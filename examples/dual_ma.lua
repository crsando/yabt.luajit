--
-- 单文件示例：单周期双均线回测（用于校验 yabt 回测框架）
--
-- 用法：
--   make dual-ma                                      # 默认跑 .cache/ticks 2025-09-12..2025-09-30
--   luajit examples/dual_ma.lua                       # 安装 sibyl/yabt 后可直接运行
--   luajit examples/dual_ma.lua 2025-09-02 2025-09-30 # 自定义日期 [from] [to]
--
local sibyl = require "sibyl"
local T     = sibyl.time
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
    bot             = sibyl.new_bot { strategy = DualMA },
    data_dir        = ".cache/ticks",
    from            = arg[1] or "2025-09-12",
    to              = arg[2] or "2025-09-30",
    initial_capital = 1000000,
    execution       = { latency_ms = 500, slippage_ticks = 1 },
    fees            = { IM = { rate = 0.000023 } },
    out_dir         = ".cache/dual_ma_run",
}

-- 3. 输出摘要与逐笔成交
local s = res.summary
print(string.format("dual_ma | %s .. %s (%d days, warmup %d/%d) | %d ticks",
    T.format_day(s.from_day), T.format_day(s.to_day), s.trading_days, s.warmup_days_act, s.warmup_days_req, s.ticks_processed))
print(string.format("Equity  : %.2f -> %.2f (net %+.2f | real %+.2f | unreal %+.2f | fee %.2f)",
    s.initial_capital, s.final_equity, s.net_pnl, s.realized_pnl, s.unrealized_pnl, s.total_fees))
print(string.format("Orders/Trades: %d / %d\n", s.total_orders, s.total_trades))

print(string.format("  %-5s %-8s %-4s %3s %10s %10s %9s %10s  %-23s  %-23s",
    "ID", "Contract", "Side", "Qty", "Price", "OppQuote", "Fee", "RealPnL", "SignalTime(BJ)", "FillTime(BJ)"))
for i = 1, math.min(#res.trades, 20) do
    local tr = res.trades[i]
    local opp = (tr.side == "buy") and tr.book_ask or tr.book_bid
    print(string.format("  %-5s %-8s %-4s %3d %10.2f %10.2f %9.2f %+10.2f  %-23s  %-23s",
        tr.trade_id, tr.contract, tr.side, tr.qty, tr.price, opp or 0, tr.fee, tr.realized_pnl,
        T.format(tr.signal_ts), T.format(tr.ts_fill)))
end
