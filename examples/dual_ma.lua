--
-- 单文件示例：单周期双均线回测（用于校验 yabt 回测框架）
--
-- 默认数据源与结果保存目录由 ~/.yabt.luajit/config.lua（或内置默认 ~/data/yabt/{ticks,runs}）决定。
--
-- 用法：
--   luajit examples/dual_ma.lua
--   make dual-ma
--
local sibyl = require "sibyl"
local yabt  = require "yabt"

-- 1. 策略：静态声明式单周期快慢均线（只通过 self:set_target 输出理论目标仓位）
local DualMA = sibyl.new_strategy {
    name       = "dual_ma",
    symbol     = "IM.main",
    period     = "15m",
    indicators = {
        fast = { "sma", period = 5 },
        slow = { "sma", period = 20 },
    },
    on_roll    = "roll",
}

function DualMA:on_bar(inst)
    if self.fast[0] > self.slow[0] then
        self:set_target(inst, 1)
    elseif self.fast[0] < self.slow[0] then
        self:set_target(inst, -1)
    end
end

-- 2. 装配 Bot（省略 executor 默认使用 sibyl 内置 simple_executor）并运行回测（自动归档到 runs_dir）
yabt.run {
    bot             = sibyl.new_bot { name = "dual_ma", strategy = DualMA },
    from            = "2025-09-12",
    to              = "2025-09-30",
    initial_capital = 1000000,
    execution       = { latency_ms = 500, slippage_ticks = 1 },
    fees            = { IM = { rate = 0.000023 } },
}
