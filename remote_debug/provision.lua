-- ============================================================================
-- provision.lua — 换盘后一次性恢复: 把软盘上的远控文件布到新盘
--
-- 运行位置: 新盘 (已装同版本 OpenOS) 的 shell 里, 从软盘运行:
--   lua /mnt/<short>/provision.lua
--   (短名每 boot 变, 用 ls /mnt 或 fs.mounts() 找; 本脚本自定位, 不硬编码)
--
-- 职责 (换盘后一次性恢复, 使后续重启不再依赖软盘):
--   1. 把软盘上的 remote_host.lua / start_all.lua 布到新盘 /home/。
--   2. 把仓库模板 rc.d_remoted.lua 布到新盘 /etc/rc.d/remoted.lua
--      (直接复用仓库模板内容, 与仓库永远一致; 模板从软盘同目录取)。
--   3. 合并 /etc/rc.cfg (不覆盖, 保留其它键), 启用 remoted 自启。
--   4. 校验 /home/start_all.lua 与 /home/remote_host.lua 能编译 (load 通过)。
--   5. 打印下一步 (reboot)。
--
-- 写入顺序 (安全): 先布文件 → 校验能编译 → 再改 rc.cfg → 最后打印下一步。
--   任一步失败明确报错, 不留下半坏状态 (rc.cfg 已启用但 start_all 不存在
--   算可接受——下次启动 skip; 但 start_all 写坏且 rc.cfg 已启用更糟, 故
--   先校验编译再改 rc.cfg)。
--
-- 关键约束:
--   * f:write 容量不足时返回 (nil, "not enough space") 不抛错 (坑 #12) →
--     每步写入后回读校验 (大小 + 内容), 失败明确报错说明哪一步坏了。
--   * fs.rename 在 OpenOS 不存在 (grep loot/openos/lib/filesystem.lua 无
--     rename/move) → 直接写目标 + 回读校验, 不做原子替换。
--   * /etc/rc.cfg 必须合并 (镜像 rc.lua enable 语义), 不覆盖其它键
--     (真机现有 enabled = {"remoted"} + example = "Hello World!" 两键)。
--   * 禁忌: 绝不往 /home/.shrc 写 lua /home/start_all.lua 钩子
--     (.shrc 被每个 popen shell source → 每条 h:exec 起一个守护 =
--      重复守护放大器; 已移除, 备份在 /home/.shrc.bak_hook)。
-- ============================================================================

local fs = require("filesystem")
local ser = require("serialization")

-- 自定位: 解析本脚本自身所在目录 (软盘)。
-- ★ 真机实证陷阱 (2026-09-16): 直觉写法 `debug.getinfo(1,"S").source` 在
--   OpenOS 上**恒返回包装函数的信息**, 取目录得 "."。两个原因叠加:
--     1. `bin/lua.lua` 用 `load(buffer, "="..filename)` 加载脚本 —— chunkname
--        以 "=" 开头, 故 source 是**不带 @ 前缀**的路径 (如 /mnt/3e9/x.lua);
--     2. OpenOS 的 sandbox 把 debug.getinfo 包了一层
--        (machine.lua: `debug = { getinfo = function(...) ... end }`),
--        该包装函数**加了一帧**, 于是 level 1 指向包装函数自身, 其 source
--        形如 "=bios"/"=machine" (无 "/"), 匹配目录失败 → 回退 "."。
--   故改为**逐级探测 1..4, 取第一个"看起来像本脚本路径"的 source**
--   (含 "/" 且以 .lua 结尾)。这是纯函数, 可离线验证; 且**不以此为唯一
--   依赖** —— find_source 另有挂载扫描兜底 (见下)。
--   ★ 另注意 chunkname 前缀: Lua 里 "@" = 文件路径, "=" = 字面名。
--     `bin/lua.lua` 用 "=" 前缀, 故 source 形如 "=/mnt/3e9/x.lua" ——
--     **必须同时剥 "@" 与 "="**, 否则目录会带上 "=" 变成 "=/mnt/3e9"
--     而 fs.exists 永远失败 (实测踩过一版)。
local function self_dir()
  for lvl = 1, 4 do
    local ok, info = pcall(debug.getinfo, lvl, "S")
    if ok and type(info) == "table" and type(info.source) == "string" then
      local s = info.source:match("^[@=](.*)$") or info.source
      if s:find("/", 1, true) and s:sub(-4) == ".lua" then
        local d = s:match("^(.*)/[^/]*$")
        if d and d ~= "" then return d end
      end
    end
  end
  return "."
end
local SELF_DIR = self_dir()

-- 查找源文件 (remote_host.lua / start_all.lua / rc.d_remoted.lua)。
-- 顺序: (a) 脚本同目录 (软盘), (b) 扫描 fs.mounts() (短名每 boot 变, 不硬编码)。
-- (c) name 专属的额外兜底路径 (见 RC_D_TEMPLATE_FALLBACKS)。
-- rc.d_remoted.lua 在真机软盘上**不在根目录**, 而在 backup_root/etc/rc.d/
-- remoted.lua —— 若不兜底, provision 会静默跳过布署 rc 服务却仍启用
-- rc.cfg 的 "remoted", 导致下次启动 rc 报 "failed to load" (真机核实)。
local RC_D_FALLBACKS = {
  "backup_root/etc/rc.d/remoted.lua",
  "etc/rc.d/remoted.lua",
}
local function find_source(name)
  local path = SELF_DIR .. "/" .. name
  if fs.exists(path) then return path end
  for _, mount in fs.mounts() do
    if mount and mount ~= "/" then
      local p = mount .. "/" .. name
      if fs.exists(p) then return p end
      if name == "rc.d_remoted.lua" then
        for _, rel in ipairs(RC_D_FALLBACKS) do
          local q = mount .. "/" .. rel
          if fs.exists(q) then return q end
        end
      end
    end
  end
  return nil
end

-- 读文件内容 (二进制模式, 避免文本模式损坏非 ASCII, 坑 #35)。
local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil, "cannot open " .. path end
  local content = f:read("*a")
  f:close()
  return content
end

-- 写文件内容 (二进制模式), 检查返回值 (f:write 容量不足时返回 nil 不抛错, 坑 #12)。
local function write_file(path, content)
  local f = io.open(path, "wb")
  if not f then return false, "cannot open " .. path .. " for write" end
  local ok, err = f:write(content)
  f:close()
  if not ok then return false, "write failed: " .. tostring(err) end
  return true
end

-- 回读校验 (大小 + 内容)。
local function verify_file(path, content)
  local readback, err = read_file(path)
  if not readback then return false, err end
  if #readback ~= #content then
    return false, "size mismatch: expected " .. #content .. ", got " .. #readback
  end
  if readback ~= content then
    return false, "content mismatch"
  end
  return true
end

-- 布一个文件 (读源 → 写目标 → 回读校验)。任一步失败 error 抛出。
local function provision_file(src, dst)
  local content, err = read_file(src)
  if not content then error("provision: " .. err) end
  local ok, werr = write_file(dst, content)
  if not ok then error("provision: " .. werr) end
  local vok, verr = verify_file(dst, content)
  if not vok then error("provision: verify failed for " .. dst .. ": " .. verr) end
  print("provision: " .. dst .. " (" .. #content .. " B) OK")
end

print("provision: 源目录 = " .. SELF_DIR)

-- Step 1: 查找源文件。
local srcRemoteHost = find_source("remote_host.lua")
local srcStartAll = find_source("start_all.lua")
local srcRcRemoted = find_source("rc.d_remoted.lua")
if not srcRemoteHost then
  error("provision: remote_host.lua 未找到 (已试: " .. SELF_DIR .. ", 及所有挂载)")
end
if not srcStartAll then
  error("provision: start_all.lua 未找到 (已试: " .. SELF_DIR .. ", 及所有挂载)")
end

-- Step 2: 布文件到 /home (先布文件, 再改 rc.cfg, 顺序安全)。
provision_file(srcRemoteHost, "/home/remote_host.lua")
provision_file(srcStartAll, "/home/start_all.lua")

-- Step 3: 布 /etc/rc.d/remoted.lua (复用仓库模板, 与仓库永远一致)。
-- ★ 必须先拿到模板: 若缺模板却继续走到 Step 4, rc.cfg 会被启用 "remoted"
--   但 /etc/rc.d/remoted.lua 不存在 → 下次启动 rc 报 "failed to load"。
--   宁可在此明确失败 (此时 /home 文件已布好, 状态一致可重试), 也不留
--   一个"启用了却加载不了"的自启项。真机软盘上模板位于
--   backup_root/etc/rc.d/remoted.lua (由 RC_D_FALLBACKS 兜底找到)。
if not srcRcRemoted then
  error("provision: rc.d_remoted.lua 未找到 (已试: " .. SELF_DIR
    .. "/rc.d_remoted.lua, 各挂载根, 及各挂载的 backup_root/etc/rc.d/remoted.lua)"
    .. " —— /home 文件已布好, 但未改 rc.cfg (避免启用了加载不了的服务)。"
    .. " 请把 rc.d_remoted.lua 放到软盘根后重跑。")
end
provision_file(srcRcRemoted, "/etc/rc.d/remoted.lua")

-- Step 4: 合并 /etc/rc.cfg (不覆盖, 保留其它键, 镜像 rc.lua enable 语义)。
-- rc.cfg 是一个 Lua 赋值片段 (不是 JSON): loadConfig() 用 loadfile('/etc/rc.cfg',
-- 't', env) 取一个 env 表; saveConfig(conf) 遍历所有 key 写
-- tostring(key) .. " = " .. serialization.serialize(value) .. "\n"。
-- enable 语义: conf.enabled = conf.enabled or {} → 已存在则 "already enabled"
-- → 否则 conf.enabled[#conf.enabled+1] = name → saveConfig(conf)。
local function merge_rc_cfg()
  local cfgPath = "/etc/rc.cfg"
  local env = {}
  local f = io.open(cfgPath, "rb")
  if f then
    local content = f:read("*a")
    f:close()
    local chunk = load(content, "@rc.cfg", "t", env)
    if chunk then chunk() end
  end
  -- 镜像 rc.lua enable 语义: conf.enabled = conf.enabled or {}
  local enabled = env.enabled or {}
  local found = false
  for _, name in ipairs(enabled) do
    if name == "remoted" then found = true break end
  end
  if not found then
    enabled[#enabled + 1] = "remoted"
    env.enabled = enabled
  end
  -- 写回所有键 (用 serialization.serialize, 保留原有其它键如 example)。
  local lines = {}
  for key, value in pairs(env) do
    lines[#lines + 1] = tostring(key) .. " = " .. ser.serialize(value) .. "\n"
  end
  table.sort(lines)
  local content = table.concat(lines)
  local ok, err = write_file(cfgPath, content)
  if not ok then error("provision: " .. err) end
  local vok, verr = verify_file(cfgPath, content)
  if not vok then error("provision: verify failed for " .. cfgPath .. ": " .. verr) end
  print("provision: /etc/rc.cfg merged (remoted "
    .. (found and "already" or "now") .. " enabled)")
end
merge_rc_cfg()

-- Step 5: 校验 /home/start_all.lua 与 /home/remote_host.lua 能编译 (load 通过)。
-- 否则 rc.d 会在下次启动静默 skip (start_all 不存在) 或起坏守护。
local function verify_compile(path)
  local f = io.open(path, "rb")
  if not f then return false, "cannot open " .. path end
  local content = f:read("*a")
  f:close()
  local chunk, err = load(content, "@" .. path, "t", _G)
  if not chunk then return false, "compile failed: " .. tostring(err) end
  return true
end
local ok1, err1 = verify_compile("/home/start_all.lua")
if not ok1 then error("provision: /home/start_all.lua 编译失败: " .. err1) end
local ok2, err2 = verify_compile("/home/remote_host.lua")
if not ok2 then error("provision: /home/remote_host.lua 编译失败: " .. err2) end

print("provision: 完成。下一步: reboot (rc remoted 已启用, 重启后守护自启, 不再依赖软盘)")
