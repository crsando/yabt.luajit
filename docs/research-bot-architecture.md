# Bot / Strategy 架构调研与起步方案

> **日期**：2026-12-15
> **目的**：梳理 NautilusTrader 等主流交易平台在策略抽象、目标仓位与执行解耦、Actor 并发模型、回测与实盘一致性上的设计思路，并据此确定 yabt 与未来基于 `ctp.luajit` + `service.lua` 的实盘执行引擎共同采用的 **`Strategy → Bot`** 起步架构。
>
> **标注**：【已核源】来自本仓库已核对源码的调研（[research-nautilus.md](research-nautilus.md)、[research-engines.md](research-engines.md)）或本机关联仓库源码；【文档】来自官方文档；【架构概览】基于公开架构共识，本次未逐行核对特定 commit；【推断】为结合本项目约束的推导。

---

## 1. 背景与目标

本项目的终极形态由两套协同系统组成：

- **回测引擎（`yabt.luajit`）**：基于历史 `.ybt` tick 回放，追求高吞吐、逐字节确定性、无未来函数。
- **执行引擎（基于 `ctp.luajit` + `service.lua`）**：采用 Actor 模型，每个运行中的交易单元（**Bot**）对应一个 `service.lua` Actor。

核心要求：

1. **`Strategy` 与 `Bot` 的定义在回测与实盘之间完全一致**，策略和组合执行代码零修改切换。
2. **起步阶段采用清晰的 `Strategy → Bot` 两层分工**：
   - **`Strategy`**：只消费行情并输出**理论目标仓位（`target`）**，不关心具体报单、撤单、追单与柜台回报细节。
   - **`Bot`**：可以挂载并调用**多个 `Strategy`**，汇总多个策略的 `target`，负责根据最终目标仓位与实际持仓的差额完成**具体交易执行**。
3. **保持克制**：先把 `Strategy → Bot` 这一主干跑通、验证可信，跨 Bot 全局 OMS、通用消息总线、生产事件回放（WAL）、复杂监管树等暂不引入。

---

## 2. 主流平台设计思路对比

### 2.1 横向速览

| 平台 | 策略与执行分层 | 并发 / Actor 形态 | 多策略组合如何处理 | 回测与实盘一致性的实现 |
|---|---|---|---|---|
| **NautilusTrader**【已核源】 | `DataActor`（纯信号/数据）+ `Strategy`（下单）；内核含 `RiskEngine` / `ExecutionEngine` | **逻辑 Actor，单线程内核**；I/O 在外部异步线程经 7 条 channel 汇入 | 订单/持仓全带 `strategy_id`，按策略 ID 隔离路由，支持 `NETTING` / `HEDGING` | 共用 `NautilusKernel`，仅替换 `Clock`、命令 `Sender`、`Data/ExecClient` |
| **WonderTrader**【已核源+架构概览】 | `CtaStrategy`（只设理论仓位）→ 引擎聚合 → `Executer`（具体拆单/追单）→ `TraderAdapter` | C++ 多引擎；策略回调与执行器解耦 | **多策略各自维护理论仓位，引擎层净额轧差**后交由 `Executer` 追平真实仓位 | `CtaMocker` 与 `CtaStraBaseCtx` 实现同一 `ICtaStraCtx` 接口 |
| **QuantConnect LEAN**【已核源+架构概览】 | 五段式：Universe → Alpha（方向）→ Portfolio（目标仓位）→ Risk → Execution（执行） | 单线程主循环 + 可插拔模型工厂（`IBrokerageModel`） | Portfolio Construction 汇总多个 Alpha 的 Insight 产出统一目标持仓 | 替换 `IBrokerage`（回测撮合 vs 实盘券商） |
| **Sans-I/O / Event-Driven 状态机**（含本机 `ctp.order_book`）【已核源】 | 纯逻辑 `(State, Event) → (State', Actions)`，I/O 全部外置到薄执行壳 | 状态机本身无线程假设；可单 VM 直调，也可装进任意 Actor 线程 | 状态机可嵌套组合，父状态机统一产出外部动作 | 回测宿主与实盘 Actor 壳消费同一份纯 Lua 状态机 |
| **Hummingbot / Freqtrade**【架构概览】 | 以独立可配置 **Bot 实例** 为运行与运维单元，带统一控制面 | 每 Bot 独立控制器/实例隔离 | 按 Bot 划分配置、资金预算与风控上限 | 底层连接器切换 `dry-run` / `paper` |

### 2.2 关键平台精析与取舍

#### A. NautilusTrader：共享内核、组件生命周期与命令队列化【已核源】

详见 [docs/research-nautilus.md](research-nautilus.md)（commit `c3bde0c1b8`，v2 Rust 内核）。对本次设计最核心的四点启发：

1. **核心不感知环境**：策略与领域引擎不知道自己在回测还是实盘，差异严格收敛在三个可替换端口——**Clock（虚拟/真实时钟）、Command Sender（同步队列/异步通道）、Execution/Data Client（模拟/实盘适配器）**。
2. **命令一律入队，禁止在回调里重入执行层**：策略/组件发出下单或撤单命令时只进入待处理队列，由主循环统一排空。这同时解决了“回调重入状态错乱”和“回测/实盘接口统一”两个问题。
3. **完整的组件生命周期**：`on_start` / `on_stop` / `on_reset` / `on_save` / `on_load` 等明确定义了组件从初始化、运行到停机及状态恢复的边界。
4. **必须看清的差异（逻辑 Actor ≠ OS 线程 Actor）**：
   - Nautilus 的 `Actor`/`Strategy` 是**单线程内核里的逻辑对象**，所有策略直读同一份内存 `Cache`。
   - 我们计划在实盘用 `service.lua` 让每个 `Bot` 独占一个 OS 线程和 LuaJIT VM（不共享 Lua 对象），换来故障隔离与多核能力，但代价是：**每个 `Bot` 必须自带本地只读镜像（最新行情、本 Bot 持仓与订单），且回报消息优先级必须高于行情消息**（对应 Nautilus 实盘的 `biased select`）。

#### B. WonderTrader：目标仓位（`target`）与执行器（`Executer`）分离【已核源+架构概览】

- WonderTrader 在国内 CTP 期货生态中被广泛验证的一个核心抽象是：**把“想要多少仓位（Strategy）”和“怎么把仓位下进去（Executer）”拆成两层**。
  - `Strategy` 只关心自身逻辑，通过 `set_position(symbol, qty)` 声明理论目标仓位；
  - 聚合层把多个 `Strategy` 对同一合约的理论目标仓位相加得到净目标仓位；
  - `Executer` 专职盯住 `actual_pos` 与 `target_pos` 的差额，处理国内期货的特有现实：对价让跳、涨跌停无对手盘等待、部分成交补单、超时撤单重发、上期所/中金所平今平昨拆分。
- **对中金所股指（如 IM）的额外收益**【推断】：同一 Bot 下的多个 Strategy 若在同合约上出现反向信号（例如策略 A +2 手、策略 B -1 手），在 Bot 聚合层内部轧差后净目标为 +1 手，既避免了交易所**自成交风险**，又直接省下了双边滑点与昂贵的平今手续费。
- **要注意的局限**：因为真实成交发生在聚合后的净差额上，单个 `Strategy` 的收益需要用“理论仓位 × 市场价（或估算滑点）”做**策略级归因统计**，而真实资金、手续费与成交明细以 **Bot 级真实账本**为准。

#### C. QuantConnect LEAN：关注点解耦与规则包工厂【已核源+架构概览】

- LEAN 的 `Alpha → Portfolio → Execution` 链路印证了“研究信号与执行逻辑分离”的长期价值：
  - 同一组 `Strategy`（输出 `target`）可以搭配不同风格的 `Bot` 执行器（例如立即对手价吃单、拆单执行、或后续 [intraday_strategy_research/README.md](../intraday_strategy_research/README.md) 中的日内择价执行）做对照实验，而无需修改 `Strategy` 本身。
- LEAN 的 `IBrokerageModel` 工厂（[research-engines.md §6](research-engines.md#6-quantconnect-lean源码只读接口和期货相关实现)）对应我们的 `rules/cffex.lua`：统一提供乘数、最小变动价位、交易时段、涨跌停与费率校验。

#### D. 本机基础设施现状与硬约束【已核源】

结合本次查阅本机仓库的最新状态（2026-12-15）：

1. **`yabt.luajit` 压测约束**（[docs/benchmarks.md](benchmarks.md)）：
   - 单 VM 裸回放 **22.55M tick/s**；逐 tick 经 `service.lua` lock-step `call` 仅 **0.107M tick/s**（慢 210 倍）；JIT 关闭慢 39 倍。
   - **结论**：`Strategy` 和 `Bot` 的内核逻辑必须能在**单 VM 内零协程、零 actor RPC** 直接运行（用于回测），而在实盘由极薄的 `service.lua` Actor 壳托管。
2. **`ctp.luajit`（commit `2e0127f`）最新进展**（[DESIGN.md](../../ctp.luajit/DESIGN.md)）：
   - 已落地 **Sans-I/O `ctp.order_book`**（`drain_actions()` 模式，覆盖两阶段超时、孤儿成交缓存、成交去重、终态幂等）；
   - 已落地 **`provider` 分层**（`provider/ctp/` 与预留 `provider/paperctp/`），未来可直接支持实盘行情驱动的模拟盘；
   - 仍待补齐（M7 前按需处理）：`ctp.templates.trader` 的正式流式事件钩子（`on_rtn_order` / `on_rtn_trade` / `on_login`）、`ctp.order_rules` 去除顶部 `require "ctp"` 以便纯 Lua 复用。
3. **`service.lua`（commit `374b45f`）运行约束**（[README.md](../../service.lua/README.md)）：
   - 每个 service 独占 pthread + LuaJIT VM + libuv loop；邮箱自动扩容无上限；`call` 无超时；每 pool 上限 32 个 service 且 ID 不复用。
   - **结论**：Bot 层与 Strategy 层禁止使用阻塞式 `service.call` 下单（避免热路径协程挂起与回调重入），一律走**异步事件回调 + 命令队列**。

---

## 3. 确立的起步架构：`Strategy → Bot` 两层模型

基于上述调研，我们确定以 **`Strategy（输出 target） → Bot（聚合 + 执行）`** 作为第一阶段的唯一主干模型。

### 3.1 总体分层与双运行时复用

```text
                ┌───────────────────────────────────────────────┐
                │   Strategy 实例 1 .. N（纯 Lua，面向实例）       │
                │   输入：Bar / 可选 Tick / 定时器 / 换月          │
                │   输出：理论目标仓位 target[inst]                │
                └───────────────────────┬───────────────────────┘
                                        │ 多个 Strategy 挂载到同一个 Bot
                                        ▼
                ┌───────────────────────────────────────────────┐
                │   Bot 内核（纯 Lua，Sans-I/O，不依赖运行时）      │
                │   1. 订阅汇总 & 行情/K线分发给各 Strategy        │
                │   2. 理论仓位聚合：target = Σ weight_i * t_i    │
                │   3. 执行器（Reconciler）：                     │
                │      对比 bot_target 与 (实仓 + 在途净挂单)      │
                │      产出下单/撤单意图，处理成交/拒单/超时追单    │
                └──────────────┬─────────────────┬──────────────┘
                               │ 只通过统一 bctx  │
            ┌──────────────────┘                 └──────────────────┐
            ▼                                                       ▼
┌───────────────────────┐                             ┌───────────────────────────┐
│  回测宿主 (yabt)       │                             │  实盘宿主 (ctp.luajit)     │
│  • 单 LuaJIT VM 直驱   │                             │  • 1 Bot = 1 service Actor│
│  • ReplayFeed (.ybt)  │                             │  • collector (行情 Actor)  │
│  • VirtualClock       │                             │  • WallClock (luv timer)  │
│  • SimBroker + 撮合    │                             │  • trader Actor (CTP/模拟) │
└───────────────────────┘                             └───────────────────────────┘
```

**为什么这样划分能保证回测与实盘完全一致？**

- **零运行时依赖**：`Strategy` 和 `Bot` 内核均不 `require "service"`，也不 `require "ctp"`，只依赖公共纯 Lua 层（`bars.lua`、`indicators.lua`、`rules/cffex.lua` 与数据结构契约）。
- **单 VM 极速回测 + 真 Actor 实盘部署**：
  - 回测时，`yabt.engine` 直接在同一 VM 内实例化 `Bot` 及其旗下的 `Strategy`，时间推进确定、全市场吞吐可达数百万 tick/s；
  - 实盘时，通用的 `bot_actor.lua` 外壳把同一份 `Bot` 包装成 `service.lua` Actor，消息收发与定时器由外壳翻译。
- **天然支持拓扑一致性验收**：上线前可用“回放 Actor → `bot_actor` → 模拟 `trader`”跑同一段录制数据，核对成交流水与单 VM 回测是否逐笔一致。

---

### 3.2 `Strategy` 职责与接口草案

**定位**：纯信号与理论仓位生成器。只回答“**现在应该持多少手**”，绝不回答“**怎么买进去**”。

**铁律**：
- 必须面向实例（`Strategy.new(params)`），**禁止使用模块级可变全局变量**（否则同一 Bot 挂载同一策略的两组不同参数时会互相污染）。
- 只读上下文 `sctx`：只能读行情、时间、自身理论仓位，不能发起真实订单，也不能直接读取其他 Strategy 的状态。

```lua
-- strategies/ema_cross.lua
local ema = require "yabt.indicators".ema

local S = {}
S.__index = S

S.name = "ema_cross"
S.defaults = { symbol = "IM.main", period = "15m", fast = 20, slow = 60, qty = 1 }

function S.new(params)
    return setmetatable({
        params = params,
        fast = ema(params.fast),
        slow = ema(params.slow),
    }, S)
end

-- 启动时声明数据需求，不下单
function S:on_start(sctx)
    self.inst = sctx:subscribe(self.params.symbol, {
        bars  = { self.params.period },
        ticks = false, -- 不需要逐 tick 止损时设为 false，实盘和回测均可跳过 on_tick
    })
end

-- K 线收线回调：通过 sctx:set_target 声明理论仓位
function S:on_bar(sctx, bar)
    local f = self.fast:update(bar.close)
    local s = self.slow:update(bar.close)
    if not self.slow:ready() then return end
    sctx:set_target(self.inst, f > s and self.params.qty or -self.params.qty)
end

-- 可选回调：
-- function S:on_tick(sctx, inst, tick) end      -- 仅当订阅了 ticks = true 时触发（用于止损等）
-- function S:on_timer(sctx, tag) end
-- function S:on_roll(sctx, old_inst, new_inst) end  -- 换月时由策略决定是否迁移 target
-- function S:on_day_begin(sctx, day) end
-- function S:on_day_end(sctx, day) end
-- function S:on_stop(sctx) end

return S
```

`sctx`（Strategy Context）最小接口：

| 方法 | 说明 |
|---|---|
| `sctx:subscribe(symbol, opts)` | 订阅合约、`bars` 周期及是否需要 `ticks`；返回规范合约标识 `inst` |
| `sctx:set_target(inst, qty)` | 设置本策略对该合约的理论目标仓位（带符号，可为整数或小数，由 Bot 聚合取整） |
| `sctx:target(inst)` | 读取本策略当前已声明的理论目标仓位 |
| `sctx:quote(inst)` | 读取当前时间片最新行情快照（只读） |
| `sctx:now()` | 当前时间戳（回测虚拟时钟，实盘墙钟） |
| `sctx:set_timer(delay_or_ts, tag)` / `sctx:cancel_timer(tag)` | 注册/取消定时器 |
| `sctx:log(...)` | 带策略 ID 前缀的日志 |

---

### 3.3 `Bot` 职责、聚合逻辑与执行器草案

**定位**：组合容器 + 交易执行单元。在实盘中，**一个 `Bot` 对应一个 `service.lua` Actor**。

**核心职责**：

1. **托管多个 Strategy**：按配置有序加载多个 `Strategy` 实例（每条配置包含 `id`、策略模块、`params`、`weight`），合并它们的行情/K 线订阅需求。
2. **分发市场事件**：按固定顺序（配置顺序，**禁止 `pairs`**）将 `on_bar` / `on_tick` / `on_day_begin` / `on_roll` 分发给对应的 `Strategy`。
3. **聚合理论目标仓位（Target Aggregation，已确认）**：
   - **`target` 语义**：`sctx:set_target(sym, qty)` 的单位为**带符号手数**（允许小数如 `0.5`，默认整数），属于**持久化状态**（初值为 `0`，Strategy 未重新设置时自动沿用上次值）；
   - **逻辑标的映射**：Strategy 面向逻辑标的（如 `"IM.main"`）订阅与设目标，Bot 内部维护 `逻辑标的 → 当前具体合约`（如 `"IM2509"`）的映射；Bot 的目标表与执行层**一律以具体合约代码为 key**；
   - **汇总与取整**：当本时间片内任意 Strategy 更新了 `target`，Bot 重新计算对应具体合约的净目标仓位：
     ```text
     raw_target(contract) = Σ (weight_i * strategy_targets[i][contract])
     bot_target(contract) = clamp(trunc(raw_target(contract)), -max_abs_pos, max_abs_pos)
     ```
     默认采用**向零取整（`trunc`）**（比四舍五入更保守，防止 `0.5` 直接进位放大仓位），也可显式配置 `nearest`。
4. **负责具体执行（Target Executor，分阶段演进，已确认）**：
   - **阶段一（当前回测起步，先跑通闭环）**：
     - 采用**最简立即执行模式**：当 `bot_target(contract) ~= actual_pos(contract)` 时，Bot 直接按目标差额 `delta = bot_target - actual_pos` 发出吃单指令；
     - 配合回测模拟的简化成交档：经过 `entry_latency > 0` 后，在下一个有效对手盘快照上**无条件一次性全成**（`book_size = false`，按对手价 ± `slippage_ticks * tick_size` 计价）；
     - 暂不在第一版引入挂单超时撤单、部分成交拆单追补、撤单竞争等复杂执行器状态机，**先把回测闭环跑起来**，后续再逐步提高执行器真实度。
     - 底线仍保留：信号所在快照不成交（无未来函数）；对手盘价为 `0`（封板）时不虚构价格成交。
   - **阶段二（后续精细回测 & 实盘阶段）**：
     - 引入 `book_size = true`、每合约单在途单状态机（防重复发单与自成交）、`FAK` / `GFD + timeout_ms` 撤单追单、连续拒单熔断、平今平昨拆分等实盘级执行逻辑。

`Bot` 配置形态示例（回测与实盘共用同一份声明；单策略回测时支持简写 `strategy = ...`，由加载器自动包装成仅挂载 1 个 Strategy 的默认 Bot）：

```lua
-- bots/im_swing_bot.lua
return {
    id = "im_swing_1",
    strategies = {
        { id = "ema_15m", module = "strategies.ema_cross", weight = 1.0, params = { symbol = "IM.main", period = "15m", fast = 20, slow = 60, qty = 1 } },
        { id = "ema_60m", module = "strategies.ema_cross", weight = 1.0, params = { symbol = "IM.main", period = "60m", fast = 10, slow = 30, qty = 1 } },
    },
    aggregator = {
        rounding = "trunc",       -- trunc（默认，向零取整） | nearest
        max_abs_pos = { IM = 2 }, -- Bot 级单品种硬上限
    },
    executor = {
        style = "immediate",      -- 阶段一默认：目标变化即按差额吃单、回测无条件全成 + 滑点；后期扩展 taker_chase / live
    },
}
```

`bctx`（Bot Context，由回测引擎或实盘 `bot_actor` 壳实现）最小接口：

| 方法 | 说明 |
|---|---|
| `bctx:submit_order(req)` | 非阻塞入队报单（`inst`, `side`, `qty`, `price`, `tif` 等），返回本地 `order_id` |
| `bctx:cancel_order(order_id)` | 非阻塞入队撤单 |
| `bctx:position(inst)` | Bot 当前实际净持仓（含今昨信息，由成交回报驱动更新） |
| `bctx:orders(inst)` | Bot 当前在途订单列表 |
| `bctx:quote(inst)` / `bctx:account()` / `bctx:now()` | 最新行情、账户权益/可用资金、当前时间 |
| `bctx:set_timer(...)` / `bctx:cancel_timer(...)` | 定时器（供执行器超时重试与策略定时） |

---

### 3.4 单个时间片 `T` 的确定性执行顺序

延续 [docs/design.md §5](design.md#5-时间与事件顺序) 的时间片模型，将 `Strategy → Bot` 嵌入后，时间片 `T` 的顺序非常干净：

```text
1. 触发时间 < T 的历史定时器与延迟回报（按 (ts, type, seq) 排序）
   → 回报更新 Bot 实际持仓与订单状态 → 必要时驱动 Bot 执行器重算 delta
2. 撮合：arrive_ts ≤ T 且在 T 有 tick 的在途订单，按当前 tick 撮合（回报按 response_latency 入队）
3. 更新 market：写入 T 时间片全部合约快照
4. 合成 K 线：ts ≥ ts_end 的 tick 关闭上一根 bar
5. 分发给 Bot 旗下各 Strategy（严格按配置数组顺序，先 on_bar，后 on_tick）
   → 各 Strategy 仅调用 sctx:set_target() 更新自己的理论目标仓位
6. Bot 聚合与执行（Reconcile）：
   → 汇总本时间片发生变动的合约的 bot_target
   → 对比 actual_pos + working_orders，通过 bctx:submit_order / cancel_order 入队命令
7. 触发时间 == T 的定时器与回报（同样遵循“先 Strategy 更新 target → 再 Bot 聚合执行”）
8. 排空 bctx 命令队列：赋予 arrive_ts = T + entry_latency（> T），最早下一时间片撮合
```

**关键收益**：同一个时间片 `T` 里，即便 15m 和 60m 两个 Strategy 同时在 `10:30:00` 触发且方向相反，Bot 也是在**两者都回调完毕之后（第 6 步）做一次统一聚合**，不会先发一笔买单再发一笔卖单！

---

### 3.5 换月（Roll）与账本归因的两个边界约定

这两个细节在起步时就定清楚，后面不会返工：

1. **换月语义（`IM.main`，已确认）**：
   - Strategy 通过逻辑标的（`"IM.main"`）读写行情与设置 `target`，Bot 内部将其解析为具体合约（如 `"IM2509"`）纳入聚合表与执行层；
   - 当主力从 `old_contract` 切换到 `new_contract` 时，引擎先回调各 Strategy 的 `on_roll(sctx, old_contract, new_contract)`；
   - 默认规则（未实现 `on_roll` 时）：Strategy 在 `old_contract` 上的 `target` 自动归零，不自动在 `new_contract` 建仓（与 [docs/design.md §4](design.md#4-策略接口) 一致）；若策略需要移仓，可在 `on_roll` 中显式指定移仓或分别设置目标；
   - Bot 的执行器随后自然看到 `old_contract` 目标变 0（发平仓单）、`new_contract` 目标非 0（发开仓单），两条腿各自真实计费与计滑点。
2. **两层账本**：
   - **Bot 真实账本（权威）**：由真实成交回报驱动，记录手续费、滑点、逐日盯市盈亏、保证金（输出 `orders.csv`、`trades.csv`、`daily.csv`）。
   - **Strategy 理论归因（辅助分析，按需输出）**：记录每次 `set_target` 的时间、目标仓位和当时盘口价，便于评估 Bot 下多个子策略各自的贡献，但不参与真实资金核算。

---

## 4. 明确暂不考虑的范围（Scope Out）

为避免过度设计，以下问题**刻意留待后续阶段**，第一阶段不进入接口和实现：

- **跨 Bot 共享同一 CTP 账户的全局 OMS / 跨 Bot 净额轧差**（初期默认 1 个 Bot 独占通道或独立品种，多 Bot 共享单账户留到实盘多 Bot 阶段再引入 OMS Actor）。
- **非交易 `SignalActor` 与通用 Topic 消息总线**（先不做跨 Actor 自定义信号编排）。
- **生产事件流 WAL 持久化与重放**。
- **复杂多级 Supervisor 监管树与远程控制面协议**。
- **被动限价单排队模型**（仍坚持 [docs/execution-model.md](execution-model.md) 的主动吃单 + 滑点敏感性定位）。

---

## 5. 对现有文档与后续里程碑的影响

如确认按本文的 `Strategy → Bot` 方案起步，后续只需对现有设计做最小范围同步（原有 `.ybt` 数据格式、时间片顺序、成交模型、M0/M1 成果完全保留）：

1. **更新 [docs/design.md](design.md) 与 [README.md](../README.md)**：将 §4 策略接口从“单策略直接调用 `ctx:target` / `ctx:buy`”调整为 **`Strategy`（`sctx:set_target`）→ `Bot`（聚合 + `bctx` 执行）**，并将 §7.2 实盘拓扑更新为 `1 Bot = 1 service.lua Actor`。
2. **M2 最小闭环模块微调**（[docs/plan.md](plan.md)）：
   - `ctx.lua` 拆分为极轻的 `sctx`（给 Strategy）和 `bctx`（给 Bot 执行器）；
   - 新增 `bot.lua`（加载多 Strategy、有序分发、目标仓位聚合、最简 `taker` 执行器）；
   - 单策略回测只是 `Bot` 仅挂载 1 个 `Strategy` 的特例，对外配置同样简洁。
3. **M7 实盘接入前**：按本文 §2.2 D 核对 `ctp.luajit` 的 `trader` 事件推送钩子与 `order_rules` 拆分，并编写薄壳 `bot_actor.lua` 与拓扑一致性测试。
