--
-- 单文件示例：单周期双均线回测（用于校验 yabt 回测框架）
--
-- 用法：
--   make dual-ma
--   luajit examples/dual_ma.lua
--
local sibyl = require "sibyl"
local yabt  = require "yabt"

-- 1. 策略：单周期快慢均线（只通过 ctx:set_target 输出理论目标仓位）
local DualMA = sibyl.new_strategy {
    name     = "dual_ma",
    defaults = { symbol = "IM.main", period = "15m", ma = "sma", fast = 5, slow = 20, qty = 1 },
}

function DualMA:on_start(ctx)
    local p = self.params
    self.inst = ctx:subscribe(p.symbol)
    self.bars = ctx:bars(self.inst, p.period, { history = 2 })
    self.fast = self.bars:indicator { p.ma, period = p.fast, history = 2 }
    self.slow = self.bars:indicator { p.ma, period = p.slow, history = 2 }
end

function DualMA:on_bar(ctx, inst)
    if not ctx:is_ready() then return end
    if self.fast[0] > self.slow[0] then
        ctx:set_target(inst, self.params.qty)
    elseif self.fast[0] < self.slow[0] then
        ctx:set_target(inst, -self.params.qty)
    end
end

function DualMA:on_roll()
    return "roll"
end

-- 2. 装配 Bot（省略 executor 默认使用 sibyl 内置 simple_executor）并运行回测
local res = yabt.run {
    bot             = sibyl.new_bot { name = "dual_ma", strategy = DualMA },
    data_dir        = ".cache/ticks",
    from            = "2025-09-12",
    to              = "2025-09-30",
    initial_capital = 1000000,
    execution       = { latency_ms = 500, slippage_ticks = 1 },
    fees            = { IM = { rate = 0.000023 } },
    out_dir         = ".cache/dual_ma_run",
}

yabt.print_summary(res)
