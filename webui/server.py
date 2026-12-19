#!/usr/bin/env python3
"""Read-only local WebUI & JSON API for yabt.luajit powered by FastAPI + Uvicorn."""

from __future__ import annotations

import argparse
from collections import OrderedDict
import json
from pathlib import Path
import re
import shutil
import subprocess
import threading
from typing import Any

from fastapi import FastAPI, HTTPException, Query
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
import uvicorn

try:
    from webui.data import RunsStore, load_global_config, parse_bj_wall_sec
except ImportError:
    from data import RunsStore, load_global_config, parse_bj_wall_sec

WEBUI_DIR = Path(__file__).resolve().parent
REPO_DIR = WEBUI_DIR.parent
STATIC_DIR = WEBUI_DIR / "static"
EXPORT_BARS_SCRIPT = WEBUI_DIR / "export_bars.lua"

VALID_CONTRACT_RE = re.compile(r"^[A-Za-z0-9._-]+$")
VALID_PERIOD_RE = re.compile(r"^([1-9]\d*[mh]|1d)$")


class BarCache:
    """Thread-safe bounded LRU cache for luajit-synthesized bars."""

    def __init__(self, max_size: int = 64):
        self._max_size = max_size
        self._lock = threading.Lock()
        self._data: OrderedDict[tuple[Any, ...], dict[str, Any]] = OrderedDict()

    def get(self, key: tuple[Any, ...]) -> dict[str, Any] | None:
        with self._lock:
            val = self._data.get(key)
            if val is not None:
                self._data.move_to_end(key)
            return val

    def put(self, key: tuple[Any, ...], val: dict[str, Any]) -> None:
        with self._lock:
            self._data[key] = val
            self._data.move_to_end(key)
            while len(self._data) > self._max_size:
                self._data.popitem(last=False)


def snap_trades_to_bars(bars: list[dict[str, Any]], trades: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Map each contract trade to the bar covering its fill timestamp (Beijing wall-clock)."""
    if not bars or not trades:
        return []

    bar_times = [b["time"] for b in bars]
    bar_ends = [b["time_end"] for b in bars]
    markers: list[dict[str, Any]] = []

    for tr in trades:
        fill_sec = parse_bj_wall_sec(tr.get("fill_ts"))
        if fill_sec is None:
            continue
        lo, hi = 0, len(bar_times) - 1
        idx = -1
        while lo <= hi:
            mid = (lo + hi) // 2
            if bar_times[mid] <= fill_sec:
                idx = mid
                lo = mid + 1
            else:
                hi = mid - 1
        if idx < 0:
            idx = 0
        if idx + 1 < len(bar_times) and fill_sec >= bar_ends[idx] and fill_sec >= bar_times[idx + 1]:
            idx += 1

        markers.append({
            "time": bar_times[idx],
            "trade_id": tr["trade_id"],
            "order_id": tr["order_id"],
            "contract": tr["contract"],
            "side": tr["side"],
            "qty": tr["qty"],
            "price": tr["price"],
            "opp_quote": tr["opp_quote"],
            "realized_slip": tr["realized_slip"],
            "realized_pnl": tr["realized_pnl"],
            "fee": tr["fee"],
            "signal_ts": tr["signal_ts"],
            "fill_ts": tr["fill_ts"],
            "pos_after": tr["pos_after"],
            "is_roll": tr["is_roll"],
        })

    markers.sort(key=lambda m: (m["time"], m["fill_ts"], m["trade_id"]))
    return markers


def export_contract_bars(
    data_dir: Path,
    contract: str,
    period: str,
    from_day: str,
    to_day: str,
    warmup_days: int,
    luajit_bin: str,
) -> dict[str, Any]:
    if not VALID_CONTRACT_RE.match(contract):
        raise ValueError(f"invalid contract: {contract}")
    if not VALID_PERIOD_RE.match(period):
        raise ValueError(f"invalid period: {period}")
    if not data_dir or not data_dir.is_dir():
        raise FileNotFoundError(f"data_dir not found: {data_dir}")

    cmd = [
        luajit_bin,
        str(EXPORT_BARS_SCRIPT),
        str(data_dir),
        contract,
        period,
        from_day,
        to_day,
        str(max(0, min(warmup_days, 30))),
    ]
    proc = subprocess.run(
        cmd,
        cwd=str(REPO_DIR),
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "export_bars failed").strip()
        raise RuntimeError(err)
    return json.loads(proc.stdout)


def create_app(store: RunsStore, luajit_bin: str | None = None) -> FastAPI:
    app = FastAPI(title="yabt WebUI", description="Read-only backtest runs browser and auditor")
    luajit = luajit_bin or shutil.which("luajit")
    bar_cache = BarCache(max_size=64)

    def _load_bundle(run_id: str) -> dict[str, Any]:
        try:
            return store.load_run_bundle(run_id)
        except FileNotFoundError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

    @app.get("/")
    def index() -> FileResponse:
        return FileResponse(STATIC_DIR / "index.html")

    @app.get("/api/meta")
    def api_meta() -> dict[str, Any]:
        return {
            "runs_dir": str(store.runs_dir),
            "data_dir": str(store.data_dir) if store.data_dir else None,
            "luajit_available": bool(luajit),
            "data_dir_exists": bool(store.data_dir and store.data_dir.is_dir()),
        }

    @app.get("/api/runs")
    def api_runs(bot: str | None = None, q: str | None = None) -> dict[str, Any]:
        runs = store.list_runs(bot=bot, query=q)
        return {"runs": runs, "total": len(runs)}

    @app.get("/api/compare")
    def api_compare(ids: str = Query(..., description="Comma-separated 2..6 run ids")) -> dict[str, Any]:
        id_list = [x.strip() for x in ids.split(",") if x.strip()]
        if len(id_list) < 2:
            raise HTTPException(status_code=400, detail="compare requires at least 2 run ids")
        if len(id_list) > 6:
            raise HTTPException(status_code=400, detail="compare supports at most 6 runs")
        try:
            return store.compare_runs(id_list)
        except FileNotFoundError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc

    # Subresources must be declared before the catch-all {run_id:path} route
    @app.get("/api/runs/{run_id:path}/daily")
    def api_run_daily(run_id: str) -> dict[str, Any]:
        bundle = _load_bundle(run_id)
        return {
            "run_id": bundle["meta"]["run_id"],
            "initial_capital": bundle["kpis"]["initial_capital"],
            "daily": bundle["daily"],
            "rolls": bundle["rolls"],
        }

    @app.get("/api/runs/{run_id:path}/trades")
    def api_run_trades(
        run_id: str,
        contract: str | None = None,
        roll_only: bool = False,
    ) -> dict[str, Any]:
        bundle = _load_bundle(run_id)
        trades = bundle["trades"]
        if contract:
            trades = [t for t in trades if t["contract"] == contract]
        if roll_only:
            trades = [t for t in trades if t["is_roll"]]
        return {
            "run_id": bundle["meta"]["run_id"],
            "audit": bundle["audit"],
            "trades": trades,
            "total": len(trades),
        }

    @app.get("/api/runs/{run_id:path}/orders")
    def api_run_orders(
        run_id: str,
        status: str | None = None,
        non_filled: bool = False,
    ) -> dict[str, Any]:
        bundle = _load_bundle(run_id)
        orders = bundle["orders"]
        if status:
            orders = [o for o in orders if o["status"] == status]
        if non_filled:
            orders = [o for o in orders if o["status"] != "filled"]
        return {
            "run_id": bundle["meta"]["run_id"],
            "stats": bundle["order_stats"],
            "orders": orders,
            "total": len(orders),
        }

    @app.get("/api/runs/{run_id:path}/bars")
    def api_run_bars(
        run_id: str,
        contract: str = "",
        period: str = Query("15m", pattern=VALID_PERIOD_RE.pattern),
        from_day: str | None = Query(None, alias="from"),
        to_day: str | None = Query(None, alias="to"),
        warmup_days: int | None = Query(None, ge=0, le=30),
    ) -> dict[str, Any]:
        if not luajit:
            raise HTTPException(status_code=500, detail="luajit not found on PATH; cannot synthesize bars")
        if not store.data_dir or not store.data_dir.is_dir():
            raise HTTPException(
                status_code=404,
                detail=f"tick data_dir not found: {store.data_dir} (set --data-dir or ~/.yabt.luajit/config.lua)",
            )

        bundle = _load_bundle(run_id)
        sym = contract.strip()
        if not sym:
            if bundle["segments"]:
                sym = bundle["segments"][0]["contract"]
            else:
                raise HTTPException(status_code=400, detail="missing contract parameter")
        if not VALID_CONTRACT_RE.match(sym):
            raise HTTPException(status_code=400, detail=f"invalid contract: {sym}")

        seg = next((s for s in bundle["segments"] if s["contract"] == sym), None)
        eff_from = from_day or (seg["first_day"] if seg else bundle["manifest"].get("from_day"))
        eff_to = to_day or (seg["last_day"] if seg else bundle["manifest"].get("to_day"))
        eff_warmup = (
            warmup_days
            if warmup_days is not None
            else min(int(bundle["manifest"].get("warmup_days_req") or 3), 10)
        )

        cache_key = (str(store.data_dir), sym, period, eff_from, eff_to, eff_warmup)
        bar_payload = bar_cache.get(cache_key)
        if bar_payload is None:
            try:
                bar_payload = export_contract_bars(
                    store.data_dir, sym, period, eff_from, eff_to, eff_warmup, luajit
                )
            except FileNotFoundError as exc:
                raise HTTPException(status_code=404, detail=str(exc)) from exc
            except ValueError as exc:
                raise HTTPException(status_code=400, detail=str(exc)) from exc
            except Exception as exc:
                raise HTTPException(status_code=500, detail=str(exc)) from exc
            bar_cache.put(cache_key, bar_payload)

        contract_trades = [t for t in bundle["trades"] if t["contract"] == sym]
        markers = snap_trades_to_bars(bar_payload.get("bars") or [], contract_trades)
        return {
            "run_id": bundle["meta"]["run_id"],
            "contract": sym,
            "period": period,
            "from_day": eff_from,
            "to_day": eff_to,
            "warmup_days": eff_warmup,
            "bars": bar_payload.get("bars") or [],
            "markers": markers,
        }

    @app.get("/api/runs/{run_id:path}")
    def api_run_detail(run_id: str) -> dict[str, Any]:
        bundle = _load_bundle(run_id)
        return {
            "meta": bundle["meta"],
            "run_dir": bundle["run_dir"],
            "manifest": bundle["manifest"],
            "kpis": bundle["kpis"],
            "audit": bundle["audit"],
            "rolls": bundle["rolls"],
            "segments": bundle["segments"],
            "monthly": bundle["monthly"],
            "order_stats": bundle["order_stats"],
        }

    app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")
    return app


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="yabt.luajit read-only WebUI for inspecting backtest runs")
    p.add_argument("--runs-dir", help="Runs directory (default: ~/.yabt.luajit/config.lua or ~/data/yabt/runs)")
    p.add_argument("--data-dir", help="Tick .ybt directory for K-line replay (default: ~/.yabt.luajit/config.lua or ~/data/yabt/ticks)")
    p.add_argument("--host", default="0.0.0.0", help="Bind host (default: 0.0.0.0, LAN accessible)")
    p.add_argument("--port", type=int, default=8765, help="Bind port (default: 8765)")
    return p


def main() -> None:
    args = build_arg_parser().parse_args()
    gcfg = load_global_config()
    runs_dir = args.runs_dir or gcfg["runs_dir"]
    data_dir = args.data_dir or gcfg["data_dir"]

    store = RunsStore(runs_dir=runs_dir, data_dir=data_dir)
    app = create_app(store=store)

    print(f"yabt WebUI listening at http://{args.host}:{args.port} (local: http://127.0.0.1:{args.port})", flush=True)
    print(f"  runs_dir : {store.runs_dir}", flush=True)
    print(f"  data_dir : {store.data_dir} ({'OK' if store.data_dir and store.data_dir.is_dir() else 'missing'})", flush=True)
    uvicorn.run(app, host=args.host, port=args.port, log_level="info")


if __name__ == "__main__":
    main()
