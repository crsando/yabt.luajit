--
-- yabt.runner: 回测顶层入口与确定性产物落盘
--
-- 若 cfg.out_dir 未传入，则纯内存运行（适合单测与参数扫描）；
-- 若传入 cfg.out_dir，则写入：
--   manifest.json / orders.csv / trades.csv / daily.csv
-- 全部日期落盘为 "YYYY-MM-DD"，时间戳为北京时间 "YYYY-MM-DD HH:MM:SS.mmm"。
--
local bit        = require "bit"
local ffi        = require "ffi"
local sibyl      = require "sibyl"
local time       = sibyl.time
local config_mod = require "yabt.config"
local feed       = require "yabt.feed"
local engine     = require "yabt.engine"

pcall(ffi.cdef, "int access(const char *path, int mode);")

local bxor  = bit.bxor
local band  = bit.band
local tohex = bit.tohex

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
    s = tostring(s)
        :gsub('\\', '\\\\')
        :gsub('"', '\\"')
        :gsub('\n', '\\n')
        :gsub('\r', '\\r')
        :gsub('\t', '\\t')
    return '"' .. s .. '"'
end

local function fmt_num(v)
    if v == nil then return "" end
    if v ~= v or v == math.huge or v == -math.huge then
        return "null"
    end
    if v == math.floor(v) and math.abs(v) < 1e15 then
        return string.format("%.0f", v)
    end
    return string.format("%.6f", v)
end

local function fmt_ts(ts)
    if ts == nil then return "" end
    return time.format(ts)
end

-- 双 32-bit FNV-1a 拼接为 16 位十六进制指纹（纯整数、零外部依赖、100% 确定性）
local function fnv_hex64(s)
    local h1 = 0x811c9dc5
    local h2 = 0x01000193
    for i = 1, #s do
        local b = string.byte(s, i)
        h1 = bxor(h1, b)
        h1 = band(h1 * 0x01000193, 0xffffffff)
        h2 = bxor(h2, b + i)
        h2 = band(h2 * 0x85ebca6b, 0xffffffff)
    end
    return tohex(h1, 8) .. tohex(h2, 8)
end

local function is_array(t)
    local n = #t
    local count = 0
    for k in pairs(t) do
        count = count + 1
        if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
            return false
        end
    end
    return count == n
end

-- 确定性 JSON 编码器（对象键严格按字典序排列，确保两次运行逐字节一致）
local function encode_json(val, indent, depth)
    depth = depth or 0
    local tv = type(val)
    if val == nil then
        return "null"
    elseif tv == "boolean" then
        return val and "true" or "false"
    elseif tv == "number" then
        return fmt_num(val)
    elseif tv == "string" then
        return json_str(val)
    elseif tv == "table" then
        if is_array(val) then
            if #val == 0 then return "[]" end
            local parts = {}
            if indent then
                local pad = string.rep(indent, depth)
                local inner = string.rep(indent, depth + 1)
                for i = 1, #val do
                    parts[i] = inner .. encode_json(val[i], indent, depth + 1)
                end
                return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "]"
            else
                for i = 1, #val do
                    parts[i] = encode_json(val[i], nil, depth + 1)
                end
                return "[" .. table.concat(parts, ",") .. "]"
            end
        else
            local keys = {}
            for k in pairs(val) do
                if type(k) == "string" or type(k) == "number" then
                    keys[#keys + 1] = k
                end
            end
            if #keys == 0 then return "{}" end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            local parts = {}
            if indent then
                local pad = string.rep(indent, depth)
                local inner = string.rep(indent, depth + 1)
                for i = 1, #keys do
                    local k = keys[i]
                    parts[i] = inner .. json_str(tostring(k)) .. ": " .. encode_json(val[k], indent, depth + 1)
                end
                return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "}"
            else
                for i = 1, #keys do
                    local k = keys[i]
                    parts[i] = json_str(tostring(k)) .. ":" .. encode_json(val[k], nil, depth + 1)
                end
                return "{" .. table.concat(parts, ",") .. "}"
            end
        end
    else
        return json_str(tostring(val))
    end
end

local function run_cmd_capture(cmd)
    local p = io.popen(cmd)
    if not p then return nil end
    local out = p:read("*a")
    p:close()
    return out
end

local function dirname_of_fn(fn)
    local info = debug.getinfo(fn, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
        return src:match("^(.*)/[^/]+$") or "."
    end
    return "."
end

local function collect_repo_info(dir)
    local escaped = dir:gsub('"', '\\"')
    local head = run_cmd_capture('git -C "' .. escaped .. '" rev-parse HEAD 2>/dev/null')
    if head then
        head = head:gsub("%s+$", "")
    end
    if not head or head == "" then
        return { commit = nil, dirty = false, dirty_fingerprint = nil }
    end
    local status = run_cmd_capture('git -C "' .. escaped .. '" status --porcelain 2>/dev/null') or ""
    local dirty = (status ~= "")
    local dirty_fp = nil
    if dirty then
        local diff = run_cmd_capture('git -C "' .. escaped .. '" diff HEAD 2>/dev/null') or ""
        dirty_fp = fnv_hex64(status .. "\0" .. diff)
    end
    return {
        commit            = head,
        dirty             = dirty,
        dirty_fingerprint = dirty_fp,
    }
end

local function compute_data_fingerprint(data_files)
    local parts = {}
    for i = 1, #data_files do
        local f = data_files[i]
        parts[i] = string.format("%d|%d|%d|%d|%s",
            f.day, f.bytes or 0, f.nsymbols or 0, f.nrows or 0, f.sym_sig or "")
    end
    return fnv_hex64(table.concat(parts, "\n"))
end

local function write_file(path, content)
    local f, err = io.open(path, "w")
    if not f then
        error("yabt.runner: cannot write " .. path .. ": " .. tostring(err), 3)
    end
    f:write(content)
    f:close()
end

local function append_file(path, content)
    local f, err = io.open(path, "a")
    if not f then
        error("yabt.runner: failed to append " .. path .. ": " .. tostring(err), 3)
    end
    f:write(content)
    f:close()
end

local function path_exists(path)
    return ffi.C.access(path, 0) == 0
end

local function sanitize_name(s)
    local cleaned = tostring(s or "bot"):gsub("[^%w_%-]", "_")
    cleaned = cleaned:gsub("_+", "_"):gsub("^_+", ""):gsub("_+$", "")
    return cleaned ~= "" and cleaned or "bot"
end

local function update_latest_symlink(runs_dir, rel_path)
    local esc_rel = rel_path:gsub('"', '\\"')
    local esc_lnk = (runs_dir .. "/latest"):gsub('"', '\\"')
    os.execute('ln -sfn "' .. esc_rel .. '" "' .. esc_lnk .. '"')
end

local function allocate_run_dir(runs_dir, bot_id, short_hash)
    local now_day = os.date("%Y-%m-%d")
    local now_hms = os.date("%H%M%S")
    local base_name = string.format("%s-%s-%s", now_hms, sanitize_name(bot_id), short_hash)
    local rel_path = now_day .. "/" .. base_name
    local full_path = runs_dir .. "/" .. rel_path
    local seq = 1
    while path_exists(full_path) do
        seq = seq + 1
        rel_path = string.format("%s/%s-%d", now_day, base_name, seq)
        full_path = runs_dir .. "/" .. rel_path
    end
    return full_path, rel_path, rel_path:gsub("/", "-")
end

local function build_manifest(cfg, res)
    local s    = res.summary
    local meta = res.meta or {}
    local exec = meta.execution or cfg.execution or {}

    local yabt_dir  = dirname_of_fn(M.run)
    local sibyl_dir = dirname_of_fn(sibyl.new_bot)

    local skipped = {}
    if s.skipped_days then
        for i = 1, #s.skipped_days do
            local item = s.skipped_days[i]
            skipped[i] = {
                day    = time.format_day(item.day),
                reason = item.reason,
            }
        end
    end

    local data_files = meta.data_files or {}
    local file_summaries = {}
    for i = 1, #data_files do
        local df = data_files[i]
        file_summaries[i] = {
            day      = time.format_day(df.day),
            bytes    = df.bytes,
            nsymbols = df.nsymbols,
            nrows    = df.nrows,
        }
    end

    local manifest = {
        -- 保持既有顶层字段兼容
        from_day         = time.format_day(s.from_day),
        to_day           = time.format_day(s.to_day),
        trading_days     = s.trading_days,
        warmup_days_req  = s.warmup_days_req,
        warmup_days_act  = s.warmup_days_act,
        skipped_days     = skipped,
        roll_rehydrate   = meta.roll_rehydrate ~= false,
        ticks_processed  = s.ticks_processed,
        latency_ms       = exec.latency_ms ~= nil and exec.latency_ms or 500,
        book_size        = exec.book_size == true,
        initial_capital  = s.initial_capital,
        final_equity     = s.final_equity,
        net_pnl          = s.net_pnl,
        realized_pnl     = s.realized_pnl,
        unrealized_pnl   = s.unrealized_pnl,
        valuation_status = s.valuation_status or "ok",
        total_fees       = s.total_fees,
        total_orders     = s.total_orders,
        total_trades     = s.total_trades,
        luajit           = jit and jit.version or _VERSION,

        -- 完整复现元数据
        bot_id            = meta.bot_id,
        symbols           = meta.symbols or {},
        initial_contracts = meta.initial_contracts,
        strategies        = meta.strategies or {},
        executor          = meta.executor,
        execution         = {
            latency_ms          = exec.latency_ms ~= nil and exec.latency_ms or 500,
            response_latency_ms = exec.response_latency_ms or 0,
            slippage_ticks      = exec.slippage_ticks ~= nil and exec.slippage_ticks or 1,
            book_size           = exec.book_size == true,
        },
        fees              = meta.fees or cfg.fees,
        data              = {
            fingerprint = compute_data_fingerprint(data_files),
            days_loaded = #data_files,
            files       = file_summaries,
        },
        repos             = {
            yabt  = collect_repo_info(yabt_dir),
            sibyl = collect_repo_info(sibyl_dir),
        },
    }

    return manifest, encode_json(manifest, "  ", 0) .. "\n"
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
        "trading_day,equity,daily_pnl,realized_pnl,unrealized_pnl,day_fees,total_fees,day_trades,open_contracts,valuation_status",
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
            d.valuation_status or "ok",
        }, ",")
    end
    rows[#rows + 1] = ""
    write_file(out_dir .. "/daily.csv", table.concat(rows, "\n"))
end

function M.format_summary(res, opts)
    opts = opts or {}
    local s     = assert(res and res.summary, "yabt.format_summary: missing res.summary")
    local meta  = res.meta or {}
    local title = opts.title or meta.bot_id or "yabt"
    local max_t = opts.max_trades
    if max_t == nil then max_t = 20 end

    local lines = {}
    lines[#lines + 1] = string.format("%s | %s .. %s (%d trading days, warmup %d/%d days)",
        title, time.format_day(s.from_day), time.format_day(s.to_day),
        s.trading_days, s.warmup_days_act, s.warmup_days_req)

    if res.elapsed_s and res.elapsed_s > 0 then
        lines[#lines + 1] = string.format("Ticks / Speed   : %d (%.3fs, %.2f M ticks/s)",
            s.ticks_processed, res.elapsed_s, s.ticks_processed / res.elapsed_s / 1e6)
    else
        lines[#lines + 1] = string.format("Ticks processed : %d", s.ticks_processed)
    end

    local pct = s.initial_capital > 0 and (s.net_pnl / s.initial_capital * 100) or 0
    lines[#lines + 1] = string.format("Equity          : %.2f -> %.2f (net %+.2f / %+.2f%% | val=%s)",
        s.initial_capital, s.final_equity, s.net_pnl, pct, tostring(s.valuation_status or "ok"))
    lines[#lines + 1] = string.format("PnL / Fees      : real %+.2f | unreal %+.2f | fees %.2f",
        s.realized_pnl, s.unrealized_pnl, s.total_fees)
    lines[#lines + 1] = string.format("Orders / Trades : %d / %d", s.total_orders, s.total_trades)

    if s.skipped_days and #s.skipped_days > 0 then
        local parts = {}
        for i = 1, #s.skipped_days do
            local sk = s.skipped_days[i]
            parts[i] = string.format("%s(%s)", time.format_day(sk.day), sk.reason)
        end
        lines[#lines + 1] = "Skipped days    : " .. table.concat(parts, ", ")
    end
    if res.data_dir then
        lines[#lines + 1] = "Data source     : " .. res.data_dir
    end
    if res.out_dir then
        lines[#lines + 1] = "Artifacts       : " .. res.out_dir .. "/{manifest.json,orders.csv,trades.csv,daily.csv}"
        if res.latest_path then
            lines[#lines + 1] = "Latest link     : " .. res.latest_path
        end
    end

    local trades = res.trades or {}
    if max_t > 0 and #trades > 0 then
        local show = math.min(#trades, max_t)
        lines[#lines + 1] = ""
        lines[#lines + 1] = string.format("Trades (showing first %d of %d):", show, #trades)
        lines[#lines + 1] = string.format("  %-5s %-8s %-4s %3s %10s %10s %9s %10s  %-23s  %-23s",
            "ID", "Contract", "Side", "Qty", "Price", "OppQuote", "Fee", "RealPnL", "SignalTime(BJ)", "FillTime(BJ)")
        for i = 1, show do
            local tr  = trades[i]
            local opp = (tr.side == "buy") and tr.book_ask or tr.book_bid
            lines[#lines + 1] = string.format("  %-5s %-8s %-4s %3d %10.2f %10.2f %9.2f %+10.2f  %-23s  %-23s",
                tr.trade_id, tr.contract, tr.side, tr.qty, tr.price, opp or 0, tr.fee, tr.realized_pnl,
                fmt_ts(tr.signal_ts), fmt_ts(tr.ts_fill))
        end
    end

    return table.concat(lines, "\n")
end

function M.print_summary(res, opts)
    print(M.format_summary(res, opts))
end

local function append_run_index(runs_dir, run_id, rel_path, manifest)
    local entry = {
        run_at           = os.date("%Y-%m-%d %H:%M:%S"),
        run_id           = run_id,
        rel_path         = rel_path,
        bot_id           = manifest.bot_id,
        symbols          = manifest.symbols,
        from_day         = manifest.from_day,
        to_day           = manifest.to_day,
        trading_days     = manifest.trading_days,
        initial_capital  = manifest.initial_capital,
        final_equity     = manifest.final_equity,
        net_pnl          = manifest.net_pnl,
        realized_pnl     = manifest.realized_pnl,
        unrealized_pnl   = manifest.unrealized_pnl,
        total_fees       = manifest.total_fees,
        total_orders     = manifest.total_orders,
        total_trades     = manifest.total_trades,
        valuation_status = manifest.valuation_status,
        data_fingerprint = manifest.data and manifest.data.fingerprint or nil,
        yabt_rev         = manifest.repos and manifest.repos.yabt and manifest.repos.yabt.rev or nil,
        sibyl_rev        = manifest.repos and manifest.repos.sibyl and manifest.repos.sibyl.rev or nil,
    }
    append_file(runs_dir .. "/index.jsonl", encode_json(entry, nil, 0) .. "\n")
end

function M.run(cfg)
    local t0   = os.clock()
    local res  = engine.run(cfg)
    res.elapsed_s = os.clock() - t0

    local out_dir = cfg.out_dir
    local auto_mode = false
    local runs_dir = nil

    if out_dir == false or cfg.save == false then
        return res
    elseif type(out_dir) == "string" then
        out_dir = feed.expand_path(out_dir)
    elseif out_dir == nil then
        local gcfg = config_mod.load()
        local should_save = (cfg.save == true) or (cfg.save == nil and gcfg.save == true)
        if not should_save then
            return res
        end
        auto_mode = true
        runs_dir = feed.expand_path(cfg.runs_dir or gcfg.runs_dir)
    else
        error("yabt.runner: cfg.out_dir must be string, false, or nil", 2)
    end

    local manifest, manifest_json = build_manifest(cfg, res)
    local rel_path, run_id
    if auto_mode then
        local short_hash = fnv_hex64(manifest_json):sub(1, 8)
        out_dir, rel_path, run_id = allocate_run_dir(runs_dir, manifest.bot_id, short_hash)
    end

    ensure_dir(out_dir)
    write_file(out_dir .. "/manifest.json", manifest_json)
    write_orders(out_dir, res.orders)
    write_trades(out_dir, res.trades)
    write_daily(out_dir, res.daily)
    res.out_dir = out_dir

    if auto_mode then
        update_latest_symlink(runs_dir, rel_path)
        append_run_index(runs_dir, run_id, rel_path, manifest)
        res.run_id      = run_id
        res.runs_dir    = runs_dir
        res.latest_path = runs_dir .. "/latest"
    end

    return res
end

return M
