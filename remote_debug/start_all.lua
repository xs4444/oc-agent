-- start_all.lua — 冷启动入口 (部署到机器人 /home/start_all.lua 或软盘)
-- 拉起 v6 守护 (remote_host.lua, 端口 8100) 作为一个 detached 线程。
--
-- 自定位 (2026-09-15, 换盘救援): 不再硬编码 /home/remote_host.lua。
--   按"脚本在哪, 服务器就在哪"解析: 先找与 start_all.lua 同目录的
--   remote_host.lua (软盘场景), 再找 /home/remote_host.lua (根盘场景),
--   最后扫描 fs.mounts() 找任一含 remote_host.lua 的挂载 (短名每 boot 变,
--   绝不硬编码)。标记文件目录同样解析到可写位置 (/home → 脚本同目录 →
--   任一可写挂载), 换盘后 /home 不存在时不漂移。详见下方 self_dir/find_server/
--   resolve_marker_dir。
--
-- v6-only (2026-09-14): v5 一次性协议 (remote_debug.lua / 端口 8001) 已废弃
--   —— 它是 v6 的严格子集 (ops ping/info/exec/read/write/delete ⊂ v6 的同 6 个
--   + auth/write_chunk/cancel), 能力更弱 (exec 7680B 截断 / 无流分离 / 无 cancel
--   / write ≤6000B / 无消息 ID), 且与 v6 同机同 modem 同 VM 同事件队列,
--   **不构成独立冗余** —— 实测两者一起被同一个楔子弄死。
--   保留它反而制造问题: 同机两个"原生 puller"互抢事件 (winner-take-all,
--   实测 8001 收 0/40 而 8100 收 40/40)。故整体退役, 只留 v6。
--   详见 docs/REMOTE_PROTOCOL.md §8 与 remote_debug/RESCUE.md。
--
-- 为什么必须 detach (docs/REMOTE_PROTOCOL.md §8-14):
--   thread.create 出的线程是创建者进程的句柄; 创建者退出时 teardown 会
--   join 每个句柄 (lib/thread.lua:121 self.close = self.join, timeout
--   math.huge) → 线程还活着时创建者永远退不出。detach() 把句柄重挂到
--   不朽的根 /init.lua 进程 (lib/thread.lua:102-104 → attach(init_thread)),
--   创建者可正常退出且线程存活到重启。
--   detach() 还为 handler 路由: thread.create 给每个线程自己的私有
--   handler 集 (lib/thread.lua:206-207); detach() 重挂到 init 进程, 其
--   data.handlers 就是共享 ROOT 表 (thread.lua:297)。不 detach 的守护
--   唤醒注册进瞬态私有集 → 守护生来即死却仍打印健康启动横幅。
--   故验证必须功能化 (ping/exec), 绝不看横幅。
--
-- 线程体必须 pcall 包裹: 未处理错误 = 静默死通道 (不拖垮整机, 记入
-- /tmp/event.log, docs §8-15)。
--
-- 幂等性 (跨进程安全):
--   标记文件 /home/.remoted_lock_<port> 记录启动时的 computer.uptime()。
--   uptime 重启归零, 故「存储值 > 当前值」证明标记来自上一次启动 (stale,
--   可安全回收); 「存储值 <= 当前值」证明标记来自本次启动 (fresh, 本启动
--   已起过守护 → 跳过)。
--   端口 isOpen 是组件状态 (NetworkCard.openPorts): 守护进程死亡不清端口,
--   故 isOpen==true 不证明有活守护 (可能已崩), 但 isOpen==false 证明无
--   守护在听。
--   (曾用「向本机地址发自测 ping」做探针 —— 恒 false: 机器收不到自己的
--    modem send, Network.scala:168-172 reachableNodes 过滤 node != reference,
--    真机实测 self_SEND_received=false。已弃用。)
--   决策表:
--     --force 标志               → 启动 (操作员显式强制, 自担重复风险)
--     标记 fresh                 → 跳过 (本启动已起守护, 假定存活)
--     标记 stale/缺失 + 端口关   → 启动 (无活守护, 写新标记)
--     标记 stale/缺失 + 端口开   → 跳过 (异常: 端口开却无 fresh 标记, 保守)
--   强制重启: 删标记文件 (端口关时生效) 或 `lua start_all.lua --force`
--   (端口开时也强制启动; 仅在你确认无活守护时使用)。
--
-- 注意: 不要用「只改本脚本的 V6_PORT」来起第二个实例 —— 被加载的
--   remote_host.lua 内部硬编码自己的 PORT (remote_host.lua:51),
--   那样会在原端口上多起一个同端口守护 (重复帧 → 协议损坏)。
--   要起备用实例须替换被加载脚本的端口常量 (见 start_rh2.lua)。

local component = require("component")
local event = require("event")
local thread = require("thread")
local computer = require("computer")
local fs = require("filesystem")

local V6_PORT = 8100

-- 自定位: 解析本脚本自身所在目录 (不硬编码路径)。
-- 换盘后 /home 可能不存在, 而软盘上 start_all.lua 与 remote_host.lua 同目录,
-- 故须按"脚本在哪, 服务器就在哪"来定位, 而非写死 /home。
-- ★ 真机实证陷阱 (2026-09-16): 直觉写法 `debug.getinfo(1,"S").source` 在
--   OpenOS 上**拿不到本脚本路径**, 恒退化为 "."。两个原因叠加:
--     1. OpenOS sandbox 把 debug.getinfo 包了一层
--        (machine.lua: `debug = { getinfo = function(...) ... end }`),
--        包装函数**加了一帧** → level 1 指向包装函数自身, source 形如
--        "=machine"/"=bios" (无 "/") → 取目录失败;
--     2. `bin/lua.lua` 用 `load(buffer, "="..filename)` → chunkname 以 "="
--        开头, 故真身 source 是 "=/mnt/3e9/start_all.lua" (**无 @ 前缀**),
--        必须同时剥 "@" 与 "=", 否则目录会带上 "=" 而 fs.exists 永远失败。
--   修法: 逐级探测 1..4, 取第一个"像本脚本路径"的 source (含 "/" 且 .lua 结尾)。
--   **本函数只是优化**: find_server() 另有 /home 与挂载扫描兜底, 故即使
--   此处退化也不会导致找不到守护 (真机已验证挂载扫描能正确命中软盘副本)。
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

-- 查找 remote_host.lua, 搜索顺序:
--   (a) 与 start_all.lua 同目录 (软盘场景: 软盘上就有 remote_host.lua)
--   (b) /home/remote_host.lua (根盘场景: 常规部署)
--   (c) 扫描 fs.mounts() 找任一含 remote_host.lua 的挂载
--       (挂载短名每 boot 变, 绝不硬编码 3e9 之类)
-- 返回找到的路径; 找不到返回 nil。
local function find_server()
  local candidates = {
    SELF_DIR .. "/remote_host.lua",
    "/home/remote_host.lua",
  }
  for _, path in ipairs(candidates) do
    if fs.exists(path) then return path end
  end
  for _, mount in fs.mounts() do
    if mount and mount ~= "/" then
      local path = mount .. "/remote_host.lua"
      if fs.exists(path) then return path end
    end
  end
  return nil
end

local V6_PATH = find_server()
if not V6_PATH then
  -- 命名所有已试位置, 便于操作员在 console 直接看到问题。
  print("start_all: remote_host.lua 未找到 (已试: "
    .. SELF_DIR .. "/remote_host.lua, /home/remote_host.lua, 及所有挂载)")
  event.onError("start_all: remote_host.lua not found")
  return
end

-- 找 modem
local modemAddr
for addr, ctype in pairs(component.list()) do
  if ctype == "modem" then
    modemAddr = addr
    break
  end
end
if not modemAddr then
  event.onError("start_all: no modem found")
  return
end

-- 注册表: 线程句柄 (per-process; stop() 和重入用)
_G.__remoted_threads = _G.__remoted_threads or {}

-- 标记文件目录: 解析到一个可写位置 (换盘后 /home 可能不存在)。
-- 顺序: (a) /home (常规), (b) 脚本同目录 (软盘场景), (c) 任一可写挂载。
-- 用写探针 (io.open "w" + 删除) 探测可写性, 与 src/agent/config.lua 的
-- find_writable_base() 同法。只解析一次, 缓存到 MARKER_DIR。
-- 选 /home 优先的原因: 根盘场景下 /home 一直可写且是历史标记所在,
-- 保持路径不变可让旧标记继续被读到 (幂等性不漂移)。
local function resolve_marker_dir()
  local candidates = { "/home", SELF_DIR }
  for _, dir in ipairs(candidates) do
    local probe = dir .. "/.remoted_write_probe"
    local f = io.open(probe, "w")
    if f then
      f:close()
      os.remove(probe)
      return dir
    end
  end
  for _, mount in fs.mounts() do
    if mount and mount ~= "/" then
      local probe = mount .. "/.remoted_write_probe"
      local f = io.open(probe, "w")
      if f then
        f:close()
        os.remove(probe)
        return mount
      end
    end
  end
  return "/home"  -- 放弃; 调用方处理写错误
end
local MARKER_DIR = resolve_marker_dir()

-- 标记文件: <MARKER_DIR>/.remoted_lock_<port>, 内容为启动时的 computer.uptime()
local function marker_path(port)
  return MARKER_DIR .. "/.remoted_lock_" .. port
end

-- 读标记: 返回存储的 uptime (number); 无标记/不可解析 → nil
local function read_marker(port)
  local f = io.open(marker_path(port), "r")
  if not f then return nil end
  local content = f:read("*a")
  f:close()
  return tonumber(content)
end

-- 写标记: 记录当前 uptime; 失败记 event.onError (不阻塞, 不重试)
local function write_marker(port)
  local f = io.open(marker_path(port), "w")
  if not f then
    event.onError("start_all: cannot write marker " .. marker_path(port))
    return false
  end
  f:write(string.format("%.6f", computer.uptime()))
  f:close()
  return true
end

-- 端口是否已开 (组件状态; 守护死亡不清端口)
local function is_port_open(port)
  local ok, res = pcall(component.invoke, modemAddr, "isOpen", port)
  return ok and res
end

-- 幂等性决策: 返回 (是否启动, 原因)。
-- 保守原则: 端口已开且无 fresh 标记时, 宁可跳过也不冒同端口重复帧风险。
local function decide_start(port, force)
  if force then
    return true, "forced via --force"
  end
  local stored = read_marker(port)
  if stored and stored <= computer.uptime() then
    -- fresh: 本启动已起过守护 → 跳过 (假定存活)
    return false, "marker fresh: daemon started this boot"
  end
  if not is_port_open(port) then
    -- 端口关 → 无活守护 (证明) → 启动
    return true, "port closed: no live daemon"
  end
  -- 端口开但无 fresh 标记 (stale 或缺失) → 异常, 保守跳过
  return false, "port open but no fresh marker: conservative skip"
end

-- 启动 v6 守护为 detached 线程, pcall 包裹。
-- 幂等性: 标记文件 + 端口状态 (跨进程安全)。
local function start_daemon(port, force)
  -- 注册表命中 (本进程已启动) → 跳过
  if _G.__remoted_threads.v6 then
    return "skipped (registry: already started this process)"
  end
  -- 幂等性守卫
  local do_start, reason = decide_start(port, force)
  if not do_start then
    return "skipped (" .. reason .. ")"
  end
  -- ⚠ 先占位再启动 (消除 TOCTOU 竞态):
  --   原先"先起线程, 再写 marker"。若两个 start_all 几乎同时进入
  --   (实测: rc 服务与 shell 路径在 boot 期并发), 双方都在对方写 marker
  --   **之前**读到 stale/MISSING, 且端口**都还没打开** -> 双方都通过
  --   decide_start -> **起了两个守护** -> 同端口重复应答, 单 ping 收 2~3 条
  --   回复 (真机实测 v6|930001|pong|ok 收到 2 份, agent 因此反复受挫)。
  --   修法: 在创建线程**之前**先写 marker 占位。后到者随即看到 fresh
  --   → 跳过。marker 是跨进程唯一可见的互斥点 (端口要等线程真正 open
  --   才开, 来不及当锁)。
  write_marker(port)
  -- 启动守护 (线程体 pcall 包裹, 错误走 event.onError)
  local t = thread.create(function()
    local ok, err = pcall(dofile, V6_PATH)
    if not ok then
      event.onError("start_all: v6 failed: " .. tostring(err))
    end
  end)
  t:detach()
  _G.__remoted_threads.v6 = t
  return "started (" .. reason .. ")"
end

-- --force 标志: 操作员显式强制启动 (端口开时也启动, 自担重复风险)
local args = {...}
local force = false
for _, a in ipairs(args) do
  if a == "--force" or a == "force" then
    force = true
  end
end

local v6_status = start_daemon(V6_PORT, force)

-- 报告服务器加载来源 (server=) 与标记目录 (marker_dir=), 便于操作员在
-- console 直接看到守护从哪块盘拉起、幂等标记写在哪。
print("start_all: v6=" .. v6_status
  .. " (server=" .. V6_PATH .. ", marker_dir=" .. MARKER_DIR .. ")")
return
