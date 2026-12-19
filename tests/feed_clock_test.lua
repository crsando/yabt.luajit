--
-- yabt.feed / yabt.clock 离线单元测试
--
local sibyl   = require "sibyl"
local T       = sibyl.time
local feed    = require "yabt.feed"
local clock_m = require "yabt.clock"
local helper  = require "ybt_helper"

local passed = 0

local function eq(a, b, msg)
    if a ~= b then
        error(string.format("%s: expected %s, got %s", msg or "eq", tostring(b), tostring(a)), 2)
    end
end

local function test(name, fn)
    fn()
    passed = passed + 1
    print("  ok: " .. name)
end

test("feed scan_dir, plan_days, extract_day_candidates, and deterministic slices", function()
    local dir = helper.mkdtemp("feed")
    local y2025 = dir .. "/2025"
    assert(os.execute('mkdir -p "' .. y2025 .. '"') == 0)

    local d1, d2, d3 = 20250901, 20250902, 20250903
    local ts1 = T.at(d2, "09:30:00.500")
    local ts2 = T.at(d2, "09:30:01.000")

    helper.write_ybt(y2025 .. "/20250901.ybt", d1, {
        { name = "IM2509", ticks = { { ts_us = T.at(d1, "09:30:00"), last = 6100, bid = 6099.8, ask = 6100.2, oi = 120000, volume = 50000 } } },
    })
    helper.write_ybt(y2025 .. "/20250902.ybt", d2, {
        { name = "IM2512", ticks = {
            { ts_us = ts1, last = 6000, bid = 5999.8, ask = 6000.2, oi = 140000, volume = 40000 },
        } },
        { name = "IM2509", ticks = {
            { ts_us = ts1, last = 6200, bid = 6199.8, ask = 6200.2, oi = 100000, volume = 10 },
            { ts_us = ts2, last = 6201, bid = 6200.8, ask = 6201.2, oi = 115000, volume = 80000 },
        } },
        { name = "IF2509", ticks = {
            { ts_us = ts1, last = 3900, bid = 3899.8, ask = 3900.2, oi = 90000, volume = 5 },
        } },
        { name = "T2509", ticks = {
            { ts_us = ts1, last = 108.5, bid = 108.495, ask = 108.505, oi = 70000, volume = 50 },
        } },
    })
    helper.write_ybt(y2025 .. "/20250903.ybt", d3, {
        { name = "IM2509", ticks = { { ts_us = T.at(d3, "09:30:00"), last = 6250, bid = 6249.8, ask = 6250.2 } } },
    })

    local all = feed.scan_dir(dir)
    eq(#all, 3)
    eq(all[1].day, d1); eq(all[2].day, d2); eq(all[3].day, d3)

    local plan, wact, start_idx = feed.plan_days(all, "2025-09-02", "2025-09-03", 2)
    eq(wact, 1, "only 1 warmup day available before 2025-09-02")
    eq(start_idx, 1)
    eq(#plan, 3)
    eq(plan[1].is_warmup, true)
    eq(plan[2].is_warmup, false)
    eq(plan[3].is_warmup, false)

    local f = assert(feed.open(all[2].path))

    -- 验证 O(1) 提取收盘 OI/成交量候选列表，且按合约名确定性排序
    local cands = feed.extract_day_candidates(f)
    eq(#cands.IM, 2)
    eq(cands.IM[1].contract, "IM2509")
    eq(cands.IM[1].prev_oi, 115000, "uses last tick OI")
    eq(cands.IM[1].prev_volume, 80000)
    eq(cands.IM[2].contract, "IM2512")
    eq(cands.IM[2].prev_oi, 140000)

    local slices = {}
    local nticks = feed.replay_file(f, { IM2509 = true, IF2509 = true }, function(ts, entries)
        local cs = {}
        for i = 1, #entries do
            cs[i] = entries[i].contract .. "@" .. tostring(entries[i].tick.last)
        end
        slices[#slices + 1] = { ts = ts, items = table.concat(cs, ",") }
    end)
    f:close()

    eq(nticks, 3, "T2509 and IM2512 filtered out")
    eq(#slices, 2)
    eq(slices[1].ts, ts1)
    eq(slices[1].items, "IF2509@3900,IM2509@6200", "sorted deterministically by contract name")
    eq(slices[2].ts, ts2)
    eq(slices[2].items, "IM2509@6201")

    helper.rmrf(dir)
end)

test("clock priority ordering (order_cancel < order_event < bar_flush < timer), lazy cancel, and monotonic guard", function()
    local c = clock_m.new()
    local t1 = 1000LL
    local t2 = 2000LL

    c:set_timer("s1", t1, "a")
    c:set_timer("s1", t1, "b")
    c:cancel_timer("s1", "a") -- 惰性取消
    c:set_bar_flush(t2)
    c:set_bar_flush(t1)       -- 覆盖旧 bar_flush
    c:schedule(t1, "order_event", { tag = "ord1" })
    c:schedule(t1, "order_event", { tag = "fill1" })
    c:schedule(t1, "order_cancel", { order_id = "o1" })

    eq(c:peek_ts(), t1)
    local e0 = c:pop(); eq(e0.kind, "order_cancel"); eq(e0.payload.order_id, "o1")
    local e1 = c:pop(); eq(e1.kind, "order_event"); eq(e1.payload.tag, "ord1")
    local e2 = c:pop(); eq(e2.kind, "order_event"); eq(e2.payload.tag, "fill1")
    local e3 = c:pop(); eq(e3.kind, "bar_flush")
    local e4 = c:pop(); eq(e4.kind, "timer"); eq(e4.payload.tag, "b")
    eq(c:peek_ts(), nil, "canceled timer and replaced bar_flush pruned")

    -- 虚拟时钟不允许倒退
    c:set_now(t2)
    eq(c:now(), t2)
    local ok, err = pcall(function() c:set_now(t1) end)
    assert(not ok and tostring(err):find("backwards", 1, true), "clock:set_now must reject backwards time")
end)

test("R8 extract_day_candidates ignores post-close OI adjustment ticks and non-continuous-only contracts", function()
    local dir = helper.mkdtemp("feed_r8")
    local day = 20250902
    helper.write_ybt(dir .. "/20250902.ybt", day, {
        { name = "IM2509", ticks = {
            { ts_us = T.at(day, "14:59:59.500"), last = 6200, bid = 6199.8, ask = 6200.2, oi = 120000, volume = 50000, flags = 0 },
            -- 盘后持仓调整快照（flags = 2），不得覆盖连续竞价 OI
            { ts_us = T.at(day, "15:00:05.000"), last = 6200, bid = 0, ask = 0, oi = 999999, volume = 50000, flags = 2 },
        } },
        { name = "IM2512", ticks = {
            -- 全天仅集合竞价快照（flags = 1），无连续竞价快照，不应进入有效候选池
            { ts_us = T.at(day, "09:29:00.000"), last = 6000, bid = 5999.8, ask = 6000.2, oi = 888888, volume = 10, flags = 1 },
        } },
    })

    local f = assert(feed.open(dir .. "/20250902.ybt"))
    local cands = feed.extract_day_candidates(f)
    f:close()

    eq(#cands.IM, 1, "contract without continuous-session ticks excluded")
    eq(cands.IM[1].contract, "IM2509")
    eq(cands.IM[1].prev_oi, 120000, "must use last continuous-session OI, not post-close adjustment")
    eq(cands.IM[1].prev_volume, 50000)

    helper.rmrf(dir)
end)

test("feed.expand_path expands leading ~ and ~/", function()
    local home = os.getenv("HOME")
    if home and home ~= "" then
        eq(feed.expand_path("~"), home)
        eq(feed.expand_path("~/data/yabt"), home .. "/data/yabt")
    end
    eq(feed.expand_path(".cache/ticks"), ".cache/ticks")
    eq(feed.expand_path("/tmp/a~b"), "/tmp/a~b")
end)

print(string.format("feed_clock_test: %d passed", passed))
