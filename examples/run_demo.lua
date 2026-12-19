--
-- 运行示例回测：IM.main 真实中金所 tick 数据
-- 无需任何外部 dominant.csv，换月完全由 simple_executor:select_contract 按 sibyl.instruments.roll（OI + major）决定。
--
-- 用法：
--   make demo                                              # 默认跑 2025-09（优先读 ~/data/yabt/ticks）
--   luajit examples/run_demo.lua 2025-01-02 2025-12-31     # 跑 2025 全年
--
local sibyl   = require "sibyl"
local T       = sibyl.time
local yabt    = require "yabt"
local DemoBot = require "examples.bots.im_demo_bot"

local function pick_data_dir()
    local home = os.getenv("HOME")
    if home then
        local full = home .. "/data/yabt/ticks/CFFEX"
        local p = io.popen('ls -d "' .. full .. '/2025" 2>/dev/null')
        if p then
            local s = p:read("*l")
            p:close()
            if s and s ~= "" then
                return full
            end
        end
    end
    return ".cache/ticks"
end

local from_day = arg[1] or "2025-09-12"
local to_day   = arg[2] or "2025-09-30"
local out_dir  = arg[3] or ".cache/demo_run"
local data_dir = pick_data_dir()

local t0 = os.clock()
local res = yabt.run({
    bot             = DemoBot,
    data_dir        = data_dir,
    from            = from_day,
    to              = to_day,
    initial_capital = 1000000,
    roll_rehydrate  = true,
    execution       = {
        latency_ms     = 500,
        slippage_ticks = 1,
        book_size      = false,
    },
    fees            = {
        IM = { rate = 0.000023 },
    },
    out_dir         = out_dir,
})
local dt = os.clock() - t0
local s  = res.summary

print("================================================================")
print(string.format("yabt demo | %s .. %s (%d trading days, warmup %d/%d days)",
    T.format_day(s.from_day), T.format_day(s.to_day),
    s.trading_days, s.warmup_days_act, s.warmup_days_req))
print("Data source     : " .. data_dir)
print("================================================================")
print(string.format("Ticks processed : %d (%.3fs, %.2f M ticks/s)",
    s.ticks_processed, dt, s.ticks_processed / dt / 1e6))
print(string.format("Initial capital : %12.2f", s.initial_capital))
print(string.format("Final equity    : %12.2f", s.final_equity))
print(string.format("Net PnL         : %+12.2f (%.2f%%)", s.net_pnl, s.net_pnl / s.initial_capital * 100))
print(string.format("  Realized PnL  : %+12.2f", s.realized_pnl))
print(string.format("  Unrealized    : %+12.2f", s.unrealized_pnl))
print(string.format("  Total fees    : %12.2f", s.total_fees))
print(string.format("Orders / Trades : %d / %d", s.total_orders, s.total_trades))
print("Artifacts       : " .. out_dir .. "/{manifest.json,orders.csv,trades.csv,daily.csv}")
print("")
local show = math.min(#res.trades, 20)
print(string.format("Trades (showing first %d of %d):", show, #res.trades))
print(string.format("  %-5s %-8s %-4s %3s %10s %10s %10s  %-23s  %-23s",
    "ID", "Contract", "Side", "Qty", "Price", "Fee", "RealPnL", "SignalTime(BJ)", "FillTime(BJ)"))
for i = 1, show do
    local tr = res.trades[i]
    print(string.format("  %-5s %-8s %-4s %3d %10.2f %10.2f %+10.2f  %-23s  %-23s",
        tr.trade_id, tr.contract, tr.side, tr.qty, tr.price, tr.fee, tr.realized_pnl,
        T.format(tr.signal_ts), T.format(tr.ts_fill)))
end
