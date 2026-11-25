-- ═══════════════════════════════════════════════════════════════
-- shared.libs — 运行时库发现（让 agent 实时知道有什么可用）
--
-- 为什么需要（2026-11-25，用户指出）：
--   OpenOS 自带 26 个 `/lib/*.lua` 库 + `robot.lua`，全部可 `require`。
--   但 `lua` op 只注入了 `os`/`computer`/`component`/`robot` ——
--   **agent 不知道还有 sides/colors/text/serialization/thread/... 可用**。
--
--   写死清单不行：用户随时可能装新库（`/home/lib/`、`/usr/lib/`），
--   或者 GTNH fork 加了新组件库。必须**运行时扫描**。
--
-- 依据（repos/opencomputers 源码实证）：
--   `loot/openos/lib/package.lua:5` 定义 package.path：
--     /lib/?.lua;/usr/lib/?.lua;/home/lib/?.lua;./?.lua;
--     /lib/?/init.lua;/usr/lib/?/init.lua;/home/lib/?/init.lua;./?/init.lua
--   即 4 个目录 × 2 种形式（`X.lua` 和 `X/init.lua`）。
--
--   组件库在 `/lib/component/<name>/lib/<name>.lua`（如 robot），
--   由 OpenOS 的组件安装机制写入，不在 package.path 里 —— 需单独扫。
--
-- 部署形态：由 scripts/build_modem.py 内联进 host 单文件产物。
-- ═══════════════════════════════════════════════════════════════

local M = {}

-- filesystem 模块只 require 一次（每次 require 都有 package.loaded 查表开销，
-- 而 scan() 会调用它 4+ 次）。
local FS = nil
local function get_fs()
  if FS then return FS end
  local ok, fs = pcall(require, "filesystem")
  if ok and fs then FS = fs end
  return FS
end

-- package.path 里的目录（去掉 ?.lua / ?/init.lua 后缀）。
-- 结果缓存：package.path 在运行时几乎不变，每次 scan 重新解析是浪费。
local _path_dirs_cache = nil
local function path_dirs()
  if _path_dirs_cache then return _path_dirs_cache end
  local dirs = {}
  local seen = {}
  local p = package and package.path or ""
  for entry in p:gmatch("[^;]+") do
    -- 去掉 ?.lua 或 ?/init.lua
    local dir = entry:match("^(.-)%?%.lua$") or entry:match("^(.-)%?/init%.lua$")
    if dir and dir ~= "" and not seen[dir] then
      seen[dir] = true
      dirs[#dirs + 1] = dir
    end
  end
  _path_dirs_cache = dirs
  return dirs
end

-- 列出某目录下的 .lua 文件（不含子目录）
local function list_lua(dir)
  local out = {}
  local fs = get_fs()
  if not fs then return out end
  local ok_e, exists = pcall(fs.exists, dir)
  if not ok_e or not exists then return out end
  local ok_l, iter = pcall(fs.list, dir)
  if not ok_l or not iter then return out end
  for name in iter do
    local mod = name:match("^(.+)%.lua$")
    if mod then out[#out + 1] = mod end
  end
  return out
end

-- 列出某目录下的子目录（用于 X/init.lua 形式）
local function list_subdirs(dir)
  local out = {}
  local fs = get_fs()
  if not fs then return out end
  local ok_e, exists = pcall(fs.exists, dir)
  if not ok_e or not exists then return out end
  local ok_l, iter = pcall(fs.list, dir)
  if not ok_l or not iter then return out end
  for name in iter do
    local sub = dir .. "/" .. name
    local ok_d, isdir = pcall(fs.isDirectory, sub)
    if ok_d and isdir then
      -- 有 init.lua 才算模块
      local ok_i, has_init = pcall(fs.exists, sub .. "/init.lua")
      if ok_i and has_init then out[#out + 1] = name end
    end
  end
  return out
end

-- 扫描所有可 require 的模块。
--
-- 返回 { {name=..., path=..., kind=...}, ... }
--   kind = "lib"       （/lib/X.lua 等）
--        = "component" （/lib/component/<name>/lib/<name>.lua）
--
-- 注意：只**列出**，不 require —— require 会执行模块顶层代码，
-- 有些库有副作用（如 rc 会读配置）。agent 需要时自己 require。
function M.scan()
  local found = {}
  local seen = {}

  -- 按 name 去重：同名模块只保留第一个（package.path 顺序即 require 的
  -- 查找顺序，第一个就是 require 会加载的那个）。
  -- 注意：组件库（kind="component"）在 package.path 之后扫描，
  -- 若同名普通库已存在，组件库会被跳过 —— 这与 require 的实际行为一致
  -- （package.path 优先），故不是 bug。
  local function add(name, path, kind)
    if seen[name] then return end
    seen[name] = true
    found[#found + 1] = { name = name, path = path, kind = kind }
  end

  -- 1. package.path 里的普通库
  for _, dir in ipairs(path_dirs()) do
    for _, mod in ipairs(list_lua(dir)) do
      add(mod, dir .. "/" .. mod .. ".lua", "lib")
    end
    for _, mod in ipairs(list_subdirs(dir)) do
      add(mod, dir .. "/" .. mod .. "/init.lua", "lib")
    end
  end

  -- 2. 组件库：/lib/component/<name>/lib/<name>.lua
  --    （OpenOS 的组件安装机制写在这里，不在 package.path）
  local comp_root = "/lib/component"
  local fs = get_fs()
  if fs then
    local ok_e, exists = pcall(fs.exists, comp_root)
    if ok_e and exists then
      local ok_l, iter = pcall(fs.list, comp_root)
      if ok_l and iter then
        for comp_name in iter do
          local lib_path = comp_root .. "/" .. comp_name .. "/lib/" .. comp_name .. ".lua"
          local ok_p, has = pcall(fs.exists, lib_path)
          if ok_p and has then
            add(comp_name, lib_path, "component")
          end
        end
      end
    end
  end

  table.sort(found, function(a, b) return a.name < b.name end)
  return found
end

-- 只返回名字列表（更省内存，适合 1MB 机器）
function M.names()
  local out = {}
  for _, item in ipairs(M.scan()) do
    out[#out + 1] = item.name
  end
  return out
end

-- 查某个模块是否可用（不 require，只查文件存在）
function M.has(name)
  if type(name) ~= "string" or name == "" then return false end

  -- 优先用 OC 正式 API `package.searchpath`（lib/package.lua:25-45）：
  -- 它按 package.path 查找，自动处理 os.getenv("PWD") 相对路径。
  -- 比手写遍历少 15 行，且与 require 的实际行为一致。
  local ok_pkg, pkg = pcall(require, "package")
  if ok_pkg and pkg and pkg.searchpath then
    local ok_sp, found = pcall(pkg.searchpath, name, pkg.path or "")
    if ok_sp and found then return true, found end
  end

  -- 回退：手写遍历（package.searchpath 不可用时）
  local fs = get_fs()
  if fs then
    for _, dir in ipairs(path_dirs()) do
      for _, cand in ipairs({ dir .. "/" .. name .. ".lua",
                              dir .. "/" .. name .. "/init.lua" }) do
        local ok_e, exists = pcall(fs.exists, cand)
        if ok_e and exists then return true, cand end
      end
    end
  end

  -- 组件库（不在 package.path，必须单独查）
  local comp_lib = "/lib/component/" .. name .. "/lib/" .. name .. ".lua"
  local ok_e, exists = pcall(fs.exists, comp_lib)
  if ok_e and exists then return true, comp_lib end
  return false
end

-- 取某模块的导出摘要（**会 require**，有副作用，按需调用）。
-- 返回 {name=..., ok=bool, type=..., keys={...}, err=...}
function M.describe(name)
  if type(name) ~= "string" or name == "" then
    return { name = tostring(name), ok = false, err = "name must be a non-empty string" }
  end
  local ok, lib = pcall(require, name)
  if not ok then
    return { name = name, ok = false, err = tostring(lib) }
  end
  local keys = {}
  if type(lib) == "table" then
    for k, v in pairs(lib) do
      if type(k) == "string" then
        keys[#keys + 1] = k .. ":" .. type(v)
      end
    end
    table.sort(keys)
  end
  return { name = name, ok = true, type = type(lib), keys = keys }
end

return M
