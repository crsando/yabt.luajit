--
-- yabt.feed: 多日、多合约 .ybt 归并回放（按时间片零拷贝输出）
--
-- 约定：
--   - 扫描 data_dir 下全部 YYYYMMDD.ybt 文件，按 trading_day 严格升序排列；
--   - 根据 (from_day, to_day, warmup_days) 切出暖机日 + 正式回测日；
--   - 日内对目标合约集合做 k 路归并，按 (ts_us, contract_name, seq) 确定性顺序
--     分组输出时间片；复用预分配的 entries/slot_pool 避免热路径 table 分配。
--
local bit         = require "bit"
local time        = require "sibyl.time"
local instruments = require "sibyl.instruments"
local tickfile    = require "yabt.tickfile"

local M = {}

local function expand_path(path)
    if type(path) ~= "string" then return path end
    if path == "~" then
        return os.getenv("HOME") or path
    end
    if path:sub(1, 2) == "~/" then
        local home = os.getenv("HOME")
        if home and home ~= "" then
            return home .. path:sub(2)
        end
    end
    return path
end

M.expand_path = expand_path

local function extract_day_from_path(path)
    local base = path:match("([^/]+)$") or path
    local d = base:match("^(%d%d%d%d%d%d%d%d)%.ybt$")
    if not d then return nil end
    return time.parse_day(d)
end

-- 扫描目录（支持扁平或按年份分目录），返回按 day 升序的 { { day=, path= }, ... }
function M.scan_dir(data_dir)
    if type(data_dir) == "table" then
        -- 允许直接传入文件清单（便于测试）：{ { day=..., path=... } } 或 { "a.ybt", ... }
        local out = {}
        for i = 1, #data_dir do
            local item = data_dir[i]
            if type(item) == "string" then
                local p = expand_path(item)
                local d = extract_day_from_path(p)
                if not d then
                    error("yabt.feed: cannot parse trading_day from path: " .. item, 2)
                end
                out[#out + 1] = { day = d, path = p }
            elseif type(item) == "table" and item.path then
                local p = expand_path(item.path)
                local d = item.day and time.parse_day(item.day) or extract_day_from_path(p)
                if not d then
                    error("yabt.feed: missing trading_day for path: " .. tostring(item.path), 2)
                end
                out[#out + 1] = { day = d, path = p }
            else
                error("yabt.feed: invalid day entry at index " .. i, 2)
            end
        end
        table.sort(out, function(a, b) return a.day < b.day end)
        return out
    end

    if type(data_dir) ~= "string" or data_dir == "" then
        error("yabt.feed: data_dir must be a non-empty path string or file list", 2)
    end
    local resolved = expand_path(data_dir)
    local escaped = resolved:gsub('"', '\\"')
    local pipe, err = io.popen('find "' .. escaped .. '" -type f -name "*.ybt" 2>/dev/null')
    if not pipe then
        error("yabt.feed: failed to scan " .. data_dir .. ": " .. tostring(err), 2)
    end
    local out = {}
    local seen = {}
    for path in pipe:lines() do
        local day = extract_day_from_path(path)
        if day and not seen[day] then
            seen[day] = true
            out[#out + 1] = { day = day, path = path }
        end
    end
    pipe:close()
    table.sort(out, function(a, b) return a.day < b.day end)
    return out
end

-- 根据 [from_day, to_day] 与 warmup_days 切出完整回放序列
function M.plan_days(all_days, from_day, to_day, warmup_days)
    if #all_days == 0 then
        return {}, 0
    end
    local d_from = from_day and time.parse_day(from_day) or all_days[1].day
    local d_to   = to_day   and time.parse_day(to_day)   or all_days[#all_days].day
    local wdays  = warmup_days or 0
    if d_from > d_to then
        error(string.format("yabt.feed: from (%d) > to (%d)", d_from, d_to), 2)
    end

    local first_run_idx = nil
    local last_run_idx  = nil
    for i = 1, #all_days do
        local d = all_days[i].day
        if d >= d_from and d <= d_to then
            if not first_run_idx then first_run_idx = i end
            last_run_idx = i
        end
    end
    if not first_run_idx then
        return {}, 0
    end

    local start_idx = first_run_idx - wdays
    if start_idx < 1 then start_idx = 1 end
    local warmup_actual = first_run_idx - start_idx

    local selected = {}
    for i = start_idx, last_run_idx do
        local rec = all_days[i]
        selected[#selected + 1] = {
            day       = rec.day,
            path      = rec.path,
            is_warmup = (i < first_run_idx),
        }
    end
    return selected, warmup_actual, start_idx
end

-- O(1) 提取 .ybt 日文件中每个合约的连续竞价收盘 OI / 成交量摘要（排除盘后持仓调整等 flags & 7 ~= 0 快照），
-- 按品种分组并按合约名排序；全天无连续竞价快照的合约不进入候选池。
function M.extract_day_candidates(ybt_file)
    local by_product = {}
    local prod_list  = {}
    local ticks = ybt_file.ticks
    for i = 0, ybt_file.nsymbols - 1 do
        local s = ybt_file.symbols[i]
        if s.count > 0 then
            local spec = instruments.try(s.name)
            if spec and spec.contract then
                local last_tick = nil
                local first_idx = s.first
                for k = first_idx + s.count - 1, first_idx, -1 do
                    local t = ticks[k]
                    if bit.band(t.flags, 7) == 0 then
                        last_tick = t
                        break
                    end
                end
                if last_tick ~= nil then
                    local list = by_product[spec.product]
                    if not list then
                        list = {}
                        by_product[spec.product] = list
                        prod_list[#prod_list + 1] = spec.product
                    end
                    list[#list + 1] = {
                        contract    = spec.contract,
                        prev_oi     = tonumber(last_tick.oi) or 0,
                        prev_volume = tonumber(last_tick.volume) or 0,
                    }
                end
            end
        end
    end
    for i = 1, #prod_list do
        table.sort(by_product[prod_list[i]], function(a, b)
            return a.contract < b.contract
        end)
    end
    return by_product
end

-- 打开 .ybt 文件并按时间片遍历；contract_set 为 nil 表示全市场，否则为 { IM2509 = true, ... }
-- on_slice(ts_us, entries)：entries 复用底层表，仅在回调期间有效。
function M.replay_file(ybt_file, contract_set, on_slice)
    local selected = {}
    for i = 0, ybt_file.nsymbols - 1 do
        local s = ybt_file.symbols[i]
        if s.count > 0 and (contract_set == nil or contract_set[s.name]) then
            selected[#selected + 1] = s
        end
    end
    local k = #selected
    if k == 0 then
        return 0
    end

    -- 显式按合约名字典序排列，彻底不依赖 .ybt 内 sym 顺序
    table.sort(selected, function(a, b) return a.name < b.name end)

    -- 单合约快速路径：单层循环，便于 LuaJIT 整条热路径编译
    if k == 1 then
        local s = selected[1]
        local name = s.name
        local p = ybt_file.ticks + s.first
        local e = p + s.count
        local slot = { contract = name, tick = nil }
        local entries = { slot }
        local total_ticks = 0
        while p < e do
            local ts = p.ts_us
            slot.tick = p
            p = p + 1
            if p < e and p.ts_us == ts then
                -- 极少数同时间戳重复 tick：临时扩展 entries
                local n = 1
                while p < e and p.ts_us == ts do
                    n = n + 1
                    entries[n] = { contract = name, tick = p }
                    p = p + 1
                end
                total_ticks = total_ticks + n
                on_slice(ts, entries)
                for j = 2, n do entries[j] = nil end
            else
                total_ticks = total_ticks + 1
                on_slice(ts, entries)
            end
        end
        return total_ticks
    end

    local names = {}
    local ptrs  = {}
    local ends  = {}
    for i = 1, k do
        local s = selected[i]
        names[i] = s.name
        ptrs[i]  = ybt_file.ticks + s.first
        ends[i]  = ybt_file.ticks + s.first + s.count
    end

    -- 预分配复用槽位与 entries，稳态零 GC 分配
    local entries = {}
    local pool = {}
    for i = 1, k do
        pool[i] = { contract = "", tick = nil }
    end
    local prev_n = 0
    local total_ticks = 0

    while true do
        -- 1. 找当前所有未耗尽流中最小的 ts_us（保留 int64_t 精确比较）
        local best_ts = nil
        for i = 1, k do
            local p = ptrs[i]
            if p < ends[i] then
                local ts = p.ts_us
                if best_ts == nil or ts < best_ts then
                    best_ts = ts
                end
            end
        end
        if best_ts == nil then
            break
        end

        -- 2. 收集全部 ts_us == best_ts 的 tick（同一合约可能有多笔同时间戳，按 seq 顺序全部收集）
        local n = 0
        for i = 1, k do
            local p = ptrs[i]
            local e = ends[i]
            while p < e and p.ts_us == best_ts do
                n = n + 1
                local slot = pool[n]
                if not slot then
                    slot = { contract = "", tick = nil }
                    pool[n] = slot
                end
                slot.contract = names[i]
                slot.tick     = p
                entries[n]    = slot
                p = p + 1
            end
            ptrs[i] = p
        end
        for j = n + 1, prev_n do
            entries[j] = nil
        end
        prev_n = n
        total_ticks = total_ticks + n

        on_slice(best_ts, entries)
    end

    return total_ticks
end

M.open = tickfile.open

return M
