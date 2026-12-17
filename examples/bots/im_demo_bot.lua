--
-- 示例 Bot：将 ema_trend 策略与内置 simple_executor 装配进同一个 Bot 运行容器
--
local sibyl    = require "sibyl"
local EmaTrend = require "examples.strategies.ema_trend"

local mybot = sibyl.new_bot {
    name       = "im_demo_bot",
    strategies = {
        {
            id       = "ema_15m_60m",
            strategy = EmaTrend,
            weight   = 1.0,
            params   = {
                symbol   = "IM.main",
                period   = "15m",
                trend_tf = "60m",
                fast     = 10,
                slow     = 30,
                trend_n  = 15,
                qty      = 1,
            },
        },
    },
    executor        = "simple_executor",
    executor_params = {
        max_abs_pos = { IM = 2 },
        rounding    = "trunc",
    },
}

return mybot
