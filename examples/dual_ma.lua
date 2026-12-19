--
-- 单文件示例：单周期双均线回测（用于校验 yabt 回测框架）
--
-- 用法（在 yabt.luajit 根目录执行）：
--   make dual-ma                                        # 默认 IM.main 2025-09-12..2025-09-30
--   luajit examples/dual_ma.lua 2025-09-02 2025-09-30   # 可选 [from] [to] [out_dir]
--
package.path = package.path
    .. ";lua/?.lua;lua/?/init.lua;../sibyl.luajit/lua/?.lua;../sibyl.luajit/lua/?/init.lua"

local ffi   = require "ffi"
local sibyl = require "sibyl"
local T     = sibyl.time
local yabt  = require "yabt"

pcall(ffi.cdef, "int access(const char *path, int mode);")

-- 所有可调参数集中在这一张表里，直接改这里做对照校验
local CFG = {
    data_dir        = nil,          -- nil 自动选用 ~/data/yabt/ticks/CFFEX 或 .cache/ticks
    from            = arg[1] or "2025-09-12",
    to              = arg[2] or "2025-09-30",
    out_dir         = arg[3] or ".cache/dual_ma_run",
    symbol          = "IM.main",    -- 逻辑主力 "IM.main" 或具体合约如 "IM2509"
    period          = "15m",        -- K 线周期
    ma_type         = "sma",        -- "sma"（手工最易复核）| "ema"
    fast            = 5,
    slow            = 20,
    qty             = 1,
    roll_mode       = "roll",       -- "roll"（移仓）| "close"（平旧不开新）
    roll_rehydrate  = true,
    initial_capital = 1000000,
    latency_ms      = 500,          -- 必须 > 0，信号所在快照绝不成交
    slippage_ticks  = 1,
    book_size       = false,
    fee_rate        = 0.000023,     -- 改 0 可做零费率账本核对
}

local function resolve_data_dir()
    if CFG.data_dir then return CFG.data_dir end
    local full = (os.getenv("HOME") or "") .. "/data/yabt/ticks/CFFEX"
    if ffi.C.access(full .. "/2025", 0) == 0 then
        return full
    end
    return ".cache/ticks"
end

-- 1. 策略：单周期快慢均线（状态跟随型，纯 sibyl 契约）
local DualMA = sibyl.new_strategy {
    name     = "dual_ma",
    defaults = { symbol = "IM.main", period = "15m", ma_type = "sma", fast = 5, slow = 20, qty = 1, roll_mode = "roll" },
}

function DualMA:on_start(ctx)
    local p = self.params
    self.inst = ctx:subscribe(p.symbol)
    self.bars = ctx:bars(self.inst, p.period, { history = 2 })
    self.fast = self.bars:indicator { p.ma_type, period = p.fast, history = 2 }
    self.slow = self.bars:indicator { p.ma_type, period = p.slow, history = 2 }
end

function DualMA:on_bar(ctx, inst, period)
    if not ctx:is_ready() then return end
    if self.fast[0] > self.slow[0] then
        ctx:set_target(inst, self.params.qty)
    elseif self.fast[0] < self.slow[0] then
        ctx:set_target(inst, -self.params.qty)
    end
end

function DualMA:on_roll()
    return self.params.roll_mode
end

-- 2. 装配 Bot（省略 executor 默认即 sibyl 内置 simple_executor）并运行回测
local product  = sibyl.instrument(CFG.symbol).product
local data_dir = resolve_data_dir()

local bot = sibyl.new_bot {
    name            = "dual_ma_bot",
    strategy        = DualMA,
    strategy_params = {
        symbol    = CFG.symbol,
        period    = CFG.period,
        ma_type   = CFG.ma_type,
        fast      = CFG.fast,
        slow      = CFG.slow,
        qty       = CFG.qty,
        roll_mode = CFG.roll_mode,
    },
    executor_params = { max_abs_pos = { [product] = CFG.qty * 2 } },
}

local t0 = os.clock()
local res = yabt.run {
    bot             = bot,
    data_dir        = data_dir,
    from            = CFG.from,
    to              = CFG.to,
    initial_capital = CFG.initial_capital,
    roll_rehydrate  = CFG.roll_rehydrate,
    execution       = {
        latency_ms     = CFG.latency_ms,
        slippage_ticks = CFG.slippage_ticks,
        book_size      = CFG.book_size,
    },
    fees            = { [product] = { rate = CFG.fee_rate } },
    out_dir         = CFG.out_dir,
}
local dt, s = os.clock() - t0, res.summary

-- 3. 输出摘要与逐笔成交
print(string.format("yabt dual_ma | %s .. %s (%d days, warmup %d/%d) | %s %s %s(%d,%d)",
    T.format_day(s.from_day), T.format_day(s.to_day), s.trading_days, s.warmup_days_act, s.warmup_days_req,
    CFG.symbol, CFG.period, CFG.ma_type:upper(), CFG.fast, CFG.slow))
print(string.format("Data / Speed : %s | %d ticks in %.3fs (%.2f M/s)",
    data_dir, s.ticks_processed, dt, dt > 0 and (s.ticks_processed / dt / 1e6) or 0))
print(string.format("Equity       : %.2f -> %.2f (net %+.2f / %.2f%% | real %+.2f | unreal %+.2f | fee %.2f)",
    s.initial_capital, s.final_equity, s.net_pnl, s.net_pnl / s.initial_capital * 100,
    s.realized_pnl, s.unrealized_pnl, s.total_fees))
print(string.format("Orders/Trades: %d / %d | Artifacts: %s/{manifest.json,orders.csv,trades.csv,daily.csv}\n",
    s.total_orders, s.total_trades, CFG.out_dir))

print(string.format("  %-5s %-8s %-4s %3s %10s %10s %9s %10s  %-23s  %-23s",
    "ID", "Contract", "Side", "Qty", "Price", "OppQuote", "Fee", "RealPnL", "SignalTime(BJ)", "FillTime(BJ)"))
for i = 1, math.min(#res.trades, 20) do
    local tr = res.trades[i]
    local opp = (tr.side == "buy") and tr.book_ask or tr.book_bid
    print(string.format("  %-5s %-8s %-4s %3d %10.2f %10.2f %9.2f %+10.2f  %-23s  %-23s",
        tr.trade_id, tr.contract, tr.side, tr.qty, tr.price, opp or 0, tr.fee, tr.realized_pnl,
        T.format(tr.signal_ts), T.format(tr.ts_fill)))
end
