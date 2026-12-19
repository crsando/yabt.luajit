--
-- 示例回测入口：单周期双均线策略（用于快速校验 yabt 回测框架）
--
-- 用法（在 yabt.luajit 根目录执行）：
--   make dual-ma                                              # 默认跑 IM.main 2025-09-12..2025-09-30
--   luajit examples/run_dual_ma.lua 2025-09-01 2025-09-30     # 自定义日期与产物目录 [out_dir]
--   SYMBOL=IM2509 MA=sma FAST=5 SLOW=20 SLIPPAGE=0 \
--     luajit examples/run_dual_ma.lua 2025-09-02 2025-09-15   # 环境变量覆盖参数，便于对照校验
--
-- 可选环境变量：
--   DATA_DIR        .ybt 数据目录（默认优先 ~/data/yabt/ticks/CFFEX，其次 .cache/ticks）
--   SYMBOL          交易标的（默认 IM.main；可改为具体合约如 IM2509、IF.main）
--   PERIOD          K 线周期（默认 15m）
--   MA              均线类型 sma|ema（默认 sma）
--   FAST / SLOW     快慢均线周期（默认 5 / 20）
--   QTY             目标手数（默认 1）
--   ROLL_MODE       换月行为 roll|close（默认 roll）
--   ROLL_REHYDRATE  换月重暖机 1|0（默认 1）
--   LATENCY_MS      下单延迟毫秒，必须 > 0（默认 500）
--   SLIPPAGE        每边滑点跳数（默认 1）
--   BOOK_SIZE       是否按一档盘口量限成 1|0（默认 0）
--   FEE_RATE        按成交额手续费率（默认 0.000023；设为 0 可做零费率账本核对）
--

-- 兜底补充模块搜索路径：即使不经 Makefile 导出 LUA_PATH 也能在仓库根目录直接运行
package.path = package.path
    .. ";lua/?.lua;lua/?/init.lua;../sibyl.luajit/lua/?.lua;../sibyl.luajit/lua/?/init.lua"

local sibyl     = require "sibyl"
local T         = sibyl.time
local yabt      = require "yabt"
local DualMA    = require "examples.strategies.dual_ma"
local DualMABot = require "examples.bots.dual_ma_bot"

local function pick_data_dir()
    local env_dir = os.getenv("DATA_DIR")
    if env_dir and env_dir ~= "" then
        return env_dir
    end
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

local function env_num(name, default)
    local v = os.getenv(name)
    if v == nil or v == "" then return default end
    return assert(tonumber(v), "invalid number for " .. name .. ": " .. v)
end

local function env_bool(name, default)
    local v = os.getenv(name)
    if v == nil or v == "" then return default end
    if v == "1" or v == "true" then return true end
    if v == "0" or v == "false" then return false end
    error("invalid boolean for " .. name .. ": " .. v)
end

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

local product = sibyl.instrument(symbol).product

local has_strat_override = os.getenv("SYMBOL") or os.getenv("PERIOD") or os.getenv("MA")
    or os.getenv("FAST") or os.getenv("SLOW") or os.getenv("QTY") or os.getenv("ROLL_MODE")

local bot_to_run = DualMABot
if has_strat_override then
    bot_to_run = sibyl.new_bot {
        name       = "dual_ma_bot",
        strategies = {
            {
                id       = "dual_ma_" .. period,
                strategy = DualMA,
                weight   = 1.0,
                params   = {
                    symbol    = symbol,
                    period    = period,
                    ma_type   = ma_type,
                    fast      = fast,
                    slow      = slow,
                    qty       = qty,
                    roll_mode = roll_mode,
                },
            },
        },
        executor        = "simple_executor",
        executor_params = {
            max_abs_pos      = { [product] = math.max(2, qty * 2) },
            rounding         = "trunc",
            chase            = true,
            roll_close_first = true,
        },
    }
end

local t0 = os.clock()
local res = yabt.run({
    bot             = bot_to_run,
    data_dir        = data_dir,
    from            = from_day,
    to              = to_day,
    initial_capital = 1000000,
    roll_rehydrate  = roll_rehydrate,
    execution       = {
        latency_ms     = latency_ms,
        slippage_ticks = slippage_ticks,
        book_size      = book_size,
    },
    fees            = {
        [product] = { rate = fee_rate },
    },
    out_dir         = out_dir,
})
local dt = os.clock() - t0
local s  = res.summary

-- 基础不变量快速自检（辅助人工核对引擎行为）
local expected_equity = s.initial_capital + s.realized_pnl + s.unrealized_pnl - s.total_fees
local equity_diff     = math.abs(s.final_equity - expected_equity)
local bad_timing      = 0
for i = 1, #res.trades do
    local tr = res.trades[i]
    if tr.signal_ts and tr.ts_fill <= tr.signal_ts then
        bad_timing = bad_timing + 1
    end
end

print("========================================================================")
print(string.format("yabt dual_ma | %s .. %s (%d trading days, warmup %d/%d days)",
    T.format_day(s.from_day), T.format_day(s.to_day),
    s.trading_days, s.warmup_days_act, s.warmup_days_req))
print(string.format("Strategy        : %s | %s | %s(%d, %d) | qty=%d | roll=%s (rehydrate=%s)",
    symbol, period, ma_type:upper(), fast, slow, qty, roll_mode, tostring(roll_rehydrate)))
print(string.format("Execution       : latency=%dms | slippage=%d ticks | book_size=%s | fee_rate=%g",
    latency_ms, slippage_ticks, tostring(book_size), fee_rate))
print("Data source     : " .. data_dir)
if s.skipped_days and #s.skipped_days > 0 then
    local parts = {}
    for i = 1, #s.skipped_days do
        local sk = s.skipped_days[i]
        parts[i] = string.format("%s(%s)", T.format_day(sk.day), sk.reason)
    end
    print("Skipped days    : " .. table.concat(parts, ", "))
end
print("========================================================================")
print(string.format("Ticks processed : %d (%.3fs, %.2f M ticks/s)",
    s.ticks_processed, dt, dt > 0 and (s.ticks_processed / dt / 1e6) or 0))
print(string.format("Initial capital : %12.2f", s.initial_capital))
print(string.format("Final equity    : %12.2f  (valuation=%s)", s.final_equity, tostring(s.valuation_status)))
print(string.format("Net PnL         : %+12.2f (%.2f%%)", s.net_pnl, s.net_pnl / s.initial_capital * 100))
print(string.format("  Realized PnL  : %+12.2f", s.realized_pnl))
print(string.format("  Unrealized    : %+12.2f", s.unrealized_pnl))
print(string.format("  Total fees    : %12.2f", s.total_fees))
print(string.format("Orders / Trades : %d / %d", s.total_orders, s.total_trades))
print(string.format("Self-checks     : ledger_diff=%.6f (%s) | fill_after_signal=%s",
    equity_diff, equity_diff < 1e-6 and "OK" or "MISMATCH",
    bad_timing == 0 and "OK" or ("FAIL:" .. bad_timing)))
print("Artifacts       : " .. out_dir .. "/{manifest.json,orders.csv,trades.csv,daily.csv}")
print("")

local show = math.min(#res.trades, 20)
print(string.format("Trades (showing first %d of %d):", show, #res.trades))
print(string.format("  %-5s %-8s %-4s %3s %10s %10s %10s %10s  %-23s  %-23s",
    "ID", "Contract", "Side", "Qty", "Price", "OppQuote", "Fee", "RealPnL", "SignalTime(BJ)", "FillTime(BJ)"))
for i = 1, show do
    local tr = res.trades[i]
    local opp = (tr.side == "buy") and tr.book_ask or tr.book_bid
    print(string.format("  %-5s %-8s %-4s %3d %10.2f %10.2f %10.2f %+10.2f  %-23s  %-23s",
        tr.trade_id, tr.contract, tr.side, tr.qty, tr.price, opp or 0, tr.fee, tr.realized_pnl,
        T.format(tr.signal_ts), T.format(tr.ts_fill)))
end
