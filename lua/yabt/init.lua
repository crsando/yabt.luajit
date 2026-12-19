--
-- yabt: 单 VM 事件驱动期货回测引擎（宿主层，领域逻辑由 sibyl.luajit 提供）
--
-- 用法：
--   local yabt  = require "yabt"
--   local MyBot = require "bots.im_portfolio"
--   local res   = yabt.run({ bot = MyBot, data_dir = ..., from = "2025-09-01", to = "2025-09-30" })
--
local config    = require "yabt.config"
local tickfile  = require "yabt.tickfile"
local feed      = require "yabt.feed"
local clock     = require "yabt.clock"
local broker    = require "yabt.sim.broker"
local portfolio = require "yabt.portfolio"
local engine    = require "yabt.engine"
local runner    = require "yabt.runner"

return {
    VERSION        = "0.1.0",
    run            = runner.run,
    format_summary = runner.format_summary,
    print_summary  = runner.print_summary,
    config         = config,
    tickfile       = tickfile,
    feed           = feed,
    clock          = clock,
    broker         = broker,
    portfolio      = portfolio,
    engine         = engine,
    runner         = runner,
}
