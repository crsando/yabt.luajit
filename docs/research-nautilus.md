# NautilusTrader 回测与实盘逻辑调研

> **日期**：2026-11-05
> **Commit**：`c3bde0c1b8d1b120c78146b7923ea266323234ba`（`develop` 分支，v2.0.0rc9，浅克隆）
> **目的**：给 yabt（LuaJIT 写的 CTP 期货回测引擎）做设计参考。
>
> **标注**：【源码】读过源码；【文档】读过官方文档；【推断】是推导；【未验证】没读到。
>
> **范围**：只读源码和文档，没有构建或运行。URL 按 commit 拼接，没有逐个点开，但每条引用的行号都对照克隆内容核过。yabt 的现状取自任务描述，没有读 yabt 代码。与 `docs/research-engines.md` 第 1 节读的是同一 commit，那里已覆盖触价语义和 L1 排队，这里不重复。CTP 行为来自任务描述和一般经验，这次没有查 CTP 文档，相关结论都标【推断】。

**版本说明（读后面之前先看）**：这个 commit 已完成 v2 切换。仓库里 `.pyx` 文件数为 0，`crates/`（Rust）是唯一内核，`python/nautilus_trader/` 是 PyO3 上的控制面，Python 策略回调同步跑在事件线程上（[python.md#L10](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L10)、[python.md#L43](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L43)）。Cython v1 留在 `develop_v1`，只收安全补丁（[MIGRATION_V2.md#L3](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/MIGRATION_V2.md#L3)）。网上的文章和问题里的部分名字是 v1 的：

| v1 / 常见说法 | 本 commit |
| --- | --- |
| `TradingNode` / `TradingNodeConfig` | `LiveNode` / `LiveNodeConfig`（[MIGRATION_V2.md#L53](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/MIGRATION_V2.md#L53)） |
| `TestClock` | `VirtualClock`（`crates/` 里没有 `struct TestClock`，Python 是否留别名【未验证】） |
| `LiveDataEngine` 队列 | 没有这个引擎，只剩 `LiveDataEngineConfig`；改成 runner 的 7 条 channel |
| `subscribe_quote_ticks` / `on_quote_tick` | `subscribe_quotes` / `on_quote` |
| `on_event` | 没有通用钩子，改为 `on_order_event` + `on_position_event`（[strategies.md#L245](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L245)） |

## 0 结论速览

1. **内核不知道自己在回测还是实盘**。差别集中在三个可替换部件：Clock、命令 sender（同步队列 / tokio channel）、ExecutionClient（模拟交易所 / 真实适配器）。【源码】
2. **回测按“每条数据”推进，不按时间片**。每条依次是：撮合旧单 → 策略回调 → 结算命令。【源码】
3. **同时间戳的定时器在该时间戳所有数据之后触发**，严格早于它的定时器在数据之前触发。有测试钉死，官方 bar 文档的说法相反。【源码】
4. **默认没有延迟模型，所以订单会和触发它的那个 tick 同刻成交**。延迟只有去程（insert/update/delete），回报没有延迟。【源码】
5. 消息总线的 publish 和 send 都是同步调用栈。只有**下单和数据命令**走队列，用来防止回调重入。【源码】
6. 实盘是单线程 `biased select` 跑 7 条无界 channel，执行事件优先于行情。文档明确说没有全局 FIFO、没有背压。【源码+文档】
7. 对账的核心原则：**启动对账完成后才启动策略；显式持仓报告是权威；缺失报告不等于空仓；对不上就拒绝启动**。【文档+源码】
8. `OrderFilled` 去重不只看 trade_id：相同 trade_id 且数量和价格都相同才算重复，价格不同算价格重述。除成交外，没有通用的 exactly-once 保证。【源码+文档】
9. **没有找到期货逐日盯市**。保证金账户的余额由成交驱动更新，权益是查询时算出的，到期用成交平仓。yabt 的结算要自己做。【源码，属于“搜索未发现”】
10. 对 yabt：**时间片模型保留**（比 Nautilus 逐条处理更不容易碰到跨合约陈旧行情），重点抄队列化命令、确定性排序、状态转移表和启动对账流程。

## 1 共享内核

### 1.1 NautilusKernel（Q1）

持有 cache、clock、portfolio、data_engine、risk_engine、exec_engine、order_emulator、trader、log_guard，以及可选的 event_store 和 streaming_writer（[kernel.rs#L97](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/system/src/kernel.rs#L97)）。MessageBus 不是字段，而是线程局部全局量（`set_message_bus`）。

```text
构建顺序 new_with_dependencies (kernel.rs:360)
日志 → Clock(:385) → EventStore → Cache → MessageBus(:393) → Portfolio(:407)
→ RiskEngine(:413) → ExecutionEngine(:421) → OrderEmulator → DataEngine(:426)
→ 注册各引擎 msgbus handler → 注册 ShutdownSystem → Trader
```

| 环境 | 配置入口 | Clock | ExecutionClient | 行情 |
| --- | --- | --- | --- | --- |
| Backtest | `BacktestEngineConfig.environment`（[src/config.rs#L78](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/config.rs#L78)） | VirtualClock | BacktestExecutionClient + SimulatedExchange | 历史回放 |
| Sandbox | `LiveNodeConfig.environment`（[node/config.rs#L765](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/config.rs#L765)） | LiveClock | SandboxExecutionClient（复用 OrderMatchingEngine，[src/execution.rs#L76](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/adapters/sandbox/src/execution.rs#L76)） | 真实行情 |
| Live | 同上 | LiveClock | 真实适配器 | 真实行情 |

`environment` 的直接作用是选默认时钟（[clock_factory.rs#L60](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/system/src/clock_factory.rs#L60)）。`LiveNode` 拒绝 Backtest 环境（[node/config.rs#L66](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/config.rs#L66)）。真正的差异在外层包装：`BacktestEngine` 和 `LiveNode` 各自注册 client、驱动循环。【源码】

撮合引擎放在 `crates/execution`，不在 `crates/backtest`，所以回测和 sandbox 用同一份。`SimulatedExchange` 只是外面那层队列和账户壳。

### 1.2 MessageBus（Q2）

- **两种路由**：topic 发布订阅（`publish_*`，支持通配）和 endpoint 点对点（`send_*`），另有 request/response 关联 ID（[msgbus/mod.rs#L16](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/msgbus/mod.rs#L16)）。行情、订单事件这类已知类型走强类型路由，自定义和 Python 走 `dyn Any`（[core.rs#L16](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/msgbus/core.rs#L16)）。
- **消息类别**：Data、Events、Commands（[message_bus.md#L13](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/message_bus.md#L13)）。消息创建后不可变。
- **同步**：`publish` 就是遍历 handler 直接调用（[typed_router.rs#L264](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/msgbus/typed_router.rs#L264)）。
- **唯一的异步缝**：`*_queue_execute` endpoint。回调里发命令先进队列，由 sender 决定怎么排（[engine/mod.rs#L132](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L132)）。
- **订阅优先级**：相同优先级不保证按订阅顺序，要可复现就得显式设优先级（[message_bus.md#L109](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/message_bus.md#L109)）。

```text
订阅（策略 → 客户端）
strategy.subscribe_quotes (data_actor.rs:1661)
  → DataActorCore::subscribe_quotes (:4797) 登记 topic handler
  → send_data_cmd (:4528) → data_engine_queue_execute (switchboard.rs:123)
  → Sync/AsyncDataCommandSender → DataEngine::execute (engine/mod.rs:822)
  → execute_subscribe (:905) → client.subscribe_quotes
       回测：空操作 (backtest/data_client.rs:121)
       实盘：适配器开始推送

行情（数据源 → 回调）
回测 process_data_ref (engine.rs:974)
实盘 adapter → data_evt_rx (node/mod.rs:1943) → handle_data_event (runner.rs:545)
  → DataEngine::handle_quote (dispatch.rs:124)  先写 Cache
  → msgbus::publish_quote (api.rs:1049)         topic: data.quotes.{venue}.{symbol}
  → DataActor::handle_quote (data_actor.rs:1020) → on_quote (:511)
```

源码：[data_actor.rs#L1661](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L1661)、[data_actor.rs#L4797](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L4797)、[data_actor.rs#L4528](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L4528)、[switchboard.rs#L123](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/msgbus/switchboard.rs#L123)、[engine/mod.rs#L822](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/mod.rs#L822)、[engine/mod.rs#L905](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/mod.rs#L905)、[data_client.rs#L121](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/data_client.rs#L121)、[node/mod.rs#L1943](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L1943)、[runner.rs#L545](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/runner.rs#L545)、[dispatch.rs#L124](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/dispatch.rs#L124)、[api.rs#L1049](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/msgbus/api.rs#L1049)、[switchboard.rs#L429](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/msgbus/switchboard.rs#L429)、[data_actor.rs#L1020](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L1020)。

### 1.3 Clock（Q3）

两者实现同一个 `Clock` trait（[clock/mod.rs#L59](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clock/mod.rs#L59)），接口没有差异：`timestamp_ns`、`set_time_alert`（[clock/mod.rs#L125](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clock/mod.rs#L125)）、`set_timer_ns`（[clock/mod.rs#L252](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clock/mod.rs#L252)）、`cancel_timer` 等。每个组件有自己的时钟实例（[clock_factory.rs#L75](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/system/src/clock_factory.rs#L75)）。

| | VirtualClock | LiveClock |
| --- | --- | --- |
| `timestamp_ns()` | 引擎设置的值（[virtual.rs#L48](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clock/virtual.rs#L48)） | 真实时间的 AtomicTime（[clock.rs#L137](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/clock.rs#L137)） |
| 定时器如何产生事件 | 主循环调 `advance_time` 按需弹出（[virtual.rs#L80](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clock/virtual.rs#L80)） | 每个定时器一个运行时任务，到点发到 channel（[timer.rs#L205](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/timer.rs#L205)） |
| 回调线程 | 主循环 | `time_evt_rx` 分支回到内核线程（[node/mod.rs#L1847](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L1847)） |
| 延迟 | 无，时间精确 | 文档明确不保证准点（[strategies.md#L310](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L310)）；固定周期定时器逾期的首次事件挪到当前时间 |

回测里策略看到的时间：数据回调中是该数据的 `ts_init`；定时器回调中是定时器的 `ts_event`（[engine.rs#L1831](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L1831)）。

### 1.4 Cache 与 Portfolio（Q4）

- **写**：DataEngine 写行情（先写再发布，[cache.md#L20](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/cache.md#L20)），ExecutionEngine 写订单和持仓（[engine/mod.rs#L3926](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L3926)）。
- **读**：策略通过 `self.cache.order/position/quote/bar`（[strategies.md#L404](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L404)）和 `self.portfolio` 读。实盘 Python 适配器只拿只读视图（[python.md#L127](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L127)）。
- **Portfolio**：订阅 `data.quotes.*`、外部 bar 和 `events.order.*`、持仓事件（[portfolio.rs#L389](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/portfolio/src/portfolio.rs#L389)），维护账户、风险敞口和未实现盈亏。余额计算在 `AccountsManager`（[manager.rs#L73](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/portfolio/src/manager.rs#L73)）。

## 2 回测

### 2.1 主循环（Q5）

`BacktestEngine` 是低层入口，`BacktestNode` 按配置从 catalog 加载数据再调它（[node.rs#L168](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/node.rs#L168)）。

**数据合并**：`DataIterator` 是 k 路归并，用二叉堆，每条流一个游标（[iterator.rs#L71](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L71)）。排序键是 `(ts_init, 区块链位置字段, 流优先级, 流内下标)`，非 DeFi 数据的区块链字段全为 0（[iterator.rs#L740](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L740)、[iterator.rs#L841](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L841)）。注意排序用 `ts_init`，不是 `ts_event`。

```text
run_impl (engine.rs:753)
 start: 所有时钟置到 start_ns → 初始化账户 → kernel.start → start_trader
        → 排空 on_start 的数据订阅（否则内部聚合丢第一个 tick）
 loop (:880)  每次一条数据
  ① peek 数据；没数据时：streaming 退出；否则 process_next_timer (:1815)
  ② ts_init > last_ns → advance_time_impl (:1723)
       触发 ts_event < ts_init 的定时器，每个时间戳触发完都 finalize_timestamp
       然后把所有时钟置到 ts_init
  ③ route_data_to_exchange (:968)
       更新合约 book → matching_engine.iterate：撮合旧单
       成交事件同步进 ExecEngine → on_order_filled   ← 早于 on_quote
  ④ data_engine.process_data_ref (:974)
       写 Cache → 发布 → on_quote/on_bar，策略下单进队列
  ⑤ advance 迭代器 → drain_command_queues (:2198) → settle_venues (:2079)
       循环直到没有可处理命令：
         排空命令 → process_for_scope → 排空 → iterate → 排空
  ⑥ 下一条 ts 更大或数据耗尽时：
       flush_accumulator_events (:990)   触发 ts_event == T 的定时器
       finalize_timestamp (:991)         再结算 → 资金费 → modules → 强平
 收尾: end() → on_stop → 排空并结算（时钟推到最晚的 inflight 到达时间）
```

源码：[engine.rs#L753](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L753)、[engine.rs#L880](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L880)、[engine.rs#L1723](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L1723)、[engine.rs#L968](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L968)、[engine.rs#L974](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L974)、[engine.rs#L2198](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L2198)、[engine.rs#L2079](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L2079)、[engine.rs#L990](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L990)、[engine.rs#L1864](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L1864)。文档：[execution-flow.md#L11](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L11)。

**同时间戳多条数据**：每条都完整走 ③④⑤，不合并成时间片。③④⑤ 对同 ts 的后续数据只是跳过 ②。同 ts 的定时器等全部数据处理完才触发，由测试 `test_same_timestamp_timer_fires_after_data_batch` 钉死（[backtest_engine.rs#L5702](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/tests/integration/backtest_engine.rs#L5702)）。

**文档与代码不一致**：bar 文档说同时间戳的数据“可能在 close timer 之后处理”，建议设 `time_bars_build_delay`（[bar-execution.md#L157](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/bar-execution.md#L157)）。按上面的源码和测试，单批数据内不会这样。文档可能是旧行为的遗留，这里以源码为准。【推断】

**几个由此推出的行为**【推断】：

- ③ 里 `on_order_filled` 触发时，DataEngine 还没写这条 quote，所以回调里读到的 Cache 行情和 Portfolio 估值还是上一条。
- 同 ts 下，合约 A 的回调给合约 B 下单，若 B 这个时间戳的 tick 排在后面，零延迟命令会先撞上 B 的旧 book。依据：`ts_init == ts_now` 的命令不受合约范围限制（[exchange.rs#L100](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L100)），文档也说同刻跨合约命令同周期结算（[execution-flow.md#L91](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L91)）。

### 2.2 SimulatedExchange 与撮合（Q6）

```text
Strategy::submit_order (strategy/mod.rs:176)
 → send_risk_command (:2537)  endpoint: risk_engine_queue_execute
 → SyncTradingCommandSender：推入线程局部队列 (common/runner.rs:700)
 → drain_trading_cmd_queue (:717)
 → RiskEngine::handle_submit_order (risk/engine/mod.rs:584)
 → send_to_execution (:1974)  endpoint: exec_engine_queue_execute（再排一次）
 → ExecutionEngine::execute_command (execution/engine/mod.rs:2077)
 → handle_submit_order (:2417)
 → BacktestExecutionClient::submit_order (execution_client.rs:200)
     OrderSubmitted 先进 queued_events，drain 时才发（避开 RefCell 重入）
 → SimulatedExchange::send (exchange.rs:933)
     use_message_queue=false      → 立即处理，事件延后
     有队列、无 latency_model     → message_queue
     有 latency_model             → inflight_queue 堆 (到达时间, 计数器)
 → process_commands (:1773) → process_trading_command (:2049)
 → OrderMatchingEngine::process_order (matching_engine/mod.rs:3060) → iterate (:4490)

回报
 matching engine event_handler (gated, exchange.rs:588)
 → msgbus::send_order_event(exec_engine_process)
 → ExecutionEngine::process (:1968) → handle_event (:3031)
 → cache.update_order (:3926)   非法转移在这里被拦
 → publish events.order.{strategy_id} (:4062)
 → Strategy::handle_order_event (strategy/mod.rs:1374) → on_order_*
```

源码：[strategy/mod.rs#L2537](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/trading/src/strategy/mod.rs#L2537)、[runner.rs#L700](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/runner.rs#L700)、[engine/mod.rs#L584](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L584)、[engine/mod.rs#L2077](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L2077)、[execution_client.rs#L200](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/execution_client.rs#L200)、[exchange.rs#L933](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L933)、[exchange.rs#L1773](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L1773)、[matching_engine/mod.rs#L3060](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/matching_engine/mod.rs#L3060)、[matching_engine/mod.rs#L4490](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/matching_engine/mod.rs#L4490)、[exchange.rs#L588](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L588)、[engine/mod.rs#L3031](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L3031)、[strategy/mod.rs#L1374](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/trading/src/strategy/mod.rs#L1374)。

**是否同步回调**：是，回报在同一调用栈内直接到策略。例外是 `OrderSubmitted`，以及 immediate 模式下处理命令窗口内产生的事件（[exchange.rs#L160](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L160)）。回调里再下单只进队列，由 `settle_venues` 的循环接住，一直转到没有可处理命令为止，所以止损单这类连锁单能在同一时间戳结算。

**延迟模型**：`到达时间 = command.ts_init + latency`（[exchange.rs#L967](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L967)），只有 insert/update/delete 三条腿（[latency.rs#L31](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/latency.rs#L31)），没有回报延迟。到点后何时释放取决于结算点（[execution-flow.md#L103](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L103)）：

| 结算点 | 释放哪些到期命令 |
| --- | --- |
| 行情数据 | 本时间戳产生的命令 + 该合约的旧命令 |
| 仅投资组合快照定时器 | 本时间戳产生的命令 |
| 其他定时器、资金费、收尾 | 全部 |

这条规则防止“别的合约的 tick 把旧命令放出来撞陈旧行情”。

### 2.3 账户与模型（Q7）

- **账户类型**：回测场地支持 CASH、MARGIN、BETTING（[accounts-and-margin.md#L36](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/accounts-and-margin.md#L36)），枚举还有 WALLET（[enums.rs#L79](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/enums.rs#L79)）。
- **MarginModel**：trait 有初始和维持保证金两个方法（[margin_model.rs#L28](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/accounts/margin_model.rs#L28)）。默认 `LeveragedMarginModel`：`(名义价值/杠杆)*保证金率`（[margin_model.rs#L311](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/accounts/margin_model.rs#L311)）。可选 `StandardMarginModel`，不除杠杆（[margin_model.rs#L251](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/accounts/margin_model.rs#L251)）。保证金账户默认杠杆 10 倍（[src/config.rs#L280](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/config.rs#L280)）。
- **FeeModel**：`fee_model` 必须显式配置，连零费率也要显式，防止静默变成无手续费回测（[src/config.rs#L290](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/config.rs#L290)）。内置 Maker/Taker、Fixed、PerContract 等（[fee.rs#L311](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/fee.rs#L311)）。
- **FillModel**：默认 `prob_fill_on_limit=1.0`、`prob_slippage=0.0`（[fill-models.md#L25](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-models.md#L25)）。L1 下滑点是一次随机判定，命中则差一跳（[fill-models.md#L17](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-models.md#L17)）。另有 10 个内置模型（[fill.rs#L290](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/fill.rs#L290)）。
- **L1 成交**：市价类吃完盘口显示量后，**剩余部分确定性地差一跳成交**，与随机滑点无关（[fill-prices-and-matching.md#L49](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-prices-and-matching.md#L49)）。
- **流动性**：历史 book 不会被扣减，默认同一份盘口量可以成交多张模拟单。要扣减需设 `liquidity_consumption=True`（[fill-prices-and-matching.md#L137](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-prices-and-matching.md#L137)）。L1 排队估计 `queue_position` 默认关（[src/config.rs#L348](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/config.rs#L348)）。
- **期货盯市/结算**：在 `model/accounts`、`backtest/src`、`portfolio/src` 和相关文档里搜 daily settlement、variation margin、daily_settle 都没找到逐日结算实现【源码，搜索未发现，不等于严格证明不存在】。现状是：余额随成交的已实现盈亏更新（[manager.rs#L73](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/portfolio/src/manager.rs#L73)），权益是 MTM 查询（[portfolio.md#L109](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/portfolio.md#L109)），到期时生成成交平仓（[matching_engine/mod.rs#L2898](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/matching_engine/mod.rs#L2898)、[clients/execution.rs#L172](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/execution.rs#L172)）。权益日频采样按 UTC 午夜（[portfolio.md#L379](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/portfolio.md#L379)），不是中国期货的交易日。扩展点是 `SimulationModule`，每个时间戳跑一次，已用于 FX 隔夜利息和 CFD swap（[engine.rs#L2133](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L2133)）。

### 2.4 流式与内存（Q8）

- **手动**：`engine.run(streaming=True)` → `clear_data()` → `add_data(next)` 循环，最后 `end()`（[engine.rs#L685](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L685)）。streaming 模式不会把定时器推过当前批（[engine.rs#L893](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L893)）。
- **自动**：`BacktestNode` 配 `chunk_size`（范围 1 到 100 万，[apis-and-runs.md#L184](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/apis-and-runs.md#L184)）。每个数据配置开一个 catalog 流（[node.rs#L524](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/node.rs#L524)），用 `DataIterator` 归并（[node.rs#L580](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/node.rs#L580)），切块时**延伸到把同一时间戳的数据全部带上**（[node.rs#L688](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/node.rs#L688)）。文档要求同一时间戳不能跨批（[execution-flow.md#L78](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L78)）。
- **防回退**：`refill_batch` 拒绝比上一批最后键更早的批次（[iterator.rs#L183](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L183)）。
- **其他内存控制**：Cache 的 `tick_capacity`、`bar_capacity`（[cache/config.rs#L72](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/cache/config.rs#L72)）；实盘还能定时清理已关闭订单和持仓（[cache.md#L716](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/cache.md#L716)）。

### 2.5 确定性（Q9）

| 来源 | 机制 |
| --- | --- |
| 数据顺序 | `(ts_init, 流优先级, 下标)`；流按 `add_data` 先后编号，先加的赢（[iterator.rs#L246](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L246)） |
| 定时器顺序 | `(ts_event, name, ts_init, 序号)`，序号专门替代随机事件 ID 做打破平局（[accumulator.rs#L39](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/accumulator.rs#L39)） |
| 随机数 | 只有 FillModel 有 `random_seed`；不设就用系统熵（[fill.rs#L236](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/fill.rs#L236)）；它不覆盖模型以外的随机性（[fill-prices-and-matching.md#L11](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-prices-and-matching.md#L11)） |
| ID | `TradeId` 是 `(venue, raw_id, ts_init)` 的 FNV-1a 加计数器（[execution-flow.md#L211](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L211)）；其他 ID 默认顺序生成（`use_random_ids=false`） |
| 日志 | 回测用静态时钟（[engine.rs#L827](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L827)） |
| 比较结果 | `get_canonical_result` 产出规范化结果，用于对比（[engine.rs#L1431](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L1431)） |

另有 DST（确定性模拟测试）：用 madsim 替换 tokio，种子决定调度和定时器，目的是测实盘并发 bug，不是回测复现（[dst.md#L5](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/dst.md#L5)）。

## 3 实盘

### 3.1 LiveNode 与适配器（Q10）

| 接口 | 方法 | 负责人 |
| --- | --- | --- |
| DataClient（[clients/data.rs#L61](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/data.rs#L61)） | `connect`、`subscribe_quotes/trades/bars…`、`request_*` | 适配器 |
| ExecutionClient 命令（[clients/execution.rs#L107](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/execution.rs#L107)） | `submit_order`、`modify_order`、`cancel_order`、`cancel_all_orders`、`batch_*`、`query_*` | 适配器 |
| ExecutionClient 报告 | `generate_order_status_report(s)`、`generate_fill_reports`、`generate_position_status_reports`、`generate_mass_status`（[clients/execution.rs#L369](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/execution.rs#L369)、[clients/execution.rs#L449](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/execution.rs#L449)） | 适配器 |
| Python 自定义适配器 | 同名加下划线：`_subscribe_quotes`、`_cancel_order`、`_generate_*`（[python_adapters.md#L274](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/developer_guide/python_adapters.md#L274)、[python_adapters.md#L377](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/developer_guide/python_adapters.md#L377)） | 适配器 |

**适配器负责**：协议翻译、连接重连、把回报变成领域事件或报告。**内核负责**：路由、风控、状态机、Cache、持仓、账户、对账决策、去重。官方适配器都用 Rust 写（[python.md#L123](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L123)）。

### 3.2 异步模型（Q11）

```text
外部线程 / tokio 多线程运行时 (common/live/runtime.rs:88)
  适配器 WS 任务 ── get_data_event_sender() ──┐
  SDK 回调线程   ── get_exec_event_sender() ──┤  无界 mpsc，Sender 可跨线程
  LiveTimer 任务 ── TimeEventSender ──────────┤
                                             ▼
LiveNode::run_with_mode (node/mod.rs:1104)  ← 调用线程，msgbus 在 TLS
 tokio::select! { biased; (:1623)
   信号/停止 → 报告任务完成 → 时间事件(:1847) → 系统事件/命令
   → 执行事件(:1884) → 执行命令(:1901) → 外部总线 → 数据事件(:1943)/数据命令(:1960)
 }
 每个分支跑完才选下一个；分支内同步走 msgbus、engine、策略回调
```

源码：[runtime.rs#L88](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/runtime.rs#L88)、[runner.rs#L38](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/runner.rs#L38)、[sender.rs#L24](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/sender.rs#L24)、[node/mod.rs#L1623](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L1623)、[runner.rs#L16](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/runner.rs#L16)。

- 内核单线程，靠 channel 串行化。Sender 可以从别的线程调用，算独立入口（[sender.rs#L24](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/sender.rs#L24)）。**CTP SDK 回调线程要接入，走的就是这个模式**【推断】。
- 策略发命令：`AsyncTradingCommandSender` 把命令放进 `exec_cmd_rx`（[runner.rs#L169](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/runner.rs#L169)），下一轮循环才执行。代码和回测同一套，只换 sender（[engine.rs#L2222](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L2222)）。
- **每进程只能跑一个 LiveNode**（[live.md#L209](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L209)）。
- Python 自定义适配器跑在 asyncio 上，通过队列输出类型化对象（[python.md#L127](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L127)）。PyO3 不会把 Python 协程变成 tokio 任务（[python.md#L50](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L50)）。

### 3.3 对账（Q12）

```text
启动 (node/mod.rs:1104 起)
 prepare_cache        恢复持久化状态（可选）
 connect 数据客户端 (:1191)；期间事件被 drive_with_event_buffering (:3337) 缓冲
 flush_pending_data (:3254)   让合约先进 Cache
 connect 执行客户端 (:1249)；同样缓冲
 perform_startup_reconciliation (:916, 调用点 :1341)
   对每个 client：
     generate_mass_status(lookback) → 订单 + 成交 + 持仓报告
     reconcile_execution_mass_status (manager.rs:751)
       去重 → 订单对齐 → 成交对齐 → 持仓对比
       持仓不符 → 生成合成订单（strategy=EXTERNAL, tag=RECONCILIATION）
       仍不符 → 启动失败，策略不启动
 kernel.start_trader (:1378)   这时策略才开始跑
 主循环；维护定时器调度 in-flight / 未结订单 / 持仓检查
```

源码：[node/mod.rs#L916](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L916)、[node/mod.rs#L1341](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L1341)、[node/mod.rs#L3337](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L3337)、[manager.rs#L751](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/execution/manager.rs#L751)。文档：[reconciliation.md#L484](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L484)。

**配置**（[node/config.rs#L409](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/config.rs#L409)）：`reconciliation`（默认开）、`reconciliation_lookback_mins`（不设则用适配器默认）、`generate_missing_orders`（默认开）、`inflight_check_*`、`open_check_interval_secs`、`position_check_interval_secs`。注意 `reconciliation_startup_delay_secs`（默认 10）的含义有分歧：代码注释说“开始对账前延迟”（[node/config.rs#L439](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/config.rs#L439)），文档说是启动对账**之后**、运行期检查之前（[reconciliation.md#L818](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L818)）。

**对 CTP RESTART 最相关的几条**（全部【文档】）：

1. **四种报告**：`OrderStatusReport`、`FillReport`、`OrderWithFills`、`PositionStatusReport`（[reconciliation.md#L169](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L169)）。运行中也可以走报告路径（[runner.rs#L638](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/runner.rs#L638)），不是只有事件。
2. **持仓报告权威，缺失不等于空仓**（[reconciliation.md#L25](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L25)）。
3. **快照新鲜度**：查询返回晚于流事件不代表它更新。例子：查询看到已成交 0，流推来成交 5，旧响应最后到；如果当作修正，就会误撤 5 手（[reconciliation.md#L193](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L193)）。运行期保护是：若缓存成交的本地时间晚于 mass status 开始采集的时间，就跳过这份订单快照。**启动对账没有这条保护**（[reconciliation.md#L234](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L234)）。
4. **事件按时间应用**：成交按 `ts_event` 排序，同一委托的其他事件不晚于其后最早的成交，保证先 accepted 后 filled（[reconciliation.md#L547](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L547)）。
5. **乱序**：成交报告先于委托报告到达时，先挂起等委托（[reconciliation.md#L1068](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L1068)）。
6. **合成 ID 确定**：合成的 trade_id、venue_order_id 由逻辑事件决定，重启重放可以去重（[reconciliation.md#L1088](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L1088)）。
7. **结果未知**：命令可能已到交易所但没回音，继续保持在途，等流更新或查询（[policies.md#L80](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/policies.md#L80)）。超过重试后，`SUBMITTED` 判 `INFLIGHT_TIMEOUT` 拒绝，`PENDING_CANCEL` 判已撤（[reconciliation.md#L824](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L824)）。这是本地策略判定，可能和交易所不一致。

### 3.4 订单状态机（Q13）

15 个状态：Initialized、Denied、Emulated、Released、Submitted、Accepted、Rejected、Canceled、Expired、Triggered、PendingUpdate、PendingCancel、PartiallyFilled、Filled、Voided（[enums.rs#L1435](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/enums.rs#L1435)）。转移表是一个 `match (状态, 事件)`，其余情况全部报 `InvalidStateTransition`（[orders/mod.rs#L207](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L207)、[orders/mod.rs#L300](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L300)）。

表里承认现实乱序的条目：

- `Submitted + Filled → Filled`：没收到 accepted 就成交（[orders/mod.rs#L236](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L236)）。
- `Canceled + Filled → Filled`：撤单后才到的成交，注释写着 Real world possibility（[orders/mod.rs#L248](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L248)）。`Expired + Filled` 同理。
- `PendingCancel + Accepted → Accepted`：撤单失败回退。
- `PendingCancel/PendingUpdate + Filled → Filled`：撤单途中成交。

**非法转移**：不 panic，记日志，事件不应用，也不发布。已关闭订单上的非成交事件是预期竞争，只记 debug；被丢弃的**成交**一定记 warn，因为可能丢了真实成交（[engine/mod.rs#L3933](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L3933)）。

**去重**（[policies.md#L45](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/policies.md#L45)）：

- 订单层：`trade_id` 相同且方向、数量、价格都相同才算重复（[orders/mod.rs#L405](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L405)）。数量相同、价格不同算价格重述，只改均价，不加数量（[orders/mod.rs#L1633](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L1633)）。
- 持仓层：同一 trade_id 不能重复加到持仓（[engine/mod.rs#L3384](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L3384)）。
- 不用 `event_id` 去重，其他生命周期事件靠状态转移过滤，**没有 exactly-once 保证**。
- 去重依赖 Cache 里保留的证据，状态丢了就无法判断。

### 3.5 RiskEngine（Q14）

回测和实盘是**同一份**，由 kernel 构建（[kernel.rs#L413](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/system/src/kernel.rs#L413)），`bypass` 可跳过。

- **下单前检查**：reduce-only 是否真减仓、合约是否存在（[engine/mod.rs#L584](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L584)）；价格精度和正数、数量精度和上下限（[engine/mod.rs#L1734](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L1734)、[engine/mod.rs#L1760](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L1760)）；账户层的名义价值上限（[engine/mod.rs#L1335](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L1335)）、风险增加检查（[engine/mod.rs#L1547](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L1547)）和现金卖出余额（[engine/mod.rs#L1627](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L1627)）。账户层细节只读到函数级别。
- **限流**：提交和改单默认都是 100 次/秒（[engine/config.rs#L52](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/config.rs#L52)）。
- **TradingState**（[enums.rs#L2115](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/enums.rs#L2115)）：Active 正常；Reducing 只允许撤单、查询和合格的减仓单；Halted 只允许撤单和查询。
- **Denied 与 Rejected 分开**：`OrderDenied` 是本地检查，单子没发出去；`OrderRejected` 是进了执行后被证明失败（[policies.md#L86](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/policies.md#L86)）。

## 4 策略接口

### 4.1 回调与下单（Q15）

- **生命周期**：`on_start/stop/resume/reset/dispose/degrade/fault`、`on_save/on_load`（[data_actor.rs#L318](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L318) 起）。
- **数据**：`on_quote`（[data_actor.rs#L511](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L511)）、`on_trade`、`on_bar`（[data_actor.rs#L531](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L531)）、`on_book*`、`on_instrument*`、`on_historical_*`、`on_time_event`。
- **订单**（[strategy/mod.rs#L1599](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/trading/src/strategy/mod.rs#L1599) 起）：`on_order_event` 总入口，加上 initialized/denied/submitted/accepted/rejected/canceled/expired/triggered/pending_*/updated/filled 等细分。
- **持仓**：`on_position_opened/changed/closed/event`（[strategy/mod.rs#L1707](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/trading/src/strategy/mod.rs#L1707)）。
- **下单**：`self.order_factory.market/limit/…` 造单（[strategies.md#L67](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L67)），`submit_order`（[strategy/mod.rs#L176](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/trading/src/strategy/mod.rs#L176)）、`cancel_order`、`modify_order`、`close_position`、`close_all_positions`、`market_exit`。

**bar 的两个来源**（[bar.md#L23](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/data/bar.md#L23)）：`bar_type` 带 `EXTERNAL` 是外部 bar，直接回放；带 `INTERNAL` 由 DataEngine 的聚合器从 tick 生成（[bar.rs#L655](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/bar.rs#L655)）。

**时间 bar 什么时候关闭**：**按定时器，不按下一条数据**（[aggregation.rs#L1679](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/aggregation.rs#L1679)、[aggregation.rs#L1797](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/aggregation.rs#L1797)）。

```text
TimeBarAggregator 启动 → clock.set_timer_ns(interval)
tick → aggregator.update：只累积，不关 bar
定时器到点 → build_bar → build_and_send → DataEngine → on_bar
回测：定时器由主循环按序触发；实盘：真实时钟，事件走 time_evt_rx
```

选项（[engine/config.rs#L38](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/config.rs#L38)）：

| 选项 | 默认 | 含义 |
| --- | --- | --- |
| `time_bars_build_with_no_updates` | true | 区间内没有 tick 也出 bar |
| `time_bars_timestamp_on_close` | true | `ts_event` 用收盘时间 |
| `time_bars_interval_type` | LeftOpen | `(start, end]` |
| `time_bars_skip_first_non_full_bar` | false | 跳过中途开始的第一根 |
| `time_bars_build_delay` | 0 | 延迟出 bar（微秒） |

外部 bar 的 `ts_init` 必须是收盘时间，否则未来函数（[bar.md#L27](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/data/bar.md#L27)）。bar 撮合按 OHLC 拆成合成 tick，在 `on_bar(N)` 之前跑完；没有“下一根开盘成交”模式（[bar-execution.md#L148](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/bar-execution.md#L148)）。

### 4.2 从回测搬到实盘（Q16）

策略代码理论上零改动（[strategies.md#L31](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L31)），官方也列了不一样的地方（[live.md#L13](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L13)）：

| 方面 | 回测 | 实盘 |
| --- | --- | --- |
| `clock` | 虚拟精确 | 真实时间，定时器可能晚 |
| `request_*` 历史 | `BacktestDataClient` 没实现 `request_bars`，默认实现直接报错（[clients/data.rs#L671](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/data.rs#L671)）；DataEngine 可从注册的 catalog 服务（[engine/mod.rs#L1651](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/mod.rs#L1651)）【推断】 | 走适配器，异步回 `on_historical_*` |
| 合约 | 显式 add | 要先确认已进 Cache（[strategies.md#L256](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L256)） |
| 启动时状态 | 干净 | 可能已有订单和持仓，含 `EXTERNAL` 单 |
| 命令结果 | 总是确定 | 可能未知 |
| 回报顺序 | 确定 | 独立输入交错 |
| `on_stop` 后 | 回调不再触发（[execution-flow.md#L198](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L198)） | 节点在 `delay_post_stop` 内继续处理残余事件（[live.md#L99](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L99)）；策略回调是否触发【未验证】 |

## 5 回测 vs 实盘对照表

| 组件 | 回测实现 | 实盘实现 | 共用部分 |
| --- | --- | --- | --- |
| 驱动循环 | `BacktestEngine::run_impl` | `LiveNode::run_with_mode` + select | 无 |
| Kernel | `NautilusKernel` | 同左 | 全部 |
| Clock | VirtualClock | LiveClock + LiveTimer | `Clock` trait、API |
| MessageBus | TLS，同步 | TLS，同步 | 全部 |
| 命令 sender | Sync*，TLS 队列 | Async*，tokio channel | `queue_execute` endpoint 和 trait |
| 数据入口 | `DataIterator` → `process_data_ref` | 适配器 → channel → runner | DataEngine 及之后全部 |
| DataClient | 订阅为空操作 | 真实适配器 | trait |
| ExecutionClient | BacktestExecutionClient | 真实适配器 | trait |
| 交易所 | SimulatedExchange + OrderMatchingEngine | 真实交易所；sandbox 复用撮合引擎 | OrderMatchingEngine（回测与 sandbox） |
| 回报时序 | 同步调用栈 | channel，下一轮 | ExecutionEngine 处理 |
| Risk / Exec Engine / Cache / Portfolio | 同一份 | 同一份 | 全部 |
| 订单 FSM、去重 | 同一份 | 同一份 | 全部 |
| 对账 | 不需要 | ExecutionManager + `reconcile_*` | 无 |
| 持久化 | 通常不用 | 可选 Redis/Postgres | Cache 接口 |
| Strategy / Actor | 同一份 | 同一份 | 全部 |
| 确定性 | 排序键 + 种子 | 不保证（DST 另算） | 无 |

## 6 对 yabt 的启示

先说明差异：下面对 yabt 的判断只依据任务描述，都是【推断】。

> **采纳情况（2026-11-05）**：第 1、3、4、5、8、9、10、11、13、14 条已写进 [design.md §5、§7.4](design.md#5-时间与事件顺序) 和 [execution-model.md §5](execution-model.md#5-柜台语义)；第 12 条（风控三态）放到 M7；6.2 的“不适合抄”全部同意。

### 6.1 值得抄

1. **命令一律进队列，sender 可替换**。`ctx.buy/sell/cancel` 只追加到队列。回测由主循环排空，实盘由 strategy actor 排空后序列化发给 trader actor。这是回测和实盘共用策略层的关键，也顺带解决回调重入（[engine/mod.rs#L132](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L132)）。
2. **排空到静止的结算循环**。回调里发单 → 排空 → 撮合 → 新回报 → 再排空，直到无可处理命令（[engine.rs#L2095](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L2095)）。yabt 有 `entry_latency` 时循环自然结束；若允许延迟为 0，要加循环次数上限防死循环（Nautilus 这个循环本身没有上限）。
3. **明确写下定时器与数据的相对顺序，并用测试钉死**。建议：`ts < T` 的定时器在时间片 T 之前触发，每个定时器的 `now()` 是它自己的时间，不是下一个 tick 的时间；`ts == T` 的定时器在 T 的策略回调之后触发。yabt 现在写的是“先触发定时器”，如果包含 `ts == T`，整点定时器就看不到 T 这批行情。这一条值得对照 `docs/execution-model.md` 确认。
4. **到期命令的释放范围**。合约 B 的到期命令只在 B 有新 tick 时撮合，避免撞陈旧行情（[exchange.rs#L100](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L100)）。但 Nautilus 的非快照定时器会释放全部到期命令，yabt 不用跟：到期命令一律等该合约的下一个 tick。
5. **确定性排序键**。tick：`(ts, 流优先级, 流内下标)`。定时器：`(ts, name, 序号)`（[accumulator.rs#L44](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/accumulator.rs#L44)）。inflight：`(到达时间, 计数器)`（[exchange.rs#L85](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L85)）。不要用 Lua 表的 `pairs` 顺序决定任何行为。
6. **确定性成交 ID**：`hash(venue, order_seq, ts) + 序号`，方便做黄金输出对比（[execution-flow.md#L211](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L211)）。
7. **切块不切时间戳，跨批单调检查**（[node.rs#L688](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/node.rs#L688)、[iterator.rs#L183](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L183)）。yabt 按天或按合约分片时直接用；数据回退时报错，不要默默吞掉。
8. **状态转移表 + 现实乱序条目**。用一张显式表，保留 `Canceled + Filled`、`Submitted + Filled`、`PendingCancel + Filled`、`PendingCancel + Accepted`。非法转移记日志不崩；被丢弃的成交要告警（[engine/mod.rs#L3933](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L3933)）。
9. **启动门控，RESTART 回放按对账处理**。这是对 yabt 实盘最重要的一条，具体流程：

   ```text
   trader actor 启动（策略还不接收回报、不许下单）
    1. 连接并 RESTART 订阅私有流；回放的委托/成交进入“恢复模式”
    2. 恢复模式：按 (交易所, TradeID, 方向) 去重后应用到本地，不回调策略
       成交按时间排序；同一委托的状态事件不晚于其最早成交
       成交先于委托到达 → 先挂起
    3. 查持仓和资金，作为权威目标与本地结果比较
       查询失败 ≠ 空仓；对不上 → 拒绝启动并报警（可配置是否生成合成调整）
    4. 把恢复后的状态一次性交给策略（on_start 里可读），再切换到正常模式
    5. 恢复期间产生的新事件走同一条去重路径
   ```

   有两个问题要先验证：CTP 回放结束没有明确信号的话，判断“回放完成”要靠查询或静默窗口，这一点我没查 CTP 文档；CTP TradeID 的唯一范围也要核实。
10. **快照不能撤销更新的成交**。在发查询**之前**记下时间，查询期间收到的成交不能被查询结果覆盖（[reconciliation.md#L225](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L225)、[reconciliation.md#L234](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L234)）。启动和盘中都要做，Nautilus 只做了运行期。
11. **Denied / Rejected 分开，结果未知单独成态**。本地风控拒绝不算发单。发出去没回音的单保持在途，不要超时就当失败，否则容易重复下单（[policies.md#L80](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/policies.md#L80)）。
12. **风控层放回测和实盘共用的位置**，至少包括 Active/Reducing/Halted 三态和限流（[enums.rs#L2115](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/enums.rs#L2115)）。
13. **手续费必须显式配置**，没有默认零费率（[src/config.rs#L290](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/config.rs#L290)）。保证金同理。
14. **执行事件优先于行情，并加队列监控**（[live.md#L335](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L335)）。yabt 的 strategy actor 每处理一批 tick 前先收 trader 消息，避免行情积压拖慢回报。队列深度阈值告警可以很简单。

### 6.2 不适合抄

| 机制 | 原因 |
| --- | --- |
| 逐条数据结算 | yabt 的时间片模型一次更新完该时刻所有合约的 market，再回调策略，跨合约看到的是一致快照。Nautilus 的逐条模型反而有 2.1 所述的陈旧 book 问题。**保留时间片** |
| 回报同步进调用栈 | yabt 有回报延迟，比 Nautilus 只有去程延迟更接近实盘（[latency.rs#L31](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/latency.rs#L31)）。保留 |
| 默认零延迟同刻成交 | 对 500ms 快照行情过于乐观，yabt 的“下个时间片才撮合”更保守 |
| 通用 topic 总线、通配符、强类型路由 | 单 VM 里固定回调表就够了，ctx 窄接口也是更好的边界。每条 tick 走 topic 匹配加事件对象，对 LuaJIT 的 trace 和 GC 都不友好 |
| 每条消息一个不可变对象 | 高频路径上分配太多。tick 用 FFI 结构体数组，订单事件频率低可以用表 |
| L2/L3 撮合、`liquidity_consumption`、`queue_position` | yabt 只做主动成交，数据是 L1 快照，排队估计没有依据。可以留一个可选项：按盘口量限制成交，超出部分差一跳（[fill-prices-and-matching.md#L49](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-prices-and-matching.md#L49)） |
| 15 状态 FSM 全量 | Emulated、Released、Triggered、Voided、PendingUpdate 都可以省：没有本地模拟单和条件单；CTP 期货一般用撤单重发而不是改单（未查证） |
| OrderEmulator、ExecAlgorithm、OCO/OTO | 超出范围。yabt 的 `target` 就是更高层的抽象 |
| 7 条 channel + biased select + DST | 依赖 tokio 和 madsim。yabt 的 actor 模型已提供串行化，只需定义邮箱处理优先级 |
| 对账全量实现 | `execution/manager.rs` 有 8820 行，因为它要覆盖约 20 个适配器的差异和外部单归属。yabt 单交易通道，用上面的流程就够 |
| 杠杆保证金、资金费、强平模块 | 面向加密货币 |
| 账户模型照搬 | 中国期货的逐日盯市、昨今仓、平今手续费这里都没有，要自己做。可以借鉴的只有“按时间戳跑一次的模块”这个扩展点（[engine.rs#L2133](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L2133)），结算做成这样一个模块 |

### 6.3 要注意的坑（Nautilus 文档承认或源码可见）

1. **未来函数**：外部 bar 的 `ts_init` 不是收盘时间（[bar.md#L27](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/data/bar.md#L27)）；在 `on_bar` 里用当根开盘价成交（[bar-execution.md#L148](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/bar-execution.md#L148)）。
2. **流动性重复使用**：默认同一份盘口量可成交多张单（[fill-models.md#L32](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-models.md#L32)）。yabt 多策略或大单同样要注意。
3. **成交回调读到旧行情**：见 2.1。yabt 的顺序是撮合旧单后才更新 market，如果成交回调读 `ctx.quote`，要明确它是哪个时刻的。
4. **时间 bar 默认出空 bar**：`time_bars_build_with_no_updates=true`。中国期货有午休和夜盘，定时器按固定周期会在非交易时段出 bar【推断】。yabt 的 bar 要感知交易时段。
5. **实盘 bar 和回测 bar 的边界不同**：回测定时器和数据同一时间轴；实盘定时器按本地时钟，交易所时间戳的迟到 tick 会落入下一根【推断】。这是最容易造成回测实盘不一致的地方。建议实盘用“收到 ts ≥ 边界的 tick”关 bar，定时器只做无 tick 时的兜底，回测也走同样逻辑。
6. **无界队列**：没有背压、不丢数据、不自动停机（[live.md#L356](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L356)），要自己监控。
7. **缺失报告当空仓**：见 3.3；有界回溯窗口可能漏掉开仓成交（[reconciliation.md#L355](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L355)）。RESTART 只回放当天，隔夜持仓必须靠查询【推断】。
8. **收尾**：`on_stop` 之后回调不再触发；停止前已在途的单可能仍成交，之后的减仓单可能被拒（[execution-flow.md#L191](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L191)）。
9. **重启后证据丢失**：去重依赖保留的 Cache（[policies.md#L59](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/policies.md#L59)）。yabt 的 RESTART 恰好能每次重建当天证据。
10. **异常处理**：回调失败在回测里中止运行（[engine.rs#L692](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L692)），`shutdown_on_error` 只认 Rust 日志（[live.md#L568](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L568)）。yabt 应明确策略回调报错时是停机还是继续；实盘不能静默吞掉。
11. **文档也会滞后**：执行流程图还写着 `_process_and_settle_venues` 这个旧函数名（[execution-flow.md#L52](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L52)），另有 2.1、3.3 提到的两处文档和代码分歧。引用 Nautilus 行为时以固定 commit 的源码和测试为准。

## 7 来源列表

基址：`https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/`

**源码**（读过相关片段，没有通读）

- 内核：[kernel.rs#L97](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/system/src/kernel.rs#L97)、[clock_factory.rs#L60](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/system/src/clock_factory.rs#L60)
- 回测：[engine.rs#L753](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/engine.rs#L753)、[exchange.rs#L146](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/exchange.rs#L146)、[execution_client.rs#L52](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/execution_client.rs#L52)、[accumulator.rs#L31](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/accumulator.rs#L31)、[node.rs#L524](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/src/node.rs#L524)、[iterator.rs#L71](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/replay/iterator.rs#L71)
- 撮合与模型：[matching_engine/mod.rs#L1851](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/matching_engine/mod.rs#L1851)、[fill.rs#L51](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/fill.rs#L51)、[latency.rs#L31](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/models/latency.rs#L31)、[margin_model.rs#L28](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/accounts/margin_model.rs#L28)
- 实盘：[runner.rs#L16](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/runner.rs#L16)、[node/mod.rs#L1104](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/mod.rs#L1104)、[manager.rs#L751](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/execution/manager.rs#L751)、[node/config.rs#L409](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/live/src/node/config.rs#L409)、[clients/execution.rs#L107](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/clients/execution.rs#L107)、[sender.rs#L28](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/live/sender.rs#L28)
- 状态与风控：[orders/mod.rs#L207](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/model/src/orders/mod.rs#L207)、[engine/mod.rs#L1968](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/execution/src/engine/mod.rs#L1968)、[engine/mod.rs#L584](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/risk/src/engine/mod.rs#L584)
- 策略与 bar：[data_actor.rs#L511](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/common/src/actor/data_actor.rs#L511)、[strategy/mod.rs#L108](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/trading/src/strategy/mod.rs#L108)、[aggregation.rs#L1500](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/aggregation.rs#L1500)、[engine/config.rs#L38](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/data/src/engine/config.rs#L38)
- 测试：[backtest_engine.rs#L5702](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/crates/backtest/tests/integration/backtest_engine.rs#L5702)

**文档**

- [execution-flow.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/execution-flow.md#L1)、[bar-execution.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/bar-execution.md#L1)、[fill-prices-and-matching.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-prices-and-matching.md#L1)、[fill-models.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/fill-models.md#L1)、[accounts-and-margin.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/accounts-and-margin.md#L1)、[apis-and-runs.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/backtesting/apis-and-runs.md#L1)
- [live.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/live.md#L1)、[reconciliation.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/reconciliation.md#L1)、[policies.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/execution/policies.md#L1)、[message_bus.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/message_bus.md#L1)、[cache.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/cache.md#L1)、[python.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/python.md#L1)、[strategies.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/strategies.md#L1)、[dst.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/concepts/dst.md#L1)、[python_adapters.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/docs/developer_guide/python_adapters.md#L1)、[MIGRATION_V2.md#L1](https://github.com/nautechsystems/nautilus_trader/blob/c3bde0c1b8d1b120c78146b7923ea266323234ba/MIGRATION_V2.md#L1)

**【未验证】**

- 没读适配器的完整实现（只看了 Bybit 取 sender 的位置）和 `reconcile_*` 的内部细节，这部分主要靠文档。
- 没读 Python 层代码，Python 行为来自文档。
- 没有运行任何东西，运行时行为全部是读代码得出。
- 没查 CTP 文档。
