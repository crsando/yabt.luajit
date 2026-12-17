--
-- yabt.portfolio: 阶段一简化账本（净持仓、加权均价成本、已实现/浮动盈亏、手续费、日频快照）
--
-- 不变量：
--   equity == initial_capital + realized_pnl + unrealized_pnl - total_fees
--   全部遍历使用确定性合约插入序，零 pairs。
--
local instruments = require "sibyl.instruments"

local abs = math.abs
local min = math.min

local M = {}

local function resolve_fee_rule(fees_cfg, product)
    if not fees_cfg then return nil end
    if fees_cfg.rate ~= nil or fees_cfg.per_lot ~= nil then
        return fees_cfg
    end
    return fees_cfg[product] or fees_cfg.default
end

local function calc_fee(rule, price, qty, mult)
    if not rule then return 0 end
    local f = 0
    if rule.rate then
        f = f + price * qty * mult * rule.rate
    end
    if rule.per_lot then
        f = f + qty * rule.per_lot
    end
    return f
end

local PortfolioMethods = {}

function PortfolioMethods:_ensure_pos(contract)
    local p = self._pos[contract]
    if p then return p end
    local spec = instruments.get(contract)
    p = {
        contract     = contract,
        product      = spec.product,
        multiplier   = spec.multiplier,
        qty          = 0,
        avg_price    = 0,
        last_price   = 0,
        realized_pnl = 0,
    }
    self._pos[contract] = p
    self._contract_list[#self._contract_list + 1] = contract
    return p
end

-- 更新最新有效价（仅 last > 0 更新）
function PortfolioMethods:mark_price(contract, price)
    if price and price > 0 then
        local p = self._pos[contract]
        if p then
            p.last_price = price
        end
    end
end

function PortfolioMethods:on_fill(fill, trading_day)
    local p = self:_ensure_pos(fill.contract)
    local mult = p.multiplier
    local rule = resolve_fee_rule(self._fees_cfg, p.product)
    local fee  = calc_fee(rule, fill.price, fill.qty, mult)

    fill.fee = fee
    self._total_fees = self._total_fees + fee
    self._day_fees   = self._day_fees + fee
    self._day_trades = self._day_trades + 1

    local old_qty = p.qty
    local old_avg = p.avg_price
    local dq = (fill.side == "buy") and fill.qty or -fill.qty
    local rpnl = 0

    if old_qty == 0 or (old_qty * dq > 0) then
        local new_qty = old_qty + dq
        p.avg_price = (abs(old_qty) * old_avg + abs(dq) * fill.price) / abs(new_qty)
        p.qty = new_qty
    else
        local close_qty = min(abs(old_qty), abs(dq))
        local sign = old_qty > 0 and 1 or -1
        rpnl = sign * (fill.price - old_avg) * close_qty * mult
        self._realized_pnl = self._realized_pnl + rpnl
        p.realized_pnl = p.realized_pnl + rpnl

        local new_qty = old_qty + dq
        p.qty = new_qty
        if new_qty == 0 then
            p.avg_price = 0
        elseif new_qty * old_qty < 0 then
            p.avg_price = fill.price
        end
    end

    p.last_price = fill.price

    self._trades[#self._trades + 1] = {
        trading_day  = trading_day,
        trade_id     = fill.trade_id,
        order_id     = fill.order_id,
        contract     = fill.contract,
        side         = fill.side,
        qty          = fill.qty,
        price        = fill.price,
        fee          = fee,
        realized_pnl = rpnl,
        signal_ts    = fill.signal_ts,
        arrive_ts    = fill.arrive_ts,
        ts_fill      = fill.ts_fill,
        book_bid     = fill.book_bid,
        book_ask     = fill.book_ask,
    }
    return fee, rpnl
end

function PortfolioMethods:unrealized_pnl()
    local u = 0
    local cs = self._contract_list
    for i = 1, #cs do
        local p = self._pos[cs[i]]
        if p.qty ~= 0 and p.last_price > 0 then
            u = u + (p.last_price - p.avg_price) * p.qty * p.multiplier
        end
    end
    return u
end

function PortfolioMethods:account_snapshot()
    local upnl = self:unrealized_pnl()
    local eq = self._initial_capital + self._realized_pnl + upnl - self._total_fees
    return {
        equity         = eq,
        available      = eq,
        margin         = 0,
        realized_pnl   = self._realized_pnl,
        unrealized_pnl = upnl,
        total_fees     = self._total_fees,
    }
end

function PortfolioMethods:snapshot_day(trading_day)
    local snap = self:account_snapshot()
    local daily_pnl = snap.equity - self._prev_day_equity
    local open_cnt = 0
    local cs = self._contract_list
    for i = 1, #cs do
        if self._pos[cs[i]].qty ~= 0 then
            open_cnt = open_cnt + 1
        end
    end
    local row = {
        trading_day    = trading_day,
        equity         = snap.equity,
        daily_pnl      = daily_pnl,
        realized_pnl   = snap.realized_pnl,
        unrealized_pnl = snap.unrealized_pnl,
        day_fees       = self._day_fees,
        total_fees     = snap.total_fees,
        day_trades     = self._day_trades,
        open_contracts = open_cnt,
    }
    self._daily[#self._daily + 1] = row
    self._prev_day_equity = snap.equity
    self._day_fees   = 0
    self._day_trades = 0
    return row
end

function PortfolioMethods:get_position(contract)
    local p = self._pos[contract]
    return p and p.qty or 0
end

function PortfolioMethods:open_contracts()
    local out = {}
    local cs = self._contract_list
    for i = 1, #cs do
        local c = cs[i]
        if self._pos[c].qty ~= 0 then
            out[#out + 1] = c
        end
    end
    return out
end

function PortfolioMethods:get_trades()
    return self._trades
end

function PortfolioMethods:get_daily()
    return self._daily
end

local PortfolioMT = { __index = PortfolioMethods }

function M.new(cfg)
    cfg = cfg or {}
    local cap = cfg.initial_capital or 1000000
    return setmetatable({
        _initial_capital = cap,
        _prev_day_equity = cap,
        _fees_cfg        = cfg.fees,
        _pos             = {},
        _contract_list   = {},
        _realized_pnl    = 0,
        _total_fees      = 0,
        _day_fees        = 0,
        _day_trades      = 0,
        _trades          = {},
        _daily           = {},
    }, PortfolioMT)
end

return M
