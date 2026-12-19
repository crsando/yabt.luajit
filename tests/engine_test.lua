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

-- 离线单测隔离真实宿主配置，避免污染用户的 ~/.yabt.luajit/config.lua 与 ~/data/yabt/runs
yabt.config.set_override({ save = false })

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
    function strat:on_start()
        self.inst = self:subscribe("IM2509")
        self:subscribe_bars(self.inst, "1m")
    end
    function strat:on_bar(inst)
        self:set_target(inst, 1)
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
        fees = { IM = { rate = 0 } },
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
    function strat:on_start()
        self.inst = self:subscribe("IM2509")
        self:subscribe_bars(self.inst, "1m")
        self.k = 0
    end
    function strat:on_bar(inst)
        self.k = self.k + 1
        local tgt = seq_targets[self.k]
        if tgt ~= nil then
            self:set_target(inst, tgt)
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
    function strat:on_start()
        self.inst = self:subscribe("IM2509")
        self:subscribe_bars(self.inst, "1m")
        self.n = 0
    end
    function strat:on_bar(inst)
        self.n = self.n + 1
        if self.n == 1 then
            self:set_target(inst, 3)
        elseif self.n == 2 then
            self:set_target(inst, 0)
        end
    end

    local res = yabt.run({
        strategy        = strat,
        data_dir        = dir,
        executor_params = { chase = false },
        execution       = { latency_ms = 500, slippage_ticks = 0, book_size = true },
        fees            = { IM = { rate = 0 } },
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
    local d0, d1, d2, d3 = 20250911, 20250912, 20250915, 20250916
    local dir = helper.mkdtemp("roll")

    -- Day 0 (2025-09-11, T-1 候选来源): 提供暖机首日盘前已知的 OI 候选（无未来函数）
    helper.write_ybt(dir .. "/20250911.ybt", d0, {
        { name = "IM2509", ticks = {
            make_tick(d0, "14:59:00.000", 6190, { volume = 10, oi = 140000 }),
        } },
        { name = "IM2510", ticks = {
            make_tick(d0, "14:59:00.000", 6140, { volume = 10, oi = 999999 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d0, "14:59:00.000", 5990, { volume = 10, oi = 130000 }),
        } },
    })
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
    -- Day 3 (2025-09-16, 换月日): Bot 按上日 OI 自动选出 IM2512，同时加载 IM2509 与 IM2512 真实盘口；
    --   盘中未平旧仓不提前强换，尾盘最后 15 分钟（14:45:00）由 simple_executor 自动下换月单（先平旧再开新）
    helper.write_ybt(dir .. "/20250916.ybt", d3, {
        { name = "IM2509", ticks = {
            make_tick(d3, "09:30:00.500", 6205, { bid = 6204.8, ask = 6205.2, volume = 10, oi = 110000 }),
            make_tick(d3, "14:45:00.500", 6210, { bid = 6209.8, ask = 6210.2, volume = 20, oi = 110000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d3, "09:30:00.500", 6008, { bid = 6007.8, ask = 6008.2, volume = 10, oi = 150000 }),
            make_tick(d3, "09:31:00.000", 6010, { bid = 6009.8, ask = 6010.2, volume = 20, oi = 150000 }),
            make_tick(d3, "14:45:01.000", 6010, { bid = 6009.8, ask = 6010.2, volume = 30, oi = 150000 }),
        } },
    })

    local seen_sma_day3 = {}
    local strat = sibyl.new_strategy {
        period     = "1m",
        history    = 2,
        indicators = { sma = { "sma", period = 2 } },
    }
    function strat:on_bar(inst)
        if self:trading_day() == d3 then
            seen_sma_day3[#seen_sma_day3 + 1] = self.sma[0]
        end
        if self.sma:is_ready() then
            self:set_target(inst, 1)
        end
    end

    local res = yabt.run({
        strategy       = strat,
        symbol         = "IM.main",
        data_dir       = dir,
        from           = "2025-09-15",
        to             = "2025-09-16",
        warmup_days    = 1,
        roll_rehydrate = true,
        execution      = { latency_ms = 500, slippage_ticks = 0 },
        fees           = { IM = { rate = 0 } },
    })

    -- Day2 买 IM2509 @ 6200.2；Day3 盘中不提前换月，14:45:00 触发尾盘换月单：先平 IM2509 @ 6209.8，成交确认后再开 IM2512 @ 6010.2
    eq(res.summary.warmup_days_act, 1)
    eq(res.summary.trading_days, 2)
    eq(#res.trades, 3)
    eq(res.trades[1].contract, "IM2509"); eq(res.trades[1].side, "buy");  near(res.trades[1].price, 6200.2)
    eq(res.trades[2].contract, "IM2509"); eq(res.trades[2].side, "sell"); near(res.trades[2].price, 6209.8)
    eq(res.trades[2].signal_ts, T.at(d3, "14:45:00.000"), "roll close triggers 15 min before close")
    eq(res.trades[3].contract, "IM2512"); eq(res.trades[3].side, "buy");  near(res.trades[3].price, 6010.2)
    eq(res.trades[3].signal_ts, res.trades[2].ts_fill, "new leg opens after old leg fill confirms")
    -- 关键断言：重暖机后 Day3 首根 IM2512(6008) 与前日 IM2512(6006) 的 SMA(2) == 6007，次根 == 6009，彻底无 IM2509(6200) 贴水污染！
    assert(#seen_sma_day3 >= 2)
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
        local strat = sibyl.new_strategy {
            period     = "1m",
            history    = 2,
            indicators = {
                fast = { "ema", period = 2 },
                slow = { "ema", period = 3 },
            },
        }
        function strat:on_bar(inst)
            self:set_target(inst, self.fast[0] > self.slow[0] and 1 or -1)
        end
        return sibyl.new_bot {
            strategies = { { id = "ema", strategy = strat, symbol = "IM2509" } },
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

    -- 确定性：4 个落盘文件逐字节一致，且使用 ISO 日期格式与完整复现 manifest 字段
    for _, fname in ipairs({ "manifest.json", "orders.csv", "trades.csv", "daily.csv" }) do
        local s1 = helper.read_all(out1 .. "/" .. fname)
        local s2 = helper.read_all(out2 .. "/" .. fname)
        eq(s1, s2, fname .. " byte-identical across runs")
    end
    local m1 = helper.read_all(out1 .. "/manifest.json")
    assert(m1:find('"repos":', 1, true), "manifest includes repos")
    assert(m1:find('"fingerprint":', 1, true), "manifest includes data fingerprint")
    assert(m1:find('"strategies":', 1, true), "manifest includes strategies")
    assert(m1:find('"executor":', 1, true), "manifest includes executor")
    assert(m1:find('"execution":', 1, true), "manifest includes execution")
    assert(m1:find('"fees":', 1, true), "manifest includes fees")
    assert(m1:find('"roll_rehydrate":', 1, true), "manifest includes roll_rehydrate")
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

-- 7. R1 回归：缺 T-1 候选时严禁偷看首日收盘选约（覆盖零暖机、有暖机、显式 initial_contracts）
test("R1 no first-day lookahead when T-1 candidates are missing", function()
    local d1, d2 = 20250902, 20250903

    local function build_dir(im2509_oi)
        local dir = helper.mkdtemp("r1")
        helper.write_ybt(dir .. "/20250902.ybt", d1, {
            { name = "IM2509", ticks = {
                make_tick(d1, "09:30:30.000", 6200, { volume = 10, oi = im2509_oi }),
                make_tick(d1, "09:31:00.000", 6205, { volume = 20, oi = im2509_oi }),
                make_tick(d1, "09:31:00.500", 6205, { volume = 25, oi = im2509_oi }),
            } },
            { name = "IM2512", ticks = {
                make_tick(d1, "09:30:30.000", 6000, { volume = 10, oi = 200 }),
                make_tick(d1, "09:31:00.000", 6005, { volume = 20, oi = 200 }),
                make_tick(d1, "09:31:00.500", 6005, { volume = 25, oi = 200 }),
            } },
        })
        helper.write_ybt(dir .. "/20250903.ybt", d2, {
            { name = "IM2509", ticks = {
                make_tick(d2, "09:30:30.000", 6210, { volume = 10, oi = 100 }),
                make_tick(d2, "09:31:00.000", 6215, { volume = 20, oi = 100 }),
                make_tick(d2, "09:31:00.500", 6215, { volume = 25, oi = 100 }),
                make_tick(d2, "14:45:00.500", 6215, { volume = 30, oi = 100 }),
            } },
            { name = "IM2512", ticks = {
                make_tick(d2, "09:30:30.000", 6010, { volume = 10, oi = 300 }),
                make_tick(d2, "09:31:00.000", 6015, { volume = 20, oi = 300 }),
                make_tick(d2, "09:31:00.500", 6015, { volume = 25, oi = 300 }),
                make_tick(d2, "14:45:01.000", 6015, { volume = 30, oi = 300 }),
            } },
        })
        return dir
    end

    local function make_strat()
        local s = sibyl.new_strategy()
        function s:on_start()
            self.inst = self:subscribe("IM.main")
            self:subscribe_bars(self.inst, "1m")
        end
        function s:on_bar(inst)
            self:set_target(inst, 1)
        end
        return s
    end

    local dir_low  = build_dir(100) -- IM2512 收盘 OI 更高
    local dir_high = build_dir(300) -- IM2509 收盘 OI 更高

    -- 7a. 零暖机且无 initial_contracts：首日仅采集候选并跳过，次日按首日收盘 OI 选约
    local r_low = yabt.run({
        strategy = make_strat(), data_dir = dir_low,
        from = "2025-09-02", to = "2025-09-03", warmup_days = 0,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees = { IM = { rate = 0 } },
    })
    local r_high = yabt.run({
        strategy = make_strat(), data_dir = dir_high,
        from = "2025-09-02", to = "2025-09-03", warmup_days = 0,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees = { IM = { rate = 0 } },
    })
    eq(#r_low.summary.skipped_days, 1)
    eq(r_low.summary.skipped_days[1].day, d1)
    eq(r_low.summary.skipped_days[1].reason, "no_prev_candidates")
    eq(r_low.summary.from_day, d2)
    eq(r_low.summary.trading_days, 1)
    eq(#r_low.trades, 1);  eq(r_low.trades[1].trading_day, d2);  eq(r_low.trades[1].contract, "IM2512")
    eq(#r_high.trades, 1); eq(r_high.trades[1].trading_day, d2); eq(r_high.trades[1].contract, "IM2509")

    -- 7b. 有暖机但 start_idx == 1：暖机首日同样跳过（不偷看收盘 OI 污染暖机指标）
    local r_warm = yabt.run({
        strategy = make_strat(), data_dir = dir_low,
        from = "2025-09-03", to = "2025-09-03", warmup_days = 1,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees = { IM = { rate = 0 } },
    })
    eq(r_warm.summary.warmup_days_act, 0, "day1 skipped as bootstrap rather than lookahead warmup")
    eq(#r_warm.summary.skipped_days, 1)
    eq(r_warm.summary.skipped_days[1].day, d1)
    eq(#r_warm.trades, 1); eq(r_warm.trades[1].contract, "IM2512")

    -- 7c. 显式提供盘前 initial_contracts：改变首日收盘 OI 不影响首日绑定与成交，次日允许换月
    local r_init_low = yabt.run({
        strategy = make_strat(), data_dir = dir_low,
        from = "2025-09-02", to = "2025-09-03", warmup_days = 0,
        initial_contracts = { ["IM.main"] = "IM2509" },
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees = { IM = { rate = 0 } },
    })
    local r_init_high = yabt.run({
        strategy = make_strat(), data_dir = dir_high,
        from = "2025-09-02", to = "2025-09-03", warmup_days = 0,
        initial_contracts = { ["IM.main"] = "IM2509" },
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees = { IM = { rate = 0 } },
    })
    eq(#r_init_low.summary.skipped_days, 0)
    eq(r_init_low.trades[1].trading_day, d1);  eq(r_init_low.trades[1].contract, "IM2509")
    eq(r_init_high.trades[1].trading_day, d1); eq(r_init_high.trades[1].contract, "IM2509")
    -- 次日 r_init_low 按首日收盘 OI 换月（先平 IM2509，再在 IM2512 收线后开多），r_init_high 继续持有 IM2509
    eq(#r_init_low.trades, 3)
    eq(r_init_low.trades[2].trading_day, d2); eq(r_init_low.trades[2].contract, "IM2509"); eq(r_init_low.trades[2].side, "sell")
    eq(r_init_low.trades[3].trading_day, d2); eq(r_init_low.trades[3].contract, "IM2512"); eq(r_init_low.trades[3].side, "buy")
    eq(#r_init_high.trades, 1)

    helper.rmrf(dir_low)
    helper.rmrf(dir_high)
end)

-- 8. R2 回归：成交价不得覆盖市场盯市价（末条快照成交、延迟成交回报、缺失市价标记）
test("R2 mark-to-market price stays isolated from fill price across last tick and delayed fills", function()
    local day = 20250902
    local dir = helper.mkdtemp("r2")

    -- 8a. 末条快照以 ask=6000.2 成交，市场 last=6000.0，无后续行情时浮亏必须为 -40（权益 999,960）
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6000.0, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6000.0, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6000.0, { bid = 5999.8, ask = 6000.2, volume = 25 }),
        } },
    })

    local equity_on_fill = nil
    local strat = sibyl.new_strategy()
    function strat:on_start()
        self.inst = self:subscribe("IM2509")
        self:subscribe_bars(self.inst, "1m")
    end
    function strat:on_bar(inst)
        self:set_target(inst, 1)
    end
    local exec = sibyl.new_executor({ template = "simple_executor" })
    function exec:on_fill(fill)
        equity_on_fill = self:get_account().equity
    end

    local res = yabt.run({
        bot             = sibyl.new_bot { strategy = strat, executor = exec },
        data_dir        = dir,
        initial_capital = 1000000,
        execution       = { latency_ms = 500, slippage_ticks = 0 },
        fees            = { IM = { rate = 0 } },
    })
    near(equity_on_fill, 999960, 1e-6, "equity immediately after fill uses market last=6000")
    near(res.summary.final_equity, 999960, 1e-6, "EOD equity without next tick still 999960")
    eq(res.summary.valuation_status, "ok")

    -- 8b. 延迟回报到达前行情已涨到 6005.0，晚到的 fill(6000.2) 不得把市价覆盖回 6000.2
    local dir2 = helper.mkdtemp("r2_delay")
    helper.write_ybt(dir2 .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6000.0, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6000.0, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6000.0, { bid = 5999.8, ask = 6000.2, volume = 25 }), -- 成交于此
            make_tick(day, "09:31:00.800", 6005.0, { bid = 6004.8, ask = 6005.2, volume = 30 }), -- 回报未到前行至 6005
        } },
    })
    local equity_on_delayed_fill = nil
    local exec2 = sibyl.new_executor({ template = "simple_executor" })
    function exec2:on_fill(fill)
        equity_on_delayed_fill = self:get_account().equity
    end
    local res2 = yabt.run({
        bot             = sibyl.new_bot { strategy = strat, executor = exec2 },
        data_dir        = dir2,
        initial_capital = 1000000,
        execution       = { latency_ms = 500, response_latency_ms = 500, slippage_ticks = 0 },
        fees            = { IM = { rate = 0 } },
    })
    -- (6005.0 - 6000.2) * 1 * 200 = +960 -> 1,000,960
    near(equity_on_delayed_fill, 1000960, 1e-6, "delayed fill must not overwrite newer mark price 6005")
    near(res2.summary.final_equity, 1000960, 1e-6)

    -- 8c. Portfolio 缺失有效市价时显式标记 missing_mark
    local port_m = require "yabt.portfolio"
    local p = port_m.new({ initial_capital = 1000000, fees = { IM = { rate = 0 } } })
    p:on_fill({ trade_id = "T1", order_id = "O1", contract = "IM2509", side = "buy", qty = 1, price = 6000.2 }, day)
    local snap = p:account_snapshot()
    eq(snap.valuation_status, "missing_mark")

    helper.rmrf(dir)
    helper.rmrf(dir2)
end)

-- 9. R3 回归：撤单独立时钟到达与成交竞争（早于快照撤单、晚于成交撤单、同刻竞争、半成撤余、无后续行情撤单）
test("R3 cancel arrival beats later tick, handles same-ts race, partial cancel, and quiet book", function()
    local day = 20250902

    local function run_cancel_case(ticks, opts)
        local dir = helper.mkdtemp("r3")
        helper.write_ybt(dir .. "/20250902.ybt", day, { { name = "IM2509", ticks = ticks } })
        local strat = sibyl.new_strategy()
        function strat:on_start()
            self:subscribe("IM2509", { ticks = true })
        end
        local exec = sibyl.new_executor()
        function exec:on_tick(contract, tick)
            self.n = (self.n or 0) + 1
            if self.n == 1 then
                self.oid = self:buy(contract, opts.qty or 1, { tif = "GFD", limit = opts.limit or 6000 })
            elseif opts.cancel_on_tick and self.n == opts.cancel_on_tick then
                self:cancel(self.oid)
            end
        end
        local res = yabt.run({
            bot       = sibyl.new_bot { strategy = strat, executor = exec },
            data_dir  = dir,
            execution = { latency_ms = opts.latency_ms or 1, slippage_ticks = 0, book_size = opts.book_size == true },
            fees      = { IM = { rate = 0 } },
        })
        helper.rmrf(dir)
        return res
    end

    -- 9a. 报告复现路径：t=0 发买单(1ms 到), t=2ms ask=6001 未成, t=3ms 发撤单(4ms 到), t=5ms ask=6000 -> 必须 canceled 0 成交
    local r1 = run_cancel_case({
        make_tick(day, "09:30:00.000", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.002", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.003", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.005", 6000, { ask = 6000, bid = 5999 }),
    }, { cancel_on_tick = 3, latency_ms = 1 })
    eq(#r1.trades, 0, "cancel arrived at 4ms must beat 5ms tick")
    eq(r1.orders[1].status, "canceled")
    eq(r1.orders[1].reason, "user_cancel")

    -- 9b. 撤单晚于成交：t=0 发单(1ms 到), t=2ms ask=6000 已成, t=3ms 发撤单 -> filled
    local r2 = run_cancel_case({
        make_tick(day, "09:30:00.000", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.002", 6000, { ask = 6000, bid = 5999 }),
        make_tick(day, "09:30:00.003", 6000, { ask = 6000, bid = 5999 }),
    }, { cancel_on_tick = 3, latency_ms = 1 })
    eq(#r2.trades, 1)
    eq(r2.orders[1].status, "filled")

    -- 9c. 同刻竞争：t=3ms 发撤单(4ms 到)，t=4ms 同时来 ask=6000 -> 按 execution-model.md 先撮合
    local r3 = run_cancel_case({
        make_tick(day, "09:30:00.000", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.002", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.003", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.004", 6000, { ask = 6000, bid = 5999 }),
    }, { cancel_on_tick = 3, latency_ms = 1 })
    eq(#r3.trades, 1, "same-timestamp race lets tick match first")
    eq(r3.orders[1].status, "filled")

    -- 9d. 部分成交后撤余：买 3 手 book_size=true，t=2ms 成 1 手，t=3ms 发撤单(4ms 到)，t=5ms 又有量 -> 只成 1 手且 user_cancel
    local r4 = run_cancel_case({
        make_tick(day, "09:30:00.000", 6001, { ask = 6001, bid = 6000, ask_vol = 5 }),
        make_tick(day, "09:30:00.002", 6000, { ask = 6000, bid = 5999, ask_vol = 1 }),
        make_tick(day, "09:30:00.003", 6001, { ask = 6001, bid = 6000, ask_vol = 5 }),
        make_tick(day, "09:30:00.005", 6000, { ask = 6000, bid = 5999, ask_vol = 5 }),
    }, { qty = 3, cancel_on_tick = 3, latency_ms = 1, book_size = true })
    eq(#r4.trades, 1)
    eq(r4.trades[1].qty, 1)
    eq(r4.orders[1].status, "canceled")
    eq(r4.orders[1].filled_qty, 1)
    eq(r4.orders[1].reason, "user_cancel")

    -- 9e. 撤单到达后再无任何行情快照：必须以 user_cancel 撤单，不能拖成 day_end
    local r5 = run_cancel_case({
        make_tick(day, "09:30:00.000", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.002", 6001, { ask = 6001, bid = 6000 }),
        make_tick(day, "09:30:00.003", 6001, { ask = 6001, bid = 6000 }),
    }, { cancel_on_tick = 3, latency_ms = 1 })
    eq(#r5.trades, 0)
    eq(r5.orders[1].status, "canceled")
    eq(r5.orders[1].reason, "user_cancel")
end)

-- 10. R4 回归：全生命周期回调时间严格单调且与宿主同步（含首日日初、盘后定时器、延迟回报、换月重暖机）
test("R4 callback timestamps stay monotonic and synced across day_begin, roll rehydrate, timers, and EOD", function()
    local d1, d2 = 20250915, 20250916
    local dir = helper.mkdtemp("r4")

    helper.write_ybt(dir .. "/20250915.ybt", d1, {
        { name = "IM2509", ticks = {
            make_tick(d1, "09:30:30.000", 6200, { volume = 10, oi = 100000 }),
            make_tick(d1, "09:31:00.000", 6205, { volume = 20, oi = 100000 }),
            make_tick(d1, "14:59:59.500", 6210, { volume = 30, oi = 100000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d1, "09:30:30.000", 6000, { volume = 10, oi = 200000 }),
            make_tick(d1, "14:59:59.500", 6010, { volume = 20, oi = 200000 }),
        } },
    })
    helper.write_ybt(dir .. "/20250916.ybt", d2, {
        { name = "IM2509", ticks = {
            make_tick(d2, "09:30:00.500", 6215, { volume = 10, oi = 90000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d2, "09:30:00.500", 6015, { volume = 10, oi = 250000 }),
        } },
    })

    local trace = {}
    local function rec(tag, ts)
        trace[#trace + 1] = { tag = tag, ts = ts }
    end

    local strat = sibyl.new_strategy()
    function strat:on_start()
        self.inst = self:subscribe("IM.main")
        self:subscribe_bars(self.inst, "1m")
    end
    function strat:on_day_begin(day)
        rec("strat:day_begin:" .. tostring(day), self:now())
        if day == d1 then
            -- 设置一个晚于末条行情(14:59:59.500)的盘后定时器(15:05:00)
            self:set_timer(T.at(d1, "15:05:00.000"), "after_close", { absolute = true })
        end
    end
    function strat:on_bar(inst)
        rec("strat:bar", self:now())
        if self:trading_day() == d1 then
            self:set_target(inst, 1)
        end
    end
    function strat:on_timer(tag)
        rec("strat:timer:" .. tag, self:now())
    end
    function strat:on_roll(old_c, new_c)
        rec("strat:roll", self:now())
    end
    function strat:on_day_end(day)
        rec("strat:day_end:" .. tostring(day), self:now())
    end

    local exec = sibyl.new_executor({ template = "simple_executor" })
    function exec:on_order(order)
        rec("exec:order:" .. order.status, self:now())
    end
    function exec:on_fill(fill)
        rec("exec:fill", self:now())
    end

    local res = yabt.run({
        bot               = sibyl.new_bot { strategy = strat, executor = exec },
        data_dir          = dir,
        from              = "2025-09-15",
        to                = "2025-09-16",
        warmup_days       = 1,
        initial_contracts = { ["IM.main"] = "IM2509" },
        roll_rehydrate    = true,
        execution         = { latency_ms = 500, response_latency_ms = 2000, slippage_ticks = 0 },
        fees              = { IM = { rate = 0 } },
    })
    assert(#res.trades >= 1)

    -- 校验：首日日初不为 0、换月重暖机后 d2 日初为 d2 零点、盘后定时器后日终不倒退、全序列单调不减
    eq(trace[1].tag, "strat:day_begin:" .. tostring(d1))
    eq(trace[1].ts, T.day_base_us(d1), "Day 1 on_day_begin must receive host day_start_ts, not 0")

    local saw_after_close = false
    local saw_d1_eod = false
    local saw_d2_begin = false
    for i = 1, #trace do
        if i > 1 then
            assert(trace[i].ts >= trace[i - 1].ts,
                string.format("timestamp moved backwards: %s (%s) -> %s (%s)",
                    trace[i - 1].tag, tostring(trace[i - 1].ts), trace[i].tag, tostring(trace[i].ts)))
        end
        if trace[i].tag == "strat:timer:after_close" then
            saw_after_close = true
            eq(trace[i].ts, T.at(d1, "15:05:00.000"))
        elseif trace[i].tag == "strat:day_end:" .. tostring(d1) then
            saw_d1_eod = true
            assert(trace[i].ts >= T.at(d1, "15:05:00.000"), "EOD must not jump backwards before post-close timer")
        elseif trace[i].tag == "strat:day_begin:" .. tostring(d2) then
            saw_d2_begin = true
            eq(trace[i].ts, T.day_base_us(d2), "Day 2 on_day_begin after roll rehydrate must be d2 day_base_us")
        end
    end
    assert(saw_after_close and saw_d1_eod and saw_d2_begin)

    helper.rmrf(dir)
end)

-- 11. R7 回归：缺失或空品种费率必须报错，显式零费率/全局费率/default 规则可正常通过
test("R7 missing or empty fee rule raises error while explicit zero-fee succeeds", function()
    local day = 20250902
    local dir = helper.mkdtemp("r7")
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6205, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6205, { volume = 25 }),
        } },
    })

    local function make_strat()
        local s = sibyl.new_strategy()
        function s:on_start()
            self.inst = self:subscribe("IM2509")
            self:subscribe_bars(self.inst, "1m")
        end
        function s:on_bar(inst)
            self:set_target(inst, 1)
        end
        return s
    end

    raises(function()
        yabt.run({ strategy = make_strat(), data_dir = dir, execution = { latency_ms = 500 } })
    end, "missing fee rule for product 'IM'")

    raises(function()
        yabt.run({
            strategy = make_strat(), data_dir = dir,
            execution = { latency_ms = 500 },
            fees = { IF = { per_lot = 10 } },
        })
    end, "missing fee rule for product 'IM'")

    raises(function()
        yabt.run({
            strategy = make_strat(), data_dir = dir,
            execution = { latency_ms = 500 },
            fees = { IM = {} },
        })
    end, "empty fee rule for product 'IM'")

    for _, fee_cfg in ipairs({
        { IM = { rate = 0 } },
        { default = { per_lot = 0 } },
        { rate = 0 },
    }) do
        local res = yabt.run({
            strategy = make_strat(), data_dir = dir,
            execution = { latency_ms = 500, slippage_ticks = 0 },
            fees = fee_cfg,
        })
        eq(#res.trades, 1)
        near(res.summary.total_fees, 0)
    end

    helper.rmrf(dir)
end)

-- 12. R5 回归：可控持续追踪（封板不轰炸柜台、解封补单、等待期间目标归零不重开、换月旧腿受阻不扩敞口）
test("R5 target chasing handles limit-lock backoff, target reset cancellation, and roll close-first exposure cap", function()
    -- 12a. 封跌停期间不轰炸柜台，解封后在重试窗口内自动补平
    do
        local day = 20250902
        local dir = helper.mkdtemp("r5a")
        helper.write_ybt(dir .. "/20250902.ybt", day, {
            { name = "IM2509", ticks = {
                make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
                make_tick(day, "09:31:00.000", 6200, { volume = 20 }), -- bar1 收线 -> 买 1 手
                make_tick(day, "09:31:00.500", 6200, { bid = 6199.8, ask = 6200.2, volume = 25 }),
                -- bar2 收线 -> 平仓 1 手，但 09:32:00 ~ 09:32:12 持续封跌停（bid == 0）
                make_tick(day, "09:32:00.000", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 30 }),
                make_tick(day, "09:32:00.500", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 35 }),
                make_tick(day, "09:32:06.000", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 40 }),
                make_tick(day, "09:32:11.000", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 45 }),
                -- 09:32:15 解封（bid 恢复），下一次探测(09:32:15.500) 自动发单并在 09:32:16.000 成交
                make_tick(day, "09:32:15.000", 5610, { bid = 5609.8, ask = 5610.2, bid_vol = 5, volume = 50 }),
                make_tick(day, "09:32:16.000", 5610, { bid = 5609.8, ask = 5610.2, bid_vol = 5, volume = 55 }),
            } },
        })
        local strat = sibyl.new_strategy()
        function strat:on_start()
            self.inst = self:subscribe("IM2509")
            self:subscribe_bars(self.inst, "1m")
            self.n = 0
        end
        function strat:on_bar(inst)
            self.n = self.n + 1
            if self.n == 1 then
                self:set_target(inst, 1)
            elseif self.n == 2 then
                self:set_target(inst, 0)
            end
        end
        local res = yabt.run({
            strategy        = strat,
            data_dir        = dir,
            executor_params = { chase = true, limit_retry_delay_ms = 5000 },
            execution       = { latency_ms = 500, slippage_ticks = 0 },
            fees            = { IM = { rate = 0 } },
        })
        -- 订单总数应为 3（买 1 成交、封板探针卖 1 撤单、解封后卖 1 成交），封板期间绝不轰炸柜台
        eq(#res.orders, 3, "no order spam during limit-down lock")
        eq(#res.trades, 2, "unfilled close completes once limit-down opens")
        eq(res.trades[2].side, "sell")
        near(res.trades[2].price, 5609.8)
        helper.rmrf(dir)
    end

    -- 12b. 等待重试期间目标归零，旧重试不得再开仓
    do
        local day = 20250902
        local dir = helper.mkdtemp("r5b")
        helper.write_ybt(dir .. "/20250902.ybt", day, {
            { name = "IM2509", ticks = {
                make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
                -- bar1 收线 -> 买 1 手，但 09:31:00.500 封涨停(ask == 0) 被撤，排期 09:31:05.500 重试
                make_tick(day, "09:31:00.000", 6800, { bid = 6800, ask = 0, ask_vol = 0, volume = 20 }),
                make_tick(day, "09:31:00.500", 6800, { bid = 6800, ask = 0, ask_vol = 0, volume = 25 }),
                -- 09:31:02.000 盘口恢复且策略通过 tick 把目标归零 -> 必须取消旧重试，后续不得再开仓
                make_tick(day, "09:31:02.000", 6790, { bid = 6789.8, ask = 6790.2, volume = 30 }),
                make_tick(day, "09:31:06.000", 6790, { bid = 6789.8, ask = 6790.2, volume = 35 }),
                make_tick(day, "09:31:07.000", 6790, { bid = 6789.8, ask = 6790.2, volume = 40 }),
            } },
        })
        local strat = sibyl.new_strategy()
        function strat:on_start()
            self.inst = self:subscribe("IM2509", { ticks = true })
            self:subscribe_bars(self.inst, "1m")
            self.armed = false
        end
        function strat:on_bar(inst)
            if not self.armed then
                self.armed = true
                self:set_target(inst, 1)
            end
        end
        function strat:on_tick(inst, tick)
            if self.armed and tick.ts_us >= T.at(day, "09:31:02.000") then
                self:set_target(inst, 0)
            end
        end
        local res = yabt.run({
            strategy        = strat,
            data_dir        = dir,
            executor_params = { chase = true, limit_retry_delay_ms = 5000 },
            execution       = { latency_ms = 500, slippage_ticks = 0 },
            fees            = { IM = { rate = 0 } },
        })
        eq(#res.orders, 1, "canceled retry must not place a new order after target reset to 0")
        eq(#res.trades, 0)
        helper.rmrf(dir)
    end

    -- 12c. 换月双腿（尾盘 15 分钟换月单）：旧腿持多 2 手且封跌停平不掉，新腿严控敞口不开仓；旧腿解封分批平仓后新腿按已平手数逐步开仓
    do
        local d1, d2 = 20250915, 20250916
        local dir = helper.mkdtemp("r5c")
        helper.write_ybt(dir .. "/20250915.ybt", d1, {
            { name = "IM2509", ticks = {
                make_tick(d1, "09:30:30.000", 6200, { volume = 10, oi = 100000 }),
                make_tick(d1, "09:31:00.000", 6200, { volume = 20, oi = 100000 }),
                make_tick(d1, "09:31:00.500", 6200, { bid = 6199.8, ask = 6200.2, volume = 25, oi = 100000 }),
            } },
            { name = "IM2512", ticks = {
                make_tick(d1, "09:30:30.000", 6000, { volume = 10, oi = 200000 }),
            } },
        })
        helper.write_ybt(dir .. "/20250916.ybt", d2, {
            { name = "IM2509", ticks = {
                -- 14:45:00.000 触发尾盘换月单；14:45:00.500 旧腿封跌停（bid=0），平旧单被撤，新腿不得在旧腿未平时先开仓
                make_tick(d2, "14:45:00.500", 5600, { bid = 0, ask = 5600, bid_vol = 0, volume = 10, oi = 90000 }),
                -- 14:45:05.000 旧腿解封但买一只有 1 手 -> 14:45:05.500 探测重试发单，14:45:06.000 成交平旧 1 手
                make_tick(d2, "14:45:05.000", 5610, { bid = 5609.8, ask = 5610.2, bid_vol = 1, volume = 15, oi = 90000 }),
                make_tick(d2, "14:45:06.000", 5610, { bid = 5609.8, ask = 5610.2, bid_vol = 1, volume = 20, oi = 90000 }),
                -- 14:45:07.500 剩余 1 手旧腿重试发单并成交
                make_tick(d2, "14:45:07.500", 5612, { bid = 5611.8, ask = 5612.2, bid_vol = 5, volume = 25, oi = 90000 }),
            } },
            { name = "IM2512", ticks = {
                make_tick(d2, "14:45:00.500", 6000, { bid = 5999.8, ask = 6000.2, ask_vol = 5, volume = 10, oi = 250000 }),
                make_tick(d2, "14:45:06.500", 6002, { bid = 6001.8, ask = 6002.2, ask_vol = 5, volume = 15, oi = 250000 }),
                make_tick(d2, "14:45:08.000", 6004, { bid = 6003.8, ask = 6004.2, ask_vol = 5, volume = 20, oi = 250000 }),
            } },
        })
        local strat = sibyl.new_strategy {
            period = "1m",
        }
        function strat:on_bar(inst)
            if self:trading_day() == d1 then
                self:set_target(inst, 2)
            end
        end
        local res = yabt.run({
            strategy          = strat,
            symbol            = "IM.main",
            data_dir          = dir,
            from              = "2025-09-15",
            to                = "2025-09-16",
            warmup_days       = 0,
            initial_contracts = { ["IM.main"] = "IM2509" },
            roll_rehydrate    = false,
            executor_params   = {
                chase                = true,
                roll_close_first     = true,
                limit_retry_delay_ms = 5000,
                retry_delays_ms      = { 1000 },
            },
            execution         = { latency_ms = 500, slippage_ticks = 0, book_size = true },
            fees              = { IM = { rate = 0 } },
        })
        -- 校验：净敞口全程不超过 2 手；先平旧腿 1 手 -> 新腿开 1 手 -> 再平旧腿 1 手 -> 新腿开 1 手
        eq(#res.trades, 5)
        eq(res.trades[1].contract, "IM2509"); eq(res.trades[1].side, "buy");  eq(res.trades[1].qty, 2)
        eq(res.trades[2].contract, "IM2509"); eq(res.trades[2].side, "sell"); eq(res.trades[2].qty, 1)
        eq(res.trades[3].contract, "IM2512"); eq(res.trades[3].side, "buy");  eq(res.trades[3].qty, 1)
        eq(res.trades[4].contract, "IM2509"); eq(res.trades[4].side, "sell"); eq(res.trades[4].qty, 1)
        eq(res.trades[5].contract, "IM2512"); eq(res.trades[5].side, "buy");  eq(res.trades[5].qty, 1)
        helper.rmrf(dir)
    end

    -- 12d. 日终 day_end 撤单不得在当日盘后继续重试并偷渡隔夜，应由次日 on_day_begin 统一追单
    do
        local d1, d2 = 20250902, 20250903
        local dir = helper.mkdtemp("r5d")
        helper.write_ybt(dir .. "/20250902.ybt", d1, {
            { name = "IM2509", ticks = {
                make_tick(d1, "14:59:30.000", 6200, { volume = 10 }),
                -- 15:00:00.500 超过收盘宽限前推一条盘后快照（flags=2），触发 15:00 bar 兜底收线但无后续连续竞价盘口
                make_tick(d1, "15:25:00.000", 6200, { flags = 2, volume = 10 }),
            } },
        })
        helper.write_ybt(dir .. "/20250903.ybt", d2, {
            { name = "IM2509", ticks = {
                make_tick(d2, "09:30:00.500", 6210, { bid = 6209.8, ask = 6210.2, volume = 10 }),
            } },
        })
        local strat = sibyl.new_strategy()
        function strat:on_start()
            self.inst = self:subscribe("IM2509")
            self:subscribe_bars(self.inst, "1m")
        end
        function strat:on_bar(inst)
            if self:trading_day() == d1 then
                self:set_target(inst, 1)
            end
        end
        local res = yabt.run({
            strategy        = strat,
            data_dir        = dir,
            from            = "2025-09-02",
            to              = "2025-09-03",
            warmup_days     = 0,
            executor_params = { chase = true },
            execution       = { latency_ms = 500, slippage_ticks = 0 },
            fees            = { IM = { rate = 0 } },
        })
        -- 订单 1 在 d1 收盘被 day_end 撤单；订单 2 必须由 d2 on_day_begin(00:00:00) 发出并在 d2 开盘成交
        eq(#res.orders, 2)
        eq(res.orders[1].status, "canceled")
        eq(res.orders[1].reason, "day_end")
        eq(res.orders[2].status, "filled")
        eq(res.orders[2].signal_ts, T.day_base_us(d2), "chase order after day_end must be submitted on next day_begin, not post-close")
        eq(#res.trades, 1)
        eq(res.trades[1].trading_day, d2)
        helper.rmrf(dir)
    end
end)

-- 13. R8 回归：换月先重暖机再回调 on_roll（策略可按新合约指标迁移自定义状态），且不改写同 Bot 其他标的历史
test("R8 roll rehydrates before on_roll and isolates sibling instruments in same Bot", function()
    local d0, d1, d2 = 20250912, 20250915, 20250916
    local dir = helper.mkdtemp("r8_iso")

    helper.write_ybt(dir .. "/20250912.ybt", d0, {
        { name = "IM2509", ticks = {
            make_tick(d0, "09:30:30.000", 6200, { volume = 10, oi = 140000 }),
            make_tick(d0, "09:31:30.000", 6210, { volume = 20, oi = 140000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d0, "09:30:30.000", 6000, { volume = 10, oi = 130000 }),
            make_tick(d0, "09:31:30.000", 6002, { volume = 20, oi = 130000 }),
        } },
        { name = "IF2509", ticks = {
            make_tick(d0, "09:30:30.000", 3900, { volume = 10, oi = 100000 }),
            make_tick(d0, "09:31:30.000", 3910, { volume = 20, oi = 100000 }),
        } },
    })
    helper.write_ybt(dir .. "/20250915.ybt", d1, {
        { name = "IM2509", ticks = {
            make_tick(d1, "09:30:30.000", 6220, { volume = 10, oi = 110000 }),
            make_tick(d1, "09:31:00.000", 6220, { volume = 20, oi = 110000 }),
            make_tick(d1, "09:31:00.500", 6220, { volume = 25, oi = 110000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d1, "09:30:30.000", 6004, { volume = 10, oi = 150000 }),
            make_tick(d1, "09:31:30.000", 6006, { volume = 20, oi = 150000 }),
        } },
        { name = "IF2509", ticks = {
            make_tick(d1, "09:30:30.000", 3920, { volume = 10, oi = 100000 }),
            make_tick(d1, "09:31:30.000", 3930, { volume = 20, oi = 100000 }),
        } },
    })
    helper.write_ybt(dir .. "/20250916.ybt", d2, {
        { name = "IM2509", ticks = {
            make_tick(d2, "09:30:00.500", 6230, { volume = 10, oi = 90000 }),
        } },
        { name = "IM2512", ticks = {
            make_tick(d2, "09:30:00.500", 6008, { volume = 10, oi = 160000 }),
            make_tick(d2, "09:31:00.000", 6010, { volume = 20, oi = 160000 }),
        } },
        { name = "IF2509", ticks = {
            make_tick(d2, "09:30:30.000", 3940, { volume = 10, oi = 100000 }),
        } },
    })

    local sma_in_on_roll = nil
    local if_len_in_on_roll = nil
    local if_sma_in_on_roll = nil
    local trailing_stop = nil

    local strat = sibyl.new_strategy()
    function strat:on_start()
        self.im     = self:subscribe("IM.main")
        self.if_c   = self:subscribe("IF2509")
        self.im_b1m = self:subscribe_bars(self.im, "1m", { history = 4 })
        self.if_b1m = self:subscribe_bars(self.if_c, "1m", { history = 4 })
        self.im_sma = self.im_b1m:indicator { "sma", period = 2 }
        self.if_sma = self.if_b1m:indicator { "sma", period = 2 }
    end
    function strat:on_bar(inst)
        if inst == self.im and self:trading_day() == d1 then
            trailing_stop = 6180
            self:set_target(inst, 1)
        end
    end
    function strat:on_roll(old_c, new_c)
        sma_in_on_roll    = self.im_sma[0]
        if_len_in_on_roll = self.if_b1m:len()
        if_sma_in_on_roll = self.if_sma[0]
        -- 策略可直接基于新合约重暖机后的指标迁移自定义移动止损
        trailing_stop = sma_in_on_roll - 20
    end

    local res = yabt.run({
        strategy          = strat,
        data_dir          = dir,
        from              = "2025-09-15",
        to                = "2025-09-16",
        warmup_days       = 1,
        initial_contracts = { ["IM.main"] = "IM2509" },
        roll_rehydrate    = true,
        execution         = { latency_ms = 500, slippage_ticks = 0 },
        fees              = { IM = { rate = 0 }, IF = { rate = 0 } },
    })
    assert(#res.trades >= 1)
    -- d1 重暖机 IM2512 两根 bar(6004, 6006) -> SMA(2) = 6005
    near(sma_in_on_roll, 6005.0, 1e-6, "on_roll sees rehydrated new-contract SMA")
    near(trailing_stop, 5985.0, 1e-6, "strategy custom state migrated from rehydrated indicator")
    -- 同 Bot 里的 IF2509 历史保持原样（d0 2 根 + d1 2 根 = 4 根，末两根 3920/3930 -> SMA=3925）
    eq(if_len_in_on_roll, 4, "sibling IF2509 BarSeries untouched by IM.main rehydrate")
    near(if_sma_in_on_roll, 3925.0, 1e-6, "sibling IF2509 SMA untouched")

    helper.rmrf(dir)
end)

-- 14. yabt.format_summary 摘要与成交表格式化
test("format_summary renders equity, PnL, and trades table", function()
    local day = 20250902
    local dir = helper.mkdtemp("summary")
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6205, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6205, { bid = 6204.8, ask = 6205.2, volume = 25 }),
        } },
    })

    local strat = sibyl.new_strategy { name = "sum_s" }
    function strat:on_start()
        self.inst = self:subscribe("IM2509")
        self:subscribe_bars(self.inst, "1m")
    end
    function strat:on_bar(inst)
        self:set_target(inst, 1)
    end

    local res = yabt.run {
        bot       = sibyl.new_bot { name = "sum_bot", strategy = strat },
        data_dir  = dir,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees      = { IM = { rate = 0 } },
    }
    local text = yabt.format_summary(res)
    assert(text:find("sum_bot | 2025-09-02 .. 2025-09-02", 1, true), "header missing")
    assert(text:find("Orders / Trades : 1 / 1", 1, true), "counts missing")
    assert(text:find("T-1", 1, true) and text:find("6205.20", 1, true), "trade row missing")

    local brief = yabt.format_summary(res, { max_trades = 0 })
    assert(not brief:find("Trades (showing", 1, true), "max_trades=0 must hide trade table")

    helper.rmrf(dir)
end)

-- 15. 全局配置加载与默认数据源解析
test("config.load merges user config, falls back to defaults, and validates errors", function()
    local dir = helper.mkdtemp("cfg")

    -- 不存在的配置文件回退内置默认
    local def = yabt.config.load(dir .. "/nonexistent.lua")
    eq(def.data_dir, "~/data/yabt/ticks")
    eq(def.runs_dir, "~/data/yabt/runs")
    eq(def.save, true)
    eq(def.config_path, nil)

    -- 合法配置文件覆盖指定项，未写项继承默认
    local ok_path = dir .. "/config.lua"
    local f = assert(io.open(ok_path, "w"))
    f:write('return { data_dir = "' .. dir .. '/ticks", save = false }\n')
    f:close()
    local loaded = yabt.config.load(ok_path)
    eq(loaded.data_dir, dir .. "/ticks")
    eq(loaded.runs_dir, "~/data/yabt/runs")
    eq(loaded.save, false)
    eq(loaded.config_path, ok_path)

    -- 返回非 table 报错
    local bad_path = dir .. "/bad.lua"
    local bf = assert(io.open(bad_path, "w"))
    bf:write('return 123\n')
    bf:close()
    raises(function()
        yabt.config.load(bad_path)
    end, "must return a table")

    -- 缺省 data_dir 走全局配置且无数据时给出明确路径提示
    yabt.config.set_override({ data_dir = dir .. "/empty_ticks", save = false })
    local strat = sibyl.new_strategy { name = "cfg_s" }
    function strat:on_start()
        self.inst = self:subscribe("IM2509")
        self:subscribe_bars(self.inst, "1m")
    end
    raises(function()
        yabt.run {
            bot  = sibyl.new_bot { strategy = strat },
            fees = { IM = { rate = 0 } },
        }
    end, "empty_ticks")
    yabt.config.set_override({ save = false })

    helper.rmrf(dir)
end)

-- 16. 默认 runs_dir 自动落盘、latest 软链、index.jsonl 试验台账与确定性
test("default runs_dir auto-save writes deterministic artifacts, latest symlink, and index.jsonl", function()
    local day = 20250902
    local dir = helper.mkdtemp("autosave")
    local ticks_dir = dir .. "/ticks"
    local runs_dir  = dir .. "/runs"
    assert(os.execute('mkdir -p "' .. ticks_dir .. '"') == 0)

    helper.write_ybt(ticks_dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            make_tick(day, "09:30:30.000", 6200, { volume = 10 }),
            make_tick(day, "09:31:00.000", 6205, { volume = 20 }),
            make_tick(day, "09:31:00.500", 6205, { bid = 6204.8, ask = 6205.2, volume = 25 }),
        } },
    })

    local function make_bot()
        local strat = sibyl.new_strategy { name = "auto_s" }
        function strat:on_start()
            self.inst = self:subscribe("IM2509")
            self:subscribe_bars(self.inst, "1m")
        end
        function strat:on_bar(inst)
            self:set_target(inst, 1)
        end
        return sibyl.new_bot { name = "auto_bot", strategy = strat }
    end

    -- 16a. 连续两次自动落盘：目录名自动避撞、4 产物逐字节一致、latest 更新、index.jsonl 追加 2 行
    local r1 = yabt.run {
        bot       = make_bot(),
        data_dir  = ticks_dir,
        runs_dir  = runs_dir,
        save      = true,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees      = { IM = { rate = 0 } },
    }
    local r2 = yabt.run {
        bot       = make_bot(),
        data_dir  = ticks_dir,
        runs_dir  = runs_dir,
        save      = true,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees      = { IM = { rate = 0 } },
    }

    assert(r1.out_dir and r2.out_dir and r1.out_dir ~= r2.out_dir, "consecutive runs must not overwrite each other")
    eq(r2.latest_path, runs_dir .. "/latest")

    -- 两目录下 4 份核心产物必须逐字节一致（墙钟时间绝不渗入产物内容）
    for _, fname in ipairs({ "manifest.json", "orders.csv", "trades.csv", "daily.csv" }) do
        local a = assert(io.open(r1.out_dir .. "/" .. fname, "rb")):read("*a")
        local b = assert(io.open(r2.out_dir .. "/" .. fname, "rb")):read("*a")
        eq(a, b, "auto-saved " .. fname .. " must be byte-identical across runs")
    end

    -- latest 软链可读且指向最新一次运行的产物
    local latest_manifest = assert(io.open(runs_dir .. "/latest/manifest.json", "rb")):read("*a")
    local r2_manifest     = assert(io.open(r2.out_dir .. "/manifest.json", "rb")):read("*a")
    eq(latest_manifest, r2_manifest, "latest symlink must resolve to latest run")

    -- index.jsonl 记录了两次运行
    local idx_lines = {}
    for line in io.lines(runs_dir .. "/index.jsonl") do
        idx_lines[#idx_lines + 1] = line
    end
    eq(#idx_lines, 2, "index.jsonl must append one entry per auto-saved run")
    assert(idx_lines[1]:find('"bot_id":"auto_bot"', 1, true), "index line missing bot_id")
    assert(idx_lines[2]:find('"run_id":', 1, true), "index line missing run_id")

    -- 16b. out_dir = false / save = false 禁用落盘
    local r3 = yabt.run {
        bot       = make_bot(),
        data_dir  = ticks_dir,
        runs_dir  = runs_dir,
        out_dir   = false,
        save      = true,
        execution = { latency_ms = 500, slippage_ticks = 0 },
        fees      = { IM = { rate = 0 } },
    }
    eq(r3.out_dir, nil, "out_dir=false must disable saving")
    local idx_count_after = 0
    for _ in io.lines(runs_dir .. "/index.jsonl") do idx_count_after = idx_count_after + 1 end
    eq(idx_count_after, 2, "out_dir=false must not append to index.jsonl")

    helper.rmrf(dir)
end)

print(string.format("engine_test: %d passed", passed))
