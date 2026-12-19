# yabt 设计

> 状态：早期方案稿（2026-11-05，历史设计参考）。M2 最小闭环已落地，领域层已独立至 [sibyl.luajit](../../sibyl.luajit)，当前架构、目录结构与宿主接口以 [host-architecture.md](host-architecture.md) 和 [README.md](../README.md) 为准。
> 依据：[压测](benchmarks.md)、[数据实测](data.md)、[成熟引擎调研](research-engines.md)、
> kline 的[回测系统研究设计](../../kline/docs/04-混合交易框架回测系统研究设计.md)。

## 1. 目标与边界

**要做**：基于国内 CTP 期货 tick 的事件驱动回测引擎，以 LuaJIT 为主，面向 5 分钟、15 分钟、1 小时的 swing 策略（2026-11-05 用户确认）。信号看 K 线，成交看 tick，对时效要求不高，滑点是配置项。策略代码不改就能从回测切到模拟盘、再切到实盘（搭配 ctp.luajit）。

**成功的标准**，按优先级：

1. **结果可信**：没有未来函数，成交假设明确且偏保守，账目能从成交流水重建。
2. **回测与实盘同构**：策略看到的 tick、订单状态序列、时序语义，和实盘一致。
3. **确定性**：相同的输入和配置，输出逐字节相同。
4. **够快**：单策略全市场回放目标 ≥ 5M tick/s（压测的裸循环是 22.5M，见 §9）。

**现阶段不做**：通用平台（多资产、多币种、股票）；图形界面；L2 或逐笔撮合（没有这个数据）；Python 策略绑定。现阶段数据只有中金所，但涉及夜盘、交易日、多交易所的接口不写死，只是不提前实现。

## 2. 核心决定

| # | 决定 | 依据 |
|---|---|---|
| D1 | **tick 主循环在单个 VM 里跑，不过 actor 邮箱** | 单 VM 22.5M tick/s，逐 tick lock-step RPC 0.107M tick/s，差 210 倍；全部 4.74 亿 tick 是 21 秒和 74 分钟的区别 |
| D2 | **service.lua 用在粗粒度**：参数并行、数据预处理、实盘外壳 | 256 tick 一批的 RPC 已有 29.8M tick/s；每个 service 独占线程和 VM，正好用来跑并行回测 |
| D3 | **策略只依赖 `ctx`，不 require service 和 ctp** | WonderTrader 的 Ctx 双实现、Nautilus 的同内核都是这个思路，也是回测实盘同构的唯一可靠做法 |
| D4 | **tick 是只读 FFI 结构体指针，不是 table** | mmap 零拷贝；关掉 JIT 是 0.58M tick/s，主循环必须能被 JIT 编译 |
| D5 | **Parquet 是事实来源，`.ybt` 是可重建的 mmap 缓存** | LuaJIT 读不了 Parquet；转换一天约 0.18 秒，见 [data.md](data.md) |
| D6 | **模拟柜台输出 CTP 语义的订单状态序列** | 策略的状态处理逻辑只写一次；CTP 的坑（AllTraded 先于 Trade、三条拒单通道）要在回测里就暴露，依据是 ctp.luajit 的[订单状态调研](../../ctp.luajit/docs/research-order-state.md) |
| D7 | **第一版只做主动成交：延迟 + 对手价 + 可配置滑点**，用不同滑点跑敏感性 | swing 策略不依赖排队；股指 500ms L1 也撑不起排队模型，见 [execution-model.md](execution-model.md) |
| D8 | **先用纯 Lua，C 只在压测证明需要时才写** | 目前的热点（归并 44ns/tick）没有必要用 C |

### 为什么不是“全 actor”

最直接的同构方案是回测也开 feed、策略、柜台三个 service，用 `service.call` 同步。放弃它有三个理由：

- **慢**：见 D1。
- **不确定**：不做 lock-step 时线程调度决定“订单先到还是下一个 tick 先到”，结果每次不同；做 lock-step 又退回 0.1M tick/s。
- **没有换来同构**：真正要同构的是**语义**（策略看到什么、什么时候看到），不是线程结构。语义由 `ctx` 和事件顺序保证。

所以线程结构的一致性放到 M7 用一致性测试验证（§8），而不是用它跑每一次回测。

## 3. 总体结构

```text
                strategy.lua（on_tick / on_order / on_trade / on_timer）
                                  │  只认识 ctx
                                  ▼
 ctx ───────── clock · market · portfolio · insert/cancel · timer · log
   │
   ├─ 行情端口 Feed        ReplayFeed（.ybt）      │ CtpFeed（collector）
   ├─ 交易端口 Broker      SimBroker（撮合+柜台）  │ CtpBroker（trader）
   └─ 时钟端口 Clock       VirtualClock            │ WallClock

   模式     Feed         Broker      Clock    运行形态
   ─────────────────────────────────────────────────────────
   回测     ReplayFeed   SimBroker   Virtual  单 VM，可被 worker 池并行
   模拟盘   CtpFeed      SimBroker   Wall     service 拓扑
   实盘     CtpFeed      CtpBroker   Wall     service 拓扑
```

计划的目录（现在只有 `tickfile.lua`）：

```text
lua/yabt/
  tickfile.lua       .ybt mmap 读取
  feed.lua           多日、多合约归并回放
  clock.lua          虚拟/真实时钟 + 定时器堆
  engine.lua         主循环、时间片、事件顺序
  ctx.lua            策略看到的上下文
  bars.lua           tick 增量合成 K 线
  indicators.lua     指标库
  roll.lua           主力映射和换月
  order.lua          订单状态机（回测实盘共用）
  sim/broker.lua     模拟柜台：校验、冻结、CTP 语义回报
  sim/match.lua      撮合：吃单、盘口消耗
  sim/latency.lua    延迟模型
  rules/cffex.lua    中金所规则包：乘数、最小变动价位、时段、费率、涨跌停（按日期生效）
  portfolio.lua      持仓批次、资金、逐日结算
  runner.lua         单次运行：配置 → 产物目录
  pool.lua           worker 池（service.lua）
  live/              CtpFeed、CtpBroker（M7）
strategies/          示例策略
tools/               数据转换、统计
bench/               压测
tests/               离线测试
```

## 4. 策略接口

完整示例和回调列表见 [README](../README.md#写一个策略)。设计上的取舍：

- **`on_bar` 是主入口，`on_tick` 可选。** swing 策略在 K 线上产生信号。只有策略实现了 `on_tick` 才回调，止损止盈写在这里。tick 只在回调期间有效，要留用就把字段拷出来。
- **下单以目标净持仓为主**（`ctx:target`、`ctx:buy`、`ctx:sell`），开平由引擎处理，语义和 ctp.luajit 的 `S.place`（先平反向再开仓）一致。
- **下单不阻塞**，结果走 `on_fill`、`on_order`。回测和实盘都一样。
- **策略拿不到未来数据**：行情只能通过回调参数和 `ctx:quote` 读取，引擎不暴露 feed。
- **止损止盈写在策略侧**（或公共库）。本地触发在回测和实盘都一样：触发是一个时刻，成交是延迟之后的另一个时刻。

**K 线规则**（2026-11-07 定，完整规范见 [bars.md](bars.md)，调研见 [research-bars.md](research-bars.md)；和 kline 的 `research_b_data.py` 一致，方便 M4 对账）：

- 左闭右开 `[ts_start, ts_end)`，**起点标签**，和 TradingView、TqSdk、kline 相同。bar 同时带 `ts_start`、`ts_end`，只在 `ts_end` 发布。
- 按时段开盘对齐，09:30 和 13:00 各自重新起算，午休不跨；1 小时线是 09:30、10:30、13:00、14:00。
- 只用连续竞价的 tick（`flags & 7 == 0`）。11:30:00.x、15:00:00.x 这种收盘快照（收盘后 `CLOSE_GRACE` = 1.2 秒内）归入最后一根。
- 普通 K 线在第一个 `ts ≥ ts_end` 的 tick 到来时走完；时段最后一根由 `close + CLOSE_GRACE` 的定时器结束。这时发的单要到下一个时段开盘才能成交。
- 没有成交的区间不产生 K 线。被时段收盘截断的 K 线（国债 60 分钟线的 15:00–15:15、90 分钟线的 11:00–11:30）带 `bar.partial = true`，由策略决定是否使用。
- 也能读 A 股 1 分钟线并聚合成更大周期，规则同上；源数据的标签必须在配置里显式声明（[bars.md §5](bars.md#5-1-分钟源a-股)）。

**跨日和换月**：swing 会隔夜持仓，所以 `IM.main` 是一等公民。主力映射只用当日收盘前已知的持仓量，下一交易日才生效（kline 04 §3.2）。换月时回调 `on_roll`，默认平掉旧合约，不自动在新合约开仓，也不做价差复权：两条腿各自计费和滑点。指标由策略决定怎么处理。

## 5. 时间与事件顺序

这是回测可信度的核心。

**时间片**：归并后 `ts_us` 相同的 tick 是一个时间片。中金所同一天所有合约共用一个相位（[实测](data.md#时间戳相位)），一个时间片通常有十几到二十几笔，所以这件事不是边角情况：如果一笔笔回调，字典序靠前的合约就能抢先用掉资金，或者先看到别的合约的“未来”。

**每个时间片 T 的顺序**（综合 Nautilus 主循环、kline 04 §5.1；Nautilus 的细节见 [research-nautilus.md §2.1](research-nautilus.md#21-主循环q5)）：

```text
1. 补发 T 之前的事件：时间 < T 的定时器和回报，按 (时间, 类型, 序号) 逐个触发，
   每个回调里 ctx:now() 是该事件自己的时间，不是 T
2. 撮合：arrive_ts ≤ T 且该合约在 T 有 tick 的订单，用这个 tick 撮合
   本时间片没有 tick 的合约，订单继续等，不拿旧盘口撮合
3. 更新 market：整个时间片的 tick 全部写入 market
4. 合成 K 线：ts ≥ ts_end 的 tick 关闭上一根（[bars.md §6](bars.md#6-可见时刻和多周期)）
5. 回调策略：先 on_bar，再 on_tick，同类按合约编号；此时 ctx:quote 是完整的横截面
6. 时间正好等于 T 的定时器和回报，在这一步之后触发（这样它们能看到 T 的行情）
7. 排空命令队列：所有回调里发出的命令得到 arrive_ts = T + entry_latency，
   最早在下一个时间片撮合
```

**命令只进队列**：`ctx:target/buy/sell/cancel` 不直接调用柜台，只追加到命令队列并返回本地订单对象，由引擎在第 7 步统一处理。回测里排空的是 SimBroker，实盘里排空后发给 trader actor。这样策略代码和回测/实盘无关，也不会出现回调里重入柜台的问题（Nautilus 用同样的办法，只替换 sender）。

**第 6 步的理由**：Nautilus 有测试保证“同时间戳的定时器在该时间戳全部数据之后触发”。整点定时器（比如 `14:55:00` 平仓）如果先于 14:55:00 的 tick 触发，看到的是 500ms 前的行情。

硬规则：

- **时间和排序键**：tick `(ts, 合约编号, seq)`；定时器和回报 `(时间, 类型, 产生序号)`；在途订单 `(arrive_ts, 产生序号)`。都不依赖 table 遍历顺序。
- **策略回调报错**：回测立即中止并输出已有产物，不吞错误；实盘记 ERROR、进入 `reducing`（只允许撤单和减仓），由人决定是否恢复。
- **`entry_latency` 不能小于等于 0**，引擎启动时校验，所以不可能用产生信号的那个快照成交。
- 撮合产生的回报在 `arrive_ts + response_latency` 送达策略，不是撮合时立刻送达。
- 历史数据只有交易所时间，没有本机接收时间，所以 feed 延迟合并进 `entry_latency`（`反应延迟 = feed + 处理 + 上行`），是**假设参数**，不是实测。模拟盘阶段可以用 `insert_at - ts` 实测 feed 延迟。

## 6. 确定性

同样的输入和配置，`trades.csv` 必须逐字节相同，并有测试保证。已知的破坏点：

- **`pairs` 的顺序每次运行都不同。** 已实测：同一张字符串键的 table，4 次运行得到 3 种顺序（LuaJIT 字符串哈希种子随机）。引擎和任何影响结果的路径上**禁止用 `pairs` 遍历**，一律用数组或排序后的键。
- 随机成交模型用显式种子，种子写进 manifest。
- 不读真实时间。`os.time`、`os.clock`、`uv.now` 只能用于统计耗时。
- 浮点累加顺序固定（由上面几条保证）。

## 7. Actor 的用法

### 7.1 并行回测（M6）

```text
root ─ pool ─┬─ worker-1 (线程 + VM)   engine.run(job) → 产物写磁盘
             ├─ worker-2               只回传摘要和路径
             └─ worker-N
```

- mmap 走系统 page cache，N 个 worker 读同一份 `.ybt` 不会占 N 份内存。
- 用固定大小的 worker 池并复用：service.lua 一个 pool 最多 32 个 service 且 ID 不复用（RT-8），不能每个任务 spawn 一个。
- 每个任务重新 load 策略文件，并调用 `jit.flush()`，避免前一个任务的状态和 trace 影响下一个。
- `service.call` 没有超时（RT-1）。job 运行时 worker 线程一直在执行 handler，无法响应消息。需要运行时写心跳文件，由 root 的定时器巡检；取消用共享内存的标志位。
- 消息里不传成交明细。

### 7.2 模拟盘和实盘（M7）

```text
root
 ├─ strategy-host   ctp.templates.collector + 策略 + order 状态机（同一个 VM）
 │       on_tick 直接在 collector 的 VM 内调用，不过邮箱
 │       下单：service.send("trader", ...)
 └─ trader          ctp.templates.trader（独立线程；查询流控、协程挂起都在这里）
         回报：send 回 strategy-host → on_order / on_trade
```

把策略和行情放进同一个 VM，是因为 collector 模板本身就提供了 `S.on_tick` 覆盖点，这样行情路径上没有线程切换。实盘 tick 经 `tick_rules` 同样的规则归一化后写入一个复用的 `yabt_tick_t`，策略看到的形态和回测完全一样。

### 7.3 对 ctp.luajit 的依赖

M7 之前需要在 ctp.luajit 侧解决（**都不在本项目改**，需要到时候单独做）：

| 问题 | 现状 | 需要 |
|---|---|---|
| `S.place` 延迟 | `plan()` 下单前要做 `query_position`、`query_depth_market_data` 两次查询，走 1 次/秒流控队列，每次下单可能额外等 1–2 秒（读代码得出，未实测） | swing 可以接受，第一版实盘直接用 `S.place`；`latency_ms` 要按实测设置，别用过小的值 |
| 订单事件流 | `order:trade` 是协程同步等到终态，没有 `on_order` / `on_trade` 这样的流式钩子 | trader 模板增加事件钩子或转发 |
| 回报正确性 | DESIGN.md 第二轮的 #8（AllTraded 先到）、#9、#10、成交去重、`OnErrRtn*` 未转发 | 第二轮完成 |
| `ctp.order_rules` | 标榜纯函数，但顶部 `require "ctp"`（会加载 libctpc 和 SDK），只为了几个常量 | 拆出常量模块，回测才能复用 `close_plan`、`aggressive_price` 而不加载 SDK |
| 注入假 trader | 模板在 require 时创建真实 trader，测试靠替换实例方法 | 允许注入，用于 §8 的一致性测试 |
| 风控闸门 | DESIGN.md 第四轮，未做 | 实盘前必须有 |

### 7.4 实盘启动：先恢复，再交给策略

CTP 私有流用 RESTART，每次登录都会回放当天全部委托和成交。参考 Nautilus 的启动对账（[research-nautilus.md §3.3、§6.1 第 9 条](research-nautilus.md#33-对账q12)），这些回放**不当作新事件推给策略**：

```text
1. trader 连接，RESTART 回放进入“恢复模式”：只更新本地订单和成交，不回调策略
   成交按 (ExchangeID, TradeID, Direction) 去重；成交先于委托到达时先挂起
2. 查询持仓和资金，作为权威值和本地结果对比
   查询失败不等于空仓；对不上就拒绝启动并报警，不自动补单
3. 恢复完成后启动策略：on_start 里 ctx:position、ctx:account 已经是恢复后的状态
4. 之后的回报走同一条去重路径
```

几条约束：

- **隔夜持仓只能靠查询**：RESTART 只回放当天，昨仓不在流里。
- **快照不能覆盖更新的成交**：发查询前记下时间，查询期间收到的成交不会被查询结果抹掉。Nautilus 只在运行期做了这个保护，启动时没有，我们两处都做。
- **结果未知的单保持在途**：发出去没有回音的单不按失败处理，否则容易重复下单。
- **待核实**：CTP 回放结束有没有明确信号（没有的话要靠查询或静默窗口判断）、TradeID 的唯一范围。M7 动手前先查。

strategy-host 的消息处理：每轮先处理 trader 发来的回报，再处理行情，避免行情积压拖慢回报（Nautilus 的执行事件也优先于行情）。

## 8. 怎么保证回测和实盘同构

光靠接口相同不够，要有测试：

1. **订单状态序列一致性**：用 ctp.luajit 调研里的 12 个回报场景（`research-order-state.md` §5.7）驱动 `order.lua`，回测和实盘共用同一份用例。
2. **拓扑一致性**（M7）：同一段录制 tick、同一个策略，分别走“单 VM 快路径”和“真实 service 拓扑 + 真实 trader 模板 + 假 libctpc（内部接 SimBroker）”，成交列表必须一致。延迟固定时才可比。
3. **模拟盘对账**：同时跑模拟盘和小资金实盘，比较信号时间、成交价、滑点。这是校准成交模型的唯一真实来源，也可以先用 `~/.ctp.luajit/tradelog.sqlite` 里已有的真实成交（156 笔，2026-11-02 起）对照当时的行情。
4. **录制回放**：把 watcher 写入 QuestDB 的实盘 tick 导出成 `.ybt`，确认历史清洗数据和实盘数据走同一条路径时没有格式差异。

## 9. 性能预算

裸归并加回调是 44ns/tick（22.5M tick/s），引擎还要加时间片分组、撮合检查、market 更新。目标是 **≥ 5M tick/s（200ns/tick）**，留给引擎约 150ns。这个目标是估算，M2 用真实引擎实测后修正。

要守住的东西：

- 主循环和 `on_tick` 路径上不能有 trace abort。`bench/` 加 `-jv` 检查，CI 里统计 abort 次数。JIT 关闭时 0.58M tick/s，差了 39 倍，所以一个 NYI 就可能毁掉性能。
- 不在热路径上分配 table 和闭包。每合约状态用按编号索引的数组或 FFI 数组。
- 压测场景 E 显示每 tick 建 table 只多花约 20% 的时间，但这很可能是 allocation sinking 把没有逃逸的 table 优化掉了，**不能理解为 table 便宜**。

C 的候选（都要先有压测证据）：多路归并、定时器堆、大规模参数并行下的指标计算。

## 10. 产物

每次运行一个目录，能独立复现和审计：

```text
runs/<时间戳>-<策略>-<短哈希>/
  manifest.json   配置、参数、种子、数据文件清单与大小、git rev、LuaJIT 版本、结算价来源（official / estimated）
  orders.csv      订单全生命周期，含拒单和撤单原因
  trades.csv      成交，含 signal_ts、arrive_ts、fill_ts、当时盘口
  daily.csv       每日账户：权益、手续费、盯市盈亏、保证金、结算价来源
  events.log      可选的事件明细（调试用，默认关）
```

报告用 Python 读 CSV 生成（kline 已经有 pandas/duckdb 环境），引擎不内置画图。

## 11. 决定和待定事项

**已确认（2026-11-05）**

- 策略以 5 分钟、15 分钟、1 小时的 swing 为主，时效要求不高，滑点作为配置项。排队模型不做。
- 暂时不区分开仓、平今、平昨的手续费。`daily.csv` 记录当日开当日平的手数，以后要算差额时有数据可查。

**已确认（2026-11-07）**

- K 线参照 TradingView：左闭右开、起点标签、按时段开盘对齐、午休不跨。原因：主要品种是股指期货，和 TradingView、TqSdk、kline 同一约定，对账不用平移；起点标签带来的未来函数风险由“同时存 `ts_end`、只按 `ts_end` 发布”兜底。之前的规则已经是按开盘对齐、左闭右开，这次补上了标签语义、`ts_end` 字段和 A 股 1 分钟源的处理。夜盘暂不考虑。详见 [bars.md](bars.md)。

**待定**（都不影响 M1、M2 动工，先按“建议”做）

| # | 问题 | 建议 | 影响 |
|---|---|---|---|
| Q1 | 换月默认行为：平掉旧合约后要不要自动在新合约开仓？ | 不自动，由 `on_roll` 决定，和 kline 04 §3.4 一致 | M3 |
| Q2 | 清洗时丢掉了涨跌停价，结算价原始数据里也没有 | 需要补一张日表。涨跌停可以从原始 zip 重导（要挂载 SMB），也可以由结算价推算；结算价先用最后一小时 VWAP 估算并标记 | M3 |
| Q3 | ctp.luajit 第二轮、`order_rules` 拆分什么时候做 | 不着急，M6 之后、M7 之前 | M7 |
