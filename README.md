# yabt

**Yet Another Back-Tester**：用 LuaJIT 写的国内 CTP 期货回测引擎，用 tick 回放驱动，面向 5 分钟、15 分钟、1 小时级别的 swing 策略。

用 K 线写信号，用真实盘口快照算成交。同一份策略代码，将来可以切到模拟盘和实盘（搭配 [ctp.luajit](../ctp.luajit)）。

> **状态：方案阶段（M0）。** 目前只有数据格式、读取器、压测和设计文档，引擎还没有开始写。下面的策略接口和 `yabt run` 命令都是**设计稿**，现在还不能运行。进度见 [docs/plan.md](docs/plan.md)。

## 写一个策略

策略是一个 Lua 模块，只和引擎传入的 `ctx` 打交道，不需要知道自己跑在回测还是实盘。

```lua
-- strategies/ema_cross.lua
local ema = require "yabt.indicators".ema

local M = {}
M.params = { fast = 20, slow = 60, qty = 1 }

local inst, fast, slow

function M.on_start(ctx, p)
    inst = ctx:subscribe("IM.main")     -- 主力合约；也可以写具体合约 "IM2509"
    ctx:bars(inst, "15m")               -- 要 15 分钟线，可以同时要多个周期
    fast, slow = ema(p.fast), ema(p.slow)
end

-- K 线走完才回调，这时发的单最早在下一个 tick 成交
function M.on_bar(ctx, bar)
    local f, s = fast:update(bar.close), slow:update(bar.close)
    if not slow:ready() then return end
    ctx:target(inst, f > s and ctx.params.qty or -ctx.params.qty)   -- 调到目标净持仓
end

return M
```

可以实现的回调，都是可选的：

| 回调 | 时机 |
|---|---|
| `on_start(ctx, params)` / `on_stop(ctx)` | 回测开始、结束 |
| `on_bar(ctx, bar)` | 一根 K 线走完，`bar.period` 区分周期。`bar.ts_start` 是标签（起点），`bar.ts_end` 是收线时刻；自己做多周期对齐时用 `ts_end`，见 [K 线规范](docs/bars.md) |
| `on_tick(ctx, inst, tick)` | 每个 tick，用来盯止损止盈。**不实现就不会调用** |
| `on_fill(ctx, fill)` | 成交 |
| `on_order(ctx, order)` | 订单状态变化，比如封板没成交、被拒 |
| `on_roll(ctx, old, new)` | 主力换月。默认平掉旧合约，由策略决定是否重新开仓 |
| `on_day_begin(ctx, day)` / `on_day_end(ctx, day)` | 交易日开始、结束 |

`ctx` 提供的能力：

```lua
ctx:target(inst, n)      -- 调到目标净持仓，n 带符号，开平由引擎处理
ctx:buy(inst, n)         -- 按净持仓加减，也可以加 { limit = 价格 }
ctx:sell(inst, n)
ctx:cancel(order)
ctx:position(inst)       -- 净持仓（带符号）
ctx:quote(inst)          -- 最新快照：last / bid / ask / bid_vol / ask_vol
ctx:account()            -- 权益、可用资金
ctx:now()                -- 当前时间：回测是虚拟时钟，实盘是真实时钟
ctx:log(...)
```

止损就写在 `on_tick` 里：

```lua
function M.on_tick(ctx, inst, tick)
    if ctx:position(inst) > 0 and tick.bid > 0 and tick.bid <= stop_price then
        ctx:target(inst, 0)
    end
end
```

`tick.bid == 0` 表示没有买盘（封跌停），这时卖不出去，回测也不会给你成交。

## 跑一次回测

**1. 准备数据**（只做一次）。把 [kline](../kline) 清洗好的 Parquet 转成可以 mmap 的文件，这一步已经可用：

```bash
tools/export_ticks.py --year 2025        # 输出到 ~/data/yabt/ticks
```

**2. 写一份回测配置：**

```lua
-- backtests/ema_im.lua
return {
    strategy = "strategies/ema_cross.lua",
    params   = { fast = 20, slow = 60 },
    from     = "20250101",
    to       = "20251231",
    capital  = 1000000,

    execution = {
        latency_ms     = 500,     -- 从发单到可成交的延迟
        slippage_ticks = 1,       -- 每边滑点，在对手价之外再加几跳
    },
    fee = {                        -- 必须写，没有默认零费率；暂时不区分开仓、平今、平昨
        IM = { rate = 0.23e-4 },   -- 按成交额
        T  = { per_lot = 3 },      -- 按手
    },
}
```

**3. 运行：**

```bash
./yabt run backtests/ema_im.lua
./yabt run backtests/ema_im.lua --set execution.slippage_ticks=2   # 临时改参数
```

**4. 看结果**，每次运行一个目录：

```text
runs/20261105-2230-ema_im-3fa9c1/
  manifest.json    配置、数据清单、代码版本、随机种子，能完整复现这次运行
  summary.txt      收益、回撤、夏普、交易次数、手续费、滑点成本
  trades.csv       每笔成交：信号时间、成交时间、当时盘口、成交价
  orders.csv       每张订单，包括没成交和被拒的原因
  daily.csv        每日权益、盈亏、手续费
```

## 成交怎么算

- 信号在 K 线走完时产生。订单经过 `latency_ms` 后，用**下一个**快照的对手价成交：买单 `ask + slippage_ticks × 最小变动价位`，卖单对称。
- 产生信号的那个快照不能成交，所以不会偷看未来。
- 对手盘为空（封板）不成交，午休和收盘后也不成交，单量超过盘口量时剩余部分等后面的快照。
- K 线从每个时段的开盘算起（09:30、13:00），不按自然整点切。

详见 [docs/execution-model.md](docs/execution-model.md)。

## 项目结构

```text
数据层     tick 回放        .ybt 文件 → 多日多合约归并 → 按时间片输出
策略层     K 线、指标、ctx   策略看到的全部东西
撮合层     模拟柜台          延迟、对手价成交、滑点、订单状态
账户层     持仓和资金        手续费、盈亏、权益、每日结算
运行层     配置和产物        单次运行、结果目录；之后用 actor 并行扫参数
实盘层     CTP 适配（后期）   行情和交易换成 ctp.luajit，策略不用改
```

tick 主循环在单个 LuaJIT VM 内运行（裸循环实测约 2250 万 tick/s），[service.lua](../service.lua) 的 actor 用于并行回测和实盘外壳，理由见 [docs/benchmarks.md](docs/benchmarks.md)。

## 开发

依赖：LuaJIT 2.1；[uv](https://docs.astral.sh/uv/)（数据转换）；kline 清洗好的数据（`~/data/kline`）；压测还需要已安装的 service.lua。

```bash
make test     # 离线测试
make sample   # 导出 2025-09 到 .cache/ticks，约 714M
make bench    # 压测，需要先 make sample
```

## 文档

| 文档 | 内容 |
|---|---|
| [docs/design.md](docs/design.md) | 架构、核心决定、时间模型、actor 用法 |
| [docs/execution-model.md](docs/execution-model.md) | 成交、柜台、账户语义 |
| [docs/data.md](docs/data.md) | `.ybt` 格式、数据实测 |
| [docs/plan.md](docs/plan.md) | 里程碑和完成标准 |
| [docs/benchmarks.md](docs/benchmarks.md) | 压测记录 |
| [docs/research-engines.md](docs/research-engines.md) | 成熟引擎和中金所规则调研 |
| [docs/research-nautilus.md](docs/research-nautilus.md) | NautilusTrader 回测与实盘逻辑精读 |
| [docs/references.md](docs/references.md) | 参考资料索引 |
| [AGENT.md](AGENT.md) | 开发约定 |
