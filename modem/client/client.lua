-- ═══════════════════════════════════════════════════════════════
-- remote_client.lua v1.3 — 主控侧远控客户端库（仅 v6 协议）
--
-- 服务器:
--   - remote_host v6.0 (消息 ID 多路复用, 流式 exec, 分块读写, cancel)
--   默认端口 8100 (opts.port 可覆盖)。
--   连接即探测: connect() 发探针 "v6|1|ping|"——回复以 "v6|" 开头 → v6 模式;
--   以 ok|/err| 开头 → 对端是已退役的 v5 守护 (v5 支持已移除, 需升级对端);
--   无回复 → 连接即失败 (REMOTE_OFFLINE)。
--
-- 用法 (主控机, 文件放 /home/remote_client.lua):
--   local remote = dofile("/home/remote_client.lua")
--   local h, err = remote.connect("84f13777-...",
--                     {modem = "3272384f-...", port = 8100})
--   if not h then error(err) end
--   local r = h:exec("lua /home/probe.lua", 120)
--   if r.offline then print("远端离线（没电?超距?）")
--   elseif not r.ok then print("执行失败: " .. r.err)
--   else print(r.out) end
--   h:close()
--
-- v6 特性 (调用方 API):
--   - exec: out/err 真流分离 (r.out=stdout, r.stderr=stderr); 无截断
--     (truncated 恒 false); 命令含管道 '|' 恒放行 (payload 转义承载)
--   - read: 分块重组, 文件 ≤1MB
--   - write: 分块传输, content ≤1MB
--   - cancel(id): 杀远端指定 id 的 exec
--
-- 硬规则 (docs/REMOTE_PROTOCOL.md §8 实证坑清单):
--   1. 所有 deadline 用 computer.uptime() (墙钟)。os.clock 是 CPU 时间,
--      等回复时线程挂起 → deadline 永不触发 (c110 事故)。
--   2. 无回复 = 主机可能没电/超距 → 显式 offline=true (绝不返回 nil)。
--   3. modem 单包 8192B: v6 块 ≤7000B。
--   4. opts.keepalive=true 起后台心跳线程 (10s ping, 3 连失 → _alive=false)
--      —— 它从机器事件队列拉事件, 会"偷"宿主脚本的事件: 主控机自身跑
--      事件循环 (如 agent) 时保持默认 false, 自己定期 h:ping() 探测。
--
-- 结果形状 (全部 table, ok 字段必有):
--   {ok=true, ...}            成功
--   {ok=false, err=...}       失败 (含服务器 err 信封)
--   {ok=false, offline=true, err="REMOTE_OFFLINE (...)"}
--                             超时**且探活 ping 也无回复** = 对端真离线
--   {ok=false, timeout=true, err="REMOTE_TIMEOUT (...)"}
--                             超时但探活 ping 有回复 = 对端在线, 只是这次操作
--                             比 timeout 慢。**不要**把它当成离线处理。
--                             此时客户端会自动 cancel 该 op 以回收远端并发槽位
--                             (服务器 MAX_EXECS=4; 不回收则 4 条慢命令即打满通道)。
--                             v1.3 起区分: 旧版把这两种情形都报 REMOTE_OFFLINE,
--                             导致调用方误判"对端掉线/断电"。
-- ═══════════════════════════════════════════════════════════════

local M = {}
local M_h = {}  -- handle 方法表（__index）

-- 分块上限必须按**转义后**线长算 (escape 最坏膨胀 2x):
--   2*V6_CHUNK + 信封(约 34B) <= 8192  ->  V6_CHUNK <= 4079, 取 4000 留余量。
-- 实证 (2026-09-15): 7000 字节的 '|' 经 write_chunk 发送, 服务端只收到 3991B。
-- ── 传输参数（2026-11-25 架构审计：从协议层剥离）────────────────
-- 与 host 侧同源（src/shared/ocremote/transport.lua）。客户端按自己的
-- 可用内存/磁盘算，但 chunk_size 必须与对端一致 —— 故 modem profile
-- 固定 3800（8192 单包 + 转义 2x，见 transport.lua 注释）。
local transport = require("shared.transport")
local TP = transport.detect({ kind = "modem", dir = "/home" })

local V6_CHUNK = TP.chunk_size  -- 原始**字节**上限; escape 最坏 2x
local V6_WRITE_MAX = TP.max_file -- v6 单文件上限（按内存/磁盘缩放）
local KEEPALIVE_INTERVAL = 10   -- s, 后台心跳周期
local KEEPALIVE_MAX_MISSES = 3  -- 连续失帧 → _alive=false

-- 找 modem 组件地址。opts.modem 指定则精确匹配（主控机可能有多 modem，
-- 机器人网络在哪个 modem 上以实测为准——真机: 3272384f-0749-4530-8b60-
-- 73eaf963d3ed）；缺省取第一个 modem。
local function find_modem(want_addr)
  local comp = require("component")
  for addr, ctype in comp.list() do
    if ctype == "modem" and (not want_addr or addr == want_addr) then
      return addr
    end
  end
  return nil
end

-- 统一把超时映射为对外的结果 table（规则 2: offline 显式）
-- peer: 可选的对端标识串 (主机名/地址), 拼进消息以免调用方认错机器。
local function offline_result(timeout, peer)
  return {
    ok = false,
    offline = true,
    err = "REMOTE_OFFLINE" .. (peer and (" [peer=" .. peer .. "]") or "")
      .. " (no reply within " .. tostring(timeout)
      .. "s — host may be powered off / out of modem range)",
  }
end

-- 操作超时(但通道其实还活着)的专用结果 —— 与 REMOTE_OFFLINE 严格区分。
-- 为什么必须区分: 二者对调用方的含义完全相反, 而旧版一律报 REMOTE_OFFLINE。
-- 实证(2026-09-15): 一个需 8s 的脚本用 exec(timeout=3) 调用 → 旧版报
--   "REMOTE_OFFLINE (host may be powered off / out of modem range)",
-- 但机器人**在线且正在执行**, 只是命令比 timeout 慢。LLM 调用方据此会误判
-- "对端掉线/断电", 做出错误决策(重连、上报故障、重启对端)。这正是本项目
-- 反复出问题的那类信息歧义(事故 A/B/本次混乱循环同源)。
local function timeout_result(timeout, op, peer)
  return {
    ok = false,
    timeout = true,
    err = "REMOTE_TIMEOUT" .. (peer and (" [peer=" .. peer .. "]") or "")
      .. " (" .. tostring(op) .. " no reply within " .. tostring(timeout)
      .. "s — peer may still be running the command; the channel itself is NOT known to be down)",
  }
end

-- ── v6 协议层 (remote_host v6.0) ─────────────────────────────
-- 信封: v6|<id>|<op>|<rest>; rest = "status|payload...";
-- payload 内 '|' 转义为 '\|' (先 \\ 后 \|)。

-- ── 线上格式原语（共享模块，构建时内联）────────────────────────
-- 2026-11-24 内聚审计: 与 remote_host.lua 逐字重复, 现抽到
-- src/shared/ocremote/wire.lua, 由 scripts/build_ocremote.py 内联。
local wire = require("shared.wire")
local clock = require("shared.clock")
local v6_escape = wire.escape
local v6_unescape = wire.unescape
local v6_split_envelope = wire.split_envelope
local v6_split_first = wire.split_first

-- 解析一帧 v6 回复 → {id, op, status, payload} | nil
-- 帧解析也走共享模块（与 host 侧同源，避免 status 缺省语义分叉）
local v6_parse_frame = wire.parse_frame

local function v6_send(h, req)
  local comp = require("component")
  return pcall(comp.invoke, h.modem, "send", h.addr, h.port, req)
end

local function v6_next_id(h)
  h._id = (h._id or 1) + 1
  return h._id
end

-- 等本 op 的帧。terminal_op 帧 (或 err 拒绝帧) → 返回; 中间帧 (chunk) →
-- 交给 on_frame。其他 id 的滞留旧帧自动忽略 (消息 ID 多路复用, 自排空)。
local function v6_wait(h, my_id, timeout, terminal_op, on_frame)
  local event = require("event")
  local computer = require("computer")
  local deadline = clock.now() + timeout
  while clock.now() < deadline do
    local sig = { event.pull(0.25) }
    if sig[1] == "modem_message" and sig[3] == h.addr and sig[4] == h.port then
      local frame = v6_parse_frame(sig[6])
      if frame and frame.id == my_id then
        local is_chunk = frame.op == "exec_chunk" or frame.op == "file_chunk"
        if frame.op == terminal_op or (frame.status == "err" and not is_chunk) then
          h._alive = true
          return frame
        end
        if on_frame and is_chunk then
          on_frame(frame)
        end
      end
    end
  end
  return nil
end

-- 超时后回收远端资源: 杀掉该 id 的 exec 并释放并发槽位。
-- 服务器 handle_cancel 会 `running_exec[key] = nil` + kill 线程 + 清理临时文件。
-- 为什么必须回收(2026-09-15 实证): 客户端超时后并未撤下远端的 exec, 它继续
-- 跑到自然结束并**占住并发槽位** —— 4 个被放弃的 exec 即撑满 MAX_EXECS=4,
-- 第 5 个 exec 直接得 "busy (max 4 concurrent execs)", 通道暂时不可用。
-- 尽力而为: cancel 自身也可能无回复, 失败不影响返回给调用方的结果。
local function reclaim_slot(h, target_id)
  if not target_id then return false end
  local id = v6_next_id(h)
  local ok = v6_send(h, string.format("v6|%d|cancel|%s", id, tostring(target_id)))
  if not ok then return false end
  -- ★ 必须等 cancel_ok，不是 "cancel"（2026-11-24 修复）。
  -- 服务端为避免广播回环，回复 op 已改名为 cancel_ok/cancel_err，
  -- 此处漏改 -> v6_wait 永远等不到 -> 超时后的槽位回收**静默失效**，
  -- 4 个被放弃的 exec 就撑满 MAX_EXECS，通道假死。
  local frame = v6_wait(h, id, math.min(h.ping_timeout, 5), "cancel_ok")
  return frame ~= nil and frame.status == "ok"
end

-- 超时裁决(所有 op 共用): 区分"真离线"与"操作慢但通道还活着"。
-- 旧版一律报 REMOTE_OFFLINE —— 对"命令比 timeout 慢"这个常见情形是**错误
-- 诊断**, 会把调用方(尤其 LLM)引向"对端掉线/断电"的错误结论。
-- 做法: 先一次短 ping 探活。活 → 回收该 op 的远端槽位(exec/write 会占槽)
-- 并报 REMOTE_TIMEOUT; 连 ping 也无回复 → 才报 REMOTE_OFFLINE。
-- 对端标识串: 优先主机名 (服务端 /etc/hostname), 回退地址前 8 位。
-- 用于把所有"认不出对端"的报错都标上身份。
local function peer_tag(h)
  if h and h._host and h._host ~= "" and h._host ~= "-" then return h._host end
  if h and h.addr then return tostring(h.addr):sub(1, 8) end
  return nil
end

local function resolve_timeout(h, op, timeout, target_id)
  local pk = v6_next_id(h)
  local pong = v6_send(h, string.format("v6|%d|ping|", pk))
    and v6_wait(h, pk, math.min(h.ping_timeout, 5), "pong")
  if pong then
    h._alive = true
    if target_id then reclaim_slot(h, target_id) end
    return timeout_result(timeout, op, peer_tag(h))
  end
  h._alive = false
  return offline_result(timeout, peer_tag(h))
end

-- 协议探测: 发 "v6|1|ping|" 并等任意回复 (墙钟 deadline)。
-- 返回 (reply_string | nil)。nil = 无回复 (离线)。
local function probe_protocol(h)
  local comp = require("component")
  local event = require("event")
  local computer = require("computer")
  local ok_send, send_err = pcall(comp.invoke, h.modem, "send", h.addr, h.port, "v6|1|ping|")
  if not ok_send then
    return nil, "send failed: " .. tostring(send_err)
  end
  local deadline = clock.now() + h.probe_timeout
  while clock.now() < deadline do
    local sig = { event.pull(0.25) }
    if sig[1] == "modem_message" and sig[3] == h.addr and sig[4] == h.port then
      return sig[6]
    end
  end
  return nil
end

-- 后台心跳线程 (opts.keepalive=true)。10s 周期 ping, 连续 3 次无回复 →
-- _alive=false。op 在飞 (_inflight>0) 时跳过本轮: 避免抢帧。注意: 本线程
-- 从机器事件队列拉事件 (会"偷"宿主脚本的事件)——主控机自身跑事件循环时
-- 不要开, 自己定期 h:ping()。
local function start_keepalive(h)
  local thread = require("thread")
  local event = require("event")
  local computer = require("computer")
  local comp = require("component")
  thread.create(function()
    local misses = 0
    while not h.closed do
      local wake = clock.now() + KEEPALIVE_INTERVAL
      while not h.closed and clock.now() < wake do
        event.pull(0.5)
      end
      if h.closed then
        break
      end
      if h._inflight > 0 then
        -- op 在飞: 跳过本轮
      else
        local id = v6_next_id(h)
        pcall(comp.invoke, h.modem, "send", h.addr, h.port, string.format("v6|%d|ping|", id))
        local frame = v6_wait(h, id, h.ping_timeout, "pong")
        -- pong 载荷自 2026-11-25 起是服务自描述（name=...;type=...），
        -- 不再是固定的 "ok"。收到 pong 即视为存活，不校验载荷内容。
        if frame then
          misses = 0
        else
          misses = misses + 1
        end
      end
      if misses >= KEEPALIVE_MAX_MISSES then
        h._alive = false
      end
    end
  end)
end

-- 连接远端 (打开本端 modem 端口，记住远端地址，协议探测)。
-- opts: {modem=<本端 modem 地址?>, port=8100, op_timeout=30, ping_timeout=5,
--        exec_timeout=120, probe_timeout=5, token=<v6 auth?>, keepalive=<bool?>}
-- v1.2 变化: 仅 v6 协议——无回复直接返回 nil,"REMOTE_OFFLINE (...)"。
function M.connect(remote_addr, opts)
  if type(remote_addr) ~= "string" or remote_addr == "" then
    return nil, "remote_addr must be a non-empty string"
  end
  opts = opts or {}
  local modem_addr = find_modem(opts.modem)
  if not modem_addr then
    return nil, "remote_client: no modem component"
      .. (opts.modem and (" (wanted " .. tostring(opts.modem) .. ")") or "")
  end
  local port = opts.port or 8100
  local comp = require("component")
  local ok_open, err_open = pcall(comp.invoke, modem_addr, "open", port)
  if not ok_open then
    return nil, "remote_client: cannot open port " .. tostring(port) .. ": "
      .. tostring(err_open)
  end
  local h = {
    addr = remote_addr,
    port = port,
    modem = modem_addr,
    op_timeout = opts.op_timeout or 30,
    ping_timeout = opts.ping_timeout or 5,
    exec_timeout = opts.exec_timeout or 120,
    probe_timeout = opts.probe_timeout or 5,
    _alive = nil,  -- 第一次有回复后 true; 超时后 false（实例字段遮蔽同名方法
    -- → 必须带下划线前缀，否则第一次 op 后 h:alive() 变成 call boolean）
    _id = 1,         -- v6 消息 id (探针用 1)
    _inflight = 0,   -- 在飞 v6 op 数 (keepalive 跳过判据)
    _authed = nil,
    _host = nil,     -- 对端主机名 (首次 info 后填充; 供日志/报错标注身份)
    closed = false,
  }
  setmetatable(h, { __index = M_h })

  -- 协议探测: "v6|1|ping|" → v6 服务器回 "v6|1|pong|ok"; v5 服务器把
  -- op 当 "v6" 回 "err|unknown op: v6"; 无回复 → 离线。
  local reply, why = probe_protocol(h)
  if why then
    return nil, why
  end
  if reply == nil then
    return nil, "REMOTE_OFFLINE (no reply to protocol probe within "
      .. tostring(h.probe_timeout) .. "s — host may be powered off / out of modem range)"
  end
  if type(reply) == "string" and reply:sub(1, 3) == "v6|" then
    h._alive = true
    if opts.token then
      -- v6.1 auth: 首帧 auth|<token>
      local id = v6_next_id(h)
      local ok_auth, err_auth = v6_send(h, string.format("v6|%d|auth|%s", id, v6_escape(opts.token)))
      if not ok_auth then
        return nil, "auth send failed: " .. tostring(err_auth)
      end
      local frame = v6_wait(h, id, h.ping_timeout, "auth")
      if not frame or frame.status ~= "ok" then
        return nil, "auth failed: " .. (frame and frame.payload or "no reply")
      end
      h._authed = true
    end
  else
    return nil, "protocol probe rejected (peer replied " .. tostring(reply):sub(1, 32)
      .. "): the peer is running the retired v5 daemon; v5 support was removed, upgrade the peer to remote_host v6.0 (port 8100)"
  end

  if opts.keepalive == true then
    start_keepalive(h)
  end
  return h
end

-- ping → {ok=true} | {ok=false, offline=true, err=...} | {ok=false, err=...}
-- (亦是"同步离线探测": 返回前完成一次墙钟 ping)
function M_h:ping()
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|ping|", id))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  local frame = v6_wait(self, id, self.ping_timeout, "pong")
  if not frame then
    self._alive = false
    return offline_result(self.ping_timeout, peer_tag(self))
  end
  -- pong 载荷自 2026-11-25 起是服务自描述（name=...;type=...;port=...），
  -- 不再是固定的 "ok"。收到 pong 即存活，并把解析出的字段一并返回。
  local info = {}
  for pair in tostring(frame.payload or ""):gmatch("[^;]+") do
    local k, v = pair:match("^([^=]+)=(.*)$")
    if k then info[k] = v end
  end
  return { ok = true, info = info, status = frame.payload }
end

-- info → {ok=true, info="id=..|..|pd=<版本>", pd=<版本?>}  (pd 形如 ocremote/6.0)
-- pd 字段: v6 服务器回 pd=modem/6.0。缓存 self._pd。
function M_h:info()
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|info|", id))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  -- 服务端回 info_ok（与请求 op "info" 区分，避免广播回环）
  local frame = v6_wait(self, id, self.ping_timeout, "info_ok")
  if not frame then
    self._alive = false
    return offline_result(self.ping_timeout, peer_tag(self))
  end
  if frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  self._pd = frame.payload:match("pd=(%S+)")
  -- 主机名 (服务端 /etc/hostname; 未设置 = "-")。转义还原: 与 v6 的
  -- 字段转义同规则 (先 \\ 后 |)。带上它是为了让调用方在任何日志/报错里
  -- 都能一眼认出对端是谁 —— 主控侧曾把游戏机与机器人搞混, 根因即对端
  -- 没有自报身份 (computer.address() 只是一串 UUID, 人读不出来)。
  local raw_host = frame.payload:match("|host=([^|]*)")
  local host = raw_host and v6_unescape(raw_host) or nil
  self._host = host

  -- 解析常用字段（2026-11-25：此前只返回原始 info 串，调用方要自己
  -- 正则匹配 —— 而 transport.lua 的动态上限需要 freeMem，测试也要用）。
  local function num(field)
    local v = frame.payload:match("|" .. field .. "=([^|]*)")
    return v and tonumber(v) or nil
  end
  local free_mem = num("freeMem")
  local total_mem = num("totalMem")
  local uptime = num("uptime")
  if free_mem then self._free_mem = free_mem end
  if total_mem then self._total_mem = total_mem end

  return {
    ok = true,
    info = frame.payload,
    pd = self._pd,
    host = host,
    freeMem = free_mem,
    totalMem = total_mem,
    uptime = uptime,
    components = frame.payload:match("|components=([^|]*)"),
  }
end

-- exec → {ok=true, code=0, out=..., stderr=..., truncated=false}
--       | {ok=false, code=1, err=..., out=..., stderr=...}   (服务器 err 信封)
--       | {ok=false, offline=true, err=...}                  (超时)
-- v6: out/err 真流分离, 管道恒放行。
function M_h:exec(cmd, timeout)
  if type(cmd) ~= "string" or cmd == "" then
    return { ok = false, err = "exec: cmd must be a non-empty string" }
  end
  if cmd:find("\n", 1, true) then
    return { ok = false, err = "exec: multi-line cmd not supported (single-line shell semantics)" }
  end
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|exec|%s", id, v6_escape(cmd)))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  self._inflight = self._inflight + 1
  local out_buf, err_buf = {}, {}
  local frame = v6_wait(self, id, timeout or self.exec_timeout, "exec_done",
    function(f)
      local tag, chunk = v6_split_first(f.payload)
      local data = v6_unescape(chunk or "")
      if tag == "out" then
        out_buf[#out_buf + 1] = data
      else
        err_buf[#err_buf + 1] = data
      end
    end)
  self._inflight = self._inflight - 1
  local out = table.concat(out_buf)
  local serr = table.concat(err_buf)
  if not frame then
    -- 超时: 先判通道是否真的还活着(一次轻量 ping), 再回收远端 exec。
    -- 顺序要紧: 若对端真离线, ping 也会无回复(→ 保持 offline 语义);
    -- 若对端只是"命令比 timeout 慢", ping 会立刻回 → 报 REMOTE_TIMEOUT
    -- 并 cancel 掉那个仍在跑的 exec(否则它占住并发槽位)。
    return resolve_timeout(self, "exec", timeout or self.exec_timeout, id)
  end
  if frame.status == "ok" then
    return {
      ok = true, code = 0, out = out,
      stderr = serr ~= "" and serr or nil, truncated = false,
    }
  end
  -- 终帧 err: payload = "code=1|<escaped reason>" (或 "code=1")
  local code_s, reason_s = v6_split_first(frame.payload)
  local code = 1
  if code_s then
    local c = code_s:match("code=(%d+)")
    if c then code = tonumber(c) end
  end
  return {
    ok = false, code = code,
    err = reason_s and v6_unescape(reason_s) or frame.payload,
    out = out ~= "" and out or nil,
    stderr = serr ~= "" and serr or nil,
    truncated = false,
  }
end

-- read → {ok=true, content=..., size=n, truncated=false}
--        | {ok=false, err="cannot open <path>"} | offline
-- v6: 分块重组 ≤1MB。
function M_h:read(path, timeout)
  if type(path) ~= "string" or path == "" then
    return { ok = false, err = "read: path must be a non-empty string" }
  end
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|read|%s", id, v6_escape(path)))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  self._inflight = self._inflight + 1
  local buf = {}
  local frame = v6_wait(self, id, timeout or 60, "file_done",
    function(f)
      buf[#buf + 1] = v6_unescape(f.payload)
    end)
  self._inflight = self._inflight - 1
  if not frame then
    return resolve_timeout(self, "read", timeout or 60, id)
  end
  if frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  local content = table.concat(buf)
  local size = tonumber(frame.payload:match("size=(%d+)")) or #content
  return { ok = true, content = content, size = size, truncated = false }
end

-- write → {ok=true, bytes=n} | {ok=false, err=...} | offline
-- v6: 分块传输 ≤1MB。
function M_h:write(path, content, timeout)
  if type(path) ~= "string" or path == "" then
    return { ok = false, err = "write: path must be a non-empty string" }
  end
  if type(content) ~= "string" then
    return { ok = false, err = "write: content must be a string" }
  end
  if #content > V6_WRITE_MAX then
    return { ok = false, err = "write: v6 supports ≤" .. V6_WRITE_MAX
      .. "B (1MB) per file" }
  end
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|write|%s|%d", id, v6_escape(path), #content))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  self._inflight = self._inflight + 1
  local start = v6_wait(self, id, 15, "write_start")
  if not start then
    self._inflight = self._inflight - 1
    return resolve_timeout(self, "write(write_start)", 15, id)
  end
  if start.status ~= "ok" then
    self._inflight = self._inflight - 1
    return { ok = false, err = start.payload }
  end
  -- 分块发送 (无逐块 ack, modem 可靠有序; 等 write_done 终帧)
  local pos, seq = 1, 0
  while pos <= #content do
    local piece = content:sub(pos, pos + V6_CHUNK - 1)
    local okc, errc = v6_send(self, string.format("v6|%d|write_chunk|%d|%s", id, seq, v6_escape(piece)))
    if not okc then
      self._inflight = self._inflight - 1
      return { ok = false, err = "write send failed: " .. tostring(errc) }
    end
    pos = pos + #piece
    seq = seq + 1
  end
  local done = v6_wait(self, id, timeout or 300, "write_done")
  self._inflight = self._inflight - 1
  if not done then
    return resolve_timeout(self, "write", timeout or 300, id)
  end
  if done.status ~= "ok" then
    return { ok = false, err = done.payload }
  end
  local n = done.payload:match("remote: (%d+) bytes written to")
  return { ok = true, bytes = n and tonumber(n) or #content }
end

-- delete → {ok=true} | {ok=false, err=...} | offline
function M_h:delete(path, timeout)
  if type(path) ~= "string" or path == "" then
    return { ok = false, err = "delete: path must be a non-empty string" }
  end
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|delete|%s", id, v6_escape(path)))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  -- 服务端回 delete_ok / delete_err（与请求 op "delete" 区分，避免广播回环）
  local frame = v6_wait(self, id, timeout or 15, "delete_ok")
  if not frame then
    return resolve_timeout(self, "delete", timeout or 15, nil)
  end
  if frame.op == "delete_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  return { ok = true }
end

-- edit(path, old_string, new_string, replace_all?) → {ok=true, msg=...} | {ok=false, err=...}
-- 精确替换（字面量，非模式）。服务端有 20KB 整文件上限（1MB 机器约束）。
function M_h:edit(path, old_string, new_string, replace_all, timeout)
  if type(path) ~= "string" or path == "" then
    return { ok = false, err = "edit: path must be a non-empty string" }
  end
  if type(old_string) ~= "string" or old_string == "" then
    return { ok = false, err = "edit: old_string must be a non-empty string" }
  end
  local payload = v6_escape(path) .. "|" .. v6_escape(old_string)
    .. "|" .. v6_escape(new_string or "")
    .. "|" .. (replace_all and "all" or "")
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|edit|%s", id, payload))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  local frame = v6_wait(self, id, timeout or 15, "edit_ok")
  if not frame then
    return resolve_timeout(self, "edit", timeout or 15, nil)
  end
  if frame.op == "edit_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  return { ok = true, msg = frame.payload }
end

-- append(path, content) → {ok=true, msg=...} | {ok=false, err=...}
-- 追加（不读原文件，比 edit 便宜）。
function M_h:append(path, content, timeout)
  if type(path) ~= "string" or path == "" then
    return { ok = false, err = "append: path must be a non-empty string" }
  end
  local payload = v6_escape(path) .. "|" .. v6_escape(content or "")
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|append|%s", id, payload))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  local frame = v6_wait(self, id, timeout or 15, "append_ok")
  if not frame then
    return resolve_timeout(self, "append", timeout or 15, nil)
  end
  if frame.op == "append_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  return { ok = true, msg = frame.payload }
end

-- search(pattern, root?, max_results?) → {ok=true, matches={...}} | {ok=false, err=...}
-- 按 glob 模式（* 和 ?）找文件，纯 Lua 无 shell。
-- search_content(pattern, root, max_results, timeout)
-- 搜索**文件内容**（对齐 OC 的 grep.lua：Lua 正则，非 POSIX）
-- 返回 {ok, matches={ "path:lineno:line", ... }, count}
function M_h:search_content(pattern, root, max_results, timeout)
  -- 用 self:search(...) 而非 M_h.search(self, ...)：前者是标准方法调用，
  -- 且若将来 search 被包装/替换，这里自动跟随。
  return self:search(pattern, root, max_results, timeout, true)
end

function M_h:search(pattern, root, max_results, timeout, content)
  if type(pattern) ~= "string" or pattern == "" then
    return { ok = false, err = "search: pattern must be a non-empty string" }
  end
  local payload = v6_escape(pattern) .. "|" .. v6_escape(root or "")
    .. "|" .. tostring(max_results or "")
    .. "|" .. (content and "1" or "")
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|search|%s", id, payload))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  local frame = v6_wait(self, id, timeout or 30, "search_ok")
  if not frame then
    return resolve_timeout(self, "search", timeout or 30, nil)
  end
  if frame.op == "search_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  local matches = {}
  local raw = frame.payload or ""
  -- 无匹配时服务端回 "No matches for ..." / "No content matches for ..."，
  -- 那不是匹配项，不能塞进 matches（否则调用方 #matches > 0 会误判）。
  local is_empty = raw:find("^No matches for ") ~= nil
    or raw:find("^No content matches for ") ~= nil
  if not is_empty then
    for line in raw:gmatch("[^\n]+") do
      matches[#matches + 1] = line
    end
  end
  return { ok = true, matches = matches, raw = raw }
end

-- cancel(target_id) → {ok=true, cancelled=id} | {ok=false, err=...} | offline
-- 杀远端指定 id 的 exec 工作线程 (服务器补发该 exec 的终帧)。
function M_h:cancel(target_id, timeout)
  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|cancel|%s", id, tostring(target_id)))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  -- 服务端回 cancel_ok / cancel_err（与请求 op "cancel" 区分，避免广播回环）
  local frame = v6_wait(self, id, timeout or self.ping_timeout, "cancel_ok")
  if not frame then
    return resolve_timeout(self, "cancel", timeout or self.ping_timeout, nil)
  end
  if frame.op == "cancel_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  return { ok = true, cancelled = target_id }
end

-- 最近一次操作后主机是否在线（nil=尚无回复记录）
function M_h:alive()
  return self._alive
end

-- who() → 对端身份串 (主机名; 未设置时为地址前 8 位)。
-- 便于日志/报错标注"我现在操作的是哪台"。不额外发帧: 用 connect 时
-- 已取得的 host (见 connect 里的自动 info)。None 则按需现取一次。
function M_h:who()
  local t = peer_tag(self)
  if t then return t end
  local i = self:info()
  if i and i.ok then return peer_tag(self) end
  return peer_tag(self) or "unknown"
end

-- lua(script, timeout) → {ok=true, result="..."} | {ok=false, err=...}
--
-- 在**对端守护进程内**执行 Lua 脚本（同进程，非同 exec 的子进程）。
--
-- 为什么需要：机器人操作一次一个 op 要一次 modem 往返（~50ms 游戏 tick）。
--   h:hw("robot","forward") × 100 = 100 次往返 = 5 秒
-- 用它一次往返跑完：
--   h:lua([[for i=1,100 do robot.forward() end return robot.position()]])
--
-- 与 exec 的区别：
--   exec → shell.execute 起**子进程**，独立 Lua VM，拿不到守护的组件绑定
--   lua  → 守护线程内 `load()` 执行，`component`/`computer` 已注入，
--          `robot` 是便捷别名，直接可用
--
-- ★ 看门狗语义：deadline 注入（包装 os.sleep/computer.sleep）。
--   脚本里**没有任何 sleep** 的死循环会冻结整个守护 —— OC 协作式调度下
--   无法抢占（平台约束，与 exec 子进程可从 C++ 层 kill 不同）。
--   写脚本时务必让循环里有 sleep 或 IO。
--
-- 大小上限按对端**可用内存**动态计算（约 freeMemory/8，4KB~256KB）。
-- 超 3800 字节的脚本自动走分块传输（lua_start + lua_chunk×N + 空块结束）。
function M_h:lua(script, timeout)
  if type(script) ~= "string" or script == "" then
    return { ok = false, err = "lua: script must be a non-empty string" }
  end
  local timeout_s = timeout or self.op_timeout

  -- 小脚本单包直达；大脚本走分块（modem 单包 8192B，留信封余量取 3800）
  local CHUNK = V6_CHUNK
  if #script <= CHUNK then
    local id = v6_next_id(self)
    local ok, err = v6_send(self, string.format("v6|%d|lua|%s", id, v6_escape(script)))
    if not ok then
      return { ok = false, err = "send failed: " .. tostring(err) }
    end
    local frame = v6_wait(self, id, timeout_s, "lua_ok")
    if not frame then
      return resolve_timeout(self, "lua", timeout_s, id)
    end
    if frame.op == "lua_err" or frame.status ~= "ok" then
      return { ok = false, err = frame.payload }
    end
    return { ok = true, result = v6_unescape(frame.payload or "") }
  end

  -- 分块传输
  local sid = v6_next_id(self)
  local ok0, err0 = v6_send(self, string.format("v6|%d|lua|", sid))
  if not ok0 then
    return { ok = false, err = "send failed: " .. tostring(err0) }
  end
  local start = v6_wait(self, sid, math.min(self.ping_timeout, 10), "lua_start")
  if not start then
    return resolve_timeout(self, "lua", math.min(self.ping_timeout, 10), sid)
  end

  local seq = 0
  local pos = 1
  while pos <= #script do
    local piece = script:sub(pos, pos + CHUNK - 1)
    pos = pos + CHUNK
    seq = seq + 1
    local okc, errc = v6_send(self, string.format("v6|%d|lua_chunk|%d|%s",
      sid, seq, v6_escape(piece)))
    if not okc then
      return { ok = false, err = "chunk send failed: " .. tostring(errc) }
    end
    -- 不加 os.sleep：与 write 分块一致（modem 可靠有序，无逐块 ack）。
    -- 2026-11-24 ocvm 实证：加 50ms 间隔反而让 300KB 脚本传 15s+ 超时。
  end

  -- 空块 = 结束标记，服务端收到后执行
  local okf, errf = v6_send(self, string.format("v6|%d|lua_chunk|%d|", sid, seq + 1))
  if not okf then
    return { ok = false, err = "final chunk failed: " .. tostring(errf) }
  end

  -- 分块传输的等待时间要覆盖"传完 + 执行"：按块数估算传输时间
  -- （每块一次 modem send，游戏 tick 级），再加执行超时。
  local nchunks = math.ceil(#script / CHUNK)
  local transfer_budget = math.max(10, nchunks * 0.1)  -- 每块约 0.1s
  local frame = v6_wait(self, sid, timeout_s + transfer_budget, "lua_ok")
  if not frame then
    return resolve_timeout(self, "lua", timeout_s + transfer_budget, sid)
  end
  if frame.op == "lua_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end
  return { ok = true, result = v6_unescape(frame.payload or "") }
end

-- hw(target, method, ...) → {ok=true, result=..., results={...}} | {ok=false, err=...}
--
-- 结构化硬件调用：直接调对端组件方法，不用写 Lua 代码。
--   target: 组件地址 | 类型名（"robot"/"modem"/...）| "" 或 "robot" 简写
--   method: 方法名
--   其余参数按类型自动编码（boolean/number/string）
--
-- 例：
--   h:hw("robot", "forward")            -- 前进一格
--   h:hw("robot", "placeDown")          -- 向下放置
--   h:hw("inventory_controller", "getStackInInternalSlot", 1)
--   h:hw("", "moveYTo", 2)              -- 简写：第一个 robot 组件
--
-- 返回 results 是全部返回值的数组（多数组件方法返回 1-2 个值）。
-- hw_doc(target, method) -> {ok=true, doc=...}
-- 复用 OC 官方 component.doc（对齐 components -l 的文档来源）
function M_h:hw_doc(target, method)
  return self:hw(target, "__doc", method)
end

-- hw_list(target) -> {ok=true, methods={{name=..., doc=...}, ...}, total=N}
-- 复用 OC 官方 component.methods + component.doc（对齐 components -l）
function M_h:hw_list(target)
  local r = self:hw(target, "__list")
  if not r.ok then return r end
  local methods = {}
  local total = nil
  -- 行分隔符是 \x01（host 侧用控制字符规避 modem 对换行的处理）
  for line in tostring(r.result or ""):gmatch("[^\1]+") do
    -- 首行是元信息 "#addr=... total=N"
    local t = line:match("^#addr=.*total=(%d+)")
    if t then
      total = tonumber(t)
    else
      -- name/doc 用 \x02 分隔（host 侧避开 hw 的 \t 多返回值分隔符）
      local name, doc = line:match("^([^\2]*)\2?(.*)$")
      if name and name ~= "" then
        methods[#methods + 1] = { name = name, doc = doc or "" }
      end
    end
  end
  return { ok = true, methods = methods, count = #methods, total = total }
end

function M_h:hw(target, method, ...)
  if type(method) ~= "string" or method == "" then
    return { ok = false, err = "hw: method must be a non-empty string" }
  end
  target = target or ""

  -- 编码参数：制表符分隔，字符串里的 \t \n \\ 转义
  local n = select("#", ...)
  local parts = {}
  for i = 1, n do
    local v = select(i, ...)
    local t = type(v)
    if t == "boolean" or t == "number" then
      parts[i] = tostring(v)
    elseif t == "string" then
      parts[i] = (v:gsub("\\", "\\\\"):gsub("\t", "\\t"):gsub("\n", "\\n"))
    elseif v == nil then
      parts[i] = "nil"
    else
      return { ok = false, err = "hw: unsupported arg type " .. t }
    end
  end
  local argstr = table.concat(parts, "\t")

  local payload = v6_escape(target) .. "|" .. v6_escape(method)
  if argstr ~= "" then
    payload = payload .. "|" .. v6_escape(argstr)
  end

  local id = v6_next_id(self)
  local ok, err = v6_send(self, string.format("v6|%d|hw|%s", id, payload))
  if not ok then
    return { ok = false, err = "send failed: " .. tostring(err) }
  end
  -- 服务端回 hw_ok（成功）或 hw_err（失败）；两者都是终帧。
  local frame = v6_wait(self, id, self.op_timeout, "hw_ok")
  if not frame then
    return resolve_timeout(self, "hw", self.op_timeout, id)
  end
  if frame.op == "hw_err" or frame.status ~= "ok" then
    return { ok = false, err = frame.payload }
  end

  -- 解析结果：制表符分隔，反转义
  local results = {}
  local raw = frame.payload or ""
  if raw ~= "" then
    for piece in (raw .. "\t"):gmatch("([^\t]*)\t") do
      local v
      if piece == "nil" then
        v = nil
      elseif piece == "true" then
        v = true
      elseif piece == "false" then
        v = false
      else
        local num = tonumber(piece)
        if num then
          v = num
        else
          v = piece:gsub("\\t", "\t"):gsub("\\n", "\n"):gsub("\\\\", "\\")
        end
      end
      results[#results + 1] = v
    end
  end
  return { ok = true, result = results[1], results = results }
end

-- 便捷封装：机器人移动/操作（等价于 h:hw("robot", ...)）
function M_h:robot(method, ...)
  return self:hw("robot", method, ...)
end

-- 便捷封装：组件调用（等价于 h:hw(addr_or_type, ...)）
function M_h:component(addr_or_type, method, ...)
  return self:hw(addr_or_type, method, ...)
end

-- 关闭（关本端端口；keepalive 线程见 closed 自行退出）。幂等。
function M_h:close()
  if not self.closed then
    local comp = require("component")
    pcall(comp.invoke, self.modem, "close", self.port)
    self.closed = true
  end
end

-- ── v6 原始帧原语导出（测试/调试钩子; 正式代码请用公开方法）────────
-- e2e 的 cancel 测试需要"先发起长 exec 拿到 id, 再 cancel 该 id",
-- 公开 API 的 exec 是同步阻塞的, 故导出底层原语:
--   remote._v6.next_id(h)      → 下一个消息 id
--   remote._v6.send(h, req)    → (ok, err) 发一帧原始 v6 请求
--   remote._v6.wait(h, id, timeout, terminal_op, on_frame) → 帧 | nil
--   remote._v6.escape/unescape(s)
--   remote._v6.split_first(s)  → (a, b|nil) 切第一个未转义 '|'
M._v6 = {
  next_id = v6_next_id,
  send = v6_send,
  wait = v6_wait,
  escape = v6_escape,
  unescape = v6_unescape,
  parse_frame = v6_parse_frame,
  split_first = v6_split_first,
}

return M
