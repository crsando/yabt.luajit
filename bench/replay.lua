--
-- 单 VM 回放压测：回答“tick 该以什么形式进入策略”。
--
--   LUA_PATH='lua/?.lua;;' luajit bench/replay.lua <dir-of-ybt-files>
--
-- 每个场景跑 3 遍取最快一遍，避免把 page cache / JIT 预热算进去。
--
local tickfile = require "yabt.tickfile"
local ffi = require "ffi"

local dir = assert(arg[1], "usage: replay.lua <dir>")
local files = {}
for path in io.popen('find "' .. dir .. '" -name "*.ybt" | sort'):lines() do
    files[#files + 1] = assert(tickfile.open(path))
end
assert(#files > 0, "no .ybt files in " .. dir)

local function now()
    return os.clock()
end

local function report(name, f)
    local best, n = math.huge, 0
    for _ = 1, 3 do
        local t0 = now()
        n = f()
        local dt = now() - t0
        if dt < best then best = dt end
    end
    print(string.format("%-46s %11d ticks %8.3fs %8.2f M ticks/s", name, n, best, n / best / 1e6))
end

-- 把 subset 个合约的段按 ts_us 归并，每个 tick 调一次 fn(tick)。同一时刻按 sym 升序。
local function merged_replay(f, fn, subset)
    local ptrs, ends, k = {}, {}, 0
    for i = 0, f.nsymbols - 1 do
        if not subset or subset[f.symbols[i].name:sub(1, 2)] then
            k = k + 1
            ptrs[k] = f.ticks + f.symbols[i].first
            ends[k] = f.ticks + f.symbols[i].first + f.symbols[i].count
        end
    end
    local count = 0
    while true do
        local best, best_ts = 0, math.huge
        for i = 1, k do
            local p = ptrs[i]
            if p < ends[i] then
                local ts = tonumber(p.ts_us)
                if ts < best_ts then best, best_ts = i, ts end
            end
        end
        if best == 0 then return count end
        local p = ptrs[best]
        fn(p)
        ptrs[best] = p + 1
        count = count + 1
    end
end

-- A: 只有一个合约，纯指针循环 + EMA，是这条路径的上限
report("A single symbol, cdata ptr, inline EMA", function()
    local n, ema = 0, 0
    for _, f in ipairs(files) do
        for s = 0, f.nsymbols - 1 do
            if f.symbols[s].name:sub(1, 2) == "IM" then
                local first, count = f.symbols[s].first, f.symbols[s].count
                local t = f.ticks
                for i = first, first + count - 1 do
                    local tick = t[i]
                    if bit.band(tick.flags, 7) == 0 and tick.last > 0 then
                        ema = ema + (tick.last - ema) * 0.01
                    end
                    n = n + 1
                end
            end
        end
    end
    assert(ema ~= 0)
    return n
end)

-- 策略状态放在按 sym 索引的 FFI 数组，这是引擎里“每合约状态”的写法
local function make_strategy()
    local state = ffi.new("double[64]")
    local trades = 0
    return function(tick)
        if bit.band(tick.flags, 7) == 0 and tick.last > 0 then
            local e = state[tick.sym]
            state[tick.sym] = e + (tick.last - e) * 0.01
            if tick.last > e * 1.5 then trades = trades + 1 end
        end
    end
end

-- B: 全部 28 个合约，k 路归并 + 函数回调
report("B merge all, on_tick(cdata), EMA per sym", function()
    local n = 0
    for _, f in ipairs(files) do
        n = n + merged_replay(f, make_strategy())
    end
    return n
end)

-- C: 只回放 IF/IM（典型研究场景）
report("C merge IF+IM only, on_tick(cdata)", function()
    local n = 0
    local subset = { IF = true, IM = true }
    for _, f in ipairs(files) do
        n = n + merged_replay(f, make_strategy(), subset)
    end
    return n
end)

-- D: B + 撮合检查：每个 tick 检查 4 张挂单是否能成交（模拟撮合器的最小负担）
report("D B + check 4 resting orders per tick", function()
    local n = 0
    local px = ffi.new("double[4]", { 1, 2, 1e9, 1e9 })
    local hits = 0
    for _, f in ipairs(files) do
        local strat = make_strategy()
        n = n + merged_replay(f, function(tick)
            local ask, bid = tick.ask, tick.bid
            for i = 0, 1 do
                if ask > 0 and px[i] >= ask then hits = hits + 1 end
            end
            for i = 2, 3 do
                if bid > 0 and px[i] <= bid then hits = hits + 1 end
            end
            strat(tick)
        end)
    end
    return n
end)

-- E: 每个 tick 转成 Lua table（实盘 collector 今天给 on_tick 的形态）
report("E merge all, tick -> Lua table per tick", function()
    local n = 0
    for _, f in ipairs(files) do
        local e = {}
        n = n + merged_replay(f, function(tick)
            local t = {
                ts_us = tonumber(tick.ts_us), last = tick.last, bid = tick.bid, ask = tick.ask,
                turnover = tick.turnover, volume = tick.volume, oi = tick.oi,
                bid_vol = tick.bid_vol, ask_vol = tick.ask_vol, seq = tick.seq,
                sym = tick.sym, flags = tick.flags,
            }
            if bit.band(t.flags, 7) == 0 and t.last > 0 then
                local v = e[t.sym] or t.last
                e[t.sym] = v + (t.last - v) * 0.01
            end
        end)
    end
    return n
end)

for _, f in ipairs(files) do f:close() end
