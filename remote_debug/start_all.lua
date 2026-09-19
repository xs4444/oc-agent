-- start_all.lua — 冷启动入口 (部署到机器人 /home/start_all.lua 或软盘)
-- 拉起 v6 守护 (remote_host.lua, 端口 8100) 作为一个 detached 线程。
--
-- 自定位 (2026-09-15, 换盘救援): 不再硬编码 /home/remote_host.lua。
--   按"脚本在哪, 服务器就在哪"解析: 先找与 start_all.lua 同目录的
--   remote_host.lua (软盘场景), 再找 /home/remote_host.lua (根盘场景),
--   最后扫描 fs.mounts() 找任一含 remote_host.lua 的挂载 (短名每 boot 变,
--   绝不硬编码)。心跳文件目录同样解析到可写位置 (/home → 脚本同目录 →
--   任一可写挂载), 换盘后 /home 不存在时不漂移。详见下方 self_dir/find_server/
--   resolve_beat_dir。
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
-- 幂等性 (跨进程安全) —— 2026-09-17 改造为**守护心跳**:
--   ★ 旧设计「一次性标记」造成真机数小时停机 (实测): 标记文件
--     <dir>/.remoted_lock_<port> 记录**本 boot 启动时**的 computer.uptime(),
--     判活写的是 `stored <= computer.uptime()` —— 而守护在本 boot 内启动后,
--     marker 内容恒 <= 当前 uptime, 于是判据**永久为真**。叠加两个 OC 事实:
--       · modem 端口 openPorts 是**组件级**状态 (NetworkCard.scala:39),
--         只在电脑断开 / 收到 computer.stopped|started 时清空
--         (NetworkCard.scala:136-143 openPorts.clear()); **进程死亡不清端口**;
--       · 断点后 isOpen(8100) 仍为 true。
--     结果: 守护线程中途死亡后, 后续每次 start_all 都打印
--       "v6=skipped (marker fresh: daemon started this boot)" 而**再也起不来**
--     (真机实测: 机器人 uptime 163730s 从未重启, 即守护是中途死的、标记却
--     仍"新鲜")。唯一恢复手段是 `lua start_all.lua -- --force`。
--   → 改为**心跳判活**: 守护运行期间每 5s 刷新 <BEAT_DIR>/.remoted_beat_<port>,
--     内容 = 刷新时刻的 computer.uptime(); 启动器只看「这个时间戳有多旧」,
--     与"哪个 boot"完全解耦。守护活着 ⇒ 心跳必然新鲜; 守护死亡 ⇒ 心跳停止
--     刷新 ⇒ 最多 BEAT_TTL 秒后被判死并可重启 (自愈)。
--   ★ 时间戳仍必须是**本机单调墙钟** computer.uptime(), 不可用 os.clock()
--     (CPU 时间, 本项目实证过它导致 deadline 永不触发)。
--   端口 isOpen 是组件状态 (见上): 只用于**清僵尸端口**, 不再作为判活依据。
--   (曾用「向本机地址发自测 ping」做探针 —— 恒 false: 机器收不到自己的
--    modem send, Network.scala:168-172 reachableNodes 过滤 node != reference,
--    真机实测 self_SEND_received=false。已弃用。)
--   决策表 (BEAT_TTL=20s):
--     --force 标志             → 启动 (操作员显式强制, 自担重复风险)
--     心跳新鲜 (≤20s)          → 跳过 (有活守护)
--     心跳 stale/缺失 + 端口关 → 启动 (无活守护)
--     心跳 stale/缺失 + 端口开 → 关端口(僵尸)后启动 (守护已死而端口未清)
--   强制重启: `lua start_all.lua -- --force` (注意 `--` 分隔是 OpenOS
--   shell.parse 要求, 否则 --force 到不了本脚本)。
--   ★ 文件名为 .remoted_beat_<port>, 与旧标记 .remoted_lock_<port> **不同名**:
--     真机 /home 上还残留旧标记文件, 若沿用同名会被当成"永远新鲜的心跳"而
--     复发同一个停机 bug。本文件只读写 .remoted_beat_<port>。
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

-- 心跳文件目录: 解析到一个可写位置 (换盘后 /home 可能不存在)。
-- 顺序: (a) /home (常规), (b) 脚本同目录 (软盘场景), (c) 任一可写挂载。
-- 用写探针 (io.open "wb" + 删除) 探测可写性, 与 src/agent/config.lua 的
-- find_writable_base() 同法。只解析一次, 缓存到 BEAT_DIR。
-- 选 /home 优先的原因: 根盘场景下 /home 一直可写, 且 **remote_host.lua 的
-- 同名函数用完全相同的顺序** —— 两文件必须解析到同一个目录, 否则启动器读
-- 的心跳和守护写的心跳不是同一个文件, 判活立即失效。
local function resolve_beat_dir()
  local candidates = { "/home", SELF_DIR }
  for _, dir in ipairs(candidates) do
    local probe = dir .. "/.remoted_write_probe"
    local f = io.open(probe, "wb")
    if f then
      f:close()
      os.remove(probe)
      return dir
    end
  end
  for _, mount in fs.mounts() do
    if mount and mount ~= "/" then
      local probe = mount .. "/.remoted_write_probe"
      local f = io.open(probe, "wb")
      if f then
        f:close()
        os.remove(probe)
        return mount
      end
    end
  end
  return "/home"  -- 放弃; 调用方处理写错误
end
local BEAT_DIR = resolve_beat_dir()

-- 心跳有效期 (秒)。守护主循环每 BEAT_INTERVAL=5s 刷新一次 (见
-- remote_host.lua), 20s 容 4 次连续丢失 —— 既不会因一两次调度延迟/瞬时
-- 写失败误判"守护已死"而重复启动, 又能在守护真死时最多 20s 后自愈。
local BEAT_TTL = 20

-- 心跳文件: <BEAT_DIR>/.remoted_beat_<port>, 内容为"最后刷新时刻"的
-- computer.uptime() (由守护周期性覆写)。
local function beat_path(port)
  return BEAT_DIR .. "/.remoted_beat_" .. port
end

-- 读心跳: 返回守护最后刷新时的 uptime (number); 无文件/不可解析 → nil
local function read_beat(port)
  -- ⚠ 必须二进制模式: OpenOS 文本模式下 f:read 按**字符**而非字节 (见
  --   remote_host.lua 顶部"二进制安全"注释), 内容虽是纯 ASCII 数字, 但两
  --   文件统一用 "rb" 以免日后误改内容类型时静默损坏。
  local f = io.open(beat_path(port), "rb")
  if not f then return nil end
  local content = f:read("*a")
  f:close()
  return tonumber(content)
end

-- 写心跳: 记录当前 uptime; 失败记 event.onError (不阻塞, 不重试)。
-- 返回是否成功 —— 调用方 (start_daemon 的 TOCTOU 占位) 不依赖它, 但仍回传
-- 以便运维从返回值判断占位是否真的生效。
local function write_beat(port)
  local f = io.open(beat_path(port), "wb")
  if not f then
    event.onError("start_all: cannot write beat " .. beat_path(port))
    return false
  end
  -- 空间不足时 OpenOS 的 f:write 返回 (nil, "not enough space") 而**不抛错**
  -- (remote_host.lua 坑 #12); 不检查返回值 = 心跳静默不落地却自以为成功。
  local ok_write, werr = f:write(string.format("%.6f", computer.uptime()))
  f:close()
  if ok_write == nil then
    event.onError("start_all: beat write failed (" .. tostring(werr) .. ")")
    return false
  end
  return true
end

-- 端口是否已开 (组件状态; 守护死亡不清端口, 故**不**代表有活守护)
local function is_port_open(port)
  local ok, res = pcall(component.invoke, modemAddr, "isOpen", port)
  return ok and res
end

-- 幂等性决策 (心跳判活): 返回 (是否启动, 原因)。
-- 判活只看"心跳有多旧", 与"哪个 boot"无关 —— 这是与旧一次性标记的本质区别。
local function decide_start(port, force)
  if force then
    return true, "forced via --force"
  end
  local beat = read_beat(port)      -- 守护写的 uptime; 无则 nil
  local now = computer.uptime()
  -- beat <= now 必须显式判定: 电脑若重启过, uptime 归零, 而残留心跳记录的
  -- 是**上一次启动**的较大 uptime → now - beat 为**负数**, 若只判 "<= BEAT_TTL"
  -- 会因负数恒真而误判"守护活着" → 又变回"重启后起不来"的停机。负数一律
  -- 视为过期 (守护不可能来自未来)。
  if beat and beat <= now and (now - beat) <= BEAT_TTL then
    -- 心跳新鲜 → 有活守护 (它每 5s 刷新) → 跳过
    return false, "daemon alive (heartbeat fresh, "
      .. string.format("%.0f", now - beat) .. "s ago)"
  end
  -- 到此证明: 没有活守护 (心跳缺失, 或已超过 BEAT_TTL 未刷新, 或来自上次启动)
  if is_port_open(port) then
    -- 僵尸端口: 守护进程已死但组件端口未清 (NetworkCard 进程死亡**不清**
    -- openPorts, 只在电脑断开/stopped/started 时清)。已由心跳证明无活守护,
    -- 故安全关闭; 否则新守护的 isOpen 单实例自防会**拒绝启动** (remote_host.lua
    -- 约第 64-68 行: 端口已开 → 打印 "another instance is running" 并 return),
    -- 于是"心跳过期但端口粘住"就会变成新的永久停机 —— 必须在这里清掉。
    -- 只 close, 不 open: open 由守护自己做 (它要按自己的顺序打印横幅)。
    pcall(component.invoke, modemAddr, "close", port)
  end
  -- 措辞区分"曾经起来过但死了"与"从来没起来过", 运维一眼可辨
  return true, beat and ("heartbeat stale (" .. string.format("%.0f", now - beat)
      .. "s): daemon dead, restarting")
    or "no heartbeat: never started"
end

-- 启动 v6 守护为 detached 线程, pcall 包裹。
-- 幂等性: 心跳文件 (判活 + TOCTOU 占位) + 僵尸端口清理 (跨进程安全)。
local function start_daemon(port, force)
  -- ★ 注册表**不能**作为跳过的唯一依据 (2026-09-17 真机实证, 同一类永久阻塞):
  --   `_G` 在 OpenOS 上**跨进程存活** —— 实测 exec 子进程能读到守护进程设的
  --   `_G.__remoted_threads.v6`(非 nil), 而在守护进程内用 lua op 反而读到 nil,
  --   证明该表挂在共享的 _G 上。且此表**非弱引用**, 守护线程退出/死亡后句柄
  --   仍留在表里 → 若仅凭 "registry 命中" 就 return, 守护死后**永久起不来**
  --   (与旧 marker 缺陷完全同型, 且它在 decide_start **之前**短路, 心跳修复
  --   也拦不住)。agent 经 exec 重启守护的路径正是踩这个。
  --   故: **心跳是唯一权威判活信号**(跨进程、会过期); registry 降级为
  --   "本进程起过"的提示, 仅在心跳新鲜(即确有活守护)时用它省一次判断。
  --   registry 仍需在启动后写入 (rc.d_remoted.lua 的 stop() 靠它 kill)。
  local beat = read_beat(port)
  local now = computer.uptime()
  local alive = (beat and beat <= now and (now - beat) <= BEAT_TTL) and true or false
  if _G.__remoted_threads.v6 and alive then
    return "skipped (registry: already started this process)"
  end
  if not alive then
    -- 陈旧句柄: 显式清掉 (指向已死线程; 留着会误导 rc 的 stop() 且易复发)
    _G.__remoted_threads.v6 = nil
  end
  -- 幂等性守卫 (权威: 心跳 + 僵尸端口)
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
  --   修法: 在创建线程**之前**先写心跳占位。后到者随即看到新鲜心跳
  --   → 跳过。心跳文件是跨进程唯一可见的互斥点 (端口要等线程真正 open
  --   才开, 来不及当锁)。
  --   ★ 心跳占位相对旧 marker 的关键改进: 旧 marker 的"fresh"是**永久**的
  --   (本 boot 内恒真), 故线程创建失败/守护秒死 → 永久卡死; 心跳占位只新鲜
  --   BEAT_TTL (=20s), 之后自动过期 → 下次 start_all 自动重试 (自愈)。
  write_beat(port)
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

-- 报告服务器加载来源 (server=) 与心跳目录 (beat_dir=), 便于操作员在
-- console 直接看到守护从哪块盘拉起、心跳写在哪 (判活是否可靠全看它俩同盘)。
-- ★ server= 字段必须保留: 运维脚本/人工排障都在 grep 它。
print("start_all: v6=" .. v6_status
  .. " (server=" .. V6_PATH .. ", beat_dir=" .. BEAT_DIR
  .. ", beat_ttl=" .. BEAT_TTL .. "s)")
return
