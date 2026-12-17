# K 线区间、标签与对齐调研

> 2026-11-07 调研，目的是确定 yabt 合成 K 线时的区间开闭、时间戳标签、对齐锚点和时段边界处理。结论和规范见 [bars.md](bars.md)。
>
> **标注**：【源码】读过源码；【文档】读过官方文档；【二手】只读到转载或搜索摘要；【推断】是推导；【未验证】没读到（凭经验，用之前要核对）。

## 1. 问题拆开是四件事

“9:15 的 5 分钟线是 9:10–9:15 还是 9:15–9:20”其实混着四个独立的问题：

1. **区间开闭**：落在边界上的那个时刻（9:20:00.000）归哪一根。一个时刻只能属于一根，所以“左闭右闭”不可能成立，只能在 `[start, end)` 和 `(start, end]` 之间选。
2. **标签**：一根 K 线用起点还是终点当它的时间戳。这是显示和存储的约定。
3. **可见时刻**：策略最早什么时候能看到这根 K 线。不管标签怎么贴，都只能是 `end`（或者更晚）。**把标签当成可见时刻，是多周期回测里最隐蔽的未来函数。**
4. **对齐锚点**：网格从哪里开始数，是整点、每个时段的开盘，还是全天连续计数。另外还有午休要不要跨、时段收盘不满周期怎么办、集合竞价和收盘快照归哪一根。

## 2. 各家做法

| 引擎 / 工具 | 区间 | 标签 | 对齐 | 核实 |
|---|---|---|---|---|
| NautilusTrader | 默认 `(start, end]`，可选 `[start, end)` | 默认终点 | 时钟对齐，可加 origin offset，不认交易时段 | 【源码】 |
| TradingView | `[start, end)` | 起点 | 时段开盘，每个时段重新起算，最后一根截断 | 【文档】 |
| vn.py `BarGenerator` | 按分钟 floor | 起点 | **整点对齐**（分钟数 / 小时数） | 【源码】 |
| TqSdk | `[start, end)` | 起点（“K线起点时间”） | — | 【文档】 |
| QuantConnect LEAN | `[Time, EndTime)` | 同时存起点和终点 | — | 【源码】（推送时机【未验证】） |
| kline `research_b_data.py` | `[start, end)`，收盘快照夹进最后一根 | 起点（同时存 `bar_end`） | 时段开盘，09:30 / 13:00 各自重新起算 | 【源码】 |
| pandas `resample` | 分钟级默认 `closed='left'` | 分钟级默认 `label='left'` | 默认从 epoch 起算（`origin='start_day'`） | 【未验证】 |
| Backtrader resample | 实际是 `(start, end]` | 终点（`rightedge=True`） | — | 【未验证】 |
| Zipline | — | 终点（美股第一根 9:31） | — | 【未验证】 |
| 通达信 / 文华 / 聚宽 / 米筐 / Wind | `[start, end)` | 终点（A 股第一根 9:31） | 时段开盘（A 股 60 分钟线标 10:30、11:30、14:00、15:00） | 【未验证】 |

### 2.1 NautilusTrader【源码】

commit `c3bde0c1b8d1b120c78146b7923ea266323234ba`。

`crates/data/src/engine/config.rs` 的默认值：

| 配置 | 默认 | 含义 |
|---|---|---|
| `time_bars_interval_type` | `LeftOpen` | `(start, end]`；`RightOpen` 是 `[start, end)` |
| `time_bars_timestamp_on_close` | `true` | `ts_event` 取收盘时刻 |
| `time_bars_build_with_no_updates` | `true` | 没有行情也出空 bar |
| `time_bars_skip_first_non_full_bar` | `false` | 中途启动时不满周期的第一根照样发 |
| `time_bars_build_delay` | 0 | 出 bar 前可延迟若干微秒，等迟到数据 |

`crates/data/src/aggregation.rs` 里值得注意的几点：

- 约 1804 行：`RightOpen` 时 `ts_event` 固定取开盘时刻，`timestamp_on_close` 不起作用。所以**它不支持“右开 + 终点标签”**，而这恰恰是国内行情软件的组合。
- `ts_init` 总是收盘时刻，bar 按 `ts_init` 进入事件流。标签（`ts_event`）和可见时刻（`ts_init`）是分开的两个字段。
- 回测模式下，左开时正好落在边界上的更新，会先挂起这次收线（`historical_event_at_ts_init`），等同一时刻的更新都进了当前 bar 再关闭（`flush_pending_historical_bar`）。
- bar 只存 `ts_event`、`ts_init`，不存起点。
- 不认交易时段：中国期货的午休、夜盘间隙会出空 bar，1 小时线对不齐 10:30（见 [research-nautilus.md](research-nautilus.md) 第 444 行附近）。

和 yabt 交叉验证时，要配成 `RightOpen`（这样标签变成起点，和我们一致），并且要处理它的空 bar 和时钟对齐。

### 2.2 TradingView【文档】

来源：[How bars are built](https://www.tradingview.com/support/solutions/43000796857-how-bars-are-built/)、[Charting Library: Trading sessions](https://www.tradingview.com/charting-library-docs/latest/connecting_data/Trading-Sessions/)，2026-11-07 读取。

- 日内 K 线的网格从**时段开盘**开始数。
- 时段收盘时当前 bar 在收盘处结束，不满周期也收。例：09:30–16:00 的 4 小时线是 09:30–13:30、13:30–16:00。
- 一天多个时段（有午休）时，**每个时段通常从新的一根开始**。文档的例子：09:00–11:30、13:00–15:00 的 1 小时线是 9:00、10:00、11:00–11:30（短），下午从 13:00 重新开始，午休不计入任何 bar。
- 例外：有些品种把多个时段当作一张连续网格；有些交易所的网格对齐整点而不是开盘分钟。
- 时段结束时刻是开区间；`0930-1630` 的 1 小时线标 9:30、10:30……15:30。即 `[start, end)` 加起点标签。
- 历史 bar 按当时生效的交易时间切；夜盘用 `F` 前缀归入下一交易日。
- 国内商品期货 10:15–10:30 的小节休息是切开还是连续，文档没写，各品种的 session 字符串网页上看不到【未验证】。

### 2.3 vn.py `BarGenerator`【源码】

`vnpy/trader/utility.py`，master 分支，2026-11-07 读取（未固定 commit）。

- 1 分钟线：`bar.datetime.replace(second=0, microsecond=0)`（约 287 行），即起点标签。
- N 分钟线：`if not (bar.datetime.minute + 1) % self.window` 时收线（约 315 行），**按小时内的分钟数对齐**，不是按开盘。A 股 9:30 开盘恰好整除 5、15、30，所以这几个周期碰巧没问题。
- 小时线：标签 `replace(minute=0, ...)`（约 327 行），`minute == 59` 时收线（约 346 行）。放到 A 股和股指期货上，切出来是 9:30–10:00（短）、10:00–11:00、11:00–11:30（短）、13:00–14:00、14:00–15:00，**和通达信、TradingView 都对不上**。这是“时钟对齐”在国内市场上的典型问题。

### 2.4 TqSdk【文档】

[API 文档](https://doc.shinnytech.com/tqsdk/latest/reference/tqsdk.api.html) K 线的 `datetime` 字段：“K线起点时间(按北京时间)，自unix epoch(1970-01-01 00:00:00 GMT)以来的纳秒数”。

### 2.5 QuantConnect LEAN【源码】

`Common/Data/Market/TradeBar.cs`（master，2026-11-07）：`EndTime => Time + Period`，起点和周期都存。按 `EndTime` 推送给策略是常见说法，本次没有读到对应代码【未验证】。

### 2.6 kline `research_b_data.py`【源码】

本机 `~/src/kline/scripts/research_b_data.py`，2026-11-07 查看。yabt 的 M2/M4 要和它对账。

- 时段判断：上午 `minute BETWEEN 570 AND 690.02`（09:30 到 11:30:01.2），下午到 900.02（股指）或 915.02（国债）。
- 分桶：`slot = floor(least(minute - 时段开盘, 119.999 或 134.999) / 15)`。`least` 把收盘后 1.2 秒内的快照夹进最后一根。
- 标签：`bar_start = 交易日 + 时段开盘 + 15 × slot`，另存 `bar_end = bar_start + 15min`。
- 60 分钟线由 15 分钟线 `slot // 4` 合并，同时段内合并；`full` 要求时长 60 分钟且 4 根齐全。

## 3. 两种标签的取舍

**起点标签**

- 和 TradingView、TqSdk、vn.py、pandas、kline 一致，`floor` 一步算出。
- 坑：按时间戳做 asof join 时，9:15 这根会被当成“9:15 就知道了”，实际要 9:20 才有。

**终点标签**

- 时间戳等于可见时刻，多周期对齐天然安全；和通达信、文华的图一致。
- 坑：和 TqSdk、pandas、kline 相反，导入导出都要转换；时段末尾不满周期的 bar，“终点”要取截断后的真实收盘时刻，不能用起点加周期。

两种都能做对。真正决定安全性的不是标签，而是**是否同时存了 `ts_end`，以及引擎是否只按 `ts_end` 发布 bar**。

## 4. 时段边界的情况（国内）

1. **普通边界**：9:35:00.000 的快照归下一根，左闭右开没有歧义。中金所快照常落在整 `.000` / `.500`，所以每根 bar 都会遇到这种情况，不是偶然。
2. **时段收盘快照**：11:30:00.x、15:00:00.x（国债 15:15:00.x）时间戳落在右端点或稍后，必须归最后一根。这是唯一需要“右闭”的地方。kline 的容差是 1.2 秒。
3. **集合竞价**：股指期货开盘集合竞价在 9:30 前；行情软件通常把竞价成交并进第一根 bar（第一根的 open 是竞价价）【未验证】。yabt 的 tick 路径只用连续竞价，第一根 open 会和软件对不上。
4. **A 股 1 分钟数据的两种格式**【未验证，导入时必须实测】：
   - 240 根：终点标签，9:31…11:30、13:01…15:00，开盘集合竞价并在 9:31 这根里；
   - 241 根：多出一根 9:30，单独装开盘集合竞价。
   - 收盘集合竞价（14:57–15:00）期间没有连续成交，14:58、14:59 可能是零成交量的 bar，15:00 这根装收盘竞价。
   - 也有起点标签的源（9:30…11:29、13:00…14:59）。
   - **13:00 是最好的判别点**：终点标签的源永远没有 13:00 这根，起点标签的源一定有（只要有成交）。
5. **历史交易时间变化**：股指期货 2016-01-01 起由 09:15–11:30、13:00–15:15 改为和股票一致的 09:30–11:30、13:00–15:00【未验证】。tick 数据（2022 起）不受影响，但更早的 1 分钟数据会受影响，所以时段表必须带生效日期。
6. **午休 / 小节休息 / 夜盘**：股指和 A 股只有午休。商品期货的 10:15 小节休息和夜盘暂不处理。

## 5. 结论

见 [bars.md](bars.md)。一句话：跟 TradingView 和 kline 一样，`[start, end)`、起点标签、按时段开盘对齐、午休不跨、收盘截断，收盘快照夹进最后一根；同时存 `ts_end`，引擎只在 `ts_end` 发布。
