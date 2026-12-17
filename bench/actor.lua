--
-- service.lua 消息开销压测：回答“能不能让每个 tick 都过一次 actor 邮箱”。
--
--   LUA_PATH='lua/?.lua;;' SERVICE_LOG_LEVEL=warn luajit bench/actor.lua <one.ybt>
--
local service = require "service"
local root = require "service.root"

local function report(name, n, unit, dt)
    print(string.format("%-46s %10d %-6s %8.3fs %10.3f M/s", name, n, unit, dt, n / dt / 1e6))
end

local function wall()
    return service.uv.hrtime() / 1e9
end

local WORKER = [=[
local service = require "service"
local tickfile = require "yabt.tickfile"
local ffi = require "ffi"

local S = {}
local got, ema = 0, 0
local file

function S.reset() got = 0; ema = 0; return true end
function S.count() return got end
function S.ping(a) return a end
function S.tick_send(t)
    got = got + 1
    ema = ema + (t.last - ema) * 0.01
end
function S.tick_call(t)
    ema = ema + (t.last - ema) * 0.01
    return ema
end
function S.open(path) file = assert(tickfile.open(path)); return true end
-- 零拷贝：只传下标区间，数据在 mmap 里
function S.batch(first, count)
    local t = file.ticks
    for i = first, first + count - 1 do
        local tick = t[i]
        if tick.last > 0 then ema = ema + (tick.last - ema) * 0.01 end
    end
    got = got + count
end
function S.batch_call(first, count)
    S.batch(first, count)
    return true
end
function S.quit() service.quit(); return true end
return S
]=]

function root.boot(path)
    assert(path, "usage: actor.lua <one.ybt>")
    local tickfile = require "yabt.tickfile"
    local f = assert(tickfile.open(path))
    service.spawn { name = "w", source = WORKER, mailbox_size = 1 << 16 }
    assert(service.call("w", "open", path))

    -- 1. 空 RPC 往返：lock-step 的下限
    local n = 200000
    local t0 = wall()
    for i = 1, n do service.call("w", "ping", i) end
    report("call round-trip, one number", n, "calls", wall() - t0)

    -- 2. 带 tick table 的 RPC 往返：逐 tick lock-step
    local function table_of(tick)
        return {
            ts_us = tonumber(tick.ts_us), last = tick.last, bid = tick.bid, ask = tick.ask,
            turnover = tick.turnover, volume = tick.volume, oi = tick.oi,
            bid_vol = tick.bid_vol, ask_vol = tick.ask_vol, seq = tick.seq,
            sym = tick.sym, flags = tick.flags,
        }
    end
    n = 200000
    t0 = wall()
    for i = 0, n - 1 do service.call("w", "tick_call", table_of(f.ticks[i % f.nrows])) end
    report("call round-trip, tick table (lock-step)", n, "ticks", wall() - t0)

    -- 3. 单向 send，发完等对端清空：不 lock-step 的吞吐
    assert(service.call("w", "reset"))
    n = math.min(f.nrows, 500000)
    t0 = wall()
    for i = 0, n - 1 do
        service.send("w", "tick_send", table_of(f.ticks[i]))
        if i % 4096 == 4095 then service.call("w", "ping", 0) end -- 防邮箱无限膨胀
    end
    service.call("w", "ping", 0)
    report("send tick table + periodic drain", n, "ticks", wall() - t0)

    -- 4. 批量零拷贝：只传 (first, count)
    for _, size in ipairs { 1, 16, 256, 4096 } do
        assert(service.call("w", "reset"))
        local total = 0
        t0 = wall()
        local rounds = size == 1 and 200000 or (size == 16 and 100000 or 8)
        local reps = size >= 256 and rounds or 1
        for _ = 1, reps do
            local msgs = size >= 256 and math.floor(f.nrows / size) or rounds
            for i = 0, msgs - 1 do
                service.call("w", "batch_call", (i * size) % (f.nrows - size), size)
                total = total + size
            end
        end
        report(string.format("call zero-copy batch, %d ticks/msg", size), total, "ticks", wall() - t0)
    end

    assert(service.call("w", "quit"))
    f:close()
    service.quit()
end

return root
