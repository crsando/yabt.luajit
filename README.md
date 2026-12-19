# yabt

**Yet Another Back-Tester**：用 LuaJIT 写的国内 CTP 期货回测引擎，tick 驱动，面向 5 分钟、15 分钟、1 小时级别的 swing 策略。

用 K 线写信号，用真实盘口快照算成交。领域层（标的规则、K 线合成、指标、Strategy / Executor / Bot 容器）独立在 [sibyl.luajit](../sibyl.luajit)，`yabt.luajit` 专注单 VM 极速回测宿主，同一份 Strategy / Bot 代码将来可直接切到模拟盘和实盘（搭配 [ctp.luajit](../ctp.luajit)）。

> **状态：M2 最小闭环已可用。** 核心回放、虚拟时钟、模拟撮合、简化账本、主连换月与产物落盘均已实现并通过离线测试与真实 IM 行情回放。完整架构取舍见 [docs/host-architecture.md](docs/host-architecture.md)，后续里程碑（M3 中金所保证金/结算、M4 与 kline 交叉验证等）见 [docs/plan.md](docs/plan.md)。

## 职责分层

| 层 | 所在仓库 | 职责 |
|---|---|---|
| **Strategy** | `sibyl.luajit` | 订阅逻辑标的（如 `IM.main`）或具体合约，读取 K 线和指标，只通过 `ctx:set_target()` 输出理论目标仓位 |
| **Executor** | `sibyl.luajit` | 负责选约换月（`select_contract`）、多策略加权汇总、封板/撤单退避追单与换月双腿敞口控制（内置 `simple_executor`） |
| **Bot** | `sibyl.luajit` | 装配 `Strategy[1..N]` + `Executor[1]`，维护 K 线、指标、订单/持仓镜像，通过 `drain_actions()` 输出纯数据动作 |
| **yabt** | `yabt.luajit` | 回测宿主：mmap 读取 `.ybt`、多日多合约时间片归并、虚拟时钟、模拟撮合、账本记账与可复现产物落盘 |

## 写一个策略并装配 Bot

下面与 [examples/strategies/ema_trend.lua](examples/strategies/ema_trend.lua) 和 [examples/bots/im_demo_bot.lua](examples/bots/im_demo_bot.lua) 一致，可直接运行：

```lua
-- 1) 信号层 Strategy（只表达理论目标仓位，不关心订单细节）
local sibyl = require "sibyl"

local strat = sibyl.new_strategy({
    name     = "ema_trend",
    defaults = { symbol = "IM.main", period = "15m", trend_tf = "60m", fast = 10, slow = 30, trend_n = 15, qty = 1 },
})

function strat:on_start(ctx)
    local p = self.params
    self.inst  = ctx:subscribe(p.symbol)
    self.b_sig = ctx:bars(self.inst, p.period,   { history = 2 })
    self.b_tf  = ctx:bars(self.inst, p.trend_tf, { history = 1 })
    self.fast  = self.b_sig:indicator { "ema", period = p.fast, history = 2 }
    self.slow  = self.b_sig:indicator { "ema", period = p.slow, history = 2 }
    self.trend = self.b_tf:indicator  { "ema", period = p.trend_n }
end

function strat:on_bar(ctx, inst, period, bar)
    if not ctx:is_ready() or period ~= self.params.period then return end
    local p = self.params
    local up = bar.close > self.trend[0]
    if up and self.fast[0] > self.slow[0] then
        ctx:set_target(inst, p.qty)
    elseif (not up) and self.fast[0] < self.slow[0] then
        ctx:set_target(inst, -p.qty)
    else
        ctx:set_target(inst, 0)
    end
end

-- 主力换月时返回 "roll" 移仓到新合约（默认 "close" 平旧不开新）
function strat:on_roll(ctx, old_contract, new_contract)
    return "roll"
end
```

```lua
-- 2) 装配 Bot 并用 yabt.run(cfg) 跑回测（完整脚本见 examples/run_demo.lua）
local yabt = require "yabt"

local mybot = sibyl.new_bot {
    name       = "im_demo_bot",
    strategies = { { id = "ema_15m_60m", strategy = strat, weight = 1.0 } },
    executor   = "simple_executor",
    executor_params = {
        max_abs_pos      = { IM = 2 },
        rounding         = "trunc",
        chase            = true, -- IOC 撤销/半成/封板后带退避自动追目标
        roll_close_first = true, -- 换月按旧腿已平手数放开新腿敞口
    },
}

local res = yabt.run({
    bot             = mybot,
    data_dir        = ".cache/ticks",
    from            = "2025-09-12",
    to              = "2025-09-30",
    initial_capital = 1000000,
    roll_rehydrate  = true,  -- 换月用新合约自身近 W 天历史重暖机，消除基差跳空
    execution       = {
        latency_ms          = 500,   -- 必须 > 0，信号所在快照绝不成交
        response_latency_ms = 0,     -- 下行回报延迟（可选）
        slippage_ticks      = 1,     -- 每边额外滑点跳数
        book_size           = false, -- true 时按一档盘口量限成
    },
    fees = {                         -- 必须显式配置，缺失品种直接报错；零费率写 { rate = 0 }
        IM = { rate = 0.000023 },
    },
    out_dir = ".cache/demo_run",     -- 可选；支持 ~/ 展开，不传则纯内存运行
})

yabt.print_summary(res)              -- 打印摘要与成交表（opts: { max_trades = 20, title = ... }）
```

## 快速开始

依赖：LuaJIT 2.1、同级目录的 [sibyl.luajit](../sibyl.luajit)；导出真实行情需要 [uv](https://docs.astral.sh/uv/) 和 `~/data/kline`；使用通用 CLI [tools/run.lua](tools/run.lua) 需要 Lua 模块 `argparse`。

```bash
make test     # 离线测试（不依赖 ~/data）
sudo make install  # 安装 yabt 到 /usr/local/share/lua/5.1/yabt（需先在 sibyl.luajit 执行 sudo make install）
make sample   # 导出 2025-09 中金所行情到 .cache/ticks
make demo     # 运行多周期 EMA 示例回测（examples/run_demo.lua）
make dual-ma  # 运行单文件双均线示例回测（examples/dual_ma.lua，便于核对引擎）
make bench    # 压测（需要先 make sample）
```

安装 `sibyl` 与 `yabt` 后，任意示例脚本都可直接执行，无需配置 `LUA_PATH`：

```bash
luajit examples/dual_ma.lua
luajit examples/run_demo.lua
```

如需命令行灵活切换 Bot/策略、日期、数据目录（`data_dir` 与 `out_dir` 均支持 `~/` 自动展开）和参数，使用通用入口 [tools/run.lua](tools/run.lua)（`luajit tools/run.lua --help` 查看全部参数）：

```bash
# 跑 Bot 蓝图（2025 全年示例）
luajit tools/run.lua --bot examples.bots.im_demo_bot \
    --data '~/data/yabt/ticks/CFFEX' --from 2025-01-02 --to 2025-12-31 \
    --fee IM=0.000023 --out .cache/demo_2025

# 跑单策略并覆写参数（零滑点零费率对照核对）
luajit tools/run.lua --strategy examples/strategies/ema_trend.lua \
    --param symbol=IM2509 --param fast=5 --param slow=20 \
    --data .cache/ticks --from 2025-09-02 --to 2025-09-12 --slippage 0 --fee IM=0
```

## 返回值与落盘产物

`yabt.run(cfg)` 返回内存结果表 `res`（可直接传给 `yabt.print_summary(res, opts)` 或 `yabt.format_summary(res, opts)`）：

| 字段 | 说明 |
|---|---|
| `res.summary` | 汇总指标：`from_day`、`to_day`、`trading_days`、`warmup_days_req/act`、`skipped_days`、`ticks_processed`、`initial_capital`、`final_equity`、`net_pnl`、`realized_pnl`、`unrealized_pnl`、`valuation_status`、`total_fees`、`total_orders`、`total_trades` |
| `res.orders` | 全量委托记录数组（`id`、`contract`、`side`、`qty`、`filled_qty`、`leaves_qty`、`status`、`reason`、`signal_ts`、`arrive_ts`、`fill_ts`、`avg_price`） |
| `res.trades` | 全量成交记录数组（`trading_day`、`trade_id`、`order_id`、`contract`、`side`、`qty`、`price`、`fee`、`realized_pnl`、`signal_ts`、`arrive_ts`、`ts_fill`、`book_bid`、`book_ask`） |
| `res.daily` | 日频账户快照数组（`trading_day`、`equity`、`daily_pnl`、`realized_pnl`、`unrealized_pnl`、`day_fees`、`total_fees`、`day_trades`、`open_contracts`、`valuation_status`） |
| `res.meta` | 本次运行元数据（策略/执行器生效参数、滑点延迟、费率、加载文件清单） |
| `res.elapsed_s` / `res.out_dir` | 仅内存：运行耗时（秒，不写入 `manifest.json`）与展开后的落盘目录路径 |

传入 `out_dir` 后，产物目录包含 4 个确定性文件（同输入连跑两次逐字节一致）：

```text
.cache/demo_run/
  manifest.json    双仓库版本及未提交指纹、数据指纹、策略/执行器生效参数、费用、滑点、暖机与汇总结果
  orders.csv       每笔委托（含未成交、撤单、封板原因与信号/到达/成交时间）
  trades.csv       每笔成交（成交价、手续费、已实现盈亏、当时盘口）
  daily.csv        每日权益、盈亏、手续费、持仓合约数与估值状态
```

## 成交与时间语义

- 信号在 K 线走完或 tick 回调时产生；委托经 `latency_ms > 0` 后，在**后续**连续竞价快照（`flags & 7 == 0`）按对手价加滑点成交。
- 对手盘为空（封板，`bid == 0` 或 `ask == 0`）绝不成交；午休、集合竞价与盘后不撮合。
- 撤单到达作为独立时钟事件处理：早于快照到达的撤单优先于该快照成交；同刻竞争先撮合再撤余。
- 订阅逻辑标的（如 `IM.main`）且缺少前一日（`T-1`）候选时，默认仅采集首日收盘候选并跳过首日回放（绝不偷看首日收盘 OI），也可显式传 `initial_contracts`。

详见 [docs/execution-model.md](docs/execution-model.md) 与 [docs/host-architecture.md](docs/host-architecture.md)。

## 项目结构

```text
lua/yabt/
  tickfile.lua      mmap 零拷贝读取 .ybt（复用 sibyl_tick_t 64B）
  feed.lua          多日多合约 k 路归并、暖机切片、连续竞价收盘 OI/成交量候选提取
  clock.lua         单调虚拟时钟 + 确定性最小堆（order_cancel / order_event / bar_flush / timer）
  sim/broker.lua    阶段一模拟撮合（延迟、对手价+滑点、盘口量开关、封板、撤单竞争）
  portfolio.lua     简化账本（净持仓、独立市场盯市价、显式费率校验、已实现/浮盈、日频快照）
  engine.lua        单 VM 事件循环驱动 sibyl Bot（支持换月双腿加载与新合约重暖机）
  runner.lua        yabt.run(cfg) 顶层入口、yabt.print_summary(res) 与确定性产物落盘
examples/           可运行的单文件双均线示例（dual_ma.lua）、多周期 EMA 策略与 Bot
tests/              离线单元测试与端到端回归测试
tools/              Parquet → .ybt 导出工具、通用 CLI 回测入口（run.lua）与 L1 统计脚本
bench/              回放与 actor 压测脚本
```

## 文档

| 文档 | 内容 |
|---|---|
| [docs/host-architecture.md](docs/host-architecture.md) | 当前回测宿主架构与 `sibyl.luajit` 职责边界 |
| [docs/plan.md](docs/plan.md) | 里程碑与完成标准 |
| [docs/execution-model.md](docs/execution-model.md) | 成交、撤单竞争、柜台与账户语义 |
| [docs/design.md](docs/design.md) | 早期总体架构与核心决定 |
| [docs/data.md](docs/data.md) | `.ybt` 格式与数据实测 |
| [docs/benchmarks.md](docs/benchmarks.md) | 压测记录 |
| [docs/review-2026-12-17.md](docs/review-2026-12-17.md) | YABT 与 Sibyl 联合代码审阅记录 |
| [AGENT.md](AGENT.md) | 开发约定与回测铁律 |
