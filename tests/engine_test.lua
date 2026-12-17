--
-- yabt.engine / yabt.sim.broker / yabt.portfolio / yabt.runner 端到端离线测试
--
-- 覆盖 M2 全部验收标准：
--   1. latency_ms <= 0 启动报错；信号快照绝不成交（严格延迟）
--   2. 手工小账本：成交价（含滑点）、手续费、已实现/浮盈、权益人工逐笔核对 + trades 独立重建
--   3. 封板（bid==0）不成交、非连续竞价时段不成交、book_size=true 盘口量限制
--   4. 自动暖机 + 主连 IM.main 换月日双腿真实盘口撮合 + BarSeries 跨换月连续
--   5. 无未来函数：截断在 T 时刻，T 之前的委托与成交逐字段一致
--   6. 确定性双跑：两次 runner 落盘产物（manifest/orders/trades/daily）逐字节一致
--
local sibyl  = require "sibyl"
local T      = sibyl.time
local yabt   = require "yabt"
local helper = require "ybt_helper"

local passed = 0

local function eq(a, b, msg)
    if a ~= b then
        error(string.format("%s: expected %s, got %s", msg or "eq", tostring(b), tostring(a)), 2)
    end
end

local function near(a, b, eps, msg)
    eps = eps or 1e-6
    if a == nil or b == nil or math.abs(a - b) > eps then
        error(string.format("%s: expected %.6f, got %s", msg or "near", b or -1, tostring(a)), 2)
    end
end

local function raises(fn, substr)
    local ok, err = pcall(fn)
    if ok then
        error("expected error, did not raise", 2)
    end
    if substr and not tostring(err):find(substr, 1, true) then
        error(string.format("error %q did not match %q", tostring(err), substr), 2)
    end
end

local function test(name, fn)
    fn()
    passed = passed + 1
    print("  ok: " .. name)
end

local function make_tick(day, hms, px, opts)
    opts = opts or {}
    local spread = opts.spread or 0.2
    local bid = opts.bid ~= nil and opts.bid or (px - spread)
    local ask = opts.ask ~= nil and opts.ask or (px + spread)
    local vol = opts.volume or 10
    return {
        ts_us    = T.at(day, hms),
        last     = px,
        bid      = bid,
        ask      = ask,
        bid_vol  = opts.bid_vol or 5,
        ask_vol  = opts.ask_vol or 5,
        volume   = vol,
        turnover = px * vol * 200,
        oi       = opts.oi or 1000,
        flags    = opts.flags or 0,
    }
end

-- 1. latency_ms <= 0 启动报错 & 信号快照绝不成交
test("latency_ms <= 0 rejected and signal snapshot never fills", function()
    local day = 20250902
    local dir = helper.mkdtemp("lat")
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6205, { volume = 20 }), -- 关闭 09:30 1m bar，触发买信号
            make_tick(day, "09:31:00.200", 6206, { volume = 25 }), -- 才过 200ms < 500ms，不能成交
            make_tick(day, "09:31:00.500", 6210, { volume = 30 }), -- 正好 500ms，必须在此成交！
        } },
    })

    local strat = sibyl.new_strategy()
    function strat:on_start(ctx)
        self.inst = ctx:subscribe("IM2509")
        ctx:bars(self.inst, "1m")
    end
    function strat:on_bar(ctx, inst)
        ctx:set_target(inst, 1)
    end
    local mybot = sibyl.new_bot { strategy = strat }

    raises(function()
        yabt.run({ bot = mybot, data_dir = dir, execution = { latency_ms = 0 } })
    end, "latency_ms must be > 0")

    raises(function()
        yabt.run({ bot = mybot, data_dir = dir, execution = { latency_ms = -100 } })
    end, "latency_ms must be > 0")

    local res = yabt.run({
        bot = mybot, data_dir = dir,
        execution = { latency_ms = 500, slippage_ticks = 1 },
    })
    eq(#res.trades, 1)
    eq(res.trades[1].signal_ts, T.at(day, "09:31:00.000"))
    eq(res.trades[1].arrive_ts, T.at(day, "09:31:00.500"))
    eq(res.trades[1].ts_fill,   T.at(day, "09:31:00.500"))
    -- 09:31:00.500 时 ask = 6210.2，+ 1 tick (0.2) = 6210.4
    near(res.trades[1].price, 6210.4)

    helper.rmrf(dir)
end)

-- 2. 手工小账本：开仓、加仓、部分平仓、反手、收盘盯市 + 从 trades 独立重建权益
test("manual ledger matches hand-calculated PnL, fees, slippage, and independent rebuild", function()
    local day = 20250902
    local dir = helper.mkdtemp("ledger")
    -- IM 乘数 = 200, tick_size = 0.2, slippage_ticks = 1 (0.2), per_lot = 25
    -- 09:31:00 bar1 收线 -> target +1 -> 09:31:00.500 买1 @ ask(6000.2)+0.2 = 6000.4, fee=25
    -- 09:32:00 bar2 收线 -> target +2 -> 09:32:00.500 买1 @ ask(6010.2)+0.2 = 6010.4, fee=25  (avg=6005.4)
    -- 09:33:00 bar3 收线 -> target -1 -> 09:33:00.500 卖3 @ bid(6020.0)-0.2 = 6019.8, fee=75
    --   平多2手 rpnl = (6019.8 - 6005.4) * 2 * 200 = 14.4 * 400 = +5760
    --   剩空1手 avg = 6019.8
    -- 收盘最后价 6015.0:
    --   空1手 upnl = (6015.0 - 6019.8) * (-1) * 200 = +960
    --   总费用 = 25 + 25 + 75 = 125
    --   最终权益 = 1,000,000 + 5760 + 960 - 125 = 1,006,595
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6000.0, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6000.0, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6000.0, { bid = 5999.8, ask = 6000.2, volume = 25 }),
            make_tick(day, "09:32:00.000", 6010.0, { volume = 35 }),
            make_tick(day, "09:32:00.500", 6010.0, { bid = 6009.8, ask = 6010.2, volume = 40 }),
            make_tick(day, "09:33:00.000", 6020.0, { volume = 50 }),
            make_tick(day, "09:33:00.500", 6020.0, { bid = 6020.0, ask = 6020.4, volume = 55 }),
            make_tick(day, "09:34:00.000", 6015.0, { volume = 60 }),
        } },
    })

    local seq_targets = { 1, 2, -1 }
    local strat = sibyl.new_strategy()
    function strat:on_start(ctx)
        self.inst = ctx:subscribe("IM2509")
        ctx:bars(self.inst, "1m")
        self.k = 0
    end
    function strat:on_bar(ctx, inst)
        self.k = self.k + 1
        local tgt = seq_targets[self.k]
        if tgt ~= nil then
            ctx:set_target(inst, tgt)
        end
    end

    local res = yabt.run({
        strategy        = strat,
        data_dir        = dir,
        initial_capital = 1000000,
        execution       = { latency_ms = 500, slippage_ticks = 1 },
        fees            = { IM = { per_lot = 25 } },
    })

    eq(#res.trades, 3)
    near(res.trades[1].price, 6000.4)
    near(res.trades[2].price, 6010.4)
    near(res.trades[3].price, 6019.8)
    near(res.summary.realized_pnl,   5760)
    near(res.summary.unrealized_pnl, 960)
    near(res.summary.total_fees,     125)
    near(res.summary.final_equity,   1006595)

    -- 独立现金流公式从 trades 重建权益（完全不复用 Portfolio 逻辑）
    local cash = 1000000
    local net_qty = 0
    for i = 1, #res.trades do
        local tr = res.trades[i]
        local dq = tr.side == "buy" and tr.qty or -tr.qty
        cash = cash - dq * tr.price * 200 - tr.fee
        net_qty = net_qty + dq
    end
    local rebuilt_eq = cash + net_qty * 6015.0 * 200
    near(rebuilt_eq, res.summary.final_equity, 1e-6, "independent trade-stream equity rebuild")

    helper.rmrf(dir)
end)

-- 3. 封跌停(bid==0)绝不成交 + 非连续竞价不成交 + book_size=true 盘口量限制
test("limit-down empty book, out-of-session ticks, and book_size cap", function()
    local day = 20250902
    local dir = helper.mkdtemp("edge")
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            -- 09:29:00 集合竞价(flags=1)：不触发撮合
            make_tick(day, "09:29:00.000", 6200, { flags = 1, volume = 5 }),
            make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
            -- 09:31:00 bar1 关闭 -> 策略发出买 3 手（book_size=true，但盘口只有 2 手）
            make_tick(day, "09:31:00.000", 6200, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6200, { bid = 6199.8, ask = 6200.2, ask_vol = 2, volume = 25 }),
            -- 09:32:00 bar2 关闭 -> 策略发出平仓 2 手，但 09:32:00.500 封跌停(bid=0)！绝不能成交
            make_tick(day, "09:32:00.000", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 30 }),
            make_tick(day, "09:32:00.500", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 35 }),
        } },
    })

    local strat = sibyl.new_strategy()
    function strat:on_start(ctx)
        self.inst = ctx:subscribe("IM2509")
        ctx:bars(self.inst, "1m")
        self.n = 0
    end
    function strat:on_bar(ctx, inst)
        self.n = self.n + 1
        if self.n == 1 then
            ctx:set_target(inst, 3)
        elseif self.n == 2 then
            ctx:set_target(inst, 0)
        end
    end

    local res = yabt.run({
        strategy  = strat,
        data_dir  = dir,
        execution = { latency_ms = 500, slippage_ticks = 0, book_size = true },
    })

    -- 第 1 单买 3 手受 ask_vol=2 限制只成 2 手（余 1 手 IOC 撤）；第 2 单封跌停 bid==0 撤单 0 成交
    eq(#res.trades, 1, "only first buy filled")
    eq(res.trades[1].qty, 2, "capped by ask_vol=2")
    eq(#res.orders, 2)
    eq(res.orders[1].status, "canceled")
    eq(res.orders[1].filled_qty, 2)
    eq(res.orders[2].status, "canceled")
    eq(res.orders[2].reason, "no_opponent_quote")

    helper.rmrf(dir)
end)

-- 4. 暖机 + IM.main 由 Bot:select_contract 按 OI/major 自动换月 + 双腿撮合 + 新合约自身历史重暖机（零贴水假跳空）
test("warmup + Bot OI/major roll executes both legs and rehydrates new contract without basis gap", function()
    local d1, d2, d3 = 20250912, 20250915, 20250916
    local dir = helper.mkdtemp("roll")

    -- Day 1 (2025-09-12, 暖机): IM2509 OI 领先（135k > 133k），同时含 IM2512 自身历史（贴水 200 点在 6000 附近）
    helper.write_ybt(dir .. "/20250912.ybt", d1, {
        { name = "IM2509", ticks = {
            make_tick(d1, "09:30:30.000", 6200, { volume = 10, oi = 135000 }),
            make_tick(d1, "09:31:30.000", 6210, { volume = 20, oi = 135000 }),
            make_tick(d1, "09:32:00.000", 6220, { volume = 30, oi = 135000 }),
        } },
        { name = "IM2510", ticks = {
            -- 非季月即使 OI 更高也应被 IM.roll.major={3,6,9,12} 忽略
            make_tick(d1, "09:30:30.000", 6150, { volume = 10, oi = 999999 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d1, "09:30:30.000", 6000, { volume = 10, oi = 133000 }),
            make_tick(d1, "09:31:30.000", 6002, { volume = 20, oi = 133000 }),
        } },
    })
    -- Day 2 (2025-09-15, 正式运行): T-1 OI 仍为 IM2509，当日收盘时 IM2512 OI 反超（140k > 116k）
    helper.write_ybt(dir .. "/20250915.ybt", d2, {
        { name = "IM2509", ticks = {
            make_tick(d2, "09:30:30.000", 6200, { volume = 10, oi = 116000 }),
            make_tick(d2, "09:31:00.000", 6200, { volume = 20, oi = 116000 }),
            make_tick(d2, "09:31:00.500", 6200, { bid = 6199.8, ask = 6200.2, volume = 25, oi = 116000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d2, "09:30:30.000", 6004, { volume = 10, oi = 140000 }),
            make_tick(d2, "09:31:30.000", 6006, { volume = 20, oi = 140000 }),
        } },
    })
    -- Day 3 (2025-09-16, 换月日): Bot 按上日 OI 自动选出 IM2512，同时加载 IM2509 与 IM2512 真实盘口
    helper.write_ybt(dir .. "/20250916.ybt", d3, {
        { name = "IM2509", ticks = {
            make_tick(d3, "09:30:00.500", 6210, { bid = 6209.8, ask = 6210.2, volume = 10, oi = 110000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d3, "09:30:00.500", 6008, { bid = 6007.8, ask = 6008.2, volume = 10, oi = 150000 }),
            make_tick(d3, "09:31:00.000", 6010, { bid = 6009.8, ask = 6010.2, volume = 20, oi = 150000 }),
        } },
    })

    local seen_sma_day3 = {}
    local strat = sibyl.new_strategy()
    function strat:on_start(ctx)
        self.inst = ctx:subscribe("IM.main")
        self.b1m  = ctx:bars(self.inst, "1m", { history = 2 })
        self.sma  = self.b1m:indicator { "sma", period = 2 }
    end
    function strat:on_bar(ctx, inst)
        if ctx:trading_day() == d3 then
            seen_sma_day3[#seen_sma_day3 + 1] = self.sma[0]
        end
        if self.sma:is_ready() then
            ctx:set_target(inst, 1)
        end
    end
    function strat:on_roll(ctx, old_c, new_c)
        return "roll"
    end

    local res = yabt.run({
        strategy       = strat,
        data_dir       = dir,
        from           = "2025-09-15",
        to             = "2025-09-16",
        warmup_days    = 1,
        roll_rehydrate = true,
        execution      = { latency_ms = 500, slippage_ticks = 0 },
    })

    -- Day2 买 IM2509 @ 6200.2；Day3 Bot 自动按 OI 选 IM2512，平 IM2509 @ 6209.8 + 开 IM2512 @ 6008.2
    eq(res.summary.warmup_days_act, 1)
    eq(res.summary.trading_days, 2)
    eq(#res.trades, 3)
    eq(res.trades[1].contract, "IM2509"); eq(res.trades[1].side, "buy");  near(res.trades[1].price, 6200.2)
    eq(res.trades[2].contract, "IM2509"); eq(res.trades[2].side, "sell"); near(res.trades[2].price, 6209.8)
    eq(res.trades[3].contract, "IM2512"); eq(res.trades[3].side, "buy");  near(res.trades[3].price, 6008.2)
    -- 关键断言：重暖机后 Day3 首根 IM2512(6008) 与前日 IM2512(6006) 的 SMA(2) == 6007，次根 == 6009，彻底无 IM2509(6200) 贴水污染！
    eq(#seen_sma_day3, 2)
    near(seen_sma_day3[1], 6007.0, 1e-6, "rehydrated first Day3 SMA uses IM2512 own history without basis jump")
    near(seen_sma_day3[2], 6009.0, 1e-6, "second Day3 SMA")

    helper.rmrf(dir)
end)

-- 5 & 6. 无未来函数截断测试 + 确定性双跑落盘逐字节一致
test("no-lookahead truncation and byte-identical determinism across two runs", function()
    local d1, d2 = 20250902, 20250903
    local dir_full  = helper.mkdtemp("full")
    local dir_trunc = helper.mkdtemp("trunc")
    local out1      = helper.mkdtemp("out1")
    local out2      = helper.mkdtemp("out2")

    local d1_ticks = {
        make_tick(d1, "09:30:30.000", 6200, { volume = 10 }),
        make_tick(d1, "09:31:00.000", 6205, { volume = 20 }),
        make_tick(d1, "09:31:00.500", 6205, { volume = 25 }),
        make_tick(d1, "09:32:00.000", 6212, { volume = 35 }),
        make_tick(d1, "09:32:00.500", 6212, { volume = 40 }),
        make_tick(d1, "09:33:00.000", 6220, { volume = 50 }),
        make_tick(d1, "09:33:00.500", 6220, { volume = 55 }),
        make_tick(d1, "09:34:00.000", 6180, { volume = 65 }),
        make_tick(d1, "09:34:00.500", 6180, { volume = 70 }),
    }
    local d2_ticks = {
        make_tick(d2, "09:30:30.000", 6180, { volume = 10 }),
        make_tick(d2, "09:31:00.000", 6220, { volume = 20 }),
        make_tick(d2, "09:31:00.500", 6220, { volume = 25 }),
    }

    helper.write_ybt(dir_full .. "/20250902.ybt", d1, { { name = "IM2509", ticks = d1_ticks } })
    helper.write_ybt(dir_full .. "/20250903.ybt", d2, { { name = "IM2509", ticks = d2_ticks } })
    -- 截断版只有 Day 1
    helper.write_ybt(dir_trunc .. "/20250902.ybt", d1, { { name = "IM2509", ticks = d1_ticks } })

    local function make_bot()
        local strat = sibyl.new_strategy()
        function strat:on_start(ctx)
            self.inst = ctx:subscribe("IM2509")
            self.b1m  = ctx:bars(self.inst, "1m", { history = 2 })
            self.fast = self.b1m:indicator { "ema", period = 2 }
            self.slow = self.b1m:indicator { "ema", period = 3 }
        end
        function strat:on_bar(ctx, inst)
            if self.fast[0] == nil or self.slow[0] == nil then return end
            ctx:set_target(inst, self.fast[0] > self.slow[0] and 1 or -1)
        end
        return sibyl.new_bot {
            strategies = { { id = "ema", strategy = strat } },
        }
    end

    local r1 = yabt.run({
        bot = make_bot(), data_dir = dir_full, from = "2025-09-02", to = "2025-09-03",
        warmup_days = 0, execution = { latency_ms = 500, slippage_ticks = 1 },
        fees = { IM = { rate = 0.000023 } }, out_dir = out1,
    })
    local r2 = yabt.run({
        bot = make_bot(), data_dir = dir_full, from = "2025-09-02", to = "2025-09-03",
        warmup_days = 0, execution = { latency_ms = 500, slippage_ticks = 1 },
        fees = { IM = { rate = 0.000023 } }, out_dir = out2,
    })
    local r_trunc = yabt.run({
        bot = make_bot(), data_dir = dir_trunc, from = "2025-09-02", to = "2025-09-02",
        warmup_days = 0, execution = { latency_ms = 500, slippage_ticks = 1 },
        fees = { IM = { rate = 0.000023 } },
    })

    -- 确定性：4 个落盘文件逐字节一致，且使用 ISO 日期格式
    for _, fname in ipairs({ "manifest.json", "orders.csv", "trades.csv", "daily.csv" }) do
        local s1 = helper.read_all(out1 .. "/" .. fname)
        local s2 = helper.read_all(out2 .. "/" .. fname)
        eq(s1, s2, fname .. " byte-identical across runs")
    end
    assert(helper.read_all(out1 .. "/daily.csv"):find("2025-09-02,", 1, true), "ISO date in daily.csv")
    assert(helper.read_all(out1 .. "/trades.csv"):find("2025-09-02 09:3", 1, true), "Beijing timestamp in trades.csv")

    -- 无未来函数：Day 1 截断运行的所有成交与完整 2 日运行中 Day 1 的成交逐字段一致
    assert(#r_trunc.trades > 0, "must have Day 1 trades")
    local d1_full_trades = {}
    for i = 1, #r1.trades do
        if r1.trades[i].trading_day == d1 then
            d1_full_trades[#d1_full_trades + 1] = r1.trades[i]
        end
    end
    eq(#r_trunc.trades, #d1_full_trades, "Day 1 trade count unchanged by Day 2 data")
    for i = 1, #r_trunc.trades do
        eq(r_trunc.trades[i].trade_id, d1_full_trades[i].trade_id)
        eq(r_trunc.trades[i].side,     d1_full_trades[i].side)
        eq(r_trunc.trades[i].qty,      d1_full_trades[i].qty)
        eq(r_trunc.trades[i].price,    d1_full_trades[i].price)
        eq(r_trunc.trades[i].ts_fill,  d1_full_trades[i].ts_fill)
    end

    helper.rmrf(dir_full)
    helper.rmrf(dir_trunc)
    helper.rmrf(out1)
    helper.rmrf(out2)
end)

print(string.format("engine_test: %d passed", passed))
