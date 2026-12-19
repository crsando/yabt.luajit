#!/usr/bin/env python3
"""Read-only local WebUI & JSON API for yabt.luajit runs (zero third-party Python deps)."""

from __future__ import annotations

import argparse
from collections import OrderedDict
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
from pathlib import Path
import re
import shutil
import subprocess
import threading
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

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
        # Binary search for last bar with bar_time <= fill_sec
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
        # If fill_sec falls before this bar's end or is the last bar of session, snap here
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


class YabtWebServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        store: RunsStore,
        luajit_bin: str | None = None,
    ):
        self.store = store
        self.luajit_bin = luajit_bin or shutil.which("luajit")
        self.bar_cache = BarCache(max_size=64)
        super().__init__(server_address, YabtRequestHandler)


class YabtRequestHandler(BaseHTTPRequestHandler):
    server: YabtWebServer

    def log_message(self, fmt: str, *args: Any) -> None:
        # Concise request log to stderr
        print(f"[yabt-webui] {self.address_string()} {fmt % args}")

    def _send_json(self, payload: Any, status: int = HTTPStatus.OK) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_error_json(self, status: int, message: str) -> None:
        self._send_json({"error": message}, status=status)

    def _serve_static(self, rel: str) -> None:
        if rel in ("", "/"):
            rel = "index.html"
        else:
            rel = rel.lstrip("/")
        try:
            target = (STATIC_DIR / rel).resolve()
            target.relative_to(STATIC_DIR.resolve())
        except Exception:
            self._send_error_json(HTTPStatus.FORBIDDEN, "forbidden")
            return
        if not target.is_file():
            self._send_error_json(HTTPStatus.NOT_FOUND, "not found")
            return
        ctype, _ = mimetypes.guess_type(str(target))
        if not ctype:
            ctype = "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
            ctype += "; charset=utf-8"
        data = target.read_bytes()
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        cache = "public, max-age=86400" if "vendor/" in rel else "no-cache"
        self.send_header("Cache-Control", cache)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = unquote(parsed.path)
        qs = parse_qs(parsed.query)

        if path == "/" or path.startswith("/static/"):
            rel = "index.html" if path == "/" else path[len("/static/"):]
            self._serve_static(rel)
            return

        if not path.startswith("/api/"):
            self._send_error_json(HTTPStatus.NOT_FOUND, "not found")
            return

        try:
            self._handle_api(path, qs)
        except FileNotFoundError as exc:
            self._send_error_json(HTTPStatus.NOT_FOUND, str(exc))
        except ValueError as exc:
            self._send_error_json(HTTPStatus.BAD_REQUEST, str(exc))
        except Exception as exc:
            self._send_error_json(HTTPStatus.INTERNAL_SERVER_ERROR, str(exc))

    def _handle_api(self, path: str, qs: dict[str, list[str]]) -> None:
        store = self.server.store

        if path == "/api/meta":
            self._send_json({
                "runs_dir": str(store.runs_dir),
                "data_dir": str(store.data_dir) if store.data_dir else None,
                "luajit_available": bool(self.server.luajit_bin),
                "data_dir_exists": bool(store.data_dir and store.data_dir.is_dir()),
            })
            return

        if path == "/api/runs":
            bot = qs.get("bot", [None])[0]
            q = qs.get("q", [None])[0]
            runs = store.list_runs(bot=bot, query=q)
            self._send_json({"runs": runs, "total": len(runs)})
            return

        if path == "/api/compare":
            raw_ids = qs.get("ids", [""])[0]
            ids = [x.strip() for x in raw_ids.split(",") if x.strip()]
            if len(ids) < 2:
                raise ValueError("compare requires at least 2 run ids (?ids=a,b)")
            if len(ids) > 6:
                raise ValueError("compare supports at most 6 runs")
            self._send_json(store.compare_runs(ids))
            return

        # /api/runs/<run_id>[/<subresource>]
        if path.startswith("/api/runs/"):
            rest = path[len("/api/runs/"):].strip("/")
            parts = rest.split("/")
            if not parts or not parts[0]:
                raise ValueError("missing run_id")

            # Support subresources: daily, trades, orders, bars
            sub = None
            if len(parts) >= 2 and parts[-1] in ("daily", "trades", "orders", "bars"):
                sub = parts[-1]
                run_id = "/".join(parts[:-1])
            else:
                run_id = "/".join(parts)

            bundle = store.load_run_bundle(run_id)

            if sub is None:
                self._send_json({
                    "meta": bundle["meta"],
                    "run_dir": bundle["run_dir"],
                    "manifest": bundle["manifest"],
                    "kpis": bundle["kpis"],
                    "audit": bundle["audit"],
                    "rolls": bundle["rolls"],
                    "segments": bundle["segments"],
                    "monthly": bundle["monthly"],
                    "order_stats": bundle["order_stats"],
                })
                return

            if sub == "daily":
                self._send_json({
                    "run_id": bundle["meta"]["run_id"],
                    "initial_capital": bundle["kpis"]["initial_capital"],
                    "daily": bundle["daily"],
                    "rolls": bundle["rolls"],
                })
                return

            if sub == "trades":
                contract_f = qs.get("contract", [None])[0]
                roll_only = qs.get("roll_only", ["0"])[0] in ("1", "true")
                trades = bundle["trades"]
                if contract_f:
                    trades = [t for t in trades if t["contract"] == contract_f]
                if roll_only:
                    trades = [t for t in trades if t["is_roll"]]
                self._send_json({
                    "run_id": bundle["meta"]["run_id"],
                    "audit": bundle["audit"],
                    "trades": trades,
                    "total": len(trades),
                })
                return

            if sub == "orders":
                status_f = qs.get("status", [None])[0]
                non_filled = qs.get("non_filled", ["0"])[0] in ("1", "true")
                orders = bundle["orders"]
                if status_f:
                    orders = [o for o in orders if o["status"] == status_f]
                if non_filled:
                    orders = [o for o in orders if o["status"] != "filled"]
                self._send_json({
                    "run_id": bundle["meta"]["run_id"],
                    "stats": bundle["order_stats"],
                    "orders": orders,
                    "total": len(orders),
                })
                return

            if sub == "bars":
                if not self.server.luajit_bin:
                    raise RuntimeError("luajit not found on PATH; cannot synthesize bars")
                if not store.data_dir or not store.data_dir.is_dir():
                    raise FileNotFoundError(
                        f"tick data_dir not found: {store.data_dir} (set --data-dir or ~/.yabt.luajit/config.lua)"
                    )
                contract = qs.get("contract", [""])[0].strip()
                if not contract:
                    if bundle["segments"]:
                        contract = bundle["segments"][0]["contract"]
                    else:
                        raise ValueError("missing contract parameter")
                period = qs.get("period", ["15m"])[0].strip()

                # Determine date span for this contract segment (default: segment's active window)
                seg = next((s for s in bundle["segments"] if s["contract"] == contract), None)
                from_day = qs.get("from", [None])[0] or (seg["first_day"] if seg else bundle["manifest"].get("from_day"))
                to_day = qs.get("to", [None])[0] or (seg["last_day"] if seg else bundle["manifest"].get("to_day"))
                default_warmup = min(int(bundle["manifest"].get("warmup_days_req") or 3), 10)
                warmup_days = int(qs.get("warmup_days", [str(default_warmup)])[0])

                cache_key = (str(store.data_dir), contract, period, from_day, to_day, warmup_days)
                bar_payload = self.server.bar_cache.get(cache_key)
                if bar_payload is None:
                    bar_payload = export_contract_bars(
                        store.data_dir,
                        contract,
                        period,
                        from_day,
                        to_day,
                        warmup_days,
                        self.server.luajit_bin,
                    )
                    self.server.bar_cache.put(cache_key, bar_payload)

                contract_trades = [t for t in bundle["trades"] if t["contract"] == contract]
                markers = snap_trades_to_bars(bar_payload.get("bars") or [], contract_trades)
                self._send_json({
                    "run_id": bundle["meta"]["run_id"],
                    "contract": contract,
                    "period": period,
                    "from_day": from_day,
                    "to_day": to_day,
                    "warmup_days": warmup_days,
                    "bars": bar_payload.get("bars") or [],
                    "markers": markers,
                })
                return

        self._send_error_json(HTTPStatus.NOT_FOUND, "unknown api endpoint")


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
    server = YabtWebServer((args.host, args.port), store=store)

    print(f"yabt WebUI listening at http://{args.host}:{args.port} (local: http://127.0.0.1:{args.port})", flush=True)
    print(f"  runs_dir : {store.runs_dir}", flush=True)
    print(f"  data_dir : {store.data_dir} ({'OK' if store.data_dir and store.data_dir.is_dir() else 'missing'})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nshutting down yabt WebUI")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
