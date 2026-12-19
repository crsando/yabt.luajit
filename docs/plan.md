# 开发计划

原则：**每个里程碑结束都能跑起来，能验证**。先做保守的最小闭环，再逐步增加真实度。每步的完成标准都是可执行的检查，不是“写完了”。

```text
M0 基础 ─ M1 数据 ─ M2 最小闭环 ─ M3 中金所规则和账户 ─ M4 与 kline 交叉验证
                                                                │
                              M7 模拟盘/实盘 ─ M6 并行和报告 ─ M5 成交校准
```

## M0 基础工作 ✅

- [x] 项目骨架、AGENT.md、设计文档、参考资料
- [x] `.ybt` 格式 v1、`tools/export_ticks.py`、`lua/yabt/tickfile.lua`、读取测试
- [x] 压测：tick 形态和 actor 开销（[记录](benchmarks.md)），决定了总体架构
- [x] 数据实测：时间戳相位、L1 特征（[记录](data.md)）

## M1 数据层 & 领域层对接 ✅（领域层已独立至 `sibyl.luajit`）

- 标的规则、K 线合成、指标、Strategy/Executor/Bot 底座与时间工具已独立至 [sibyl.luajit](../../sibyl.luajit)（`sibyl.instruments` / `sibyl.bars` / `sibyl.indicators` / `sibyl.bot` / `sibyl.time`），架构衔接与取舍见 [docs/host-architecture.md](host-architecture.md)
- 主力映射取消外部 `dominant.csv` / `dominant.lua`，改由 `feed.extract_day_candidates` 从上日 `.ybt` 连续竞价快照 O(1) 提取候选，交由 `Executor:select_contract` 按 `sibyl.instruments.roll` 决策（零未来函数）
- `feed.lua`：多日、多合约归并，按时间片输出；暖机窗口自动回溯；合约按需过滤（活跃合约 ∪ 持仓/在途合约）
- （按需）全量导出 4 年 `.ybt` 与校验

## M2 最小闭环（S3：接入 `sibyl.luajit`） ✅

- [x] `clock.lua`（单调虚拟时钟、确定性最小堆，含 `order_cancel` 独立撤单到达事件）、`engine.lua`（[时间片顺序](host-architecture.md#3-时间片主循环顺序enginelua)）
- [x] `sim/broker.lua`：阶段一默认无条件吃单 + 可配置滑点（留 `book_size = true` 开关）、强制 `latency_ms > 0`、封板不成交、CTP 回报顺序与撤单竞争
- [x] `portfolio.lua` 简化版：净持仓、独立市场盯市价、已实现/浮动盈亏、按品种显式费率校验（缺失报错），不做保证金
- [x] `runner.lua` + `init.lua`：`yabt.run(cfg)` 与可复现产物目录（完整 `manifest.json` / `orders.csv` / `trades.csv` / `daily.csv`）
- [x] 全套离线测试（合成 `.ybt`、手工小账本、确定性双跑、无未来函数截断、主力换月双腿撮合、R1–R8 审阅回归）

**完成标准（2026-12-17 验收通过）**

- [x] 手工小账本：开/加/平/反手/收盘盯市与人工计算及 `trades` 独立现金流重建一致（`tests/engine_test.lua`）
- [x] **确定性**：连跑两次 `manifest.json` / `orders.csv` / `trades.csv` / `daily.csv` 逐字节一致
- [x] **无未来函数**：具体合约数据截断与逻辑合约首日缺 `T-1` 候选双路径验证通过
- [x] 延迟 ≤ 0 启动报错；信号所在快照绝不成交
- [x] K 线与 kline 的 `research/b_regime_2022_2025/data/bars_15m.parquet` 抽样对比（2025-09-02..05 IM2509 共 64 根）：`ts_start`/`ts_end`/`high`/`low`/`close` 64/64 零误差；3 根 `open` 差异源于整点零成交快照（`delta_vol == 0`），`sibyl.bars` 按规范跳过零成交快照而 kline 取首条快照，差异已解释
- [x] IM 单品种 2025 全年一次跑通（243 交易日 + 13 天暖机，7,232,719 ticks，386 笔成交）；全市场 `bench-replay` 20.90M tick/s，完整引擎 `-jp=vf` 实测 92% Compiled / 0% Interpreted / 0% GC（见 [benchmarks.md](benchmarks.md)）

## M3 中金所规则和账户 ⬅ 下一阶段（可先做 M4 轻量交叉核对）

- [x] `IM.main` 主力映射和换月（已在 M2 提前落地，含换月双腿撮合与新合约历史重暖机）
- [ ] 持仓批次、保证金冻结、资金校验拒单
- [ ] 逐日结算：结算价估算（最后一小时 VWAP）、盯市
- [ ] 涨跌停、封板、最后交易日、国债到期日 11:30 收盘
- [ ] CTP 语义回报：柜台拒单、交易所拒单、撤单竞争
- [ ] 补日表（**要用户确认来源**，[Q2](design.md#11-待定事项)）

**完成标准**

- [execution-model §7](execution-model.md#7-必须通过的场景m2m5) 中的场景全部通过，特别是 **2025-04-07 封跌停**
- 权益可由 `trades.csv` 独立重建（Python 写一份，不复用引擎代码）
- 结算价估算和官方值抽样对比，误差写进文档
- ctp.luajit 调研 §5.7 的 12 个回报场景通过

## M4 与 kline 交叉验证

kline 已有独立的 Python 回测（`scripts/research_b_backtest.py`，结果在 `research/b_regime_2022_2025/results/trades.parquet`），假设是 bar 收盘产生信号、下一 bar 首个有效对手价入场、止损触发后按该快照加滑点成交、每边滑点 1 跳、一手。

- 用同样的假设（在 yabt 里配成兼容档）重写 B 策略
- 逐笔对比成交；**每一笔差异都要解释**，判断是哪边的 bug，哪边都可能错

**完成标准**：差异都有解释，写入 `docs/cross-check.md`。两套独立实现互相核对，是发现账目和时序 bug 最有效的办法。

## M5 成交校准

范围随 swing 的定位缩小，不做排队模型（[说明](execution-model.md#3-挂单暂缓)）。

- 盘口消耗跟踪：同一份盘口量不重复使用
- 用 `~/.ctp.luajit/tradelog.sqlite` 的真实成交，对照当时的行情，估计实际滑点和延迟
- 滑点、延迟的敏感性一键报告

**完成标准**：真实成交和模拟成交的滑点分布有对比，`slippage_ticks`、`latency_ms` 的默认值有依据。

## M6 并行和报告

- `pool.lua`：固定 worker 池、任务队列、心跳、取消；参数扫描
- 试验登记：每次运行都记录，包括失败的（kline 04 §8.2 的要求，防止只留最好的结果）
- Python 报告：kline 04 §8.4 的最小面板

**完成标准**：16 核并行效率 > 70%；并行和串行的结果字节相同；单个 worker 失败不影响其他任务。

## M7 模拟盘和实盘

前置：ctp.luajit 侧的改动（[清单](design.md#73-对-ctpluajit-的依赖)）。

顺序：`CtpFeed + SimBroker`（模拟盘）→ 拓扑一致性测试 → 回放 QuestDB 录制数据 → `CtpBroker`，风控闸门 → 只读模式 → 小资金。

**完成标准**：同一段行情、同一策略，单 VM 和真实 service 拓扑的成交一致；模拟盘和回测对同一天的信号、成交差异可解释。**上真实资金之前由用户逐步确认，不自动进行。**

## C 优化（按需）

只在压测证明热点时做，候选在 [design.md §9](design.md#9-性能预算)。每次在 [benchmarks.md](benchmarks.md) 记录改前改后。

## 风险

| 风险 | 对策 |
|---|---|
| 成交假设过于乐观，策略实盘失效 | 滑点和延迟敏感性，M5 用真实成交校准 |
| 不区分平今费率，低估短周期策略的成本 | 已确认暂不做；`daily.csv` 记录当日开平手数，上实盘前重新评估 |
| 账目 bug 悄悄污染所有结果 | 手工账本 + 独立重建 + kline 交叉验证 |
| JIT 退化，性能断崖 | trace abort 纳入检查，压测进 CI |
| 参考数据（费率、保证金、结算价）不全 | 按日期配置，缺失就标记估算，不把近似结果当正式结果 |
| service.lua / ctp.luajit 接口变化 | 单向依赖，只经 `live/` 和 `pool.lua` 两处接触；记录核对过的 commit |
| 单一数据源（只有中金所，品种历史短） | 不追求通用；接口不写死交易所，夜盘等真有数据再做 |
