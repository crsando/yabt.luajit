#!/usr/bin/env python3
"""Offline unit & HTTP integration tests for yabt.luajit/webui."""

from __future__ import annotations

import json
from pathlib import Path
import tempfile
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import urlopen

from webui.data import RunsStore, load_global_config
from webui.server import YabtWebServer, snap_trades_to_bars


def _write_sample_run(
    runs_dir: Path,
    rel: str,
    bot_id: str,
    slippage_ticks: int = 1,
    tamper_fee: float | None = None,
) -> dict:
    rdir = runs_dir / rel
    rdir.mkdir(parents=True, exist_ok=True)

    # IM multiplier = 200:
    # T-1 IM2509 buy 1 @ 7400.2 (ask 7400.0, slip +0.2), fee 34.04
    # T-2 IM2509 sell 1 @ 7390.0 (bid 7390.2, slip +0.2), fee 33.99, rpnl = (7390.0 - 7400.2) * 200 = -2040.0
    # T-3 IM2512 buy 1 @ 7170.2 (ask 7170.0, slip +0.2), fee 32.98, rpnl = 0 (roll leg on same day)
    total_fees = 34.04 + 33.99 + 32.98
    m_fees = tamper_fee if tamper_fee is not None else total_fees
    rpnl = -2040.0
    upnl = 400.0
    init_cap = 1000000.0
    final_eq = init_cap + rpnl + upnl - m_fees

    manifest = {
        "bot_id": bot_id,
        "symbols": ["IM.main"],
        "from_day": "2025-09-15",
        "to_day": "2025-09-16",
        "trading_days": 2,
        "warmup_days_req": 3,
        "warmup_days_act": 3,
        "roll_rehydrate": True,
        "initial_capital": init_cap,
        "final_equity": final_eq,
        "net_pnl": final_eq - init_cap,
        "realized_pnl": rpnl,
        "unrealized_pnl": upnl,
        "total_fees": m_fees,
        "total_orders": 4,
        "total_trades": 3,
        "valuation_status": "ok",
        "execution": {
            "latency_ms": 500,
            "response_latency_ms": 0,
            "slippage_ticks": slippage_ticks,
            "book_size": False,
        },
        "fees": {"IM": {"rate": 0.000023}},
        "strategies": [{"id": "dual_ma", "name": "dual_ma", "params": {"period": "15m", "fast": 5, "slow": 20}}],
        "executor": {"name": "simple_executor", "params": {"chase": True}},
        "data": {"fingerprint": "abcd1234", "days_loaded": 2},
    }
    (rdir / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    (rdir / "daily.csv").write_text(
        "trading_day,equity,daily_pnl,realized_pnl,unrealized_pnl,day_fees,total_fees,day_trades,open_contracts,valuation_status\n"
        f"2025-09-15,999965.96,-34.04,0,0,34.04,34.04,1,1,ok\n"
        f"2025-09-16,{final_eq:.2f},{final_eq - 999965.96:.2f},-2040.00,400.00,66.97,{m_fees:.2f},2,1,ok\n",
        encoding="utf-8",
    )

    (rdir / "trades.csv").write_text(
        "trading_day,trade_id,order_id,contract,side,qty,price,fee,realized_pnl,signal_ts,arrive_ts,fill_ts,book_bid,book_ask\n"
        "2025-09-15,T-1,o-1,IM2509,buy,1,7400.2,34.04,0,2025-09-15 09:45:00.000,2025-09-15 09:45:00.500,2025-09-15 09:45:00.500,7399.8,7400.0\n"
        "2025-09-16,T-2,o-2,IM2509,sell,1,7390.0,33.99,-2040.0,2025-09-16 00:00:00.000,2025-09-16 00:00:00.500,2025-09-16 09:30:00.200,7390.2,7390.6\n"
        "2025-09-16,T-3,o-3,IM2512,buy,1,7170.2,32.98,0,2025-09-16 09:30:00.200,2025-09-16 09:30:00.700,2025-09-16 09:30:00.700,7169.8,7170.0\n",
        encoding="utf-8",
    )

    (rdir / "orders.csv").write_text(
        "order_id,contract,side,qty,filled_qty,leaves_qty,limit_price,tif,status,reason,signal_ts,arrive_ts,fill_ts,avg_price,tag\n"
        "o-1,IM2509,buy,1,1,0,,IOC,filled,,2025-09-15 09:45:00.000,2025-09-15 09:45:00.500,2025-09-15 09:45:00.500,7400.2,\n"
        "o-2,IM2509,sell,1,1,0,,IOC,filled,,2025-09-16 00:00:00.000,2025-09-16 00:00:00.500,2025-09-16 09:30:00.200,7390.0,\n"
        "o-3,IM2512,buy,1,1,0,,IOC,filled,,2025-09-16 09:30:00.200,2025-09-16 09:30:00.700,2025-09-16 09:30:00.700,7170.2,\n"
        "o-4,IM2512,buy,1,0,1,,IOC,canceled,no_opponent_quote,2025-09-16 14:00:00.000,2025-09-16 14:00:00.500,2025-09-16 14:00:00.500,,\n",
        encoding="utf-8",
    )

    entry = {
        "run_at": "2026-12-19 22:00:00",
        "run_id": rel.replace("/", "-"),
        "rel_path": rel,
        "bot_id": bot_id,
        "symbols": ["IM.main"],
        "from_day": "2025-09-15",
        "to_day": "2025-09-16",
        "trading_days": 2,
        "initial_capital": init_cap,
        "final_equity": final_eq,
        "net_pnl": final_eq - init_cap,
        "realized_pnl": rpnl,
        "unrealized_pnl": upnl,
        "total_fees": m_fees,
        "total_orders": 4,
        "total_trades": 3,
        "valuation_status": "ok",
    }
    with (runs_dir / "index.jsonl").open("a", encoding="utf-8") as f:
        f.write(json.dumps(entry) + "\n")
    return entry


class WebUITest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="yabt_webui_test_")
        self.root = Path(self.tmp.name)
        self.runs_dir = self.root / "runs"
        self.runs_dir.mkdir()

        self.e1 = _write_sample_run(self.runs_dir, "2026-12-19/220001-dual_ma-aaaaaaaa", "dual_ma", slippage_ticks=1)
        self.e2 = _write_sample_run(self.runs_dir, "2026-12-19/220002-dual_ma-bbbbbbbb", "dual_ma", slippage_ticks=0)
        (self.runs_dir / "latest").symlink_to("2026-12-19/220002-dual_ma-bbbbbbbb")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_load_global_config(self) -> None:
        missing = load_global_config(self.root / "none.lua")
        self.assertEqual(missing["runs_dir"], "~/data/yabt/runs")
        self.assertTrue(missing["save"])

        cfg_file = self.root / "config.lua"
        cfg_file.write_text(
            '-- comment\nreturn {\n  data_dir = "~/d1", -- trailing\n  runs_dir = "~/r1",\n  save = false,\n}\n',
            encoding="utf-8",
        )
        loaded = load_global_config(cfg_file)
        self.assertEqual(loaded["data_dir"], "~/d1")
        self.assertEqual(loaded["runs_dir"], "~/r1")
        self.assertFalse(loaded["save"])

    def test_store_audit_roll_and_compare(self) -> None:
        store = RunsStore(self.runs_dir)
        runs = store.list_runs()
        self.assertEqual(len(runs), 2)
        latest_flags = {r["run_id"]: r["is_latest"] for r in runs}
        self.assertTrue(latest_flags[self.e2["run_id"]])
        self.assertFalse(latest_flags[self.e1["run_id"]])

        bundle = store.load_run_bundle(self.e1["run_id"])
        self.assertEqual(bundle["audit"]["status"], "OK")
        self.assertTrue(bundle["audit"]["independent_pnl_verified"])
        self.assertEqual(bundle["audit"]["bad_timing_count"], 0)
        self.assertAlmostEqual(bundle["audit"]["avg_slip"], 0.2, places=6)

        # Roll detection & contract segments
        self.assertEqual(len(bundle["rolls"]), 1)
        roll = bundle["rolls"][0]
        self.assertEqual(roll["old_contract"], "IM2509")
        self.assertEqual(roll["new_contract"], "IM2512")
        self.assertAlmostEqual(roll["basis"], -219.8, places=4)
        self.assertTrue(bundle["trades"][1]["is_roll"])
        self.assertTrue(bundle["trades"][2]["is_roll"])
        self.assertEqual([s["contract"] for s in bundle["segments"]], ["IM2509", "IM2512"])

        # Order stats
        self.assertEqual(bundle["order_stats"]["non_filled"], 1)
        self.assertEqual(bundle["order_stats"]["by_reason"]["no_opponent_quote"], 1)

        # Multi-run compare detects slippage_ticks difference
        cmp = store.compare_runs([self.e1["run_id"], self.e2["run_id"]])
        diff_keys = {d["key"] for d in cmp["config_diff"]}
        self.assertIn("execution.slippage_ticks", diff_keys)

        # Tampered ledger triggers MISMATCH
        bad = _write_sample_run(self.runs_dir, "2026-12-19/220003-bad-cccccccc", "bad_bot", tamper_fee=999.0)
        bad_bundle = store.load_run_bundle(bad["run_id"])
        self.assertEqual(bad_bundle["audit"]["status"], "MISMATCH")

    def test_snap_trades_to_bars(self) -> None:
        bars = [
            {"time": 1757928600, "time_end": 1757929500},  # 2025-09-15 09:30..09:45
            {"time": 1757929500, "time_end": 1757930400},  # 2025-09-15 09:45..10:00
        ]
        trades = [{
            "trade_id": "T-1", "order_id": "o-1", "contract": "IM2509", "side": "buy",
            "qty": 1, "price": 7400.2, "opp_quote": 7400.0, "realized_slip": 0.2,
            "realized_pnl": 0.0, "fee": 34.04, "pos_after": 1, "is_roll": False,
            "signal_ts": "2025-09-15 09:45:00.000", "fill_ts": "2025-09-15 09:45:00.500",
        }]
        markers = snap_trades_to_bars(bars, trades)
        self.assertEqual(len(markers), 1)
        self.assertEqual(markers[0]["time"], 1757929500)

    def test_http_endpoints(self) -> None:
        store = RunsStore(self.runs_dir)
        srv = YabtWebServer(("127.0.0.1", 0), store=store)
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            base = f"http://127.0.0.1:{port}"
            with urlopen(f"{base}/") as r:
                self.assertEqual(r.status, 200)
                self.assertIn("yabt", r.read().decode("utf-8"))

            with urlopen(f"{base}/static/vendor/lightweight-charts.standalone.production.js") as r:
                self.assertEqual(r.status, 200)
                self.assertGreater(len(r.read()), 10000)

            with urlopen(f"{base}/api/runs") as r:
                runs = json.loads(r.read().decode("utf-8"))
                self.assertEqual(runs["total"], 2)

            with urlopen(f"{base}/api/runs/latest") as r:
                detail = json.loads(r.read().decode("utf-8"))
                self.assertEqual(detail["audit"]["status"], "OK")

            with urlopen(f"{base}/api/runs/latest/orders?non_filled=1") as r:
                orders = json.loads(r.read().decode("utf-8"))
                self.assertEqual(orders["total"], 1)

            ids = f"{self.e1['run_id']},{self.e2['run_id']}"
            with urlopen(f"{base}/api/compare?ids={ids}") as r:
                cmp = json.loads(r.read().decode("utf-8"))
                self.assertEqual(len(cmp["runs"]), 2)

            with self.assertRaises(HTTPError) as ctx:
                urlopen(f"{base}/api/runs/..%2Fetc%2Fpasswd")
            self.assertEqual(ctx.exception.code, 404)
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
