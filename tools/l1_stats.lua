--
-- L1 快照的统计特征：判断 Δ成交额/Δ成交量 反推成交价是否可用，以及盘口有多薄。
-- 只看每个品种当天成交量最大的合约、连续竞价时段。结果记录在 docs/data.md。
--
--   LUA_PATH='lua/?.lua;;' luajit tools/l1_stats.lua <dir-of-ybt-files>
--
local tickfile = require "yabt.tickfile"
local bit = require "bit"

local dir = assert(arg[1], "usage: l1_stats.lua <dir>")

local SPEC = { -- 乘数, 最小变动价位（2025 年）
    IF = { 300, 0.2 }, IH = { 300, 0.2 }, IC = { 200, 0.2 }, IM = { 200, 0.2 },
    T = { 10000, 0.005 }, TF = { 10000, 0.005 }, TS = { 20000, 0.002 }, TL = { 10000, 0.01 },
}
local PRODUCTS = { "IF", "IH", "IC", "IM", "T", "TF", "TS", "TL" }

local stats = {}
for _, p in ipairs(PRODUCTS) do
    stats[p] = {
        ticks = 0, traded = 0, in_prev = 0, in_cur = 0, in_either = 0, outside = 0,
        spread1 = 0, spread2 = 0, spread3 = 0, one_sided = 0, sum_bv = 0, sum_av = 0, n_book = 0,
        bv_le2 = 0, moved = 0, dv = 0,
    }
end

for path in io.popen('find "' .. dir .. '" -name "*.ybt" | sort'):lines() do
    local f = assert(tickfile.open(path))
    local active = {} -- product -> { symbol index, volume }
    for s = 0, f.nsymbols - 1 do
        local sym = f.symbols[s]
        if sym.count > 0 then
            local product = sym.name:match("^%a+")
            local v = f.ticks[sym.first + sym.count - 1].volume
            if SPEC[product] and (not active[product] or v > active[product][2]) then
                active[product] = { s, v }
            end
        end
    end
    for _, product in ipairs(PRODUCTS) do
        local a = active[product]
        if a then
            local st, mult, tick = stats[product], SPEC[product][1], SPEC[product][2]
            local sym = f.symbols[a[1]]
            local half = tick / 2
            local prev
            for i = sym.first, sym.first + sym.count - 1 do
                local t = f.ticks[i]
                if bit.band(t.flags, tickfile.OUT_OF_SESSION) == 0 and prev then
                    st.ticks = st.ticks + 1
                    if t.bid > 0 and t.ask > 0 then
                        local sp = math.floor((t.ask - t.bid) / tick + 0.5)
                        if sp <= 1 then st.spread1 = st.spread1 + 1
                        elseif sp == 2 then st.spread2 = st.spread2 + 1
                        else st.spread3 = st.spread3 + 1 end
                        st.sum_bv = st.sum_bv + t.bid_vol
                        st.sum_av = st.sum_av + t.ask_vol
                        st.n_book = st.n_book + 1
                        if t.bid_vol <= 2 then st.bv_le2 = st.bv_le2 + 1 end
                    else
                        st.one_sided = st.one_sided + 1
                    end
                    if t.bid ~= prev.bid or t.ask ~= prev.ask then st.moved = st.moved + 1 end
                    local dv = t.volume - prev.volume
                    if dv > 0 then
                        st.traded = st.traded + 1
                        st.dv = st.dv + dv
                        local vwap = (t.turnover - prev.turnover) / dv / mult
                        local in_prev = prev.bid > 0 and prev.ask > 0
                            and vwap >= prev.bid - half and vwap <= prev.ask + half
                        local in_cur = t.bid > 0 and t.ask > 0
                            and vwap >= t.bid - half and vwap <= t.ask + half
                        if in_prev then st.in_prev = st.in_prev + 1 end
                        if in_cur then st.in_cur = st.in_cur + 1 end
                        if in_prev or in_cur then st.in_either = st.in_either + 1
                        else st.outside = st.outside + 1 end
                    end
                end
                prev = t
            end
        end
    end
    f:close()
end

print("product  ticks     traded%  dv/trade  in_prev%  in_cur%  outside%  sp=1%  sp=2%  sp>=3%  1side%  avg_bv  avg_av  bv<=2%  moved%")
for _, p in ipairs(PRODUCTS) do
    local s = stats[p]
    if s.ticks > 0 then
        print(string.format("%-7s %9d %7.1f %9.1f %9.1f %8.1f %9.2f %6.1f %6.1f %7.1f %7.3f %7.1f %7.1f %7.1f %7.1f",
            p, s.ticks, 100 * s.traded / s.ticks, s.dv / math.max(1, s.traded),
            100 * s.in_prev / math.max(1, s.traded), 100 * s.in_cur / math.max(1, s.traded),
            100 * s.outside / math.max(1, s.traded),
            100 * s.spread1 / math.max(1, s.n_book), 100 * s.spread2 / math.max(1, s.n_book),
            100 * s.spread3 / math.max(1, s.n_book), 100 * s.one_sided / s.ticks,
            s.sum_bv / math.max(1, s.n_book), s.sum_av / math.max(1, s.n_book),
            100 * s.bv_le2 / math.max(1, s.n_book), 100 * s.moved / s.ticks))
    end
end
