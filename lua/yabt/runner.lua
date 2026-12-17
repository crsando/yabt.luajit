--
-- yabt.runner: 回测顶层入口与确定性产物落盘
--
-- 若 cfg.out_dir 未传入，则纯内存运行（适合单测与参数扫描）；
-- 若传入 cfg.out_dir，则写入：
--   manifest.json / orders.csv / trades.csv / daily.csv
-- 全部日期落盘为 "YYYY-MM-DD"，时间戳为北京时间 "YYYY-MM-DD HH:MM:SS.mmm"。
--
local time   = require "sibyl.time"
local engine = require "yabt.engine"

local M = {}

local function ensure_dir(dir)
    local escaped = dir:gsub('"', '\\"')
    local ok = os.execute('mkdir -p "' .. escaped .. '"')
    if ok ~= 0 and ok ~= true then
        error("yabt.runner: failed to create out_dir: " .. dir, 3)
    end
end

local function json_str(s)
    if s == nil then return "null" end
    s = tostring(s):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n')
    return '"' .. s .. '"'
end

local function fmt_num(v)
    if v == nil then return "" end
    if v == math.floor(v) and math.abs(v) < 1e15 then
        return string.format("%.0f", v)
    end
    return string.format("%.6f", v)
end

local function fmt_ts(ts)
    if ts == nil then return "" end
    return time.format(ts)
end

local function write_file(path, content)
    local f, err = io.open(path, "w")
    if not f then
        error("yabt.runner: cannot write " .. path .. ": " .. tostring(err), 3)
    end
    f:write(content)
    f:close()
end

local function write_manifest(out_dir, cfg, res)
    local s = res.summary
    local exec = cfg.execution or {}
    local lines = {
        "{",
        '  "from_day": '        .. json_str(time.format_day(s.from_day)) .. ",",
        '  "to_day": '          .. json_str(time.format_day(s.to_day)) .. ",",
        '  "trading_days": '    .. tostring(s.trading_days) .. ",",
        '  "warmup_days_req": ' .. tostring(s.warmup_days_req) .. ",",
        '  "warmup_days_act": ' .. tostring(s.warmup_days_act) .. ",",
        '  "ticks_processed": ' .. tostring(s.ticks_processed) .. ",",
        '  "latency_ms": '      .. tostring(exec.latency_ms ~= nil and exec.latency_ms or 500) .. ",",
        '  "book_size": '       .. tostring(exec.book_size == true) .. ",",
        '  "initial_capital": ' .. fmt_num(s.initial_capital) .. ",",
        '  "final_equity": '    .. fmt_num(s.final_equity) .. ",",
        '  "net_pnl": '         .. fmt_num(s.net_pnl) .. ",",
        '  "total_fees": '      .. fmt_num(s.total_fees) .. ",",
        '  "total_orders": '    .. tostring(s.total_orders) .. ",",
        '  "total_trades": '    .. tostring(s.total_trades) .. ",",
        '  "luajit": '          .. json_str(jit and jit.version or _VERSION),
        "}",
        "",
    }
    write_file(out_dir .. "/manifest.json", table.concat(lines, "\n"))
end

local function write_orders(out_dir, orders)
    local rows = {
        "order_id,contract,side,qty,filled_qty,leaves_qty,limit_price,tif,status,reason,signal_ts,arrive_ts,fill_ts,avg_price,tag",
    }
    for i = 1, #orders do
        local o = orders[i]
        rows[#rows + 1] = table.concat({
            o.id or "",
            o.contract or "",
            o.side or "",
            tostring(o.qty),
            tostring(o.filled_qty),
            tostring(o.leaves_qty),
            o.limit_price and fmt_num(o.limit_price) or "",
            o.tif or "",
            o.status or "",
            o.reason or "",
            fmt_ts(o.signal_ts),
            fmt_ts(o.arrive_ts),
            fmt_ts(o.fill_ts),
            o.filled_qty > 0 and fmt_num(o.avg_price) or "",
            o.tag or "",
        }, ",")
    end
    rows[#rows + 1] = ""
    write_file(out_dir .. "/orders.csv", table.concat(rows, "\n"))
end

local function write_trades(out_dir, trades)
    local rows = {
        "trading_day,trade_id,order_id,contract,side,qty,price,fee,realized_pnl,signal_ts,arrive_ts,fill_ts,book_bid,book_ask",
    }
    for i = 1, #trades do
        local t = trades[i]
        rows[#rows + 1] = table.concat({
            time.format_day(t.trading_day),
            t.trade_id,
            t.order_id,
            t.contract,
            t.side,
            tostring(t.qty),
            fmt_num(t.price),
            fmt_num(t.fee),
            fmt_num(t.realized_pnl),
            fmt_ts(t.signal_ts),
            fmt_ts(t.arrive_ts),
            fmt_ts(t.ts_fill),
            fmt_num(t.book_bid),
            fmt_num(t.book_ask),
        }, ",")
    end
    rows[#rows + 1] = ""
    write_file(out_dir .. "/trades.csv", table.concat(rows, "\n"))
end

local function write_daily(out_dir, daily)
    local rows = {
        "trading_day,equity,daily_pnl,realized_pnl,unrealized_pnl,day_fees,total_fees,day_trades,open_contracts",
    }
    for i = 1, #daily do
        local d = daily[i]
        rows[#rows + 1] = table.concat({
            time.format_day(d.trading_day),
            fmt_num(d.equity),
            fmt_num(d.daily_pnl),
            fmt_num(d.realized_pnl),
            fmt_num(d.unrealized_pnl),
            fmt_num(d.day_fees),
            fmt_num(d.total_fees),
            tostring(d.day_trades),
            tostring(d.open_contracts),
        }, ",")
    end
    rows[#rows + 1] = ""
    write_file(out_dir .. "/daily.csv", table.concat(rows, "\n"))
end

function M.run(cfg)
    local res = engine.run(cfg)
    if cfg.out_dir then
        ensure_dir(cfg.out_dir)
        write_manifest(cfg.out_dir, cfg, res)
        write_orders(cfg.out_dir, res.orders)
        write_trades(cfg.out_dir, res.trades)
        write_daily(cfg.out_dir, res.daily)
        res.out_dir = cfg.out_dir
    end
    return res
end

return M
