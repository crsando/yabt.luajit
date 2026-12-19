--
-- 运行示例回测：IM.main 多周期 EMA 趋势跟随（真实中金所 tick 数据）
-- 默认数据源与结果保存目录由 ~/.yabt.luajit/config.lua（或内置默认 ~/data/yabt/{ticks,runs}）决定。
--
-- 用法：
--   luajit examples/run_demo.lua
--   make demo
--   # 如需命令行切日期/数据/参数，可使用通用入口：
--   luajit tools/run.lua --bot examples.bots.im_demo_bot --from 2025-01-02 --to 2025-12-31 --fee IM=0.000023
--
local yabt    = require "yabt"
local DemoBot = require "examples.bots.im_demo_bot"

local res = yabt.run {
    bot             = DemoBot,
    from            = "2025-09-12",
    to              = "2025-09-30",
    initial_capital = 1000000,
    roll_rehydrate  = true,
    execution       = {
        latency_ms     = 500,
        slippage_ticks = 1,
        book_size      = false,
    },
    fees            = {
        IM = { rate = 0.000023 },
    },
}

yabt.print_summary(res)
