# 成熟回测引擎与中金所规则调研

> 2026-11-05 调研，目的是给 yabt 的时间模型、撮合、排队、结算设计提供依据。
>
> **标注**：【源码】读过源码；【文档】读过官方文档；【二手】只读到转载或搜索摘要；【推断】是推导；【未验证】没读到。
>
> **版本**：GitHub URL 固定到本次读取的 commit。源码用 git 读取，URL 按 commit 拼接，没有逐个点开验证。

## 1. NautilusTrader

**值得抄的设计**

- **同一内核**：backtest、sandbox、live 共用 `NautilusKernel`，持有 cache、portfolio、engines、clock、messaging。回测时数据直接喂入，实盘走异步 channel。行情先写 Cache，再发布到 MessageBus。【文档】
- **确定性时钟**：当前叫 `VirtualClock`，`advance_time(to, set_time)` 返回到期的 `TimeEvent`。Python 层是否还有 TestClock【未验证】。【源码】
- **每个时间点分三相**：先让交易所撮合旧单，再回调策略，最后结算当前时间点的命令（循环到没有可执行命令）。旧单因此一定先于新单看到新行情。【文档】
- **触价语义**：行情穿越限价直接成交；只有触价才抽 `prob_fill_on_limit`，默认 1.0。【源码】`prob_slippage` 只对 L1 生效，默认 0。【文档】
- **`liquidity_consumption`**：历史盘口不可变，开启后按价位累计已消耗量，新数据到来时重置。例：挂 1000 手，卖一移到限价内且只有 30 手，则成交 30 手、留 970 手。【文档】
- **L1 排队（`queue_position`）**：成交量扣减前方量；价格反向穿过时清零；同价报价把队列上限压到显示量，显示量增加不往后排。【文档+源码】
- **延迟**：`LatencyModel` 分 insert、update、delete 三项。其他合约的行情不会释放旧命令，避免用陈旧盘口撮合。【源码+文档】

**要避开的陷阱**

- 默认配置过于乐观：全量触价成交，且同一份流动性可重复使用。
- `NO_AGGRESSOR` 成交会同时扣两侧队列，官方明确说偏乐观。CTP 没有主动方向字段，直接套用会踩中。【文档】
- L1 成交会临时把盘口两侧都改成成交价和成交量，用 Δvolume 合成 TradeTick 时要注意。【文档】
- trait 没有响应腿方法，sandbox 文档也明说只覆盖入向。【源码+文档】

**来源**

- [architecture.md](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/docs/concepts/architecture.md)
- [execution-flow.md](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/docs/concepts/backtesting/execution-flow.md)
- [fill-prices-and-matching.md](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/docs/concepts/backtesting/fill-prices-and-matching.md)
- [fill-models.md](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/docs/concepts/backtesting/fill-models.md)
- [trade-execution.md](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/docs/concepts/backtesting/trade-execution.md)
- [matching_engine/mod.rs](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/crates/execution/src/matching_engine/mod.rs#L1138)（触价抽样在 L5335，滑点在 L5729）
- [models/latency.rs](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/crates/execution/src/models/latency.rs)
- [clock/virtual.rs](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/crates/common/src/clock/virtual.rs#L80)

## 2. hftbacktest

**值得抄的设计**

- **三种延迟分离**：feed 延迟由每条事件的 `exch_ts` 和 `local_ts` 表达；entry 和 response 由 LatencyModel 给出；`IntpOrderLatency` 用实测的 `(req_ts, exch_ts, resp_ts)` 插值，数据可通过定期发不可成交单采集。【文档】
- **双时间线**：Local 和 Exchange 各持一份 depth，`goto` 从 EventSet 取下一个事件推进。策略看到延迟后的盘口，撮合用交易所时间的盘口。【源码】
- **队列模型接口**只有 `new_order`、`trade`、`depth`、`is_filled` 四个方法，适合直接移植。【源码】
  - 初值：`front = 同价显示量`。
  - `RiskAdverseQueueModel`（文档标题拼作 RiskAverse）：成交时 `front -= qty`，盘口变化时 `front = min(front, new_qty)`。
  - `ProbQueueModel`：`chg = prev - new - cum_trade`（扣掉成交避免重复计数）；`est = front - (1-p)*chg + min(back - p*chg, 0)`，再与 `new_qty` 取小。
  - 概率函数：Power 为 `f(back)/(f(back)+f(front))`，`f=x^n`；Power2 为 `f(back)/f(back+front)`；Power3 为 `1-f(front/(front+back))`；Log 系列用 `log(1+x)`。
- **ExchangeModel**（两者都不改变回放盘口）：共同点是对手盘穿价或成交价穿限价时全部成交。`NoPartialFill`：排到队首且同价有成交就全成，吃单无视数量全成。`PartialFill`：队首按剩余成交量部分成交，吃单按盘口量成交。【文档+源码】

**要避开的陷阱**

- 文档和 README 没有关于 L1 或“tick 不完整”的说明（关键词检索零命中），官方表述【未验证】。文档只说支持 MBP 和 L3。
- 【推断】模型依赖带方向的逐笔成交事件和同价深度：限价不在买一/卖一时拿不到真实量，初始队列会被低估；500ms 快照下 `cum_trade_qty` 的去重假设只能近似成立。

**来源**

- [latency_models.rst](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/docs/latency_models.rst)
- [order_fill.rst](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/docs/order_fill.rst)
- [data.rst](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/docs/data.rst)
- [models/queue.rs](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/hftbacktest/src/backtest/models/queue.rs)
- [proc/partialfillexchange.rs](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/hftbacktest/src/backtest/proc/partialfillexchange.rs)
- [backtest/mod.rs](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/hftbacktest/src/backtest/mod.rs)

## 3. WonderTrader（全部【源码】）

**值得抄的设计**

- **接口复用**：策略只依赖上下文接口，回测和实盘各有实现。`HftMocker : IHftStraCtx` 对应实盘 `HftStraBaseCtx`；`CtaMocker : ICtaStraCtx` 对应实盘 `CtaStraBaseCtx`。实盘类只读了声明。
- **`match_this_tick` 开关**：显式选择先回调策略还是先撮合，把常被隐藏的假设暴露成配置。

**排队实际只存在于 `ExecMocker` 用的 `MatchEngine`**

- 下单时：限价等于买一，`queue = bidqty`；限价等于最新价，`queue = (askqty*ask + bidqty*bid)/(ask+bid)`；然后一次性扣 `queue * cancelrate`。
- 撮合时：被动单只在 `last == limit` 时用 tick 的 `volume()` 扣队列（不区分方向），量超过队列的部分才成交；`last` 穿过限价则全部成交。

**要避开的陷阱**

- `HftMocker::procOrder` 完全不排队：对手价满足限价就成交，数量取 `min(对手量, 剩余)`，价格取对手价。
- `CtaMocker` 不走盘口：信号直接按 `cur_px` 或指定价改仓位，加固定滑点。
- `MatchEngine` 的具体问题：`match_orders` 和 `fire_orders` 不按合约过滤，多合约会串单；`update_lob` 买盘分支写的是 `askqty(i)`，属于笔误；穿价被动单按 `last` 成交，价格优于限价，偏乐观；限价不等于买一、卖一或最新价时 `queue` 为 0；撤单在撮合之前生效，撤单总能赢；队列不随盘口缩减；撤单率只用一次；`volume()==0` 的 tick 整体跳过，吃单也不成交。

**来源**

- [MatchEngine.cpp](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/WtBtCore/MatchEngine.cpp)
- [HftMocker.cpp](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/WtBtCore/HftMocker.cpp#L699)
- [CtaMocker.cpp](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/WtBtCore/CtaMocker.cpp#L693)
- [ExecMocker.cpp](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/WtBtCore/ExecMocker.cpp)
- [IHftStraCtx.h](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/Includes/IHftStraCtx.h)、[ICtaStraCtx.h](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/Includes/ICtaStraCtx.h)

## 4. vn.py（【源码】）

**撮合语义（`new_tick` 顺序：先撮合，再回调策略）**

- 限价单：买单在 `limit >= ask1` 且 `ask1 > 0` 时全成，价格 `min(limit, ask1)`，卖单对称。t 时刻下的单最早在 t+1 撮合。
- 停止单：`stop <= last` 触发，按 `max(stop, last)` 直接生成成交。

**值得抄的设计**

- 日盈亏结构清晰：`holding = 期初仓*(close-pre_close)*size`，`trading = Σ仓变*(close-成交价)*size`。把 close 换成结算价，就是交易所细则里的盈亏公式。【推断】
- `ask1 > 0` 的判断能处理涨跌停时没有对手盘的情况。

**要避开的陷阱**

- 乐观：无视 `ask_volume_1` 全量成交；没有延迟和排队；停止单不看盘口和涨跌停。
- 悲观与逆向选择并存【推断】：挂在买一的单在 last 成交到限价时不成交，要等卖一跌到限价才一次全成，此时恰好是被扫穿的时刻。
- 按自然日 `datetime.date()` 分日，夜盘会被切开；close 用 `last_price`，不是结算价；手续费只有一个 `rate`，不区分开平今，也没有按手收费。
- 实盘 `CtaEngine` 未读，复用方式【未验证】。

**来源**：[backtesting.py](https://github.com/vnpy/vnpy_ctastrategy/blob/7a8768de97/vnpy_ctastrategy/backtesting.py#L688)（停止单在 L762，日结果在 L1082）

## 5. TqSdk TqSim（【源码+文档】）

**撮合规则（`match_order`）**

- 限价单：`limit` 达到对手价才成交，成交价取**报单价**（买 100 而卖一 99，也按 100 成交）。
- 市价单：取对手价；没有对手盘（涨跌停）则撤单。
- 永远全部成交，不看盘口量。下单时立即判定一次，再在每次行情更新时判定，没有延迟。

**K 线回测**：盘口是收盘价加减一跳，volume 恒为 0，不会有部分成交。未订阅时隐式订阅 1 分钟线。

**值得抄的设计**：账户结构完整，有今仓/昨仓、冻结量和平今校验；涨跌停判断来自 NaN 比较失败，语义干净；交易日结束时自动撤销当日有效单。

**要避开的陷阱**

- `_on_settle` 用 `last_price` 重置持仓价，不用交易所结算价。
- 手续费是 `每手固定值 * 手数`，不区分平今和按金额收费。
- 保证金是每手固定值，取自 `quote["margin"]`，不随价格变化。
- 排在买一的被动单同样要等卖一跌到限价才成交，且被动单全成。
- 实盘账户路径未读，只确认了 `TqApi(TqSim(), backtest=TqBacktest(...))` 这种切换方式。

**来源**：[trade_base.py](https://github.com/shinnytech/tqsdk-python/blob/cde7f57e79/tqsdk/tradeable/sim/trade_base.py#L256)、[trade_future.py](https://github.com/shinnytech/tqsdk-python/blob/cde7f57e79/tqsdk/tradeable/sim/trade_future.py#L118)、[sim/utils.py](https://github.com/shinnytech/tqsdk-python/blob/cde7f57e79/tqsdk/tradeable/sim/utils.py)、[backtest.rst](https://github.com/shinnytech/tqsdk-python/blob/cde7f57e79/doc/usage/backtest.rst)

## 6. QuantConnect LEAN（【源码】，只读接口和期货相关实现）

**值得抄的设计**

- **`Security` 上挂独立模型**：`IFillModel`、`ISlippageModel`、`IFeeModel`、`IBuyingPowerModel`、`ISettlementModel`。
- **`IBrokerageModel` 是工厂**：`GetFillModel`、`GetFeeModel` 等成套产出模型，再加 `CanSubmitOrder`、`CanUpdateOrder`、`CanExecuteOrder` 校验。很适合表达“中金所规则包”。
- **职责边界**：`IBrokerage` 只有 `PlaceOrder`、`UpdateOrder`、`CancelOrder`、`Connect` 等，实盘和回测各实现一份。`BacktestingBrokerage.Scan` 扫描未完成订单并调用 fill model。
- **`ISettlementModel`**：`ApplyFunds` 处理成交资金，`Scan` 处理定期结算。`FutureSettlementModel.Scan` 每日按结算价把盈亏划入现金，平仓时再冲回已结算部分，与逐日盯市一致。

**要避开的陷阱**

- `FutureFillModel.MarketFill` 按最新价加滑点，并直接全部成交（注释写 "assume the order completely filled"）。
- 滑点接口只返回一个数，无法表达排队。
- 结算按 `LocalTime.Date` 触发，直接用于夜盘时交易日会错。【推断】
- `FillModel` 基类的限价逻辑和 `QCAlgorithm`【未读】。

**来源**：[Security.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Securities/Security.cs#L220)、[IBrokerageModel.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Brokerages/IBrokerageModel.cs)、[IBrokerage.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Interfaces/IBrokerage.cs)、[BacktestingBrokerage.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Brokerages/Backtesting/BacktestingBrokerage.cs#L240)、[FutureFillModel.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Orders/Fills/FutureFillModel.cs)、[FutureSettlementModel.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Securities/Future/FutureSettlementModel.cs)、[ISettlementModel.cs](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Securities/ISettlementModel.cs)

## 7. Δvolume / Δturnover 反推方向

- **Lee-Ready（1991，读了首页和 p.745 的 Table IV）**：成交价等于卖一算买，等于买一算卖；当前报价不足 5 秒时用 5 秒前的报价，因为报价可能领先于成交；价差内成交按离哪边近归类，正中间用 tick test。它针对 NYSE 单笔成交，不是快照聚合数据，不能直接套用。[论文 PDF](https://www.acsu.buffalo.edu/~keechung/MGF743/Readings/Inferring%20trade%20direction%20from%20intraday%20data.pdf)
- **快期文章（厂商资料，已读）**：`推算价 = Δ成交额/Δ成交量/合约乘数`，明说逐笔是推算结果，不是真实流水，没有给出分配公式。[快期说明](https://www.shinnytech.com/articles/use-case/q73/0514-article/kuaiqi3-tick-vs-transaction-data-guide)
- **两点分配**【推断，未找到可引用的一手来源】：`V = ΔTurn/(Δv*M)`；`v_ask = Δv*(V-bid)/(ask-bid)`，clamp 到 `[0, Δv]`，余下归 `v_bid`。参照 Lee-Ready 的报价领先问题，优先用上一快照的报价。V 落在价差外时说明价格跳动，整段记为不确定方向。只在“成交都发生在买一和卖一两个价位”的假设下成立。本项目对这个假设的实测见 [data.md](data.md#l1-特征实测)。
- **BVC（Easley 等）**：只读到 SSRN 摘要，全文【未验证】。[SSRN](https://papers.ssrn.com/sol3/papers.cfm?abstract_id=1989555)

## 8. 中金所规则

| 项目 | 规则 | 来源与状态 |
|---|---|---|
| IF 当日结算价 | 最后一小时成交量加权均价，保留 1 位小数（第十四条） | IF 细则，已读，文本为 2015 年修订版 |
| IF 交割结算价 | 最后交易日**标的指数**最后 2 小时算术平均价（第十七条） | 同上 |
| IF 涨跌停 | 上一交易日结算价 ±10%；季月合约上市首日及最后交易日 ±20% | 同上 |
| T 当日结算价 | 最后一小时 VWAP，保留 3 位小数（第十二条） | T 细则，已读，2020 年第五次修订 |
| T 涨跌停 | ±2%，上市首日 ±4%（第十九条） | 同上 |
| T 交易时段 | 9:30–11:30、13:00–15:15；最后交易日只到 11:30（第十一条） | 同上 |
| T 交割结算价 | 最后交易日前为申报当日结算价；最后交易日为当日全部成交 VWAP（第二十七条） | 交割细则，已读 |
| 无成交回退 | 该时段无成交往前推相应时段；扣除熔断、集合竞价和暂停时间后向前取满 | 结算细则第四十六条，已读，但为 ssf.gov.cn 转载（第九次修订） |
| 当日盈亏公式 | 按当日结算价和上一日结算价逐日盯市 | IF 第十五条、T 第十三条 |
| 手续费上限 | T 每手不高于 5 元；IF 由交易所另行规定 | 细则，已读 |
| 股指平今 | 2023-03-20 起万分之 2.3，此前万分之 3.45 | 【二手】每经转载，原文被拦截 |
| 5 年国债平今 | 2015-12-01 起 3 元/手 | 【二手】搜索摘要，页面被拦截 |

**现行费率和通知列表【未验证】**：`jysgz.html` 和 `hs300.html` 都读不到内容，手续费和平今费率必须做成按日期生效的配置表。上表细则也可能已有更新版本。

**结算价估算**【推断】：可用累计字段差分 `(Turn_end - Turn_start)/(Vol_end - Vol_start)/M` 估算，误差主要来自窗口边界。验收时要与官方结算价核对。

**来源**：[IF 细则](http://www.cffex.com.cn/u/cms/www/202003/271653469y5i.pdf)、[T 细则](http://www.cffex.com.cn/cn/ssxz/20200612/43096.html)、[交割细则](http://www.cffex.com.cn/u/cms/www/202003/27171223j3cq.pdf)、[结算细则（转载）](https://www.ssf.gov.cn/portal/rootfiles/2026/08/12/1788306861531028-1788306861548099.pdf)、[股指平今（二手）](https://finance.sina.cn/2023-03-18/detail-imymheue4260204.d.html)、[5 年国债平今（二手）](http://www.cffex.com.cn/cn/jystz/20151120/19352.html)

## 9. 横向对比

| 引擎 | 时间模型 | 撮合 | 排队 | 延迟 | 实盘复用 |
|---|---|---|---|---|---|
| Nautilus | VirtualClock，三相循环 | 穿价成交，触价按概率，可记消耗量 | 可选，L1 有专门规则 | 仅入向，分三类 | 同一内核，换适配器 |
| hftbacktest | local 与 exch 双时间线 | 两种 ExchangeModel | Risk 与 Prob 系列 | feed、entry、response 分离 | 文档未读到 L1 说明；实盘复用未核对 |
| WonderTrader | tick 驱动，无独立时钟（未深读） | Hft 对价；Exec 用 last | 仅 Exec，粗略 | 无，靠下一 tick | Ctx 接口双实现 |
| vn.py | tick 驱动，自然日 | 对价全成 | 无 | 无，t+1 撮合 | 模板加引擎（实盘未读） |
| TqSim | 行情推进，下单即判定 | 对价全成，按报单价 | 无 | 无 | 换账户对象（未读实盘） |
| LEAN | 引擎时间（未深读） | 可插拔，期货默认全成 | 无内置 | 未读 | IBrokerage 双实现 |
