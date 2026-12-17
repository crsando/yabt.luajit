-- yabt.tickfile 的离线测试：手工写一个小 .ybt，不依赖 ~/data。
local ffi = require "ffi"
local tickfile = require "yabt.tickfile"

local path = os.tmpname()

local function u32(v)
    local b = ffi.new("uint32_t[1]", v)
    return ffi.string(b, 4)
end

local function u64(v)
    local b = ffi.new("uint64_t[1]", v)
    return ffi.string(b, 8)
end

local function symbol(name, first, count)
    return name .. string.rep("\0", 16 - #name) .. u64(first) .. u64(count)
end

local function tick(t)
    local p = ffi.new("sibyl_tick_t", t)
    return ffi.string(p, 64)
end

local function header(nsym, nrows, day, magic, version)
    local h = (magic or "YBT1") .. u32(version or 1) .. u32(64) .. u32(nsym) .. u64(nrows) .. u32(day)
    return h .. string.rep("\0", 64 - #h)
end

local function write(s)
    local f = assert(io.open(path, "wb"))
    f:write(s)
    f:close()
end

local body = symbol("IF2509", 0, 2) .. symbol("T2509", 2, 1)
    .. tick { ts_us = 1756776600100000LL, last = 3900.2, bid = 3900.0, ask = 3900.4, turnover = 1e8,
              volume = 100, oi = 2000, bid_vol = 3, ask_vol = 4, seq = 7, sym = 0, flags = 0 }
    .. tick { ts_us = 1756776600600000LL, last = 3900.4, bid = 0, ask = 3900.6, turnover = 2e8,
              volume = 150, oi = 2001, bid_vol = 0, ask_vol = 1, seq = 8, sym = 0, flags = 0 }
    .. tick { ts_us = 1756776600100000LL, last = 108.5, bid = 108.495, ask = 108.5, turnover = 3e8,
              volume = 42, oi = 900, bid_vol = 70, ask_vol = 71, seq = 0, sym = 1, flags = tickfile.NO_TRADE }

-- 正常读取
write(header(2, 3, 20250902) .. body)
local f = assert(tickfile.open(path))
assert(f.nrows == 3 and f.nsymbols == 2 and f.trading_day == 20250902)
assert(f.symbols[0].name == "IF2509" and f.symbols[0].first == 0 and f.symbols[0].count == 2)
assert(f.symbols[1].name == "T2509" and f.symbols[1].first == 2 and f.symbols[1].count == 1)
assert(f.ticks[0].ts_us == 1756776600100000LL and f.ticks[0].last == 3900.2)
assert(f.ticks[0].bid_vol == 3 and f.ticks[0].ask_vol == 4 and f.ticks[0].seq == 7)
assert(f.ticks[1].bid == 0, "没有买一时价格是 0")
assert(f.ticks[2].ask == 108.5 and f.ticks[2].sym == 1 and f.ticks[2].flags == tickfile.NO_TRADE)
f:close()
assert(f.ticks == nil, "close 之后不能再访问 ticks")
f:close() -- 幂等

-- 各种坏文件都返回 nil, err，而不是读到垃圾
local function rejected(content, what)
    write(content)
    local r, err = tickfile.open(path)
    assert(r == nil and type(err) == "string", what)
end
rejected(header(2, 3, 20250902, "NOPE") .. body, "bad magic")
rejected(header(2, 3, 20250902, nil, 2) .. body, "unknown version")
rejected(header(2, 3, 20250902) .. body:sub(1, #body - 1), "truncated")
rejected(header(2, 4, 20250902) .. body, "nrows mismatch")

os.remove(path)

local r, err = tickfile.open(path)
assert(r == nil and err:find("cannot open"), "missing file")

print("tickfile_test ok")
