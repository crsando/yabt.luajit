--
-- 离线测试辅助：在临时目录生成合成 .ybt 文件
--
local ffi = require "ffi"
require "yabt.tickfile"

local M = {}

local function u32(v)
    return ffi.string(ffi.new("uint32_t[1]", v), 4)
end

local function u64(v)
    return ffi.string(ffi.new("uint64_t[1]", v), 8)
end

-- contracts_ticks = { { name = "IM2509", ticks = { { ts_us=..., last=..., ... }, ... } }, ... }
function M.write_ybt(path, trading_day, contracts_ticks)
    local chunks = {}
    local nsym = #contracts_ticks
    local nrows = 0
    for i = 1, nsym do
        nrows = nrows + #contracts_ticks[i].ticks
    end

    local h = "YBT1" .. u32(1) .. u32(64) .. u32(nsym) .. u64(nrows) .. u32(trading_day)
    chunks[#chunks + 1] = h .. string.rep("\0", 64 - #h)

    local offset = 0
    for i = 1, nsym do
        local c = contracts_ticks[i]
        local name = c.name
        local cnt = #c.ticks
        chunks[#chunks + 1] = name .. string.rep("\0", 16 - #name) .. u64(offset) .. u64(cnt)
        offset = offset + cnt
    end

    for i = 1, nsym do
        local ticks = contracts_ticks[i].ticks
        for j = 1, #ticks do
            local t = ticks[j]
            local row = ffi.new("sibyl_tick_t", {
                ts_us    = t.ts_us,
                last     = t.last or 0,
                bid      = t.bid or 0,
                ask      = t.ask or 0,
                turnover = t.turnover or 0,
                volume   = t.volume or 0,
                oi       = t.oi or 0,
                bid_vol  = t.bid_vol or 0,
                ask_vol  = t.ask_vol or 0,
                seq      = t.seq or (j - 1),
                sym      = i - 1,
                flags    = t.flags or 0,
            })
            chunks[#chunks + 1] = ffi.string(row, 64)
        end
    end

    local f = assert(io.open(path, "wb"))
    f:write(table.concat(chunks))
    f:close()
end

function M.mkdtemp(prefix)
    local p = os.tmpname()
    os.remove(p)
    local dir = p .. "_" .. (prefix or "yabt")
    assert(os.execute('mkdir -p "' .. dir .. '"') == 0)
    return dir
end

function M.rmrf(dir)
    os.execute('rm -rf "' .. dir .. '"')
end

function M.read_all(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
end

return M
