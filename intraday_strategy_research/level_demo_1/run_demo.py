"""level_demo_1：昨日成交量价值区（VAH / VAL）当 level，IM 主力上跑一个固定震荡策略，并跟平移后的假 level 对比。

用法（在 kline 的 uv 环境里跑，需要 duckdb / pyarrow）：
    cd ~/src/kline && uv run --with pandas --with matplotlib python \
        ~/src/yabt.luajit/intraday_strategy_research/level_demo_1/run_demo.py

第一次运行会从 ~/data/kline 的 tick 生成 1 分钟 K 线，缓存在 .cache/（约 5 秒）。
结果写到 results/ 和 figures/。规则说明见 README.md。
"""
from pathlib import Path
import duckdb
import numpy as np
import pandas as pd

HERE = Path(__file__).resolve().parent
CACHE, RES, FIG = HERE / '.cache', HERE / 'results', HERE / 'figures'
LABELS = Path.home() / 'src/kline/research/b_regime_refined/labels_natural.csv'
TICK = 0.2
SHIFTS = [-0.3, -0.2, -0.1, 0.0, 0.1, 0.2, 0.3]   # × ATR14
KS = [1.0, 1.5]                                   # 止盈 = k × R
OPEN_FEE = 0.23e-4
RNG = np.random.default_rng(20261107)


# ---------- 1. tick -> IM 主力 1 分钟 K 线 ----------
def build_bars(out):
    con = duckdb.connect()
    con.execute("SET TimeZone='Asia/Shanghai'")
    con.execute("""
    CREATE TABLE t AS SELECT ts, symbol, trading_day, last_price p, volume v, open_interest oi,
           bid_price1 b, ask_price1 a
    FROM read_parquet('~/data/kline/ctp_tick/CFFEX/*/*.parquet')
    WHERE product='IM' AND (flags & 7)=0 AND last_price IS NOT NULL;
    CREATE TABLE dc AS SELECT trading_day, symbol, max(v) vol, arg_max(oi, ts) oi_close FROM t GROUP BY ALL;
    CREATE TABLE days AS SELECT DISTINCT trading_day FROM dc;
    -- 主力 = 前一交易日收盘持仓最大的合约（因果）；首日用当日成交量最大的
    CREATE TABLE main AS
    WITH r AS (SELECT trading_day, symbol, row_number() OVER (PARTITION BY trading_day ORDER BY oi_close DESC) rn FROM dc),
         m AS (SELECT trading_day, symbol FROM r WHERE rn=1),
         d AS (SELECT trading_day, lag(trading_day) OVER (ORDER BY trading_day) pd FROM days)
    SELECT d.trading_day, coalesce(m.symbol, (SELECT symbol FROM dc WHERE dc.trading_day=d.trading_day ORDER BY vol DESC LIMIT 1)) symbol
    FROM d LEFT JOIN m ON m.trading_day=d.pd;
    CREATE TABLE tm AS SELECT t.*, v - coalesce(lag(v) OVER (PARTITION BY t.trading_day ORDER BY ts, p), 0) dv
    FROM t JOIN main USING (trading_day, symbol);
    """)
    con.execute(f"""
    COPY (
      SELECT trading_day, symbol,
        CAST(strftime(ts,'%H') AS INT)*60 + CAST(strftime(ts,'%M') AS INT)
          - CASE WHEN strftime(ts,'%H:%M') IN ('11:30','15:00') THEN 1 ELSE 0 END AS t,
        arg_min(p, ts) o, max(p) h, min(p) l, arg_max(p, ts) c, sum(dv) vol, sum(p*dv) pv,
        median(CASE WHEN a IS NOT NULL AND b IS NOT NULL THEN (a-b)/{TICK} END) spread
      FROM tm GROUP BY ALL ORDER BY trading_day, t
    ) TO '{out}' (FORMAT parquet)""")


# ---------- 2. 日线特征与昨日价值区 ----------
def value_area(x):
    """成交量分布：bar 均价按 2 点分桶，POC 向两侧扩展到 70%。"""
    px = np.where(x.vol > 0, x.pv / x.vol.where(x.vol > 0), x.c)
    vp = x.vol.groupby((px / 2).round() * 2).sum().sort_index()
    idx, w = vp.index.values, vp.values
    i = int(np.argmax(w)); lo = hi = i; acc = w[i]; tot = w.sum()
    while acc < 0.7 * tot and (lo > 0 or hi < len(w) - 1):
        up = w[hi + 1] if hi < len(w) - 1 else -1
        dn = w[lo - 1] if lo > 0 else -1
        if up >= dn: hi += 1; acc += up
        else: lo -= 1; acc += dn
    return pd.Series(dict(poc=idx[i], vah=idx[hi], val=idx[lo]))


def daily_table(b):
    g = b.groupby('trading_day', sort=True)
    d = g.agg(symbol=('symbol', 'first'), o=('o', 'first'), h=('h', 'max'), l=('l', 'min'), c=('c', 'last'))
    d['switch'] = d.symbol != d.symbol.shift()
    pc = d.c.shift()
    tr = np.maximum(d.h, pc) - np.minimum(d.l, pc)
    tr[d.switch] = (d.h - d.l)[d.switch]                      # 切换日不跨合约
    d['atr14'] = tr.rolling(14).mean().shift()                # 只用前一日及以前
    b5 = b.assign(k=b.t // 5).groupby(['trading_day', 'k']).agg(h=('h', 'max'), l=('l', 'min'))
    d['atr5'] = (b5.h - b5.l).groupby('trading_day').mean().shift()
    d = d.join(g.apply(value_area, include_groups=False))
    for k in ['h', 'l', 'c', 'poc', 'vah', 'val']:
        d['p_' + k] = d[k].shift()
    d['close_fee'] = np.where(d.index < '20230320', 3.45e-4, 2.3e-4)
    return d


def regime_map():
    lab = pd.read_csv(LABELS, dtype={'start': str, 'end': str})
    lab = lab[lab['product'] == 'IM']
    bias = {'range_up': 'up', 'trend_up': 'up', 'range_down': 'down', 'trend_down': 'down',
            'range_flat': 'flat', 'uncertain': 'unc'}
    return [(r.start, r.end, bias[r.manual_label], r.manual_label) for r in lab.itertuples()]


# ---------- 3. 探针策略 ----------
def in_window(t):
    return (585 <= t < 685) or (785 <= t < 870)   # 09:45–11:25、13:05–14:30


def simulate(arr, L, hw, a5, a14, k, close_fee):
    t, o, h, l, c, spr = arr
    n = len(t)
    i0 = int(np.searchsorted(t, 585))
    if i0 == 0 or i0 >= n: return None
    lo, hi = L - hw, L + hw
    ref = c[i0 - 1]                                    # 09:44 收盘决定角色
    if ref > hi: side = 1
    elif ref < lo: side = -1
    else: return None
    entry = hi if side > 0 else lo
    stop = lo - 0.3 * a5 if side > 0 else hi + 0.3 * a5
    R = abs(entry - stop)
    if R < 0.1 * a14:
        R = 0.1 * a14; stop = entry - side * R
    rec = dict(side=side, R=R, filled=False)
    fi = None
    for i in range(i0, n):
        through = l[i] <= entry - TICK if side > 0 else h[i] >= entry + TICK
        if through:
            if not in_window(t[i]):                    # 挂单暂停或已截止时被穿过：放弃
                return rec
            fi = i; break
        if t[i] >= 870: return rec                     # 14:30 未成交，撤单
    if fi is None: return rec
    target = entry + side * k * R
    slip = lambda j: TICK + (spr[j] if np.isfinite(spr[j]) else 4) * TICK / 2
    for j in range(fi, n):
        if (side > 0 and l[j] <= stop) or (side < 0 and h[j] >= stop):
            px = min(stop, o[j]) if side > 0 else max(stop, o[j])     # 午休跳空按开盘价
            if j == fi: px = stop
            raw, ex, why = px, px - side * slip(j), 'stop'
        elif j > fi and ((side > 0 and h[j] >= target + TICK) or (side < 0 and l[j] <= target - TICK)):
            raw, ex, why = target, target, 'target'
        elif j - fi >= 30:
            raw, ex, why = c[j], c[j] - side * slip(j), 'time'
        elif t[j] >= 894:
            raw, ex, why = c[j], c[j] - side * slip(j), 'eod'
        else:
            continue
        fee = entry * OPEN_FEE + ex * close_fee
        # grossR：不计手续费和滑点；netR：扣掉两者
        rec.update(filled=True, entry=entry, exit=ex, why=why, fill_t=int(t[fi]),
                   grossR=side * (raw - entry) / R, netR=(side * (ex - entry) - fee) / R,
                   cost_R=(fee + abs(ex - raw)) / R)
        return rec
    return rec


# ---------- 4. 主流程 ----------
def main():
    for p in (CACHE, RES, FIG): p.mkdir(exist_ok=True)
    bars_path = CACHE / 'im_1m.parquet'
    if not bars_path.exists(): build_bars(bars_path)
    b = pd.read_parquet(bars_path).sort_values(['trading_day', 't'])
    assert b.t.min() >= 570, '时区不对：第一根 K 线应在 09:30'
    d = daily_table(b)
    regimes = regime_map()
    days = d[(~d.switch) & d.atr14.notna() & d.p_vah.notna() & d.atr5.notna()]
    arrs = {k: (g.t.values, g.o.values, g.h.values, g.l.values, g.c.values, g.spread.values)
            for k, g in b.groupby('trading_day')}

    rows = []
    for day, r in days.iterrows():
        bias, label = next(((bi, lb) for s, e, bi, lb in regimes if s <= day <= e), ('none', 'none'))
        real = [r.p_h, r.p_l, r.p_c, r.p_poc, r.p_vah, r.p_val]
        hw = max(0.15 * r.atr5, 3 * TICK)
        for name in ['VAH', 'VAL']:
            base = r.p_vah if name == 'VAH' else r.p_val
            for s in SHIFTS:
                L = round((base + s * r.atr14) / TICK) * TICK
                if s != 0 and min(abs(L - x) for x in real) < 0.05 * r.atr14:
                    continue                            # 假 level 撞上了真 level，丢掉
                for k in KS:
                    z = simulate(arrs[day], L, hw, r.atr5, r.atr14, k, r.close_fee)
                    if z is None: continue
                    z.update(day=day, year=day[:4], level=name, shift=s, k=k, bias=bias, label=label,
                             atr14=r.atr14)
                    rows.append(z)
    T = pd.DataFrame(rows)
    T['role'] = np.where(T.side > 0, 'support', 'resistance')
    T['align'] = np.select([(T.bias == 'up') & (T.side > 0), (T.bias == 'down') & (T.side < 0),
                            (T.bias == 'up') & (T.side < 0), (T.bias == 'down') & (T.side > 0)],
                           ['with', 'with', 'against', 'against'], 'none')
    T['grp'] = np.where(T['shift'] == 0, 'real', 'control')
    T.to_csv(RES / 'trades.csv', index=False)

    F = T[T.filled].copy()
    F['win'] = F.netR > 0

    def summ(x):
        return pd.Series(dict(orders=len(x), fills=int(x.filled.sum()), fill_rate=x.filled.mean(),
                              win=(x.netR > 0).sum() / max(x.filled.sum(), 1),
                              E_gross=x.grossR.mean(), E_net=x.netR.mean(), sum_net=x.netR.sum()))

    shift_tab = T.groupby(['k', 'shift']).apply(summ, include_groups=False)
    shift_tab.to_csv(RES / 'shift_curve.csv')

    # ΔE 按交易日分块自助
    def delta(x, iters=2000):
        dl = sorted(x.day.unique()); pos = {v: i for i, v in enumerate(dl)}
        di = x.day.map(pos).values; real = (x.grp == 'real').values; y = x.netR.values
        sums = [np.bincount(di[m], y[m], len(dl)) for m in (real, ~real)]
        cnts = [np.bincount(di[m], None, len(dl)) for m in (real, ~real)]
        est = sums[0].sum() / cnts[0].sum() - sums[1].sum() / cnts[1].sum()
        bs = []
        for _ in range(iters):
            w = np.bincount(RNG.integers(0, len(dl), len(dl)), None, len(dl))
            bs.append((w @ sums[0]) / (w @ cnts[0]) - (w @ sums[1]) / (w @ cnts[1]))
        lo, hi = np.percentile(bs, [2.5, 97.5])
        return pd.Series(dict(n_real=int(real.sum()), n_ctrl=int((~real).sum()),
                              E_real=y[real].mean(), E_ctrl=y[~real].mean(), dE=est, ci_lo=lo, ci_hi=hi,
                              win_real=(y[real] > 0).mean(), win_ctrl=(y[~real] > 0).mean()))

    out = {}
    out['overall'] = F.groupby(['k']).apply(delta, include_groups=False)
    out['by_level'] = F.groupby(['k', 'level']).apply(delta, include_groups=False)
    out['by_year'] = F.groupby(['k', 'year']).apply(delta, include_groups=False)
    out['by_align'] = F.groupby(['k', 'align']).apply(delta, include_groups=False)
    out['by_bias_role'] = F.groupby(['k', 'bias', 'role']).apply(delta, include_groups=False)
    for name, tab in out.items():
        tab.to_csv(RES / f'delta_{name}.csv')
    R0 = F[F.grp == 'real']
    exits = R0.groupby(['k', 'why']).size().unstack(fill_value=0)
    exits.to_csv(RES / 'exit_reasons_real.csv')
    cost = R0.groupby('k').agg(cost_R=('cost_R', 'median'), R_pts=('R', 'median'))
    cost.to_csv(RES / 'cost_real.csv')

    # 图
    import matplotlib; matplotlib.use('Agg'); import matplotlib.pyplot as plt, matplotlib.dates
    fig, ax = plt.subplots(1, 3, figsize=(15, 4.2))
    for k in KS:
        s = shift_tab.loc[k]
        ax[0].plot(s.index, s.E_net, 'o-', label=f'k={k}')
        ax[1].plot(s.index, s.win * 100, 'o-', label=f'k={k}')
    ax[0].axhline(0, color='grey', lw=.8); ax[0].set_title('Net expectancy per trade (R) vs shift')
    ax[1].set_title('Win rate (%) vs shift'); ax[1].axhline(50, color='grey', lw=.8)
    for a in ax[:2]: a.set_xlabel('level shift (x ATR14), 0 = real VAH/VAL'); a.legend(); a.axvline(0, color='k', lw=.5, ls=':')
    for k in KS:
        x = R0[R0.k == k].sort_values(['day', 'fill_t'])
        ax[2].plot(pd.to_datetime(x.day), x.netR.cumsum().values, label=f'real k={k}')
        g = x.grossR.cumsum().values
        ax[2].plot(pd.to_datetime(x.day), g, ls='--', label=f'real k={k}, before cost')
    ax[2].set_title('Cumulative R, real VAH/VAL'); ax[2].axhline(0, color='grey', lw=.8); ax[2].legend(fontsize=8)
    ax[2].xaxis.set_major_formatter(matplotlib.dates.DateFormatter('%Y'))
    fig.tight_layout(); fig.savefig(FIG / 'level_demo_1.png', dpi=120)

    pd.set_option('display.width', 200)
    print('days', len(days), 'orders', len(T), 'fills', len(F))
    print(shift_tab.round(3).to_string()); print()
    for name, tab in out.items():
        print('==', name); print(tab.round(3).to_string()); print()
    print(exits.to_string()); print(cost.round(3).to_string())


if __name__ == '__main__':
    main()
