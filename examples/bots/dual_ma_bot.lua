--
-- 示例 Bot：将双均线策略（dual_ma）与内置 simple_executor 装配为 Bot 容器
--
-- 说明：
--   - Strategy（dual_ma）只输出理论目标仓位；
--   - Executor（simple_executor）负责主力选约、差额下单、封板退避追单与换月双腿敞口控制。
--
local sibyl  = require "sibyl"
local DualMA = require "examples.strategies.dual_ma"

local mybot = sibyl.new_bot {
    name       = "dual_ma_bot",
    strategies = {
        {
            id       = "dual_ma_15m",
            strategy = DualMA,
            weight   = 1.0,
            params   = {
                symbol    = "IM.main",
                period    = "15m",
                ma_type   = "sma",
                fast      = 5,
                slow      = 20,
                qty       = 1,
                roll_mode = "roll",
            },
        },
    },
    executor        = "simple_executor",
    executor_params = {
        max_abs_pos      = { IM = 2, IF = 2, IH = 2, IC = 2 },
        rounding         = "trunc",
        chase            = true,
        roll_close_first = true,
    },
}

return mybot
