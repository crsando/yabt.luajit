--
-- webui/export_bars.lua: 复用 yabt.feed 与 sibyl.bars 合成单合约 K 线并输出 JSON
-- 确保 WebUI K 线图与回测引擎 100% 同口径（左闭右开、起点标签、连续竞价、收盘宽限、时段对齐）。
--
-- 用法：
--   luajit webui/export_bars.lua <data_dir> <contract> <period> <from_day> <to_day> [warmup_days]
--
local sibyl       = require "sibyl"
local T           = sibyl.time
local instruments = sibyl.instruments
local bars        = sibyl.bars
local feed        = require "yabt.feed"

local data_dir    = assert(arg[1], "missing data_dir")
local contract    = assert(arg[2], "missing contract")
local period      = assert(arg[3], "missing period")
local from_day    = assert(arg[4], "missing from_day")
local to_day      = assert(arg[5], "missing to_day")
local warmup_days = tonumber(arg[6]) or 0

local spec = instruments.get(contract)
local pmin = bars.parse_period(period)
local all_days = feed.scan_dir(data_dir)
if #all_days == 0 then
    io.stdout:write('{"bars":[],"error":"no .ybt files found"}\n')
    os.exit(0)
end

local days = feed.plan_days(all_days, from_day, to_day, warmup_days)
local single_set = { [spec.contract] = true }
local out = {}
local is_warmup_cur = false

-- Lightweight Charts 时间轴按 UTC 渲染；加 +8h 让图表直接显示北京时间（09:30..15:00）
local BJ_SHIFT_SEC = 8 * 3600

local agg = bars.new_aggregator({
    sessions = spec,
    periods  = { period },
    on_bar   = function(p, bar)
        local t_sec = tonumber(bar.ts_start / 1000000LL) + BJ_SHIFT_SEC
        local t_end = tonumber(bar.ts_end / 1000000LL) + BJ_SHIFT_SEC
        out[#out + 1] = string.format(
            '{"time":%d,"time_end":%d,"ts_start":"%s","ts_end":"%s","day":"%s","open":%.6g,"high":%.6g,"low":%.6g,"close":%.6g,"volume":%d,"oi":%d,"warmup":%s}',
            t_sec, t_end, T.format(bar.ts_start), T.format(bar.ts_end),
            T.format_day(bar.trading_day),
            bar.open, bar.high, bar.low, bar.close,
            tonumber(bar.volume), tonumber(bar.oi),
            is_warmup_cur and "true" or "false"
        )
    end,
})

for i = 1, #days do
    local drec = days[i]
    is_warmup_cur = drec.is_warmup
    local f = feed.open(drec.path)
    if f then
        agg:on_day_begin(drec.day)
        feed.replay_file(f, single_set, function(ts_us, entries)
            for j = 1, #entries do
                agg:on_tick(entries[j].tick)
            end
        end)
        local nxt = agg:next_close_ts()
        if nxt then
            agg:flush_at(nxt)
        end
        f:close()
    end
end

io.stdout:write('{"contract":"', spec.contract, '","period":"', period, '","period_min":', tostring(pmin), ',"bars":[', table.concat(out, ","), ']}\n')
