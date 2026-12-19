--
-- yabt.config: 全局配置加载（~/.yabt.luajit/config.lua）与内置默认值
--
-- 优先级：调用方显式传参 > ~/.yabt.luajit/config.lua > 内置默认
-- 配置文件为可选纯 Lua 表（与 ~/.ctp.luajit/accounts.lua 风格一致），不存在时直接走内置默认：
--   return {
--       data_dir = "~/data/yabt/ticks",
--       runs_dir = "~/data/yabt/runs",
--       save     = true,
--   }
--
local feed = require "yabt.feed"

local M = {}

M.CONFIG_PATH = "~/.yabt.luajit/config.lua"

M.DEFAULTS = {
    data_dir = "~/data/yabt/ticks",
    runs_dir = "~/data/yabt/runs",
    save     = true,
}

local _override = nil

-- 仅供离线测试隔离宿主环境使用（避免单测读写真实 ~/.yabt.luajit/config.lua 或 ~/data/yabt/runs）
function M.set_override(tbl)
    _override = tbl
end

local function file_exists(path)
    local f = io.open(path, "r")
    if f then
        f:close()
        return true
    end
    return false
end

function M.load(config_path)
    local out = {
        data_dir    = M.DEFAULTS.data_dir,
        runs_dir    = M.DEFAULTS.runs_dir,
        save        = M.DEFAULTS.save,
        config_path = nil,
    }

    local raw_path = config_path or M.CONFIG_PATH
    local path = feed.expand_path(raw_path)

    -- 未设置测试 override 或显式传入 config_path 时才读取磁盘配置
    if config_path ~= nil or _override == nil then
        if path and file_exists(path) then
            local chunk, lerr = loadfile(path)
            if not chunk then
                error("yabt.config: failed to parse " .. path .. ": " .. tostring(lerr), 2)
            end
            local ok, res = pcall(chunk)
            if not ok then
                error("yabt.config: failed to execute " .. path .. ": " .. tostring(res), 2)
            end
            if type(res) ~= "table" then
                error("yabt.config: " .. path .. " must return a table, got " .. type(res), 2)
            end
            if res.data_dir ~= nil then out.data_dir = res.data_dir end
            if res.runs_dir ~= nil then out.runs_dir = res.runs_dir end
            if res.save ~= nil then out.save = res.save == true end
            out.config_path = path
        end
    end

    if config_path == nil and type(_override) == "table" then
        if _override.data_dir ~= nil then out.data_dir = _override.data_dir end
        if _override.runs_dir ~= nil then out.runs_dir = _override.runs_dir end
        if _override.save ~= nil then out.save = _override.save == true end
    end

    return out
end

return M
