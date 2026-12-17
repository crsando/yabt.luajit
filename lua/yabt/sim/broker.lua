--
-- yabt.sim.broker: 阶段一模拟撮合与柜台语义（主动吃单 + 可配置滑点 + 强制延迟 > 0）
--
-- 设计守则（详见 docs/host-architecture.md 与 docs/execution-model.md）：
--   1. latency_ms 必须 > 0，绝不允许产生信号的同一快照成交（杜绝未来函数）；
--   2. 仅在连续竞价快照（flags & 7 == 0）撮合；对手价为 0（封板）绝不成交；
--   3. 阶段一默认 book_size = false（无条件全成 + slippage_ticks），可切 true 限制一档盘口量；
--   4. 回报顺序贴合 CTP：先 on_order，再 on_fill；撤单同样受延迟约束并与成交竞争。
--
local bit         = require "bit"
local time        = require "sibyl.time"
local instruments = require "sibyl.instruments"

local min = math.min
local max = math.max

local M = {}

local function resolve_slippage(cfg, product)
    if type(cfg) == "number" then
        return cfg
    elseif type(cfg) == "table" then
        local v = cfg[product]
        if v ~= nil then return v end
        return cfg.default or 0
    end
    return 0
end

local BrokerMethods = {}

function BrokerMethods:_add_working(o)
    local c = o.contract
    local list = self._working_by_contract[c]
    if not list then
        list = {}
        self._working_by_contract[c] = list
        self._working_contract_list[#self._working_contract_list + 1] = c
    end
    list[#list + 1] = o
    self._working_count = self._working_count + 1
end

function BrokerMethods:_emit_order(clock, resp_ts, o)
    clock:schedule(resp_ts, "order_event", {
        event_type = "order",
        order = {
            id         = o.id,
            contract   = o.contract,
            status     = o.status,
            filled_qty = o.filled_qty,
            leaves_qty = o.leaves_qty,
            reason     = o.reason,
        },
    })
end

function BrokerMethods:_emit_fill(clock, resp_ts, o, fill_qty, fill_px, ts_fill, tick)
    self._trade_seq = self._trade_seq + 1
    clock:schedule(resp_ts, "order_event", {
        event_type = "fill",
        fill = {
            trade_id     = string.format("T-%d", self._trade_seq),
            order_id     = o.id,
            contract     = o.contract,
            side         = o.side,
            qty          = fill_qty,
            price        = fill_px,
            fee          = 0, -- 由 portfolio:on_fill 计算后回填
            signal_ts    = o.signal_ts,
            arrive_ts    = o.arrive_ts,
            ts_fill      = ts_fill,
            book_bid     = tick.bid,
            book_ask     = tick.ask,
            book_bid_vol = tick.bid_vol,
            book_ask_vol = tick.ask_vol,
        },
    })
end

function BrokerMethods:submit(action, signal_ts)
    local o = {
        id               = action.order_id,
        contract         = action.contract,
        side             = action.side,
        qty              = action.qty,
        filled_qty       = 0,
        leaves_qty       = action.qty,
        limit_price      = action.limit_price,
        tif              = action.tif or "IOC",
        tag              = action.tag,
        status           = "submitted",
        signal_ts        = signal_ts,
        arrive_ts        = signal_ts + self._entry_latency_us,
        fill_ts          = nil,
        avg_price        = 0,
        reason           = nil,
        cancel_arrive_ts = nil,
    }
    self._orders[#self._orders + 1] = o
    self._by_id[o.id] = o
    self:_add_working(o)
    return o
end

function BrokerMethods:_remove_working(o)
    local list = self._working_by_contract[o.contract]
    if not list then return false end
    for i = 1, #list do
        if list[i] == o then
            table.remove(list, i)
            self._working_count = self._working_count - 1
            return true
        end
    end
    return false
end

function BrokerMethods:cancel(order_id, ts_us, clock)
    local o = self._by_id[order_id]
    if not o or o.leaves_qty == 0 then
        return
    end
    local arrive = ts_us + self._entry_latency_us
    if o.cancel_arrive_ts == nil or arrive < o.cancel_arrive_ts then
        o.cancel_arrive_ts = arrive
        if clock then
            clock:schedule(arrive, "order_cancel", { order_id = order_id })
        end
    end
end

-- 撤单到达独立时钟事件：无后续行情时也能按时撤单
function BrokerMethods:process_cancel(order_id, ts_us, clock)
    local o = self._by_id[order_id]
    if not o or o.leaves_qty == 0 then
        return
    end
    if o.cancel_arrive_ts == nil or ts_us < o.cancel_arrive_ts then
        return
    end
    o.leaves_qty = 0
    o.status = "canceled"
    o.reason = "user_cancel"
    self:_remove_working(o)
    if clock then
        self:_emit_order(clock, ts_us + self._resp_latency_us, o)
    end
end

function BrokerMethods:match_slice(ts_us, entries, trading_day, clock)
    if self._working_count == 0 then
        return
    end
    local resp_ts = ts_us + self._resp_latency_us
    local book_size = self._book_size

    for ei = 1, #entries do
        local e = entries[ei]
        local c = e.contract
        local list = self._working_by_contract[c]
        if list and #list > 0 then
            local tick = e.tick
            -- 仅连续竞价快照参与撮合（flags & 7 == 0）
            if bit.band(tick.flags, 7) == 0 then
                local spec    = instruments.get(c)
                local tick_sz = spec:tick_size(trading_day)
                local slip    = resolve_slippage(self._slippage_ticks, spec.product)
                local rem_ask = tick.ask_vol
                local rem_bid = tick.bid_vol

                local keep = 0
                for oi = 1, #list do
                    local o = list[oi]
                    local done = false

                    -- 1. 严格早于当前快照到达的撤单优先成交前生效（同刻竞争先撮合再撤余）
                    if o.cancel_arrive_ts and (
                        o.cancel_arrive_ts < ts_us
                        or (o.cancel_arrive_ts == ts_us and o.arrive_ts > ts_us)
                    ) then
                        o.leaves_qty = 0
                        o.status = "canceled"
                        o.reason = "user_cancel"
                        self:_emit_order(clock, resp_ts, o)
                        done = true
                    elseif o.arrive_ts <= ts_us then
                        local is_buy = (o.side == "buy")
                        local opp = is_buy and tick.ask or tick.bid
                        local can_price = (opp > 0) and (
                            o.limit_price == nil
                            or (is_buy and o.limit_price >= opp)
                            or ((not is_buy) and o.limit_price <= opp)
                        )

                        if can_price then
                            local fill_qty = o.leaves_qty
                            if book_size then
                                local avail = is_buy and rem_ask or rem_bid
                                if avail < 0 then avail = 0 end
                                fill_qty = min(fill_qty, avail)
                            end
                            if fill_qty > 0 then
                                if book_size then
                                    if is_buy then rem_ask = rem_ask - fill_qty
                                    else rem_bid = rem_bid - fill_qty end
                                end
                                local raw_px = is_buy
                                    and (opp + slip * tick_sz)
                                    or  (opp - slip * tick_sz)
                                if o.limit_price ~= nil then
                                    if is_buy and raw_px > o.limit_price then raw_px = o.limit_price end
                                    if (not is_buy) and raw_px < o.limit_price then raw_px = o.limit_price end
                                end
                                local fill_px = spec:round_price(raw_px, trading_day)

                                local prev_filled = o.filled_qty
                                o.filled_qty = prev_filled + fill_qty
                                o.leaves_qty = o.qty - o.filled_qty
                                o.avg_price  = (o.avg_price * prev_filled + fill_px * fill_qty) / o.filled_qty
                                o.fill_ts    = ts_us

                                if o.leaves_qty == 0 then
                                    o.status = "filled"
                                    done = true
                                else
                                    o.status = "partial"
                                end

                                -- CTP 回报顺序：先 on_order，再 on_fill
                                self:_emit_order(clock, resp_ts, o)
                                self:_emit_fill(clock, resp_ts, o, fill_qty, fill_px, ts_us, tick)
                            end
                        end

                        -- 2. 未全成时处理撤单到达或 IOC/FAK 立即撤余
                        if not done then
                            if o.cancel_arrive_ts and o.cancel_arrive_ts <= ts_us then
                                o.leaves_qty = 0
                                o.status = "canceled"
                                o.reason = "user_cancel"
                                self:_emit_order(clock, resp_ts, o)
                                done = true
                            elseif o.tif == "IOC" or o.tif == "FAK" then
                                o.leaves_qty = 0
                                o.status = "canceled"
                                o.reason = (opp <= 0) and "no_opponent_quote" or "ioc_unfilled"
                                self:_emit_order(clock, resp_ts, o)
                                done = true
                            end
                        end
                    end

                    if done then
                        self._working_count = self._working_count - 1
                    else
                        keep = keep + 1
                        list[keep] = o
                    end
                end
                for j = keep + 1, #list do
                    list[j] = nil
                end
            end
        end
    end
end

-- 交易日结束：撤销所有残留挂单（GFD 等）
function BrokerMethods:on_day_end(ts_us, clock)
    if self._working_count == 0 then
        return
    end
    local resp_ts = ts_us + self._resp_latency_us
    local cs = self._working_contract_list
    for i = 1, #cs do
        local list = self._working_by_contract[cs[i]]
        if list and #list > 0 then
            for j = 1, #list do
                local o = list[j]
                o.leaves_qty = 0
                o.status = "canceled"
                o.reason = "day_end"
                self:_emit_order(clock, resp_ts, o)
                self._working_count = self._working_count - 1
            end
            self._working_by_contract[cs[i]] = {}
        end
    end
end

function BrokerMethods:working_contracts()
    local out = {}
    local cs = self._working_contract_list
    for i = 1, #cs do
        local c = cs[i]
        local list = self._working_by_contract[c]
        if list and #list > 0 then
            out[#out + 1] = c
        end
    end
    return out
end

function BrokerMethods:get_orders()
    return self._orders
end

local BrokerMT = { __index = BrokerMethods }

function M.new(cfg)
    cfg = cfg or {}
    local latency_ms = cfg.latency_ms
    if latency_ms == nil then latency_ms = 500 end
    if type(latency_ms) ~= "number" or latency_ms <= 0 then
        error("yabt.sim.broker: execution.latency_ms must be > 0, got " .. tostring(latency_ms), 2)
    end
    local resp_ms = cfg.response_latency_ms or 0
    if type(resp_ms) ~= "number" or resp_ms < 0 then
        error("yabt.sim.broker: execution.response_latency_ms must be >= 0, got " .. tostring(resp_ms), 2)
    end
    local slip = cfg.slippage_ticks
    if slip == nil then slip = 1 end

    return setmetatable({
        _entry_latency_us      = time.ms(latency_ms),
        _resp_latency_us       = time.ms(resp_ms),
        _slippage_ticks        = slip,
        _book_size             = cfg.book_size == true,
        _orders                = {},
        _by_id                 = {},
        _working_by_contract   = {},
        _working_contract_list = {},
        _working_count         = 0,
        _trade_seq             = 0,
    }, BrokerMT)
end

return M
