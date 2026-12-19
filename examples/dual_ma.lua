--
-- 单文件示例：单周期双均线回测（用于快速校验 yabt 回测框架）
--
-- 用法（在 yabt.luajit 根目录执行）：
--   make dual-ma                                              # 默认 IM.main 2025-09-12..2025-09-30
--   luajit examples/dual_ma.lua 2025-09-02 2025-09-30         # [from] [to] [out_dir]
--   SYMBOL=IM2509 MA=sma FAST=5 SLOW=20 SLIPPAGE=0 FEE_RATE=0 \
--     luajit examples/dual_ma.lua 2025-09-02 2025-09-12       # 环境变量覆盖参数对照校验
--
package.path = package.path
    .. ";lua/?.lua;lua/?/init.lua;../sibyl.luajit/lua/?.lua;../sibyl.luajit/lua/?/init.lua"

local sibyl = require "sibyl"
local T     = sibyl.time
local yabt  = require "yabt"

local function env_num(k, def)
    local v = os.getenv(k)
    return (v and v ~= "") and assert(tonumber(v), "invalid " .. k .. ": " .. v) or def
end

local function env_bool(k, def)
    local v = os.getenv(k)
    if not v or v == "" then return def end
    if v == "1" or v == "true" then return true end
    if v == "0" or v == "false" then return false end
    error("invalid " .. k .. ": " .. v)
end

local function pick_data_dir()
    local d = os.getenv("DATA_DIR")
    if d and d ~= "" then return d end
    local home = os.getenv("HOME")
    if home then
        local full = home .. "/data/yabt/ticks/CFFEX"
        local p = io.popen('ls -d "' .. full .. '/2025" 2>/dev/null')
        local s = p and p:read("*l")
        if p then p:close() end
        if s and s ~= "" then return full end
    end
    return ".cache/ticks"
end

-- 1. 策略：单周期快慢均线交叉（只通过 ctx:set_target 输出理论目标仓位）
local DualMA = sibyl.new_strategy {
    name     = "dual_ma",
    defaults = { symbol = "IM.main", period = "15m", ma_type = "sma", fast = 5, slow = 20, qty = 1, roll_mode = "roll" },
}

function DualMA:on_start(ctx)
    local p = self.params
    assert(p.ma_type == "sma" or p.ma_type == "ema", "ma_type must be 'sma' or 'ema'")
    assert(p.fast > 0 and p.slow > p.fast, "requires 0 < fast < slow")
    self.inst = ctx:subscribe(p.symbol)
    self.bars = ctx:bars(self.inst, p.period, { history = 2 })
    self.fast = self.bars:indicator { p.ma_type, period = p.fast, history = 2 }
    self.slow = self.bars:indicator { p.ma_type, period = p.slow, history = 2 }
end

function DualMA:on_bar(ctx, inst, period, bar)
    if not ctx:is_ready() or period ~= self.params.period then return end
    if self.fast[0] > self.slow[0] then
        ctx:set_target(inst, self.params.qty)
    elseif self.fast[0] < self.slow[0] then
        ctx:set_target(inst, -self.params.qty)
    end
end

function DualMA:on_roll()
    return self.params.roll_mode
end

-- 2. 读取运行参数并装配 Bot（默认使用 sibyl 内置 simple_executor）
local from_day       = arg[1] or "2025-09-12"
local to_day         = arg[2] or "2025-09-30"
local out_dir        = arg[3] or ".cache/dual_ma_run"
local data_dir       = pick_data_dir()

local symbol         = os.getenv("SYMBOL") or "IM.main"
local period         = os.getenv("PERIOD") or "15m"
local ma_type        = os.getenv("MA") or "sma"
local fast           = env_num("FAST", 5)
local slow           = env_num("SLOW", 20)
local qty            = env_num("QTY", 1)
local roll_mode      = os.getenv("ROLL_MODE") or "roll"
local roll_rehydrate = env_bool("ROLL_REHYDRATE", true)
local latency_ms     = env_num("LATENCY_MS", 500)
local slippage_ticks = env_num("SLIPPAGE", 1)
local book_size      = env_bool("BOOK_SIZE", false)
local fee_rate       = env_num("FEE_RATE", 0.000023)
local product        = sibyl.instrument(symbol).product

local bot = sibyl.new_bot {
    name            = "dual_ma_bot",
    strategy        = DualMA,
    strategy_params = { symbol = symbol, period = period, ma_type = ma_type, fast = fast, slow = slow, qty = qty, roll_mode = roll_mode },
    executor_params = { max_abs_pos = { [product] = math.max(2, qty * 2) }, rounding = "trunc", chase = true, roll_close_first = true },
}

-- 3. 运行回测并输出核对摘要
local t0 = os.clock()
local res = yabt.run {
    bot             = bot,
    data_dir        = data_dir,
    from            = from_day,
    to              = to_day,
    initial_capital = 1000000,
    roll_rehydrate  = roll_rehydrate,
    execution       = { latency_ms = latency_ms, slippage_ticks = slippage_ticks, book_size = book_size },
    fees            = { [product] = { rate = fee_rate } },
    out_dir         = out_dir,
}
local dt, s = os.clock() - t0, res.summary

local equity_diff = math.abs(s.final_equity - (s.initial_capital + s.realized_pnl + s.unrealized_pnl - s.total_fees))
local bad_timing = 0
for i = 1, #res.trades do
    if res.trades[i].signal_ts and res.trades[i].ts_fill <= res.trades[i].signal_ts then
        bad_timing = bad_timing + 1
    end
end

print(string.format("yabt dual_ma | %s .. %s (%d days, warmup %d/%d) | %s %s %s(%d,%d)",
    T.format_day(s.from_day), T.format_day(s.to_day), s.trading_days, s.warmup_days_act, s.warmup_days_req,
    symbol, period, ma_type:upper(), fast, slow))
print(string.format("Config       : latency=%dms slippage=%d book_size=%s fee_rate=%g roll=%s(rehydrate=%s)",
    latency_ms, slippage_ticks, tostring(book_size), fee_rate, roll_mode, tostring(roll_rehydrate)))
print(string.format("Data / Speed : %s | %d ticks in %.3fs (%.2f M/s)",
    data_dir, s.ticks_processed, dt, dt > 0 and (s.ticks_processed / dt / 1e6) or 0))
print(string.format("Equity       : %.2f -> %.2f (net %+.2f / %.2f%% | real %+.2f | unreal %+.2f | fee %.2f)",
    s.initial_capital, s.final_equity, s.net_pnl, s.net_pnl / s.initial_capital * 100,
    s.realized_pnl, s.unrealized_pnl, s.total_fees))
print(string.format("Orders/Trades: %d / %d | Self-check: ledger_diff=%.6f (%s) fill_after_signal=%s",
    s.total_orders, s.total_trades, equity_diff, equity_diff < 1e-6 and "OK" or "MISMATCH",
    bad_timing == 0 and "OK" or ("FAIL:" .. bad_timing)))
print("Artifacts    : " .. out_dir .. "/{manifest.json,orders.csv,trades.csv,daily.csv}\n")

local show = math.min(#res.trades, 20)
print(string.format("  %-5s %-8s %-4s %3s %10s %10s %9s %10s  %-23s  %-23s",
    "ID", "Contract", "Side", "Qty", "Price", "OppQuote", "Fee", "RealPnL", "SignalTime(BJ)", "FillTime(BJ)"))
for i = 1, show do
    local tr = res.trades[i]
    local opp = (tr.side == "buy") and tr.book_ask or tr.book_bid
    print(string.format("  %-5s %-8s %-4s %3d %10.2f %10.2f %9.2f %+10.2f  %-23s  %-23s",
        tr.trade_id, tr.contract, tr.side, tr.qty, tr.price, opp or 0, tr.fee, tr.realized_pnl,
        T.format(tr.signal_ts), T.format(tr.ts_fill)))
end
