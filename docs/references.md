# 参考资料

## 本机相关项目

记录写方案时核对的版本，接口变了要回来看。

| 项目 | 版本 | 看什么 |
|---|---|---|
| `~/src/ctp.luajit` | `2e0127f`（原 `924ecde`） | [DESIGN.md](../../ctp.luajit/DESIGN.md)（已知问题和路线，含 Sans-I/O `ctp.order_book` 与 `provider` 分层）、[订单状态调研](../../ctp.luajit/docs/research-order-state.md)（回报语义，§5.7 的测试场景）、[行情时间字段](../../ctp.luajit/docs/md-time-fields.md)（各所日期字段的坑，做夜盘时必读）、`lua/ctp/templates/{collector,trader}.lua`、`lua/ctp/order_rules.lua`、`examples/watcher/`（实盘录制、`tick_rules`）、`examples/tradelog/`（真实成交落库） |
| `~/src/service.lua` | `374b45f`（原 `4bfc5a9`） | [使用指南](../../service.lua/doc/guide.md)、[API](../../service.lua/doc/api.md)、[已知限制](../../service.lua/doc/known-issues.md)（RT-1 无超时、RT-8 32 个 service 上限、RT-11 邮箱无上限） |
| `~/src/kline`（不是 git 仓库） | 2026-11-05 查看 | [02 清洗方案](../../kline/docs/02-中金所tick清洗方案.md)、[04 回测系统研究设计](../../kline/docs/04-混合交易框架回测系统研究设计.md)（**正确性检查清单的主要来源**）、[05 来源与证据](../../kline/docs/05-量化交易研究来源与证据评估.md)、`kline/cffex.py`、`scripts/research_b_backtest.py`（交叉验证对象） |

## 本项目的研究记录

- [成熟引擎与中金所规则调研](research-engines.md)：各引擎的具体语义、陷阱和源码 URL
- [NautilusTrader 回测与实盘精读](research-nautilus.md)：共享内核、主循环、模拟交易所、实盘异步模型、启动对账、订单状态机（commit `c3bde0c1b8`，v2 Rust 内核）
- [Bot / Strategy 架构调研与起步方案](research-bot-architecture.md)：综合 NautilusTrader、WonderTrader、LEAN、Sans-I/O 等平台思路，确立 `Strategy(target) → Bot(聚合+执行)` 两层架构与双运行时复用方案
- [K 线区间、标签与对齐调研](research-bars.md)：Nautilus、TradingView、vn.py、TqSdk、LEAN、kline 的 K 线约定对比
- [数据实测](data.md)、[压测](benchmarks.md)

## 从各引擎借了什么

| 来源 | 借鉴 | 没有照搬 |
|---|---|---|
| [NautilusTrader](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8/docs/concepts/architecture.md) | 回测和实盘同内核；虚拟时钟；每个时间点先撮合旧单、再回调、最后处理命令；盘口消耗；L1 排队规则 | 乐观的默认值；`NO_AGGRESSOR` 两侧都扣；新数据到来就重置消耗量 |
| [hftbacktest](https://github.com/nkaz001/hftbacktest/blob/5f3ec40b2a/docs/order_fill.rst) | feed/entry/response 延迟分离；四方法队列接口；RiskAdverse 和概率队列 | 独立的 local/exchange 两份盘口：L1 快照下没有必要，用一个时间线加延迟表达 |
| [WonderTrader](https://github.com/wondertrader/wondertrader/blob/08b230dd05/src/WtBtCore/MatchEngine.cpp) | Ctx 接口的回测/实盘双实现；把“先撮合还是先回调”显式化 | 撤单总能赢；不分方向扣队列；被动单价格改善 |
| [vn.py](https://github.com/vnpy/vnpy_ctastrategy/blob/7a8768de97/vnpy_ctastrategy/backtesting.py#L688) | 先撮合再回调的顺序；日盈亏分解；`ask1 > 0` 判断 | 无视盘口量；按自然日分日；用 last 结算；单一费率 |
| [TqSdk TqSim](https://github.com/shinnytech/tqsdk-python/blob/cde7f57e79/tqsdk/tradeable/sim/trade_base.py#L256) | 今昨仓结构、冻结；交易日结束撤单 | 按报单价成交；永远全成；用 last 结算；保证金按固定值 |
| [QuantConnect LEAN](https://github.com/QuantConnect/Lean/blob/d1c09284c4/Common/Brokerages/IBrokerageModel.cs) | 规则包的成套工厂、可插拔的 fill/fee/settlement 模型、逐日盯市分层 | 滑点只返回一个数；按本地日期结算 |

## 方法论

kline 05 已有完整的来源评估，这里只列直接相关的：

- Lee & Ready（1991），成交方向推断：[论文 PDF](https://www.acsu.buffalo.edu/~keechung/MGF743/Readings/Inferring%20trade%20direction%20from%20intraday%20data.pdf)
- 快期：tick 与成交数据的关系（厂商资料）：[说明](https://www.shinnytech.com/articles/use-case/q73/0514-article/kuaiqi3-tick-vs-transaction-data-guide)
- Bulk Volume Classification（全文未读）：[SSRN](https://papers.ssrn.com/sol3/papers.cfm?abstract_id=1989555)
- 多重试验：DSR、PBO/CSCV、White Reality Check，见 kline 04 §8 和 kline 05

## 中金所规则

详见[调研 §8](research-engines.md#8-中金所规则)。

- [IF 细则](http://www.cffex.com.cn/u/cms/www/202003/271653469y5i.pdf)（2015 年修订文本）
- [T 细则](http://www.cffex.com.cn/cn/ssxz/20200612/43096.html)
- [交割细则](http://www.cffex.com.cn/u/cms/www/202003/27171223j3cq.pdf)
- [结算细则（转载）](https://www.ssf.gov.cn/portal/rootfiles/2026/08/12/1788306861531028-1788306861548099.pdf)

**未核实**：现行手续费、保证金、平仓今昨分配顺序。用之前要查官方通知或用真实账户验证。

## LuaJIT

- [扩展与 FFI 语义](https://luajit.org/ext_ffi_semantics.html)
- [NYI 列表](https://github.com/tarantool/tarantool/wiki/LuaJIT-Not-Yet-Implemented)（第三方维护；用 `luajit -jv` 实测为准）
