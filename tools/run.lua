#!/usr/bin/env luajit
--
-- yabt 通用命令行回测入口（基于 argparse）
--
-- 将命令行参数解析与策略/Bot 文件彻底分离，支持按模块名或 .lua 文件路径加载。
--
-- 示例：
--   luajit tools/run.lua --bot examples.bots.im_demo_bot \
--       --from 2025-09-12 --to 2025-09-30 --fee IM=0.000023
--
--   luajit tools/run.lua --strategy examples/strategies/ema_trend.lua \
--       --symbol IM2509 --param fast=5 --param slow=20 \
--       --from 2025-09-02 --to 2025-09-12 --slippage 0 --fee IM=0 --no-save
--
local argparse = require "argparse"
local sibyl    = require "sibyl"
local yabt     = require "yabt"

local function parse_scalar(s)
    if s == "true" then return true end
    if s == "false" then return false end
    local n = tonumber(s)
    if n ~= nil then return n end
    return s
end

local function parse_kv_list(list, flag_name)
    local out = {}
    for i = 1, #(list or {}) do
        local k, v = list[i]:match("^([^=]+)=(.*)$")
        if not k or k == "" then
            error(string.format("tools/run.lua: invalid %s '%s' (expected key=value)", flag_name, list[i]), 0)
        end
        out[k] = parse_scalar(v)
    end
    return out
end

-- 解析 --fee：支持 PRODUCT=rate（如 IM=0.000023 或 IM=0）、PRODUCT=per_lot:N、default=rate
local function parse_fees(list)
    if not list or #list == 0 then
        return nil
    end
    local fees = {}
    for i = 1, #list do
        local prod, spec = list[i]:match("^([^=]+)=(.+)$")
        if not prod or prod == "" then
            error(string.format("tools/run.lua: invalid --fee '%s' (expected PRODUCT=rate or PRODUCT=per_lot:N)", list[i]), 0)
        end
        local per_lot = spec:match("^per_lot:(.+)$")
        if per_lot then
            local n = assert(tonumber(per_lot), "invalid per_lot fee: " .. list[i])
            fees[prod] = { per_lot = n }
        else
            local n = assert(tonumber(spec), "invalid rate fee: " .. list[i])
            fees[prod] = { rate = n }
        end
    end
    return fees
end

local function load_target(spec)
    if spec:match("%.lua$") or spec:find("/", 1, true) then
        return assert(dofile(spec), "tools/run.lua: file returned nil: " .. spec)
    end
    return require(spec)
end

local parser = argparse("yabt-run", "Run a sibyl Bot or Strategy backtest on yabt.")

parser:option("--bot", "Bot module name or .lua file path (e.g. examples.bots.im_demo_bot)")
parser:option("--strategy", "Strategy module name or .lua file path (wrapped with default simple_executor)")
parser:option("-s --symbol", "Instrument symbol to bind when using --strategy (e.g. IM.main or IM2509)")
parser:option("-d --data", "Tick .ybt data directory (default: ~/.yabt.luajit/config.lua or ~/data/yabt/ticks)")
parser:option("--from", "Start trading day (YYYY-MM-DD or YYYYMMDD)")
parser:option("--to", "End trading day (YYYY-MM-DD or YYYYMMDD)")
parser:option("-o --out", "Explicit output directory (overrides automatic runs_dir allocation)")
parser:option("--runs-dir", "Override default runs root directory (default: ~/data/yabt/runs)")
parser:flag("--no-save", "Run in memory only without writing artifacts or index.jsonl")

parser:option("--capital", "Initial capital", "1000000"):convert(tonumber)
parser:option("--latency", "Order entry latency in ms (must be > 0)", "500"):convert(tonumber)
parser:option("--response-latency", "Order response latency in ms", "0"):convert(tonumber)
parser:option("--slippage", "Slippage ticks per side", "1"):convert(tonumber)
parser:flag("--book-size", "Cap fill quantity to displayed L1 book size")
parser:flag("--no-roll-rehydrate", "Disable new-contract warmup rehydration on roll")
parser:option("--warmup", "Override warmup days"):convert(tonumber)

parser:option("-f --fee", "Fee rule: PRODUCT=rate or PRODUCT=per_lot:N (repeatable)"):count("*")
parser:option("-p --param", "Strategy parameter override key=value (for --strategy, repeatable)"):count("*")
parser:option("--exec-param", "Executor parameter override key=value (for --strategy, repeatable)"):count("*")
parser:option("--max-trades", "Max trades to print in summary (0 to hide)", "20"):convert(tonumber)

local args = parser:parse()

if (args.bot and args.strategy) or (not args.bot and not args.strategy) then
    parser:error("specify exactly one of --bot or --strategy")
end

local bot
if args.bot then
    if args.symbol or #(args.param or {}) > 0 or #(args.exec_param or {}) > 0 then
        parser:error("--symbol / --param / --exec-param can only be used with --strategy")
    end
    bot = load_target(args.bot)
else
    local strat       = load_target(args.strategy)
    local sparams     = parse_kv_list(args.param, "--param")
    local exec_params = parse_kv_list(args.exec_param, "--exec-param")
    bot = sibyl.new_bot {
        name            = strat.name or "cli_bot",
        strategy        = strat,
        symbol          = args.symbol,
        strategy_params = next(sparams) and sparams or nil,
        executor_params = next(exec_params) and exec_params or nil,
    }
end

local save_opt = nil
if args.no_save then
    save_opt = false
end

local res = yabt.run {
    bot             = bot,
    data_dir        = args.data,
    from            = args.from,
    to              = args.to,
    warmup_days     = args.warmup,
    initial_capital = args.capital,
    roll_rehydrate  = not args.no_roll_rehydrate,
    execution       = {
        latency_ms          = args.latency,
        response_latency_ms = args.response_latency,
        slippage_ticks      = args.slippage,
        book_size           = args.book_size == true,
    },
    fees            = parse_fees(args.fee),
    out_dir         = args.out,
    runs_dir        = args.runs_dir,
    save            = save_opt,
}

yabt.print_summary(res, { max_trades = args.max_trades })
