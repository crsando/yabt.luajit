--
-- yabt.tickfile: mmap 读取 .ybt 日文件（格式见 docs/data.md）
--
--   local f = tickfile.open(path)
--   f.nrows, f.nsymbols, f.trading_day
--   f.symbols[i]              i 从 0 开始 -> { name=, first=, count= }
--   f.ticks                   const sibyl_tick_t *，从 0 开始
--   f:close()
--
-- 只读、零拷贝：f.ticks 指向 mmap 区，f 被关闭或回收后不能再用。
-- 行结构直接复用 sibyl.ticks 的 sibyl_tick_t（64 字节，全栈唯一定义）。
--
local ffi   = require "ffi"
local ticks = require "sibyl.ticks"

pcall(ffi.cdef, [[
typedef struct {
    char     magic[4];
    uint32_t version;
    uint32_t tick_size;
    uint32_t nsymbols;
    uint64_t nrows;
    uint32_t trading_day;
    uint8_t  _reserved[36];
} yabt_header_t;

typedef struct {
    char     name[16];
    uint64_t first;
    uint64_t count;
} yabt_symbol_t;

int   open(const char *path, int flags, ...);
int   close(int fd);
long  lseek(int fd, long offset, int whence);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, long off);
int   munmap(void *addr, size_t len);
const char *strerror(int errnum);
]])

assert(ffi.sizeof("sibyl_tick_t") == 64)
assert(ffi.sizeof("yabt_header_t") == 64)
assert(ffi.sizeof("yabt_symbol_t") == 32)

local C = ffi.C
local O_RDONLY, SEEK_END, PROT_READ, MAP_PRIVATE = 0, 2, 1, 2
local MAP_FAILED = ffi.cast("void *", -1)

local File = {}
File.__index = File

function File:close()
    if self._map then
        ffi.gc(self._map, nil)
        C.munmap(self._map, self._len)
        self._map, self.ticks = nil, nil
    end
end

local M = {}

M.AUCTION        = ticks.AUCTION
M.BREAK          = ticks.BREAK
M.POST_CLOSE     = ticks.POST_CLOSE
M.NO_TRADE       = ticks.NO_TRADE
M.OUT_OF_SESSION = ticks.OUT_OF_SESSION
M.tick_t         = ticks.tick_t

function M.open(path)
    local fd = C.open(path, O_RDONLY)
    if fd < 0 then
        return nil, "cannot open " .. path .. ": " .. ffi.string(C.strerror(ffi.errno()))
    end
    local len = tonumber(C.lseek(fd, 0, SEEK_END))
    local map = C.mmap(nil, len, PROT_READ, MAP_PRIVATE, fd, 0)
    C.close(fd)
    if map == MAP_FAILED then
        return nil, "mmap failed: " .. path
    end
    map = ffi.gc(map, function(p) C.munmap(p, len) end)

    local base = ffi.cast("const uint8_t *", map)
    local h = ffi.cast("const yabt_header_t *", base)
    if ffi.string(h.magic, 4) ~= "YBT1" or h.version ~= 1 or h.tick_size ~= 64 then
        return nil, "not a v1 .ybt file: " .. path
    end
    local nsym = tonumber(h.nsymbols)
    local dir = ffi.cast("const yabt_symbol_t *", base + 64)
    local symbols = {}
    for i = 0, nsym - 1 do
        symbols[i] = {
            name = ffi.string(dir[i].name),
            first = tonumber(dir[i].first),
            count = tonumber(dir[i].count),
        }
    end
    local nrows = tonumber(h.nrows)
    if len ~= 64 + 32 * nsym + 64 * nrows then
        return nil, "truncated .ybt file: " .. path
    end
    return setmetatable({
        _map = map,
        _len = len,
        nrows = nrows,
        nsymbols = nsym,
        trading_day = tonumber(h.trading_day),
        symbols = symbols,
        ticks = ffi.cast(ticks.const_tick_ptr_t, base + 64 + 32 * nsym),
    }, File)
end

return M
