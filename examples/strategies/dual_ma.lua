--
-- 示例策略：单周期双均线交叉（Dual Moving Average Crossover）
--
-- 定位：结构最简单、无多周期过滤，方便逐根 K 线人工/脚本核对 yabt 回测引擎行为
-- （K 线切分、暖机、信号时刻、延迟成交、滑点、手续费、盈亏与主连换月）。
--
-- 规则（每根 period K 线收盘、且全部指标暖机就绪后）：
--   - fast[0] > slow[0]  -> 目标持仓 +qty（做多）
--   - fast[0] < slow[0]  -> 目标持仓 -qty（做空）
--   - fast[0] == slow[0] -> 保持当前目标不变
--
-- 纯 sibyl 契约，零 yabt/ctp 依赖，回测与实盘零改动复用。
--
local sibyl = require "sibyl"

local strat = sibyl.new_strategy({
    name     = "dual_ma",
    defaults = {
        symbol    = "IM.main", -- 逻辑主力 "IM.main" 或具体合约如 "IM2509"
        period    = "15m",     -- 单个 K 线周期：5m / 15m / 60m 等
        ma_type   = "sma",     -- "sma"（手工最易复核）或 "ema"
        fast      = 5,         -- 快线周期
        slow      = 20,        -- 慢线周期（必须 > fast）
        qty       = 1,         -- 单边目标手数
        roll_mode = "roll",    -- 主力换月行为："roll"（移仓）| "close"（平旧不开新）
    },
})

function strat:on_start(ctx)
    local p = self.params
    assert(p.ma_type == "sma" or p.ma_type == "ema",
        "dual_ma: ma_type must be 'sma' or 'ema', got " .. tostring(p.ma_type))
    assert(p.fast > 0 and p.slow > p.fast,
        "dual_ma: requires 0 < fast < slow")

    self.inst = ctx:subscribe(p.symbol)
    self.bars = ctx:bars(self.inst, p.period, { history = 2 })
    self.fast = self.bars:indicator { p.ma_type, period = p.fast, history = 2 }
    self.slow = self.bars:indicator { p.ma_type, period = p.slow, history = 2 }
end

function strat:on_bar(ctx, inst, period, bar)
    if not ctx:is_ready() or period ~= self.params.period then
        return
    end

    local f = self.fast[0]
    local s = self.slow[0]
    if f > s then
        ctx:set_target(inst, self.params.qty)
    elseif f < s then
        ctx:set_target(inst, -self.params.qty)
    end
end

function strat:on_roll(ctx, old_contract, new_contract)
    return self.params.roll_mode or "roll"
end

return strat
