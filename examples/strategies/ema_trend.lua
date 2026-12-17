--
-- 示例策略：多周期 EMA 趋势跟随（纯 sibyl 契约，回测与实盘零改动复用）
--
-- 逻辑：
--   - 60m EMA(trend_n) 作为大周期方向过滤；
--   - 15m 快慢 EMA(fast, slow) 作为顺势入场/反手信号；
--   - 主力换月时显式返回 "roll" 自动移仓到新主力。
--
local sibyl = require "sibyl"

local strat = sibyl.new_strategy({
    name     = "ema_trend",
    defaults = {
        symbol   = "IM.main",
        period   = "15m",
        trend_tf = "60m",
        fast     = 10,
        slow     = 30,
        trend_n  = 15,
        qty      = 1,
    },
})

function strat:on_start(ctx)
    local p = self.params
    self.inst  = ctx:subscribe(p.symbol)
    self.b_sig = ctx:bars(self.inst, p.period,   { history = 2 })
    self.b_tf  = ctx:bars(self.inst, p.trend_tf, { history = 1 })

    self.fast  = self.b_sig:indicator { "ema", period = p.fast, history = 2 }
    self.slow  = self.b_sig:indicator { "ema", period = p.slow, history = 2 }
    self.trend = self.b_tf:indicator  { "ema", period = p.trend_n }
end

function strat:on_bar(ctx, inst, period, bar)
    if not ctx:is_ready() then return end
    if period ~= self.params.period then return end

    local p  = self.params
    local up = bar.close > self.trend[0]
    if up and self.fast[0] > self.slow[0] then
        ctx:set_target(inst, p.qty)
    elseif (not up) and self.fast[0] < self.slow[0] then
        ctx:set_target(inst, -p.qty)
    else
        ctx:set_target(inst, 0)
    end
end

function strat:on_roll(ctx, old_contract, new_contract)
    return "roll"
end

return strat
