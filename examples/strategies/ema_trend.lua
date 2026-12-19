--
-- 示例策略：多周期 EMA 趋势跟随（纯 sibyl 契约，回测与实盘零改动复用）
--
-- 逻辑：
--   - 60m EMA(trend_n) 作为大周期方向过滤；
--   - 15m 快慢 EMA(fast, slow) 作为顺势入场/反手信号；
--   - 策略与具体品种及换月执行完全解耦（symbol 与换月均由 Bot / Executor 负责）。
--
local sibyl = require "sibyl"

local strat = sibyl.new_strategy({
    name     = "ema_trend",
    defaults = {
        period   = "15m",
        trend_tf = "60m",
        fast     = 10,
        slow     = 30,
        trend_n  = 15,
        qty      = 1,
    },
})

function strat:on_start()
    local p = self.params
    assert(self.symbol, "ema_trend: requires 'symbol' bound on Bot")
    self.inst  = self:subscribe(self.symbol)
    self.b_sig = self:subscribe_bars(self.inst, p.period,   { history = 2 })
    self.b_tf  = self:subscribe_bars(self.inst, p.trend_tf, { history = 1, on_bar = false })

    self.fast  = self.b_sig:indicator { "ema", period = p.fast, history = 2 }
    self.slow  = self.b_sig:indicator { "ema", period = p.slow, history = 2 }
    self.trend = self.b_tf:indicator  { "ema", period = p.trend_n }
end

function strat:on_bar(inst, period, bar)
    local p  = self.params
    local up = bar.close > self.trend[0]
    if up and self.fast[0] > self.slow[0] then
        self:set_target(inst, p.qty)
    elseif (not up) and self.fast[0] < self.slow[0] then
        self:set_target(inst, -p.qty)
    else
        self:set_target(inst, 0)
    end
end

return strat
