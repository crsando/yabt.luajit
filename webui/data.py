"""Read-only data loader, independent ledger auditor, and comparator for yabt runs."""

from __future__ import annotations

import csv
from datetime import datetime
import json
import math
from pathlib import Path
import re
from typing import Any

# Built-in CFFEX multipliers matching sibyl.instruments (for independent PnL audit)
PRODUCT_MULTIPLIERS: dict[str, float] = {
    "IF": 300.0,
    "IH": 300.0,
    "IC": 200.0,
    "IM": 200.0,
    "T": 10000.0,
    "TF": 10000.0,
    "TS": 20000.0,
    "TL": 10000.0,
}

DEFAULT_CONFIG_PATH = "~/.yabt.luajit/config.lua"
DEFAULT_DATA_DIR = "~/data/yabt/ticks"
DEFAULT_RUNS_DIR = "~/data/yabt/runs"


def expand_path(path: str) -> Path:
    return Path(path).expanduser()


def load_global_config(config_path: str | Path | None = None) -> dict[str, Any]:
    """Read optional ~/.yabt.luajit/config.lua with pure-Python parser."""
    out: dict[str, Any] = {
        "data_dir": DEFAULT_DATA_DIR,
        "runs_dir": DEFAULT_RUNS_DIR,
        "save": True,
        "config_path": None,
    }
    p = expand_path(str(config_path)) if config_path else expand_path(DEFAULT_CONFIG_PATH)
    if not p.is_file():
        return out

    text = p.read_text(encoding="utf-8", errors="replace")
    # Strip Lua single-line comments
    cleaned = "\n".join(re.sub(r"--.*$", "", line) for line in text.splitlines())
    for key in ("data_dir", "runs_dir"):
        m = re.search(rf'\b{key}\s*=\s*["\']([^"\']+)["\']', cleaned)
        if m:
            out[key] = m.group(1)
    m_save = re.search(r"\bsave\s*=\s*(true|false)\b", cleaned)
    if m_save:
        out["save"] = m_save.group(1) == "true"
    out["config_path"] = str(p)
    return out


def _float(v: Any, default: float = 0.0) -> float:
    if v is None or v == "":
        return default
    try:
        x = float(v)
        return x if math.isfinite(x) else default
    except (TypeError, ValueError):
        return default


def _int(v: Any, default: int = 0) -> int:
    if v is None or v == "":
        return default
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return default


def _parse_ts_ms(ts_str: str | None) -> int | None:
    """Parse 'YYYY-MM-DD HH:MM:SS.mmm' (Beijing time) into epoch-like ms for diffs."""
    if not ts_str:
        return None
    s = ts_str.strip()
    if not s:
        return None
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
        try:
            dt = datetime.strptime(s, fmt)
            # Treat Beijing wall-clock consistently as UTC epoch ms
            epoch = datetime(1970, 1, 1)
            delta = dt - epoch
            return int(delta.total_seconds() * 1000 + round(delta.microseconds / 1000.0) - delta.microseconds // 1000)
        except ValueError:
            continue
    return None


def parse_bj_wall_sec(ts_str: str | None) -> int | None:
    """Convert 'YYYY-MM-DD HH:MM:SS.mmm' to Lightweight-Charts Beijing wall-clock epoch seconds."""
    if not ts_str:
        return None
    s = ts_str.strip()
    if not s:
        return None
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
        try:
            dt = datetime.strptime(s, fmt)
            return int((dt - datetime(1970, 1, 1)).total_seconds())
        except ValueError:
            continue
    return None


def product_of(contract: str) -> str:
    m = re.match(r"^([A-Za-z]+)", contract or "")
    return m.group(1).upper() if m else ""


def _read_csv(path: Path) -> list[dict[str, str]]:
    if not path.is_file():
        return []
    with path.open("r", encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f))


def _read_json(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    return json.loads(path.read_text(encoding="utf-8"))


class RunsStore:
    """Read-only index and loader for a yabt runs directory."""

    def __init__(self, runs_dir: str | Path, data_dir: str | Path | None = None):
        self.runs_dir = expand_path(str(runs_dir)).resolve()
        self.data_dir = expand_path(str(data_dir)).resolve() if data_dir else None

    def _latest_rel_path(self) -> str | None:
        latest = self.runs_dir / "latest"
        if not latest.exists() and not latest.is_symlink():
            return None
        try:
            resolved = latest.resolve()
            return resolved.relative_to(self.runs_dir).as_posix()
        except Exception:
            return None

    def list_runs(self, bot: str | None = None, query: str | None = None) -> list[dict[str, Any]]:
        if not self.runs_dir.is_dir():
            return []

        latest_rel = self._latest_rel_path()
        entries_by_rel: dict[str, dict[str, Any]] = {}
        ordered_rels: list[str] = []

        # 1. Load index.jsonl (fast path, preserves run_at timestamp)
        idx_path = self.runs_dir / "index.jsonl"
        if idx_path.is_file():
            for raw in idx_path.read_text(encoding="utf-8", errors="replace").splitlines():
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    row = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                rel = row.get("rel_path")
                if not rel:
                    continue
                run_dir = (self.runs_dir / rel).resolve()
                if not run_dir.is_dir() or not (run_dir / "manifest.json").is_file():
                    continue
                run_id = row.get("run_id") or rel.replace("/", "-")
                init_cap = _float(row.get("initial_capital"), 0.0)
                net_pnl = _float(row.get("net_pnl"), 0.0)
                item = {
                    "run_id": run_id,
                    "rel_path": rel,
                    "run_at": row.get("run_at") or "",
                    "bot_id": row.get("bot_id") or "bot",
                    "symbols": row.get("symbols") or [],
                    "from_day": row.get("from_day") or "",
                    "to_day": row.get("to_day") or "",
                    "trading_days": _int(row.get("trading_days")),
                    "initial_capital": init_cap,
                    "final_equity": _float(row.get("final_equity")),
                    "net_pnl": net_pnl,
                    "return_pct": (net_pnl / init_cap * 100.0) if init_cap > 0 else 0.0,
                    "realized_pnl": _float(row.get("realized_pnl")),
                    "unrealized_pnl": _float(row.get("unrealized_pnl")),
                    "total_fees": _float(row.get("total_fees")),
                    "total_orders": _int(row.get("total_orders")),
                    "total_trades": _int(row.get("total_trades")),
                    "valuation_status": row.get("valuation_status") or "ok",
                    "data_fingerprint": row.get("data_fingerprint"),
                    "is_latest": (rel == latest_rel),
                }
                if rel not in entries_by_rel:
                    ordered_rels.append(rel)
                entries_by_rel[rel] = item

        # 2. Fallback scan for runs not in index.jsonl (e.g., explicit out_dir inside runs_dir)
        for mpath in sorted(self.runs_dir.glob("**/manifest.json")):
            run_dir = mpath.parent.resolve()
            try:
                rel = run_dir.relative_to(self.runs_dir).as_posix()
            except ValueError:
                continue
            if rel == "latest" or rel.startswith("latest/") or rel in entries_by_rel:
                continue
            try:
                m = _read_json(mpath)
            except Exception:
                continue
            init_cap = _float(m.get("initial_capital"), 0.0)
            net_pnl = _float(m.get("net_pnl"), 0.0)
            mtime = datetime.fromtimestamp(mpath.stat().st_mtime).strftime("%Y-%m-%d %H:%M:%S")
            entries_by_rel[rel] = {
                "run_id": rel.replace("/", "-"),
                "rel_path": rel,
                "run_at": mtime,
                "bot_id": m.get("bot_id") or run_dir.name,
                "symbols": m.get("symbols") or [],
                "from_day": m.get("from_day") or "",
                "to_day": m.get("to_day") or "",
                "trading_days": _int(m.get("trading_days")),
                "initial_capital": init_cap,
                "final_equity": _float(m.get("final_equity")),
                "net_pnl": net_pnl,
                "return_pct": (net_pnl / init_cap * 100.0) if init_cap > 0 else 0.0,
                "realized_pnl": _float(m.get("realized_pnl")),
                "unrealized_pnl": _float(m.get("unrealized_pnl")),
                "total_fees": _float(m.get("total_fees")),
                "total_orders": _int(m.get("total_orders")),
                "total_trades": _int(m.get("total_trades")),
                "valuation_status": m.get("valuation_status") or "ok",
                "data_fingerprint": (m.get("data") or {}).get("fingerprint"),
                "is_latest": (rel == latest_rel),
            }
            ordered_rels.append(rel)

        runs = [entries_by_rel[r] for r in ordered_rels]
        runs.sort(key=lambda x: (x.get("run_at") or "", x.get("rel_path") or ""), reverse=True)

        if bot:
            bot_l = bot.lower()
            runs = [r for r in runs if bot_l in (r.get("bot_id") or "").lower()]
        if query:
            q = query.lower()
            runs = [
                r
                for r in runs
                if q in (r.get("bot_id") or "").lower()
                or q in (r.get("run_id") or "").lower()
                or q in " ".join(r.get("symbols") or []).lower()
                or q in (r.get("from_day") or "").lower()
                or q in (r.get("to_day") or "").lower()
            ]
        return runs

    def resolve_run_dir(self, run_id: str) -> tuple[Path, dict[str, Any]]:
        if not run_id or ".." in run_id or run_id.startswith("/"):
            raise FileNotFoundError(f"invalid run_id: {run_id}")
        runs = self.list_runs()
        if run_id == "latest":
            for r in runs:
                if r.get("is_latest"):
                    return (self.runs_dir / r["rel_path"]).resolve(), r
            if runs:
                return (self.runs_dir / runs[0]["rel_path"]).resolve(), runs[0]
            raise FileNotFoundError("no runs found")
        for r in runs:
            if r["run_id"] == run_id or r["rel_path"] == run_id:
                p = (self.runs_dir / r["rel_path"]).resolve()
                # Ensure path stays inside runs_dir
                p.relative_to(self.runs_dir)
                return p, r
        raise FileNotFoundError(f"run not found: {run_id}")

    def load_run_bundle(self, run_id: str) -> dict[str, Any]:
        run_dir, index_entry = self.resolve_run_dir(run_id)
        manifest = _read_json(run_dir / "manifest.json")
        daily_raw = _read_csv(run_dir / "daily.csv")
        trades_raw = _read_csv(run_dir / "trades.csv")
        orders_raw = _read_csv(run_dir / "orders.csv")

        trades, audit, rolls, segments = analyze_trades(trades_raw, manifest)
        daily, kpis, monthly = analyze_daily(daily_raw, manifest, rolls)
        orders, order_stats = analyze_orders(orders_raw)

        return {
            "meta": index_entry,
            "run_dir": str(run_dir),
            "manifest": manifest,
            "kpis": kpis,
            "audit": audit,
            "rolls": rolls,
            "segments": segments,
            "monthly": monthly,
            "order_stats": order_stats,
            "daily": daily,
            "trades": trades,
            "orders": orders,
        }

    def compare_runs(self, run_ids: list[str]) -> dict[str, Any]:
        bundles = [self.load_run_bundle(rid) for rid in run_ids]
        items = []
        manifests = []
        for b in bundles:
            m = b["manifest"]
            init_cap = _float(m.get("initial_capital"), 1.0) or 1.0
            curve = [
                {
                    "day": d["trading_day"],
                    "equity": d["equity"],
                    "nav": round(d["equity"] / init_cap * 100.0, 4),
                    "drawdown_pct": d["drawdown_pct"],
                }
                for d in b["daily"]
            ]
            items.append({
                "run_id": b["meta"]["run_id"],
                "bot_id": b["meta"]["bot_id"],
                "run_at": b["meta"]["run_at"],
                "from_day": m.get("from_day"),
                "to_day": m.get("to_day"),
                "symbols": m.get("symbols") or [],
                "kpis": b["kpis"],
                "audit_ok": b["audit"]["status"] == "OK",
                "curve": curve,
            })
            manifests.append((b["meta"]["run_id"], _extract_config_snapshot(m)))

        config_diff = diff_manifests(manifests)
        return {"runs": items, "config_diff": config_diff}


def analyze_trades(
    rows: list[dict[str, str]],
    manifest: dict[str, Any],
) -> tuple[list[dict[str, Any]], dict[str, Any], list[dict[str, Any]], list[dict[str, Any]]]:
    pos_by_contract: dict[str, dict[str, float]] = {}
    last_contract_by_product: dict[str, str] = {}
    trades: list[dict[str, Any]] = []
    rolls: list[dict[str, Any]] = []
    roll_by_key: dict[tuple[str, str, str, str], dict[str, Any]] = {}
    seg_map: dict[str, dict[str, Any]] = {}
    seg_order: list[str] = []

    total_fees = 0.0
    total_reported_rpnl = 0.0
    total_rebuilt_rpnl = 0.0
    all_mult_known = True
    bad_timing_count = 0
    slip_values: list[float] = []

    for r in rows:
        day = r.get("trading_day", "")
        contract = r.get("contract", "")
        prod = product_of(contract)
        side = r.get("side", "")
        qty = _int(r.get("qty"))
        price = _float(r.get("price"))
        fee = _float(r.get("fee"))
        reported_rpnl = _float(r.get("realized_pnl"))
        signal_ts = r.get("signal_ts", "")
        arrive_ts = r.get("arrive_ts", "")
        fill_ts = r.get("fill_ts", "")
        book_bid = _float(r.get("book_bid"))
        book_ask = _float(r.get("book_ask"))

        sig_ms = _parse_ts_ms(signal_ts)
        arr_ms = _parse_ts_ms(arrive_ts)
        fill_ms = _parse_ts_ms(fill_ts)
        delay_ms = (fill_ms - sig_ms) if (sig_ms is not None and fill_ms is not None) else None
        arrive_delay_ms = (arr_ms - sig_ms) if (sig_ms is not None and arr_ms is not None) else None
        if delay_ms is not None and delay_ms <= 0:
            bad_timing_count += 1

        opp_quote = book_ask if side == "buy" else book_bid
        realized_slip: float | None = None
        if opp_quote > 0:
            raw_slip = (price - book_ask) if side == "buy" else (book_bid - price)
            realized_slip = round(raw_slip, 6)
            slip_values.append(realized_slip)

        # Independent position & weighted-average realized PnL reconstruction
        st = pos_by_contract.setdefault(contract, {"qty": 0.0, "avg": 0.0})
        old_qty = st["qty"]
        old_avg = st["avg"]
        dq = float(qty if side == "buy" else -qty)
        mult = PRODUCT_MULTIPLIERS.get(prod)
        rebuilt_rpnl: float | None = 0.0 if mult is not None else None
        if mult is None:
            all_mult_known = False

        if old_qty == 0 or (old_qty * dq > 0):
            new_qty = old_qty + dq
            st["avg"] = (abs(old_qty) * old_avg + abs(dq) * price) / abs(new_qty) if new_qty != 0 else 0.0
            st["qty"] = new_qty
        else:
            close_qty = min(abs(old_qty), abs(dq))
            sign = 1.0 if old_qty > 0 else -1.0
            if mult is not None:
                rebuilt_rpnl = sign * (price - old_avg) * close_qty * mult
            new_qty = old_qty + dq
            st["qty"] = new_qty
            if new_qty == 0:
                st["avg"] = 0.0
            elif new_qty * old_qty < 0:
                st["avg"] = price

        pos_after = int(round(st["qty"]))
        product_pos_after = int(
            round(sum(v["qty"] for c, v in pos_by_contract.items() if product_of(c) == prod))
        )

        total_fees += fee
        total_reported_rpnl += reported_rpnl
        if rebuilt_rpnl is not None:
            total_rebuilt_rpnl += rebuilt_rpnl

        # Detect roll transition when product switches contract
        is_roll = False
        prev_c = last_contract_by_product.get(prod)
        if prev_c and prev_c != contract:
            # Find if previous trade on same day closed old_c (or old_c pos == 0)
            is_roll = True
            key = (day, prod, prev_c, contract)
            if key not in roll_by_key:
                # Retroactively mark same-day closing trades on prev_c as roll leg
                old_price = None
                old_fees = 0.0
                old_cnt = 0
                for prev_tr in reversed(trades):
                    if prev_tr["trading_day"] == day and prev_tr["contract"] == prev_c:
                        prev_tr["is_roll"] = True
                        old_fees += prev_tr["fee"]
                        old_cnt += 1
                        if old_price is None:
                            old_price = prev_tr["price"]
                    elif prev_tr["trading_day"] != day:
                        break
                basis = round(price - old_price, 4) if old_price is not None else None
                ev = {
                    "trading_day": day,
                    "product": prod,
                    "old_contract": prev_c,
                    "new_contract": contract,
                    "old_price": old_price,
                    "new_price": price,
                    "basis": basis,
                    "roll_fees": round(old_fees + fee, 4),
                    "legs": old_cnt + 1,
                }
                roll_by_key[key] = ev
                rolls.append(ev)
        last_contract_by_product[prod] = contract

        # Contract segment stats
        if contract not in seg_map:
            seg_order.append(contract)
            seg_map[contract] = {
                "contract": contract,
                "product": prod,
                "first_day": day,
                "last_day": day,
                "trade_count": 0,
                "buy_count": 0,
                "sell_count": 0,
                "realized_pnl": 0.0,
                "fees": 0.0,
            }
        seg = seg_map[contract]
        if day < seg["first_day"]:
            seg["first_day"] = day
        if day > seg["last_day"]:
            seg["last_day"] = day
        seg["trade_count"] += 1
        if side == "buy":
            seg["buy_count"] += 1
        else:
            seg["sell_count"] += 1
        seg["realized_pnl"] = round(seg["realized_pnl"] + reported_rpnl, 4)
        seg["fees"] = round(seg["fees"] + fee, 4)

        trades.append({
            "trading_day": day,
            "trade_id": r.get("trade_id", ""),
            "order_id": r.get("order_id", ""),
            "contract": contract,
            "product": prod,
            "side": side,
            "qty": qty,
            "price": price,
            "fee": round(fee, 4),
            "realized_pnl": round(reported_rpnl, 4),
            "rebuilt_realized_pnl": round(rebuilt_rpnl, 4) if rebuilt_rpnl is not None else None,
            "cum_realized_pnl": round(total_reported_rpnl, 4),
            "signal_ts": signal_ts,
            "arrive_ts": arrive_ts,
            "fill_ts": fill_ts,
            "delay_ms": delay_ms,
            "arrive_delay_ms": arrive_delay_ms,
            "book_bid": book_bid,
            "book_ask": book_ask,
            "opp_quote": opp_quote,
            "realized_slip": realized_slip,
            "pos_after": pos_after,
            "product_pos_after": product_pos_after,
            "is_roll": is_roll,
        })

    # Audit against manifest
    init_cap = _float(manifest.get("initial_capital"))
    final_eq = _float(manifest.get("final_equity"))
    m_rpnl = _float(manifest.get("realized_pnl"))
    m_upnl = _float(manifest.get("unrealized_pnl"))
    m_fees = _float(manifest.get("total_fees"))

    equity_diff = abs(final_eq - (init_cap + m_rpnl + m_upnl - m_fees))
    fees_diff = abs(total_fees - m_fees)
    rpnl_diff = abs(total_rebuilt_rpnl - m_rpnl) if all_mult_known else abs(total_reported_rpnl - m_rpnl)
    ok = (equity_diff < 1e-3) and (fees_diff < 1e-2) and (rpnl_diff < 1e-2) and (bad_timing_count == 0)

    audit = {
        "status": "OK" if ok else "MISMATCH",
        "equity_diff": round(equity_diff, 6),
        "fees_diff": round(fees_diff, 6),
        "realized_pnl_diff": round(rpnl_diff, 6),
        "independent_pnl_verified": all_mult_known,
        "bad_timing_count": bad_timing_count,
        "avg_slip": round(sum(slip_values) / len(slip_values), 6) if slip_values else None,
        "max_slip": round(max(slip_values), 6) if slip_values else None,
        "min_slip": round(min(slip_values), 6) if slip_values else None,
        "roll_count": len(rolls),
        "total_roll_fees": round(sum(x["roll_fees"] for x in rolls), 4),
    }

    segments = [seg_map[c] for c in seg_order]
    return trades, audit, rolls, segments


def analyze_daily(
    rows: list[dict[str, str]],
    manifest: dict[str, Any],
    rolls: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], dict[str, Any], list[dict[str, Any]]]:
    init_cap = _float(manifest.get("initial_capital"), 1000000.0)
    roll_days = {r["trading_day"] for r in rolls}

    daily: list[dict[str, Any]] = []
    peak = init_cap
    peak_day = rows[0]["trading_day"] if rows else ""
    max_dd = 0.0
    max_dd_pct = 0.0
    max_dd_peak_day = ""
    max_dd_trough_day = ""
    cur_dd_days = 0
    max_dd_days = 0

    prev_eq = init_cap
    returns: list[float] = []
    win_days = 0
    loss_days = 0
    flat_days = 0
    gross_win = 0.0
    gross_loss = 0.0
    bad_val_days = 0

    month_map: dict[str, dict[str, Any]] = {}
    month_order: list[str] = []

    for r in rows:
        day = r.get("trading_day", "")
        eq = _float(r.get("equity"))
        dpnl = _float(r.get("daily_pnl"))
        rpnl = _float(r.get("realized_pnl"))
        upnl = _float(r.get("unrealized_pnl"))
        dfee = _float(r.get("day_fees"))
        tfee = _float(r.get("total_fees"))
        dtrades = _int(r.get("day_trades"))
        open_c = _int(r.get("open_contracts"))
        vstat = r.get("valuation_status") or "ok"
        if vstat != "ok":
            bad_val_days += 1

        if eq >= peak:
            peak = eq
            peak_day = day
            cur_dd_days = 0
        else:
            cur_dd_days += 1
            if cur_dd_days > max_dd_days:
                max_dd_days = cur_dd_days

        dd = eq - peak
        dd_pct = (dd / peak * 100.0) if peak > 0 else 0.0
        if dd < max_dd:
            max_dd = dd
            max_dd_pct = dd_pct
            max_dd_peak_day = peak_day
            max_dd_trough_day = day

        ret = (dpnl / prev_eq) if prev_eq > 0 else 0.0
        returns.append(ret)
        prev_eq = eq

        if dpnl > 1e-9:
            win_days += 1
            gross_win += dpnl
        elif dpnl < -1e-9:
            loss_days += 1
            gross_loss += abs(dpnl)
        else:
            flat_days += 1

        ym = day[:7]
        if ym not in month_map:
            month_order.append(ym)
            month_map[ym] = {
                "month": ym,
                "start_equity": eq - dpnl,
                "end_equity": eq,
                "pnl": 0.0,
                "fees": 0.0,
                "trades": 0,
                "days": 0,
            }
        mm = month_map[ym]
        mm["end_equity"] = eq
        mm["pnl"] += dpnl
        mm["fees"] += dfee
        mm["trades"] += dtrades
        mm["days"] += 1

        daily.append({
            "trading_day": day,
            "equity": round(eq, 4),
            "daily_pnl": round(dpnl, 4),
            "realized_pnl": round(rpnl, 4),
            "unrealized_pnl": round(upnl, 4),
            "day_fees": round(dfee, 4),
            "total_fees": round(tfee, 4),
            "day_trades": dtrades,
            "open_contracts": open_c,
            "valuation_status": vstat,
            "drawdown": round(dd, 4),
            "drawdown_pct": round(dd_pct, 4),
            "is_roll_day": day in roll_days,
        })

    n_days = len(returns)
    final_eq = _float(manifest.get("final_equity"), daily[-1]["equity"] if daily else init_cap)
    net_pnl = _float(manifest.get("net_pnl"), final_eq - init_cap)
    ret_pct = (net_pnl / init_cap * 100.0) if init_cap > 0 else 0.0
    ann_ret_pct = (ret_pct * 252.0 / n_days) if n_days > 0 else 0.0

    sharpe: float | None = None
    ann_vol_pct: float | None = None
    if n_days >= 2:
        mean_r = sum(returns) / n_days
        var_r = sum((x - mean_r) ** 2 for x in returns) / (n_days - 1)
        std_r = math.sqrt(var_r)
        ann_vol_pct = std_r * math.sqrt(252.0) * 100.0
        if std_r > 1e-12:
            sharpe = (mean_r / std_r) * math.sqrt(252.0)

    calmar = (ann_ret_pct / abs(max_dd_pct)) if max_dd_pct < -1e-9 else None
    active_days = win_days + loss_days
    win_rate = (win_days / active_days * 100.0) if active_days > 0 else None
    profit_factor = (gross_win / gross_loss) if gross_loss > 1e-9 else None

    total_orders = _int(manifest.get("total_orders"))
    total_trades = _int(manifest.get("total_trades"))
    total_fees = _float(manifest.get("total_fees"))
    gross_pnl = net_pnl + total_fees

    kpis = {
        "initial_capital": round(init_cap, 2),
        "final_equity": round(final_eq, 2),
        "net_pnl": round(net_pnl, 2),
        "return_pct": round(ret_pct, 2),
        "ann_return_pct": round(ann_ret_pct, 2),
        "ann_vol_pct": round(ann_vol_pct, 2) if ann_vol_pct is not None else None,
        "sharpe": round(sharpe, 2) if sharpe is not None else None,
        "calmar": round(calmar, 2) if calmar is not None else None,
        "max_drawdown": round(max_dd, 2),
        "max_drawdown_pct": round(max_dd_pct, 2),
        "max_drawdown_days": max_dd_days,
        "max_drawdown_peak_day": max_dd_peak_day,
        "max_drawdown_trough_day": max_dd_trough_day,
        "realized_pnl": round(_float(manifest.get("realized_pnl")), 2),
        "unrealized_pnl": round(_float(manifest.get("unrealized_pnl")), 2),
        "total_fees": round(total_fees, 2),
        "fee_to_gross_pct": round(total_fees / abs(gross_pnl) * 100.0, 2) if abs(gross_pnl) > 1e-6 else None,
        "trading_days": n_days,
        "win_days": win_days,
        "loss_days": loss_days,
        "flat_days": flat_days,
        "win_rate_pct": round(win_rate, 2) if win_rate is not None else None,
        "profit_factor": round(profit_factor, 2) if profit_factor is not None else None,
        "total_orders": total_orders,
        "total_trades": total_trades,
        "bad_valuation_days": bad_val_days,
    }

    monthly = []
    for ym in month_order:
        mm = month_map[ym]
        base = mm["start_equity"] if mm["start_equity"] > 0 else init_cap
        monthly.append({
            "month": ym,
            "days": mm["days"],
            "trades": mm["trades"],
            "pnl": round(mm["pnl"], 2),
            "return_pct": round(mm["pnl"] / base * 100.0, 2) if base > 0 else 0.0,
            "fees": round(mm["fees"], 2),
            "end_equity": round(mm["end_equity"], 2),
        })

    return daily, kpis, monthly


def analyze_orders(rows: list[dict[str, str]]) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    orders: list[dict[str, Any]] = []
    by_status: dict[str, int] = {}
    by_reason: dict[str, int] = {}
    non_filled = 0

    for r in rows:
        status = r.get("status", "")
        reason = r.get("reason", "")
        by_status[status] = by_status.get(status, 0) + 1
        if reason:
            by_reason[reason] = by_reason.get(reason, 0) + 1
        if status != "filled":
            non_filled += 1

        orders.append({
            "order_id": r.get("order_id", ""),
            "contract": r.get("contract", ""),
            "product": product_of(r.get("contract", "")),
            "side": r.get("side", ""),
            "qty": _int(r.get("qty")),
            "filled_qty": _int(r.get("filled_qty")),
            "leaves_qty": _int(r.get("leaves_qty")),
            "limit_price": _float(r.get("limit_price")) if r.get("limit_price") else None,
            "tif": r.get("tif", ""),
            "status": status,
            "reason": reason,
            "signal_ts": r.get("signal_ts", ""),
            "arrive_ts": r.get("arrive_ts", ""),
            "fill_ts": r.get("fill_ts", ""),
            "avg_price": _float(r.get("avg_price")) if r.get("avg_price") else None,
            "tag": r.get("tag", ""),
        })

    stats = {
        "total": len(orders),
        "non_filled": non_filled,
        "by_status": by_status,
        "by_reason": by_reason,
    }
    return orders, stats


def _extract_config_snapshot(m: dict[str, Any]) -> dict[str, Any]:
    return {
        "bot_id": m.get("bot_id"),
        "from_day": m.get("from_day"),
        "to_day": m.get("to_day"),
        "symbols": m.get("symbols"),
        "initial_capital": m.get("initial_capital"),
        "roll_rehydrate": m.get("roll_rehydrate"),
        "warmup_days_req": m.get("warmup_days_req"),
        "warmup_days_act": m.get("warmup_days_act"),
        "execution": m.get("execution"),
        "fees": m.get("fees"),
        "strategies": m.get("strategies"),
        "executor": m.get("executor"),
        "data_fingerprint": (m.get("data") or {}).get("fingerprint"),
        "repos": m.get("repos"),
    }


def _flatten(obj: Any, prefix: str = "") -> dict[str, Any]:
    out: dict[str, Any] = {}
    if isinstance(obj, dict):
        for k in sorted(obj.keys()):
            sub = f"{prefix}.{k}" if prefix else str(k)
            out.update(_flatten(obj[k], sub))
    elif isinstance(obj, list):
        if all(not isinstance(x, (dict, list)) for x in obj):
            out[prefix] = obj
        else:
            for i, x in enumerate(obj):
                out.update(_flatten(x, f"{prefix}[{i}]"))
    else:
        out[prefix] = obj
    return out


def diff_manifests(named_manifests: list[tuple[str, dict[str, Any]]]) -> list[dict[str, Any]]:
    if len(named_manifests) < 2:
        return []
    flat_list = [(rid, _flatten(cfg)) for rid, cfg in named_manifests]
    all_keys = sorted({k for _, d in flat_list for k in d.keys()})
    diffs: list[dict[str, Any]] = []
    for k in all_keys:
        vals = [d.get(k) for _, d in flat_list]
        first = vals[0]
        if any(v != first for v in vals[1:]):
            diffs.append({
                "key": k,
                "values": {rid: d.get(k) for rid, d in flat_list},
            })
    return diffs
