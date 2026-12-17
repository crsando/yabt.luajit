#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyarrow>=15", "numpy>=1.26"]
# ///
"""把 kline 清洗好的 ctp_tick Parquet 转成 LuaJIT 可 mmap 的 .ybt 日文件。

Parquet 是事实来源，.ybt 只是可随时重建的缓存。格式定义见 docs/data.md，
必须与 lua/yabt/tickfile.lua 中的 cdef 保持一致。

用法:
    tools/export_ticks.py --days 20250902 --out .cache/ticks
    tools/export_ticks.py --month 202509 --out .cache/ticks
    tools/export_ticks.py --year 2025            # 默认输出到 ~/data/yabt/ticks
"""
from __future__ import annotations

import argparse
import glob
import os
import struct
import sys
import time

import numpy as np
import pyarrow.parquet as pq

MAGIC = b"YBT1"
VERSION = 1
HEADER_SIZE = 64
SYMBOL_SIZE = 32
TICK_SIZE = 64

TICK_DTYPE = np.dtype(
    [
        ("ts_us", "<i8"),
        ("last", "<f8"),
        ("bid", "<f8"),
        ("ask", "<f8"),
        ("turnover", "<f8"),
        ("volume", "<i4"),
        ("oi", "<i4"),
        ("bid_vol", "<i4"),
        ("ask_vol", "<i4"),
        ("seq", "<i4"),
        ("sym", "<u2"),
        ("flags", "u1"),
        ("_pad", "u1"),
    ]
)
assert TICK_DTYPE.itemsize == TICK_SIZE

COLUMNS = [
    "ts", "symbol", "last_price", "bid_price1", "ask_price1", "turnover",
    "volume", "open_interest", "bid_volume1", "ask_volume1", "seq", "flags",
]


def _floats(table, name):
    """NULL 价格 / 成交额写成 0：与 CTP 的“无效价”语义一致，也让 JIT 不必处理 NaN。"""
    return table[name].combine_chunks().to_numpy(zero_copy_only=False).astype("f8")


def _ints(table, name):
    return table[name].combine_chunks().to_numpy(zero_copy_only=False)


def convert(src: str, dst: str, day: str) -> int:
    table = pq.read_table(src, columns=COLUMNS)
    n = table.num_rows
    symbols_arr = table["symbol"].combine_chunks().to_numpy(zero_copy_only=False).astype("U16")
    seq = _ints(table, "seq")
    # 文件内每个合约一段连续行，段内按 seq（源文件顺序）。回放时 k 路归并。
    order = np.lexsort((seq, symbols_arr))
    symbols, sym_ids, counts = np.unique(symbols_arr[order], return_inverse=True, return_counts=True)

    rows = np.zeros(n, dtype=TICK_DTYPE)
    rows["ts_us"] = table["ts"].cast("int64").combine_chunks().to_numpy()[order]
    for field, col in (("last", "last_price"), ("bid", "bid_price1"), ("ask", "ask_price1"), ("turnover", "turnover")):
        rows[field] = np.nan_to_num(_floats(table, col), nan=0.0)[order]
    for field, col in (("volume", "volume"), ("oi", "open_interest"), ("bid_vol", "bid_volume1"),
                       ("ask_vol", "ask_volume1"), ("seq", "seq"), ("flags", "flags")):
        rows[field] = _ints(table, col)[order]
    rows["sym"] = sym_ids

    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = f"{dst}.tmp-{os.getpid()}"
    with open(tmp, "wb") as f:
        # magic, version, tick_size, nsymbols, nrows, trading_day, 其余保留
        header = struct.pack("<4sIIIQI", MAGIC, VERSION, TICK_SIZE, len(symbols), n, int(day))
        f.write(header.ljust(HEADER_SIZE, b"\0"))
        start = 0
        for symbol, count in zip(symbols, counts):
            f.write(struct.pack("<16sQQ", str(symbol).encode(), start, int(count)))
            start += int(count)
        rows.tofile(f)
    os.replace(tmp, dst)
    return n


def select_days(src_root: str, args) -> list[str]:
    files = sorted(glob.glob(os.path.join(src_root, "*", "*.parquet")))
    if args.days:
        want = set(args.days.split(","))
        return [f for f in files if os.path.basename(f)[:8] in want]
    if args.month:
        return [f for f in files if os.path.basename(f).startswith(args.month)]
    if args.year:
        return [f for f in files if os.path.basename(f).startswith(args.year)]
    return []


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", default=os.path.expanduser("~/data/kline/ctp_tick/CFFEX"))
    ap.add_argument("--out", default=os.path.expanduser("~/data/yabt/ticks"))
    ap.add_argument("--exchange", default="CFFEX")
    ap.add_argument("--days", help="逗号分隔，如 20250902,20251103")
    ap.add_argument("--month", help="如 202509")
    ap.add_argument("--year", help="如 2025")
    ap.add_argument("--force", action="store_true", help="覆盖已有文件")
    args = ap.parse_args(argv)

    files = select_days(args.src, args)
    if not files:
        print("no parquet selected (use --days / --month / --year)", file=sys.stderr)
        return 1

    t0 = time.time()
    total = done = 0
    for path in files:
        day = os.path.basename(path)[:8]
        dst = os.path.join(args.out, args.exchange, day[:4], f"{day}.ybt")
        if not args.force and os.path.exists(dst):
            continue
        total += convert(path, dst, day)
        done += 1
    print(f"{done} days, {total} rows, {time.time() - t0:.1f}s -> {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
