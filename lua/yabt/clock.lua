--
-- yabt.clock: 虚拟时钟与确定性最小堆事件队列
--
-- 排序键严格为 (ts_us, priority, seq)：
--   1. order_cancel（撤单到达，独立于行情快照驱动）
--   2. order_event （成交/委托延迟回报，优先于同刻定时器和行情之后的处理）
--   3. bar_flush   （K 线兜底收线时刻）
--   4. timer       （Bot / Strategy 定时器）
--
-- 采用惰性取消（ev.canceled = true），支持 O(1) 取消与去重更新，零 pairs 遍历。
--
local M = {}

local PRIORITY = {
    order_cancel = 1,
    order_event  = 2,
    bar_flush    = 3,
    timer        = 4,
}

M.PRIORITY = PRIORITY

local function less(a, b)
    if a.ts_us ~= b.ts_us then
        return a.ts_us < b.ts_us
    end
    if a.prio ~= b.prio then
        return a.prio < b.prio
    end
    return a.seq < b.seq
end

local ClockMethods = {}

function ClockMethods:now()
    return self._now_us
end

function ClockMethods:set_now(ts_us)
    if self._now_us ~= 0LL and ts_us < self._now_us then
        error("yabt.clock: virtual time cannot move backwards", 2)
    end
    self._now_us = ts_us
end

function ClockMethods:_push(ev)
    local h = self._heap
    local i = #h + 1
    h[i] = ev
    while i > 1 do
        local p = math.floor(i / 2)
        if less(h[i], h[p]) then
            h[i], h[p] = h[p], h[i]
            i = p
        else
            break
        end
    end
end

function ClockMethods:_pop_raw()
    local h = self._heap
    local n = #h
    if n == 0 then return nil end
    local top = h[1]
    h[1] = h[n]
    h[n] = nil
    n = n - 1
    local i = 1
    while true do
        local l = i * 2
        if l > n then break end
        local r = l + 1
        local s = l
        if r <= n and less(h[r], h[l]) then
            s = r
        end
        if less(h[s], h[i]) then
            h[i], h[s] = h[s], h[i]
            i = s
        else
            break
        end
    end
    return top
end

function ClockMethods:_prune_top()
    local h = self._heap
    while h[1] and h[1].canceled do
        self:_pop_raw()
    end
end

function ClockMethods:schedule(ts_us, kind, payload)
    local prio = PRIORITY[kind]
    if not prio then
        error("yabt.clock: unknown event kind: " .. tostring(kind), 2)
    end
    self._seq = self._seq + 1
    local ev = {
        ts_us    = ts_us,
        prio     = prio,
        seq      = self._seq,
        kind     = kind,
        payload  = payload,
        canceled = false,
    }
    self:_push(ev)
    return ev
end

-- 设置或覆盖 (owner, tag) 对应的定时器
function ClockMethods:set_timer(owner, ts_us, tag)
    local key = tostring(owner) .. "\0" .. tostring(tag)
    local old = self._timers[key]
    if old then
        old.canceled = true
    end
    local ev = self:schedule(ts_us, "timer", { owner = owner, tag = tag, key = key })
    self._timers[key] = ev
    return ev
end

function ClockMethods:cancel_timer(owner, tag)
    local key = tostring(owner) .. "\0" .. tostring(tag)
    local old = self._timers[key]
    if old then
        old.canceled = true
        self._timers[key] = nil
    end
end

-- 同步最早的 K 线兜底收线时刻（同一时刻堆中最多保留 1 个有效 bar_flush）
function ClockMethods:set_bar_flush(ts_us)
    local cur = self._bar_flush
    if ts_us == nil then
        if cur then
            cur.canceled = true
            self._bar_flush = nil
        end
        return
    end
    if cur and not cur.canceled and cur.ts_us == ts_us then
        return
    end
    if cur then
        cur.canceled = true
    end
    self._bar_flush = self:schedule(ts_us, "bar_flush", nil)
end

function ClockMethods:peek_ts()
    local top = self._heap[1]
    if not top then return nil end
    if top.canceled then
        self:_prune_top()
        top = self._heap[1]
        if not top then return nil end
    end
    return top.ts_us
end

function ClockMethods:pop()
    self:_prune_top()
    local ev = self:_pop_raw()
    if not ev then return nil end
    if ev.kind == "timer" then
        local key = ev.payload.key
        if self._timers[key] == ev then
            self._timers[key] = nil
        end
    elseif ev.kind == "bar_flush" then
        if self._bar_flush == ev then
            self._bar_flush = nil
        end
    end
    return ev
end

local ClockMT = { __index = ClockMethods }

function M.new()
    return setmetatable({
        _now_us    = 0LL,
        _seq       = 0,
        _heap      = {},
        _timers    = {},
        _bar_flush = nil,
    }, ClockMT)
end

return M
