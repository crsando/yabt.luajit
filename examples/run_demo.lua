--
-- 运行示例回测：IM.main 多周期 EMA 趋势跟随（真实中金所 tick 数据）
-- 无需外部 dominant.csv，换月由 simple_executor:select_contract 按 sibyl.instruments.roll 决定。
--
-- 用法：
--   make demo
--   luajit examples/run_demo.lua
--   # 如需命令行切日期/数据/参数，可使用通用入口：
--   luajit tools/run.lua --bot examples.bots.im_demo_bot --data ~/data/yabt/ticks/CFFEX --from 2025-01-02 --to 2025-12-31 --fee IM=0.000023
--
local yabt    = require "yabt"
local DemoBot = require "examples.bots.im_demo_bot"

local res = yabt.run({
    bot             = DemoBot,
    data_dir        = ".cache/ticks",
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
    out_dir         = ".cache/demo_run",
})

yabt.print_summary(res)
