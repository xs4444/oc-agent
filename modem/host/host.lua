-- remote_host.lua v6.0 — v6 协议服务器 (Phase 2, 运行在远控机/机器人)
-- 配套客户端: remote_client.lua (主控侧, v6 自动探测)
-- 协议规范: docs/REMOTE_PROTOCOL.md §4
--
-- 协议代际: v5 一次性协议 (remote_debug.lua / 端口 8001) 已于 2026-09-14
--   整体退役 (它是本协议的严格子集, 且同机双守护会互抢事件) ——
--   本文件是当前唯一守护。以下为相对 v5 的能力差异 (历史记录):
--   - 消息 ID 多路复用: 信封 v6|<id>|<op>|<payload>, 每条回复回显 id,
--     多个 op 可同时在飞 (对照 ssh 通道 ID; session.c:2344)
--   - exec 流式: out/err 真流分离 (cmd > out 2> err), ≤7000B 分块
--     exec_chunk + 终帧 exec_done (对照 ssh: 流数据先于 exit-status 帧)
--   - read/write 分块: file_chunk/file_done, write_start/write_chunk/
--     write_done —— 大文件不再受 v5.2 一次性 6000B 限制
--   - cancel: 杀指定 id 的 exec 线程 + 清理临时文件 (对照 ssh signal
--     通道请求, session.c:2350)
--   - auth (v6.1): AUTH_TOKEN 非空时, 对端首帧必须 auth|<token>
--
-- 硬约束 (docs §2/§8 实证坑清单):
--   - modem 单包 8192B → 块载荷 ≤7000B (留信封余量)
--   - 1MB RAM → 并发文件传输 ≤4、并发 exec ≤4 (块逐块进出, 不整文件进内存)
--   - 全墙钟 computer.uptime() (os.clock 是 CPU 时间, 坑 #1)
--   - fs.remove or fs.delete 跨版本 (坑 #2); 本版本无 fs.move → 流式拷贝实现
--   - 纯文本 + 转义 (JSON 解析有 bug, 坑 #5); payload 内管道转义为 \|
--   - lua 脚本崩溃 ≠ shell.execute 失败 (坑 #12): exec_done code 只是
--     shell 层信号, 崩溃行在 out/err 流里
--
-- 守护心跳 (2026-09-17, 见下方"守护心跳"段): 本守护在运行期间每 5s 刷新
--   <BEAT_DIR>/.remoted_beat_<PORT> (内容 = 墙钟 computer.uptime()), 供
--   start_all.lua 判活。起因是真机实测数小时停机: openPorts 是组件级状态,
--   进程死亡不清端口, 而旧版启动器用"一次性标记"判活 → 守护中途死亡后再也
--   起不来 (详见下方段落与 start_all.lua 顶部说明)。

local component = require("component")
local event = require("event")
local thread = require("thread")
local computer = require("computer")
local fs = require("filesystem")
local process = require("process")

-- 墙钟辅助 (坑 #1: os.clock 是 CPU 时间)
-- 2026-11-24 内聚审计: 走共享 clock 模块（与 client 同源），
-- 由 scripts/build_ocremote.py 内联。
local clock = require("shared.clock")
local computer_uptime = clock.now
local function computer_address() return computer.address() end
local function computer_freeMemory() return computer.freeMemory() end
local function computer_totalMemory() return computer.totalMemory() end

-- 自定位: 解析本脚本自身所在目录 (不硬编码路径)。
-- 与 start_all.lua 的 self_dir() **逐字保持一致** —— 心跳目录的候选 2 是
-- "脚本同目录", 两边若解析出不同目录, 软盘场景下启动器读的心跳和守护写的
-- 心跳就不是同一个文件, 判活立即失效。
-- 真机实证陷阱 (2026-09-16): 直觉写法 debug.getinfo(1,"S").source 在
--   OpenOS 上**拿不到本脚本路径**, 恒退化为 "."。两个原因叠加:
--     1. OpenOS sandbox 把 debug.getinfo 包了一层
--        (machine.lua: `debug = { getinfo = function(...) ... end }`),
--        包装函数**加了一帧** → level 1 指向包装函数自身, source 形如
--        "=machine"/"=bios" (无 "/") → 取目录失败 (真身在第 2 级);
--     2. `bin/lua.lua` 用 `load(buffer, "="..filename)` → chunkname 以 "="
--        开头, 故真身 source 是 "=/mnt/3e9/remote_host.lua" (**无 @ 前缀**),
--        必须同时剥 "@" 与 "=", 否则目录会带上 "=" 而 fs.exists 永远失败。
--   修法: 逐级探测 1..4, 取第一个"像本脚本路径"的 source (含 "/" 且 .lua 结尾)。
--   **本函数只是优化**: resolve_beat_dir() 另有 /home 与挂载扫描兜底。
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

local function find_modem()
  for addr, ctype in pairs(component.list()) do
    if ctype == "modem" then
      return addr
    end
  end
  return nil
end

local modemAddr = find_modem()
if not modemAddr then
  print("ERROR: no modem found")
  os.exit(1)
end

local PORT = 8100  -- v6 唯一守护端口 (v5/8001 已退役; 9090/9091/9092 = subagent)

-- ── 守护心跳 (2026-09-17) ────────────────────────────────────────
-- 为什么需要心跳: OpenComputers 的 modem 端口 openPorts 是**组件级**集合
--   (NetworkCard.scala:39), 只在电脑断开 / 收到 computer.stopped|started 时
--   清空 (:136-143 openPorts.clear()) —— **守护进程死亡不清端口**。故
--   isOpen(PORT) 无法区分"有活守护"与"守护已崩、端口粘住"。
--   配套的 start_all.lua 原先用"一次性标记文件"判活, 而标记记录的是**本 boot
--   的 uptime**, 其判据 `stored <= computer.uptime()` 在本 boot 内恒真 ⇒
--   守护中途死亡后启动器**永久**打印 "marker fresh" 而拒绝重启 (真机实测
--   停机数小时, 机器人 uptime 163730s 证明它从未重启)。唯一恢复手段是
--   `lua start_all.lua -- --force`。
-- 修法: 守护在运行期间**持续刷新心跳文件**, 内容 = 刷新时刻的墙钟
--   computer.uptime()。启动器据此判断"心跳有多旧" ⇒ 守护活着心跳必然新鲜,
--   守护死亡心跳停止刷新 ⇒ 最多 BEAT_TTL(=20s) 后被判死并自动重启 (自愈)。
-- 节流必须用墙钟 computer_uptime() —— 绝不可用 os.clock() (CPU 时间, 本项目
--   实证过它导致 deadline 永不触发, 因为主循环大部分时间在 event.pull 阻塞,
--   CPU 时间几乎不增长)。
-- 注意：这里的写失败**只告警一次且绝不中断主循环**。磁盘写满 (OpenOS 空间
--   不足时 f:write 返回 (nil,"not enough space") 而**不抛错**) 是可能发生的,
--   而"守护因为写不出心跳就自杀"会把小问题放大成全通道死亡 —— 宁可丢掉
--   判活能力 (退化为下次全靠 --force) 也不能丢掉守护本身。反之 start_all
--   写不出占位心跳会失去 TOCTOU 保护, 但那边是启动瞬间, 影响面小。
local BEAT_INTERVAL = 5  -- s, 心跳刷新间隔 (墙钟)
local beat_warned = false  -- 写失败只在首次告警, 避免刷屏

-- 心跳目录解析: 与 start_all.lua 的 resolve_beat_dir() 保持**完全相同的顺序**
--   (a) /home → (b) 脚本自身目录 → (c) 任一非根挂载。写探针确认可写性。
--   两边必须解析到同目录, 否则心跳读写错位 → 判活失效。
--   二进制模式 "wb": 与全文件其余 io.open 一致 (文本模式按字符读写, 见下方
--   顶部"二进制安全"注释)。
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
  return "/home"  -- 放弃; write_beat 会告警一次并继续运行
end
local BEAT_DIR = resolve_beat_dir()

-- 临时文件目录：与心跳同源（都要求可写）。
-- 2026-11-25 修复：此前 outpath/errpath/temp 硬编码 "/home/..."，
-- 若 /home 只读（只读盘挂载）则所有 exec/write 全部失败，而心跳
-- 因为走了 resolve_beat_dir() 反而正常 —— 不一致。
local TMP_DIR = BEAT_DIR

-- 心跳文件名刻意与旧标记 (start_all.lua v6 旧版写的 .remoted_lock_<port>)
-- **不同名**: 真机 /home 上还残留旧标记, 同名会被当成"永远新鲜的心跳"从而
-- 复发同一个永久停机 bug。本文件只写 .remoted_beat_<port>。
local function beat_path(port)
  return BEAT_DIR .. "/.remoted_beat_" .. port
end

-- 写心跳。返回是否成功 (调用方主循环忽略返回值)。
-- 注意：io.open 可能返回 nil (目录不可写/空间不足), 必须检查 —— 否则
--   `f:write` 变成 "attempt to index a nil value" 直接把主循环打崩。
-- 注意：f:write 空间不足时返回 (nil,"not enough space") 而**不抛错** (坑 #12),
--   也必须检查, 否则心跳静默不更新却每次"都算成功"。
local function write_beat(path)
  local f = io.open(path, "wb")
  if not f then
    if not beat_warned then
      beat_warned = true
      print("WARNING: cannot write heartbeat " .. path .. " (判活失效, 守护继续运行)")
    end
    return false
  end
  local ok_write, werr = f:write(string.format("%.6f", computer_uptime()))
  f:close()
  if ok_write == nil then
    if not beat_warned then
      beat_warned = true
      print("WARNING: heartbeat write failed: " .. tostring(werr) .. " (守护继续运行)")
    end
    return false
  end
  return true
end

local beat_file = beat_path(PORT)


-- ── 单实例自防 (2026-09-15 真机实证) ──────────────────────────────
-- OpenOS 的 modem "open" 是**幂等**的: 同端口重复 open 不报错, 于是
-- **多个守护可以共存于同一端口**并各自应答 —— 表现为"单次 ping 收到
-- 2~3 条相同回复"(实测 v6|930001|pong|ok 收到 2 份)。上游 agent 每次
-- exec 只发一帧却收多份回复, 会反复误判、重试, 直至撞循环护栏。
-- 触发路径: rc 服务的 start() 与 shell 路径在 boot 期并发调用
-- start_all.lua, 二者都在对方写 marker 之前通过幂等检查 (TOCTOU)。
-- 故守护自身必须防御: 端口已被监听 = 已有实例 → 直接退出。
-- (注意：这里只判断, 不 close —— 关闭端口属于现有实例, 会打断它。)
local ok_open, already = pcall(component.invoke, modemAddr, "isOpen", PORT)
if ok_open and already then
  print("remote_host: port " .. PORT .. " already open — another instance is running; exiting")
  return
end
component.invoke(modemAddr, "open", PORT)
local isWireless = component.invoke(modemAddr, "isWireless")

-- v6.1 auth: 对端首帧必须 auth|<token>; 空 = 关闭认证 (启动时打印告警)
local AUTH_TOKEN = ""

-- 分块上限 —— 必须按**转义后**的线长算, 不是原始字节数!
--   escape() 最坏膨胀 2x (每个字节都可能是 | 或 \), 故:
--     线上长度 = 2*CHUNK + 信封(约 34B) <= 8192 (modem 单包)
--     -> CHUNK <= (8192-34)/2 ≈ 4079, 取 4000 留余量。
--   实证 (2026-09-15): CHUNK=7000 时, 一个 7000 字节的 '|' 文件 read 回来
--   只剩 3991 字节 (服务端仍报 size=7000) —— 转义后 14024B 超单包被静默截断;
--   同一文件的纯 'a' 版本 7000B 完好。**纯 ASCII 也不例外**, 只要含 | 或 \。
--   这与"非二进制模式"是两个独立成因, 症状相同(静默截断)。
-- ── 传输参数（2026-11-25 架构审计：从协议层剥离）────────────────
-- 此前 CHUNK/MAX_*/EXEC_OUTPUT_MAX 全部硬编码，且注释写明"为 modem 算的"
-- —— 传输层约束泄漏到协议层，换传输就要改协议代码。
-- 现由 src/shared/ocremote/transport.lua 按「传输类型 + 可用内存/磁盘」
-- 计算。modem profile 的 3800 由来见该模块注释（8192 单包 + 转义 2x）。
local transport = require("shared.transport")
local TP = transport.detect({ kind = "modem", dir = "/home" })

local CHUNK = TP.chunk_size            -- 走线块的原始**字节**上限

-- 注意：二进制安全 (2026-09-15 实证修复): 所有 io.open 一律带 "b" (rb/wb/ab)。
--   OpenOS 的 buffer 按 mode.b 决定 f:read(n) 的 n 是**字节**还是**字符**
--   (lib/core/full_buffer.lua:134-143 readBytesOrChars: mode.b → rawlen/string.sub,
--    否则 unicode.len/unicode.sub)。文本模式下 f:read(7000) 读 7000 个*字符*,
--   含中文时单块可达 ~21KB > modem 8192B 单包 → 静默截断。
--   实测: 31500B 的中文文件 io.open(path,"r") 读回只剩 15962B (而机器上文件
--   完好, 机器人自校验 len=31500)。write 侧同理会劈开多字节字符 → U+FFFD。
--   这正是本文件自身的注释被写坏(─ e29480 → efbfbd, 等长替换, size 校验查不出)
--   的原因 —— 非 ASCII 内容经 v6 read/write 必损坏, 而本项目文件满是中文。
local MAX_TRANSFERS = TP.max_transfers  -- 并发文件传输 (按内存缩放)
local MAX_EXECS = TP.max_execs          -- 并发 exec (按内存缩放)
local WRITE_GAP_TIMEOUT = TP.gap_timeout -- s, write_chunk 间隙超时 (墙钟)
local MAX_WRITE_SIZE = TP.max_file      -- 单文件上限 (按内存/磁盘缩放)

-- exec 输出上限（2026-11-25 磁盘风险修复）
--
-- 为什么必须有：`shell.execute(cmd .. " > out 2> err")` 把输出重定向到
-- 文件，**没有任何大小限制**。客户端跑 `cat /dev/urandom` 或 `find /`
-- 会一直写直到磁盘满。而 GTNH fork 的盘只有 1-4MB，写满后：
--   1. f:write 返回 (nil,"not enough space") 但不抛错（坑 #12）
--   2. shell.execute 继续跑，输出被静默丢弃
--   3. 但文件已占满所有空间
--   4. 守护自己的心跳写不进去 → 判活失效
--   5. 其他 op 的临时文件也写不进去 → 整个通道瘫痪
--
-- 取 256KB：足够容纳正常命令输出（ls/find/lua 脚本报错），又不会
-- 在 1MB 盘上撑死。超限时截断并明确告知客户端。
local EXEC_OUTPUT_MAX = TP.exec_output_max  -- per stream (out / err 各自)

-- ── 线上格式原语（共享模块，构建时内联）────────────────────────
-- 2026-11-24 内聚审计: escape/unescape/split_envelope/split_first 此前
-- 在本文件与 remote_client.lua 里**逐字重复**。协议原语必须两端严格一致,
-- 任何一侧单独改动都会造成静默的解析错位。现抽到 src/shared/ocremote/wire.lua,
-- 由 scripts/build_ocremote.py 内联进单文件产物（机器人 package.path 不可靠,
-- 不能运行时 require）。
local wire = require("shared.wire")
local libs = require("shared.libs")
local files = require("shared.files")
local escape = wire.escape
local unescape = wire.unescape
local split_envelope = wire.split_envelope
local split_first_unescaped = wire.split_first

local function send_reply(sender, payload)
  -- 单帧上限来自传输层（modem: 8000，tcp: 1MB）。
  -- 2026-11-25: 此前硬编码 8000 —— 换传输后仍被限死。
  if #payload > TP.max_frame then
    payload = payload:sub(1, TP.max_frame)
  end
  pcall(component.invoke, modemAddr, "send", sender, PORT, payload)
end

-- ── 状态 ─────────────────────────────────────────────────────────
local authenticated = {}  -- sender -> true (auth 开启时)
local running_exec = {}   -- sender..":"..id -> {thread, outpath, errpath}
local active_writes = {}  -- sender..":"..id -> {path, size, received, temp, last_wall, sender, id}
local active_lua = {}     -- sender..":"..id -> {script, size, received, last_wall, sender, id}
local aborted_lua = {}    -- sender..":"..id -> true（已中止，丢弃后续块）

local function exec_count()
  local n = 0
  for _ in pairs(running_exec) do n = n + 1 end
  return n
end
local function write_count()
  local n = 0
  for _ in pairs(active_writes) do n = n + 1 end
  return n
end

local fs_remove
-- 删文件，带重试。
--
-- 为什么需要重试（2026-11-25 ocvm 实证）：`shell.execute` 返回后，其
-- 子进程可能仍持有输出文件的句柄（OpenOS 的 fs.remove 对打开的文件
-- 会失败）。实测 exec 完成后 rh_out_*/rh_err_* 残留，而 cleanup_file
-- 确实被调用了 —— 是 fs.remove 静默失败。
--
-- 重试 3 次，每次间隔 0.1s（给子进程退出的时间）。仍失败则放弃 ——
-- 下次启动的 startup_cleanup 会兜底清掉。
local function cleanup_file(path)
  if not fs_remove then
    local fs = require("filesystem")
    fs_remove = fs.remove or fs.delete
  end
  for attempt = 1, 3 do
    local ok, err = pcall(fs_remove, path)
    if ok then
      -- 确认真的删掉了（fs.remove 对不存在的文件返回 false 而不抛错）
      local f = io.open(path, "rb")
      if not f then return true end
      f:close()
    end
    if attempt < 3 then os.sleep(0.1) end
  end
  return false
end

-- 无 fs.move 的流式 move (块拷贝 + 删源, RAM 峰值 ~14KB)
-- 本地操作, 不走线, 故可继续用较大块 (转义约束不适用)
-- 本地文件拷贝的块大小。**与传输无关**（不过网），此前误抄成 7000
-- （与 modem 的 7000 相近），实际应取内存友好的值。
local LOCAL_COPY_CHUNK = 65536
local function move_file(src, dst)
  local inf = assert(io.open(src, "rb"))
  local outf = assert(io.open(dst, "wb"))
  while true do
    local chunk = inf:read(LOCAL_COPY_CHUNK)
    if not chunk then break end
    -- 坑 #12: OpenOS 容量层空间不足时 f:write 返回 (nil,"not enough space")
    -- **不抛错**; 不检查返回值 = 静默丢数据却报成功(实测 50400B 只落 42000B)。
    local wr, werr = outf:write(chunk)
    if wr == nil then
      inf:close(); outf:close()
      error("no space: " .. tostring(werr))
    end
  end
  inf:close()
  outf:close()
  cleanup_file(src)
end

local function abort_write(key, w, reason)
  active_writes[key] = nil
  cleanup_file(w.temp)
  send_reply(w.sender, string.format("v6|%s|write_done|err|%s", w.id, escape(reason)))
end

-- 启动清理: 上次运行残留的 rh_* 临时文件 (所有在飞 op 随进程死亡)
local function startup_cleanup()
  local fs = require("filesystem")
  -- 扫 TMP_DIR（与临时文件写入位置一致）。同时扫 /home 兜底：旧版本
  -- 把临时文件写在 /home，升级后残留需要清掉（2026-11-25）。
  local dirs = { TMP_DIR }
  if TMP_DIR ~= "/home" then dirs[#dirs + 1] = "/home" end
  for _, dir in ipairs(dirs) do
    local ok_l, iter = pcall(fs.list, dir)
    if ok_l and iter then
      for name in iter do
        if name:sub(1, 3) == "rh_" then
          cleanup_file(dir .. "/" .. name)
        end
      end
    end
  end
end

-- ── ops ──────────────────────────────────────────────────────────

-- lua: 在守护进程内执行客户端下发的 Lua 脚本（同进程，非子进程）
--
-- 为什么必须有（2026-11-24 内聚审计）：
--   agent 侧早有 `lua` op（src/agent/remote.lua:382），ocremote 却没有 ——
--   同一个项目能力倒退。而 `exec` **不能替代**：它走 shell.execute 起
--   **子进程**，子进程有独立 Lua VM，拿不到守护进程的组件绑定，且 1MB
--   内存下每次起进程都很贵。
--
--   没有它，机器人操作只能一次一个 op：
--     h:hw("robot","forward")  -- 一次 modem 往返 ~50ms
--     h:hw("robot","forward")  -- 又一次
--   挖 100 个方块 = 400 次往返 = 20 秒。有它之后：
--     h:lua([[for i=1,100 do robot.forward() ... end]])  -- 1 次往返
--
-- payload: <script>（转义后的 Lua 源码）
-- 回复:    v6|<id>|lua_ok|ok|<tostring(返回值)>
--          v6|<id>|lua_err|err|<错误>
--
-- 看门狗：deadline 注入（照抄 agent 的实证结论，勿改回子线程方案）
--   agent 侧在 ocvm 两次实证失败：①子线程 waitForAll 长超时不可靠（守护
--   卡 100s+）②`while true do os.sleep(0) end` 紧循环会饿死全部其他线程
--   （守护+TUI 同冻结，t.kill 无机会生效）。
--   OC 协作式调度下 sleepless 紧循环**本就不可杀**（平台约束）—— 唯一
--   可靠锚点是脚本自己的 sleep 调用：包装注入的 os.sleep/computer.sleep，
--   sleep 内精确到期即 error 杀（无超调）。
--   **无 sleep 的死循环 = 冻结机器**（文档化，与 exec 子进程的 C++ 层
--   kill 不同 —— lua 脚本跑在守护线程里）。
-- 大小上限：按**可用内存**动态计算，而非写死 4KB。
--
-- 为什么不能写死（2026-11-24 用户指出）：典型 OC 内存是 1M/2M/4M，
-- 磁盘 1M/2M/4M。写死 4KB 在 4MB 机器上浪费 99% 空间，在 1MB 机器上
-- 又可能不够（一个稍复杂的脚本就超）。
--
-- 约束来源（两条硬线）：
--   1. **modem 单包 8192B** → 脚本必须分块传（复用 write 的 write_chunk
--      机制），单块 ≤CHUNK(3800)。所以脚本总大小不受单包限制。
--   2. **内存** → 脚本源码 + 执行时的变量 + 结果字符串同时在内存里。
--      取 freeMemory 的 1/8 作为脚本上限，1/8 作为结果上限，留 3/4 给
--      执行本身和守护。
--
-- 下限 4KB（再小没意义），上限 256KB（再大 1MB 机器必 OOM）。
local LUA_MIN_BYTES = 4096
local LUA_MAX_BYTES_CAP = TP.lua_max_bytes
local LUA_DEFAULT_TIMEOUT = 30  -- 默认 deadline（秒）

-- 按当前可用内存算脚本/结果上限。每次调用现算（内存会变）。
local function lua_limits()
  local ok, comp = pcall(require, "computer")
  local free = 0
  if ok and comp and comp.freeMemory then
    local ok2, f = pcall(comp.freeMemory)
    if ok2 and type(f) == "number" then free = f end
  end
  if free <= 0 then
    -- 拿不到内存信息时用保守值
    return LUA_MIN_BYTES, LUA_MIN_BYTES
  end
  local script_max = math.floor(free / 8)
  if script_max < LUA_MIN_BYTES then script_max = LUA_MIN_BYTES end
  if script_max > LUA_MAX_BYTES_CAP then script_max = LUA_MAX_BYTES_CAP end
  -- 结果上限受**两条**约束，取小者：
  --   1. 内存（与脚本同量级，free/8）
  --   2. **modem 单包 8192B** —— 结果走单帧 lua_ok 回传，send_reply 有
  --      8000B 硬截断。若 result_max 只按内存算（256KB），结果会被
  --      send_reply 静默切掉，连 "...(truncated)" 标记都留不下
  --      （2026-11-24 ocvm 实证：T9 返回 7985B 且无 truncated 标记）。
  --      留 200B 给信封 + 转义膨胀（转义最多翻倍，故取 3800）。
  local result_max = math.min(script_max, 3800)
  return script_max, result_max
end

-- 执行脚本（单包与分块两条路径共用）
local function lua_exec(sender, id, script)
  local script_max, result_max = lua_limits()
  if #script > script_max then
    send_reply(sender, string.format("v6|%s|lua_err|err|lua: script too large (%d > %d bytes, free mem based)",
      id, #script, script_max))
    return
  end

  local cap = LUA_DEFAULT_TIMEOUT
  local deadline = computer_uptime() + cap

  -- deadline 注入：包装 os.sleep / computer.sleep，到期即 error
  local function kill_at_deadline(s, real_sleep)
    s = s or 0
    local rem = deadline - computer_uptime()
    if rem < s then
      if rem > 0 then real_sleep(rem) end
      error("deadline exceeded after " .. cap .. "s (killed at sleep)", 0)
    end
    real_sleep(s)
  end

  local injected = {}
  local wos = {}
  for k, v in pairs(os) do wos[k] = v end
  wos.sleep = function(s) kill_at_deadline(s, os.sleep) end
  injected.os = wos

  local ok_c, comp = pcall(require, "computer")
  if ok_c and type(comp) == "table" then
    local wc = {}
    for k, v in pairs(comp) do wc[k] = v end
    wc.sleep = function(s) kill_at_deadline(s, function(x) comp.sleep(x) end) end
    injected.computer = wc
  end

  -- component 必须注入：守护线程上下文无 component 全局（agent 侧实证
  -- "attempt to index a nil value (local 'comp')"）。机器人操作全靠它。
  local ok_k, komp = pcall(require, "component")
  if ok_k and type(komp) == "table" then injected.component = komp end

  -- 便捷别名：脚本里直接写 robot.forward() 而不必 component.robot.forward()
  if injected.component then
    local ok_r, robot = pcall(function() return injected.component.robot end)
    if ok_r and robot then
      injected.robot = robot
      -- 不注入 robot_api（2026-11-25 删除）。
      -- 理由：lua op 本身已解决往返问题（一次 op 跑完整脚本），
      -- robot_api 并不减少往返；而它 310 行代码在 1MB 机器人上是真实开销。
      -- agent 用原生 robot.forward() 即可（oc_libs 能发现 robot 库）。
      -- 唯一需要注意的坑已写进 docs/REMOTE_PROTOCOL.md：
      -- robot 方法失败返回 (nil, reason) 而非 false。
    end
  end

  -- 库发现（2026-11-25）：让 agent 实时知道有哪些库可用。
  -- OpenOS 自带 26 个 /lib/*.lua + 组件库（robot 等），但 agent 不知道。
  -- 写死清单不行 —— 用户随时可能装新库到 /home/lib/ 或 /usr/lib/。
  -- 故提供运行时扫描：oc_libs.names() / scan() / has() / describe()。
  injected.oc_libs = libs

  local script_env = setmetatable(injected, {__index = _G})
  local loadfn = load or loadstring
  local f, lerr = loadfn(script, "=ocremote-lua", "t", script_env)
  if not f then
    send_reply(sender, string.format("v6|%s|lua_err|err|lua: load failed: %s",
      id, escape(tostring(lerr))))
    return
  end

  local ok_run, result = pcall(f)
  if not ok_run then
    send_reply(sender, string.format("v6|%s|lua_err|err|lua: %s",
      id, escape(tostring(result))))
    return
  end

  local out
  if result == nil then
    out = "(no return value)"
  else
    out = tostring(result)
  end
  if #out > result_max then
    out = out:sub(1, result_max) .. "...(truncated)"
  end
  send_reply(sender, string.format("v6|%s|lua_ok|ok|%s", id, escape(out)))
end

-- lua op 入口：payload 为空 → 分块模式（等 lua_chunk）；否则单包执行。
--
-- 为什么要分块（2026-11-24）：modem 单包 8192B，而脚本上限按可用内存
-- 动态算（4KB~256KB）。超过 ~3800B 的脚本单包发不完，必须复用 write 的
-- 分块机制。
--
-- 分块协议（与 write 同形，客户端无需学新东西）：
--   1. 客户端发 `lua|`（payload 空）→ 服务端回 `lua_start|ok`
--   2. 客户端发 `lua_chunk|<seq>|<≤CHUNK B>` 若干次
--   3. 服务端收满后执行，回 `lua_ok` / `lua_err`
local function handle_lua(sender, id, payload)
  local raw = unescape(payload or "")
  if raw == "" then
    -- 分块模式：登记，等 lua_chunk
    local key = sender .. ":" .. id
    active_lua[key] = {
      script = {}, size = nil, received = 0,
      last_wall = computer_uptime(), sender = sender, id = id,
    }
    send_reply(sender, string.format("v6|%s|lua_start|ok", id))
    return
  end
  -- 单包模式
  lua_exec(sender, id, raw)
end

-- lua_chunk: seq|<escaped ≤CHUNK B>
-- 与 write_chunk 的差别：脚本在**内存**里拼（不落盘），故有内存上限。
local function handle_lua_chunk(sender, id, payload)
  local key = sender .. ":" .. id
  local w = active_lua[key]
  if not w then
    -- 会话已中止（超限/超时）。客户端可能还在发剩余块 —— 静默丢弃，
    -- 只在**首个**迟到块回一次错，避免刷屏（2026-11-24 ocvm 实证：
    -- 400KB 脚本超限后客户端继续发 100+ 块，每块都回错会刷爆日志）。
    local aborted = aborted_lua[key]
    if not aborted then
      aborted_lua[key] = true
      send_reply(sender, string.format("v6|%s|lua_err|err|no lua in progress (aborted)", id))
    end
    return
  end
  local _, data_s = split_first_unescaped(payload or "")
  local data = unescape(data_s or "")
  w.script[#w.script + 1] = data
  w.received = w.received + #data
  w.last_wall = computer_uptime()

  -- 内存保护：拼到一半就超上限则中止（不等收完）
  local script_max = lua_limits()
  if w.received > script_max then
    active_lua[key] = nil
    aborted_lua[key] = true
    send_reply(sender, string.format("v6|%s|lua_err|err|lua: script too large (%d > %d bytes)",
      id, w.received, script_max))
    return
  end

  -- 客户端用空 chunk 表示结束（与 write 的 size 声明不同 —— 脚本长度
  -- 事先不知道，故用终止标记）
  if data == "" then
    active_lua[key] = nil
    aborted_lua[key] = nil
    lua_exec(sender, id, table.concat(w.script))
  end
end

-- hw: 结构化硬件调用（不写 Lua 代码，直接调组件方法）
--
-- payload 格式: <target>|<method>|<arg1>\t<arg2>\t...
--   target  = 组件地址，或类型名（如 "robot"/"modem"/"inventory_controller"），
--             或 "robot" 简写（自动找第一个 robot 组件）
--   method  = 方法名
--   args    = 制表符分隔的参数，每个参数按字面量解析：
--             true/false → boolean, 纯数字 → number, 其余 → string
--
-- 回复: v6|<id>|hw|ok|<result>\t<result2>...  或  v6|<id>|hw|err|<msg>
--
-- 为什么不用 JSON: 机器人内存紧张（1MB），且 OpenOS 无内置 json 库。
-- 制表符分隔足够表达 robot.move/placeDown/component.invoke 这类调用。
local function hw_parse_arg(s)
  if s == "true" then return true end
  if s == "false" then return false end
  if s == "nil" then return nil end
  local n = tonumber(s)
  if n then return n end
  return s
end

local function hw_encode_result(...)
  local n = select("#", ...)
  local parts = {}
  for i = 1, n do
    local v = select(i, ...)
    local t = type(v)
    if t == "nil" then
      parts[i] = "nil"
    elseif t == "boolean" or t == "number" then
      parts[i] = tostring(v)
    elseif t == "string" then
      -- 字符串里的制表符/换行转义，避免破坏分隔
      parts[i] = (v:gsub("\\", "\\\\"):gsub("\t", "\\t"):gsub("\n", "\\n"))
    else
      parts[i] = "<" .. t .. ">"
    end
  end
  return table.concat(parts, "\t")
end

local function hw_resolve_target(target)
  -- 空串或 "robot" 简写：优先 robot，没有则报错（不静默回退到任意组件）
  if target == "" or target == "robot" then
    for addr in component.list("robot") do
      return addr
    end
    return nil, "no robot component on this host"
  end
  -- 先当类型名找（"computer"/"modem"/"inventory_controller" ...）
  for addr in component.list(target) do
    return addr
  end
  -- computer 是特殊组件：component.list("computer") 可能为空，
  -- 但 component.computer 代理始终可用。
  -- 注意（2026-11-25 ocvm 实测）：proxy 上的 `address` 是**字符串字段**，
  -- 不是函数 —— 写成 `component.computer.address()` 会报
  -- "attempt to call a string value (field 'address')"。
  if target == "computer" then
    local ok, caddr = pcall(function() return component.computer.address end)
    if ok and type(caddr) == "string" then
      return caddr
    end
  end
  -- 用 OC 正式 API `component.get` 解析缩写地址（api/component.md:24-25）
  -- 它支持按类型过滤，且与 component.proxy 的解析规则一致。
  local ok_get, full = pcall(component.get, target)
  if ok_get and type(full) == "string" then
    return full
  end

  -- 再当地址试
  local ok, ctype = pcall(component.type, target)
  if ok and ctype then
    return target
  end
  return nil, "no such component: " .. target
end

local function handle_hw(sender, id, payload)
  local raw = unescape(payload or "")
  local target, rest = split_first_unescaped(raw)
  if not rest then
    send_reply(sender, string.format("v6|%s|hw_err|err|hw: bad payload (want target|method|args)", id))
    return
  end
  local method, argstr = split_first_unescaped(rest)
  if not method or method == "" then
    send_reply(sender, string.format("v6|%s|hw_err|err|hw: missing method", id))
    return
  end

  local addr, terr = hw_resolve_target(target)
  if not addr then
    send_reply(sender, string.format("v6|%s|hw_err|err|%s", id, escape(terr)))
    return
  end

  -- 解析参数
  local args = {}
  if argstr and argstr ~= "" then
    for piece in (argstr .. "\t"):gmatch("([^\t]*)\t") do
      args[#args + 1] = hw_parse_arg(piece)
    end
  end

  -- 元方法（2026-11-25 审计补全，复用 OC 官方 API）
  -- 依据 repos/opencomputers/.../loot/openos/bin/components.lua:33-45：
  --   `component.doc(address, name)` 取方法文档
  --   `component.proxy(address)` 遍历取方法名
  -- 这两个是 OC 正式 API，比我们自建的方法枚举更稳。
  if method == "__doc" then
    local ok_d, doc = pcall(component.doc, addr, args[1])
    if not ok_d then
      send_reply(sender, string.format("v6|%s|hw_err|err|%s", id, escape(tostring(doc))))
      return
    end
    send_reply(sender, string.format("v6|%s|hw_ok|ok|%s", id, escape(tostring(doc or ""))))
    return
  end

  if method == "__list" then
    -- 列出该组件的所有方法名（含文档），对齐 components -l 的输出。
    -- 优先用 OC 正式 API `component.methods(address)`
    -- （api/component.md:12-13：返回 {方法名 = 是否直接调用}），
    -- 它比遍历 proxy 可靠 —— proxy 在部分实现（如 ocvm）里只暴露少数成员。
    local names = {}
    local ok_m, methods = pcall(component.methods, addr)
    if ok_m and type(methods) == "table" then
      for name in pairs(methods) do names[#names + 1] = name end
    end
    -- 回退：methods 不可用时遍历 proxy
    if #names == 0 then
      local ok_p, proxy = pcall(component.proxy, addr)
      if ok_p and proxy then
        for name, member in pairs(proxy) do
          local t = type(member)
          if t == "table" or t == "function" then names[#names + 1] = name end
        end
      end
    end
    if #names == 0 then
      send_reply(sender, string.format("v6|%s|hw_err|err|no methods for %s", id, escape(tostring(addr))))
      return
    end
    table.sort(names)
    local lines = {}
    for _, name in ipairs(names) do
      local ok_d, doc = pcall(component.doc, addr, name)
      local d = (ok_d and doc) and tostring(doc) or ""
      -- 文档可能含换行，压成单行。
      -- 同时剥掉控制字符（\x01/\x02 是 __list 的分隔符，若 doc 里出现
      -- 会破坏客户端解析；%s 不匹配这些字符，必须显式处理）。
      d = d:gsub("%s+", " "):gsub("[%z\1-\8\11\12\14-\31]", "")
      -- 用 \x02 分隔 name/doc：hw 的返回值用 \t 分隔多返回值，
      -- 若这里也用 \t 会被客户端当成第二个返回值（实测只收到第一行）。
      lines[#lines + 1] = name .. "\2" .. d
    end
    -- 行分隔符用 \x01：modem 传输对换行可能有特殊处理（实测 234 字节
    -- 只送达 78 字节），改用不可见控制字符规避。
    --
    -- 不额外加元信息行（2026-11-25 review 修正）：此前首行是
    -- "#addr=<地址> total=<N>"，客户端靠认 "#addr=" 前缀区分元信息与
    -- 方法名。但 `#` 前缀是**自创约定**，OC 源码与 269 页文档里零匹配
    -- （OC 的 lshw 用表头 + 列对齐，不用前缀）。自创约定只存在于实现者
    -- 脑中，改格式时客户端会静默把元信息当成方法名。
    -- 现在客户端直接数行数即可，无需元信息。
    local SEP = "\1"
    send_reply(sender, string.format("v6|%s|hw_ok|ok|%s", id,
      escape(table.concat(lines, SEP))))
    return
  end

  local ok, r1, r2, r3 = pcall(component.invoke, addr, method, table.unpack(args))
  if not ok then
    send_reply(sender, string.format("v6|%s|hw_err|err|%s", id, escape(tostring(r1))))
    return
  end
  send_reply(sender, string.format("v6|%s|hw_ok|ok|%s", id, hw_encode_result(r1, r2, r3)))
end

-- 杀掉某个 exec 派生出的所有子进程。
--
-- 为什么需要（2026-11-24 ocvm 实测）：`thread.kill()` 只把 Lua 协程标记为
-- dead，**shell.execute 启动的子进程完全不受影响**。实测 `sleep 5`：
--   kill 前进程数 5 → kill 后仍是 5 → 6 秒后仍是 5（子进程跑完才消失）
-- 后果：cancel 后 wget/install/sleep 继续吃 CPU 和内存（机器人只有 1MB），
-- 且它们的 stdout 写到已被 cleanup_file 删除的临时文件（fd 还开着，写入丢失）。
--
-- 做法：exec 启动前拍进程快照，cancel 时把「快照之后新增的」进程 close 掉。
-- 用快照差集而不是按 path 匹配，因为 path 可能是 "function: 0x..." 这种
-- 匿名值，无法可靠识别归属。
local function snapshot_procs()
  local snap = {}
  for th in pairs(process.list) do
    snap[th] = true
  end
  return snap
end

local function kill_new_procs(snap)
  local killed = 0
  for th, p in pairs(process.list) do
    if not snap[th] then
      -- process.internal.close 对已死线程会 `process.info(thread).data` 取到 nil
      -- 而报 "attempt to index a nil value"（实测），先判活。
      local info = process.info(th)
      if info and info.data then
        pcall(process.internal.close, th)
        killed = killed + 1
      end
    end
  end
  return killed
end

-- exec: 工作线程跑 shell.execute (阻塞式), 完成后流式回传 out/err 两块
local function handle_exec(sender, id, payload)
  local cmd = unescape(payload or "")
  if cmd == "" then
    send_reply(sender, string.format("v6|%s|exec_done|err|exec: empty command", id))
    return
  end
  if exec_count() >= MAX_EXECS then
    send_reply(sender, string.format("v6|%s|exec_done|err|busy (max %d concurrent execs)", id, MAX_EXECS))
    return
  end
  local key = sender .. ":" .. id
  local outpath = TMP_DIR .. "/rh_out_" .. sender .. "_" .. id
  local errpath = TMP_DIR .. "/rh_err_" .. sender .. "_" .. id
  -- 先注册再 create: 若先 create, 快命令的工作线程可能在主线程写表前
  -- 完成并清表 → 主线程再写入表留下僵尸条目
  local entry = { outpath = outpath, errpath = errpath }
  running_exec[key] = entry
  local t = thread.create(function()
    -- 快照必须在 shell.execute 之前拍（此时子进程还没创建）
    entry.procsnap = snapshot_procs()
    local ok, res = pcall(function()
      local shell = require("shell")
      local fsmod = require("filesystem")

      -- 执行前空间预检。
      --
      -- 2026-11-25 修正：此前用 `fsmod.spaceAvailable(TMP_DIR)` —— 但
      -- **OC 没有这个函数**（全仓 grep 零匹配；`filesystem` 库只导出
      -- canonical/concat/get/realPath/mount/path/name/proxy/exists/
      -- isDirectory/list/open）。pcall 吞掉了"函数不存在"的错误，
      -- free 恒为 0，`if free > 0` 永远为假 —— 预检从未生效。
      --
      -- OC 的正确接口是文件系统代理上的 spaceUsed()/spaceTotal()
      -- （Capacity.scala:20-22，`bin/df.lua:47` 就是这么用的）。
      -- 注意 spaceTotal 可能是 math.huge（只读盘/无限容量），此时跳过检查。
      local free = 0
      local ok_proxy, proxy = pcall(fsmod.get, TMP_DIR)
      if ok_proxy and proxy then
        local ok_u, used = pcall(function() return proxy.spaceUsed() end)
        local ok_t, total = pcall(function() return proxy.spaceTotal() end)
        if ok_u and ok_t and type(used) == "number" and type(total) == "number"
           and total ~= math.huge then
          free = total - used
        end
      end
      if free > 0 and free < EXEC_OUTPUT_MAX then
        error(string.format(
          "insufficient disk space: %d bytes free, need >= %d (exec output cap)",
          free, EXEC_OUTPUT_MAX))
      end

      -- 真流分离 (2> 单独重定向 stderr; OpenOS sh 支持, full_sh.lua:42)
      local ok2, err2 = shell.execute(cmd .. " > " .. outpath .. " 2> " .. errpath)

      -- 后续处理全部包在 pcall 里，确保 cleanup 一定执行（finally 语义）。
      -- 2026-11-25 实证：cap_file/stream 任一处抛错都会跳过 cleanup_file，
      -- 在 1-4MB 盘上留下 rh_out_*/rh_err_* 残留（ocvm T5 leftovers=2）。
      local proc_ok, proc_err = pcall(function()

      -- 执行后截断（2026-11-25）
      -- shell.execute 是阻塞的，执行中无法干预。故执行完检查文件大小，
      -- 超限则截断到 EXEC_OUTPUT_MAX 并追加提示。截断而非删除：保留
      -- 前 256KB 对调试通常够用（错误信息一般在开头）。
      local function cap_file(path)
        local ok_s, size = pcall(fsmod.size, path)
        if not ok_s or type(size) ~= "number" or size <= EXEC_OUTPUT_MAX then
          return false, size
        end
        local inf = io.open(path, "rb")
        if not inf then return false, size end
        local head = inf:read(EXEC_OUTPUT_MAX)
        inf:close()
        local outf = io.open(path, "wb")
        if not outf then return false, size end
        local note = string.format(
          "\n...(truncated: %d bytes total, showing first %d)\n", size, EXEC_OUTPUT_MAX)
        local w1 = outf:write(head or "")
        local w2 = outf:write(note)
        outf:close()
        if w1 == nil or w2 == nil then return false, size end
        return true, size
      end
      local out_trunc, out_size = cap_file(outpath)
      local err_trunc, err_size = cap_file(errpath)

      local function stream(path, tag)
        local f = io.open(path, "rb")
        if not f then return end
        while true do
          local chunk = f:read(CHUNK)
          if not chunk then break end
          send_reply(sender, string.format("v6|%s|exec_chunk|ok|%s|%s", id, tag, escape(chunk)))
        end
        f:close()
      end
      stream(outpath, "out")
      stream(errpath, "err")

      -- 截断过就明确告知（否则客户端以为拿到的是完整输出）
      if out_trunc or err_trunc then
        send_reply(sender, string.format(
          "v6|%s|exec_chunk|ok|warn|output truncated to %d bytes (out=%s err=%s)",
          id, EXEC_OUTPUT_MAX,
          out_trunc and tostring(out_size) or "ok",
          err_trunc and tostring(err_size) or "ok"))
      end
      end)  -- pcall(处理段)

      -- 无论处理段成败，临时文件必须清理（finally 语义）
      cleanup_file(outpath)
      cleanup_file(errpath)

      if not proc_ok then
        error("exec post-process failed: " .. tostring(proc_err))
      end
      if not ok2 then
        error("exec failed: " .. tostring(err2))
      end
    end)
    if running_exec[key] == entry then
      running_exec[key] = nil
    end
    if ok then
      send_reply(sender, string.format("v6|%s|exec_done|ok|code=0", id))
    else
      -- 已捕获的 out/err 流先于终帧发出 (对照 ssh 流数据先于 exit-status)
      send_reply(sender, string.format("v6|%s|exec_done|err|code=1|%s", id, escape(tostring(res))))
    end
  end)
  entry.thread = t
end

-- read: 事件循环内联流式回传 (块逐块, 不整文件进内存)
local function handle_read(sender, id, payload)
  local path = unescape(payload or "")
  if write_count() + exec_count() >= MAX_TRANSFERS then
    send_reply(sender, string.format("v6|%s|file_done|err|busy (max %d concurrent transfers)", id, MAX_TRANSFERS))
    return
  end
  local f = io.open(path, "rb")
  if not f then
    send_reply(sender, string.format("v6|%s|file_done|err|cannot open %s", id, escape(path)))
    return
  end
  local total = 0
  while true do
    local chunk = f:read(CHUNK)
    if not chunk then break end
    total = total + #chunk
    send_reply(sender, string.format("v6|%s|file_chunk|ok|%s", id, escape(chunk)))
  end
  f:close()
  send_reply(sender, string.format("v6|%s|file_done|ok|size=%d", id, total))
end

-- write: 首帧声明 path|size → 建临时文件 → write_chunk 逐块追加 →
-- 收满 size 流式 move 到目标 → write_done
local function handle_write(sender, id, payload)
  local path, size_s = split_first_unescaped(payload or "")
  local size = tonumber(size_s or "0") or 0
  if path == "" or size <= 0 then
    send_reply(sender, string.format("v6|%s|write_done|err|write: bad path/size", id))
    return
  end
  if size > MAX_WRITE_SIZE then
    send_reply(sender, string.format("v6|%s|write_done|err|write: size > %d (max)", id, MAX_WRITE_SIZE))
    return
  end
  -- 磁盘预检（2026-11-25）：提前拒绝，不浪费传输。
  -- 用 OC 的 spaceUsed()/spaceTotal()（Capacity.scala:20-22），
  -- 不是不存在的 spaceAvailable。spaceTotal 为 math.huge 时跳过。
  do
    local ok_fs, fsmod = pcall(require, "filesystem")
    if ok_fs and fsmod then
      local ok_proxy, proxy = pcall(fsmod.get, TMP_DIR)
      if ok_proxy and proxy then
        local ok_u, used = pcall(function() return proxy.spaceUsed() end)
        local ok_t, total = pcall(function() return proxy.spaceTotal() end)
        if ok_u and ok_t and type(used) == "number" and type(total) == "number"
           and total ~= math.huge then
          local free = total - used
          if free < size then
            send_reply(sender, string.format(
              "v6|%s|write_done|err|insufficient disk: need %d, have %d", id, size, free))
            return
          end
        end
      end
    end
  end
  if write_count() + exec_count() >= MAX_TRANSFERS then
    send_reply(sender, string.format("v6|%s|write_done|err|busy (max %d concurrent transfers)", id, MAX_TRANSFERS))
    return
  end
  local temp = TMP_DIR .. "/rh_wt_" .. sender .. "_" .. id
  local f = io.open(temp, "wb")
  if not f then
    send_reply(sender, string.format("v6|%s|write_done|err|cannot create temp %s", id, escape(temp)))
    return
  end
  f:close()
  active_writes[sender .. ":" .. id] = {
    sender = sender, id = id, path = path, size = size,
    received = 0, temp = temp, last_wall = computer_uptime(),
  }
  send_reply(sender, string.format("v6|%s|write_start|ok", id))
end

-- write_chunk: seq|<escaped ≤CHUNK B>; 无逐块 ack (modem 可靠有序),
-- 客户端等 write_done 终帧
local function handle_write_chunk(sender, id, payload)
  local key = sender .. ":" .. id
  local w = active_writes[key]
  if not w then
    send_reply(sender, string.format("v6|%s|write_done|err|no write in progress", id))
    return
  end
  local _, data_s = split_first_unescaped(payload or "")
  local data = unescape(data_s or "")
  if w.received + #data > w.size then
    abort_write(key, w, "write aborted (oversize: got more than declared size)")
    return
  end
  local f = io.open(w.temp, "ab")
  if not f then
    abort_write(key, w, "write aborted (cannot append to temp)")
    return
  end
  -- 坑 #12: 空间不足时 f:write 返回 (nil, "not enough space") 而不抛错。
  -- 旧代码忽略返回值 -> 临时文件短于 w.size 却仍走到 move 并报成功。
  local wr, werr = f:write(data)
  f:close()
  if wr == nil then
    abort_write(key, w, "write aborted (no space: " .. tostring(werr) .. ")")
    return
  end
  w.received = w.received + #data
  w.last_wall = computer_uptime()
  if w.received == w.size then
    active_writes[key] = nil
    local ok_move, err_move = pcall(move_file, w.temp, w.path)
    if not ok_move then
      cleanup_file(w.temp)
      send_reply(sender, string.format("v6|%s|write_done|err|move failed: %s", id, escape(tostring(err_move))))
      return
    end
    send_reply(sender, string.format("v6|%s|write_done|ok|remote: %d bytes written to %s", id, w.size, escape(w.path)))
  end
  -- seq 字段当前协议不用 (modem 可靠有序, 无需按序校验); 保留信封字段供 v6.1 扩展
end

-- edit: 精确替换（字面量）。payload = <path>|<old>|<new>|<replace_all?>
-- 用 split_first_unescaped 逐段切，因为 old/new 里可能含 '|'（已转义）。
local function handle_edit(sender, id, payload)
  local raw = unescape(payload or "")
  local path, rest = split_first_unescaped(raw)
  if not rest then
    send_reply(sender, string.format("v6|%s|edit_err|err|edit: want path|old|new", id))
    return
  end
  local old_s, rest2 = split_first_unescaped(rest)
  if not rest2 then
    send_reply(sender, string.format("v6|%s|edit_err|err|edit: want path|old|new", id))
    return
  end
  local new_s, flags = split_first_unescaped(rest2)
  local replace_all = (flags == "all")
  local result, is_err = files.edit({
    path = path, old_string = old_s, new_string = new_s or "",
    replace_all = replace_all,
  })
  send_reply(sender, string.format("v6|%s|edit_%s|%s|%s", id,
    is_err and "err" or "ok", is_err and "err" or "ok", escape(result)))
end

-- append: 追加。payload = <path>|<content>
local function handle_append(sender, id, payload)
  local raw = unescape(payload or "")
  local path, content = split_first_unescaped(raw)
  if not content then
    send_reply(sender, string.format("v6|%s|append_err|err|append: want path|content", id))
    return
  end
  local result, is_err = files.append({ path = path, content = content })
  send_reply(sender, string.format("v6|%s|append_%s|%s|%s", id,
    is_err and "err" or "ok", is_err and "err" or "ok", escape(result)))
end

-- search: 按 glob 找文件。payload = <pattern>|<root>|<max_results>|<content?>
-- content = "1" 时改为搜索文件内容（对齐 OC 的 grep.lua）
local function handle_search(sender, id, payload)
  local raw = unescape(payload or "")
  local pattern, rest = split_first_unescaped(raw)
  local root, max_s, content_flag = nil, nil, nil
  if rest then
    root, rest = split_first_unescaped(rest)
    if rest then
      max_s, content_flag = split_first_unescaped(rest)
    end
  end
  local result, is_err = files.search({
    pattern = pattern,
    path = (root and root ~= "") and root or nil,
    max_results = tonumber(max_s),
    content = (content_flag == "1"),
  })
  send_reply(sender, string.format("v6|%s|search_%s|%s|%s", id,
    is_err and "err" or "ok", is_err and "err" or "ok", escape(result)))
end

local function handle_delete(sender, id, payload)
  local path = unescape(payload or "")
  -- fs.remove 对不存在的文件**返回 false 而不抛异常**（OpenOS 组件方法语义），
  -- 所以不能只看 pcall 的 ok —— 必须同时检查返回值，否则删不存在的文件
  -- 会误报成功（2026-11-24 ocvm 实测：OP_delete_err 期望失败却返回 ok=true）。
  local ok, removed, rerr = pcall(function()
    local fs = require("filesystem")
    local remove = fs.remove or fs.delete
    return remove(path)
  end)
  if ok and removed then
    send_reply(sender, string.format("v6|%s|delete_ok|ok|remote: deleted %s", id, escape(path)))
  else
    local reason = ok and (rerr or "file not found") or tostring(removed)
    send_reply(sender, string.format("v6|%s|delete_err|err|cannot delete %s: %s",
      id, escape(path), escape(tostring(reason))))
  end
end

-- cancel: 杀指定 id 的 exec 线程 + 清临时文件 + 补发该 exec 的终帧
local function handle_cancel(sender, id, payload)
  local target_id = payload or ""
  local r = running_exec[sender .. ":" .. target_id]
  if r then
    running_exec[sender .. ":" .. target_id] = nil
    -- 顺序要紧：先杀子进程，再杀协程。
    -- 反过来的话协程死了但 shell.execute 的子进程还活着（实测 sleep 5 在
    -- kill 后继续跑满 5 秒），且它们的 stdout 指向即将被删的临时文件。
    local killed = 0
    if r.procsnap then
      killed = kill_new_procs(r.procsnap)
    end
    pcall(r.thread.kill, r.thread)
    cleanup_file(r.outpath)
    cleanup_file(r.errpath)
    -- exec 侧终帧 (客户端 exec 收集器等待它, 不必干等超时)
    send_reply(sender, string.format("v6|%s|exec_done|err|cancelled", target_id))
    send_reply(sender, string.format("v6|%s|cancel_ok|ok|cancelled (killed %d procs)", id, killed))
    return
  end
  -- 也可能是被客户端放弃的**文件传输**。原先只认 exec, 于是传输槽位只能等
  -- 自然结束或 WRITE_GAP_TIMEOUT(=120s) 才释放 —— 与 exec 同类的槽位泄漏。
  -- 客户端超时后统一用 cancel 回收, 故这里也要覆盖 write 在飞的情形。
  local wkey = sender .. ":" .. target_id
  local w = active_writes[wkey]
  if w then
    -- 复用统一的中止路径: 清 active_writes + 删临时文件 + 发 write_done(err)
    abort_write(wkey, w, "cancelled")
    send_reply(sender, string.format("v6|%s|cancel_ok|ok|cancelled", id))
    return
  end
  send_reply(sender, string.format("v6|%s|cancel_err|err|no running op %s", id, escape(target_id)))
end

-- 主机名: 用 OpenOS **原生**机制 (/etc/hostname), 不自造文件。
--   OpenOS 的 computer.address() 只给一串 UUID, 而人类/LLM 需要的是
--   "这台是谁"。原生 hostname 机制完整可用:
--     · /etc/hostname 存名字 (bin/hostname.lua 读写)
--     · boot/94_shell.lua 开机自动 loadfile("/bin/hostname.lua")("--update")
--       → 设 $HOSTNAME / $HOSTNAME_SEPARATOR (PS1 提示符会显示它)
--     · 命令行 `hostname` 直接可查/可改
--   故我们只在 info 里透出它, 让主控侧一眼分清对端身份。
--   实测痛点(2026-09-15): 主控侧曾把"游戏机"与"机器人"的磁盘/文件搞混,
--   根因就是对端没有自报身份的东西 —— 这正是本字段要消除的。
--   返回: 名字 (首行, 去空白); 未设置 → "-" (显式区别于"名字为空")。
local function get_hostname()
  local f = io.open("/etc/hostname", "rb")
  if not f then return "-" end
  local line = f:read("*l")
  f:close()
  if not line then return "-" end
  line = line:gsub("^%s+", ""):gsub("%s+$", "")
  if line == "" then return "-" end
  -- hostname 会被塞进纯文本信封, 转义 '|' 与 '\\' 以免破坏字段切分
  return (line:gsub("\\", "\\\\"):gsub("|", "\\|"))
end

-- 服务发现应答体（2026-11-25，移植自两处参考实现）
--
-- 参考 1: OC 官方 network 软盘（loot/network/data/lib/network.lua:28-41）
--   ICMP ping 把 compid/pingid/payload 拼进数据串，应答原样透传 payload。
--   我们照此让 pong 携带服务自描述，而不是只有 "ok"。
--
-- 参考 2: CoffeeLink_OC-Sockets 的 SDP（src/socket.lua:489-503）
--   SDP_RESPONSE 回 {name, socketType, localPort}，客户端拼上 senderAddress
--   组成 {name, type, address, port}。我们沿用这个字段集合。
--
-- 格式: key=value 用 ';' 分隔（modem 单包很小，够用且无需 JSON）
--   name=<hostname>;type=robot|computer;port=8100;ver=6.0;mem=<freeKiB>
local function get_pong_payload()
  local kind = "computer"
  local ok_r, has_robot = pcall(function()
    return component.isAvailable("robot")
  end)
  if ok_r and has_robot then kind = "robot" end
  return "name=" .. get_hostname()
    .. ";type=" .. kind
    .. ";port=" .. tostring(PORT)
    .. ";ver=6.0"
    .. ";mem=" .. tostring(math.floor(computer_freeMemory() / 1024))
end

local function get_info_payload()
  local comps = {}
  for _, ctype in pairs(component.list()) do
    comps[#comps + 1] = ctype
  end
  table.sort(comps)

  -- arch / robot（2026-11-25 审计补全）
  -- 依据 repos/opencomputers/src/main/scala/li/cil/oc/server/machine/Machine.scala
  -- 的 @Callback 清单：getArchitecture / isRobot 都是正式 API。
  -- 用 pcall 保护：ocvm 未实现部分 computer 方法。
  local arch = "?"
  local ok_a, a = pcall(function() return computer.getArchitecture() end)
  if ok_a and type(a) == "string" then arch = a end

  local is_robot = "false"
  local ok_r, r = pcall(function() return computer.isRobot() end)
  if ok_r and r then is_robot = "true" end

  return "id=" .. tostring(computer_address())
    .. "|host=" .. get_hostname()
    .. "|uptime=" .. string.format("%.1f", computer_uptime())
    .. "|freeMem=" .. tostring(computer_freeMemory())
    .. "|totalMem=" .. tostring(computer_totalMemory())
    .. "|components=" .. table.concat(comps, ",")
    .. "|arch=" .. arch
    .. "|robot=" .. is_robot
    .. "|pd=modem/6.0"
end

-- ── 主循环 ───────────────────────────────────────────────────────
startup_cleanup()
print("Remote Host v6.0: " .. (isWireless and "wireless" or "wired"))
print("Addr: " .. modemAddr)
print("Port " .. PORT .. " open: " .. tostring(component.invoke(modemAddr, "isOpen", PORT)))
if AUTH_TOKEN == "" then
  print("WARNING: auth disabled (AUTH_TOKEN empty) — any machine in modem range can exec")
end
print("Waiting for commands... (Ctrl+C to stop)")

-- 启动即写一次心跳: 让"刚起来的守护"立刻可被判活 (否则要等第一个
-- BEAT_INTERVAL 周期, 而 start_all 若与守护几乎同时跑, 会在这 5s 窗口里
-- 看到"心跳过期"→ 误判并关掉我们刚打开的端口/重复拉起)。
write_beat(beat_file)
local last_beat = computer_uptime()

while true do
  -- 心跳刷新 (墙钟节流 BEAT_INTERVAL=5s)。放在循环最前, 保证即使本周期里
  -- 有阻塞的 op (exec/read/write 在飞) 也尽量按期更新。
  -- 用墙钟而非 os.clock: 见上方"守护心跳"段 (os.clock 是 CPU 时间, 主循环
  -- 大部分时间阻塞在 event.pull, CPU 时间几乎不增长 → 节流永不触发)。
  local beat_now = computer_uptime()
  if beat_now - last_beat >= BEAT_INTERVAL then
    last_beat = beat_now
    write_beat(beat_file)
  end
  -- 墙钟: 中止卡死的 write (write_chunk 间隙超时)
  local now = computer_uptime()
  for key, w in pairs(active_writes) do
    if now - w.last_wall > WRITE_GAP_TIMEOUT then
      abort_write(key, w, "write aborted (gap timeout " .. WRITE_GAP_TIMEOUT .. "s)")
    end
  end
  -- lua 分块同样要超时清理：脚本拼在**内存**里，卡住的分块会一直占着
  -- 已收到的部分（1MB 机器上很贵）。用同一个 WRITE_GAP_TIMEOUT。
  for key, w in pairs(active_lua) do
    if now - w.last_wall > WRITE_GAP_TIMEOUT then
      active_lua[key] = nil
      send_reply(w.sender, string.format("v6|%s|lua_err|err|lua aborted (gap timeout %ds)",
        w.id, WRITE_GAP_TIMEOUT))
    end
  end
  local sig = { event.pull(0.5) }
  if sig[1] == "modem_message" then
    local sender, port, data = sig[3], sig[4], sig[6]
    if port == PORT and type(data) == "string" then
      local parts = split_envelope(data)
      local magic, id, op, payload = parts[1], parts[2], parts[3], parts[4]
      -- 忽略"回复类" op（广播回环防护）。
      -- modem.broadcast 会把消息也投递给发送方自己；守护若把收到的回复帧
      -- （pong/hw/exec_done/...）当成新请求，会回 "unknown op" → 再收到
      -- → 无限回环（实测 143 条 pong|err|unknown op 刷爆日志）。
      -- 用 op 白名单比 sender 地址判断更可靠：ocvm 里同秒启动的实例
      -- 可能生成相同 modem 地址（srand(time)），地址比较会误伤。
      -- 只列"服务端才会发出"的 op；info/auth/ping/exec 等是请求 op，不能列。
      -- 只列"服务端才会发出"的 op。请求 op（ping/info/exec/hw/read/write/
      -- write_chunk/delete/cancel/auth）绝不能列，否则请求被静默丢弃。
      -- 2026-11-24 审计：此前漏了 file_done / write_start / delete，
      --   它们会被自己的广播回环收到 → 当成新请求 → 回 "unknown op" → 再收到
      --   → 无限递归。delete 与请求 op 同名，故回复改用 delete_ok/delete_err。
      local REPLY_OPS = {
        pong = true, info_ok = true, hw_ok = true, hw_err = true,
        lua_ok = true, lua_err = true, lua_start = true,
        exec_done = true, exec_chunk = true,
        file_chunk = true, file_done = true,
        read_done = true, write_start = true, write_done = true,
        delete_ok = true, delete_err = true,
        edit_ok = true, edit_err = true,
        append_ok = true, append_err = true,
        search_ok = true, search_err = true,
        cancel_ok = true, cancel_err = true,
        boot = true,
      }
      if REPLY_OPS[op] then
        op = nil
      end
      if not op then
        -- 回复帧，忽略
      elseif magic ~= "v6" then
        send_reply(sender, string.format("v6|0|boot|err|unknown envelope: %s", escape(tostring(magic))))
      elseif AUTH_TOKEN ~= "" and not authenticated[sender] then
        if op == "auth" then
          if unescape(payload or "") == AUTH_TOKEN then
            authenticated[sender] = true
            send_reply(sender, string.format("v6|%s|auth|ok", id))
          else
            send_reply(sender, string.format("v6|%s|auth|err|bad token", id))
          end
        else
          send_reply(sender, string.format("v6|%s|auth|err|auth required (send auth first)", id))
        end
      elseif op == "ping" then
        -- pong 携带服务自描述（移植 OC network 的 payload 透传 + SDP 的字段集）
        send_reply(sender, string.format("v6|%s|pong|%s", id, get_pong_payload()))
      elseif op == "info" then
        send_reply(sender, string.format("v6|%s|info_ok|ok|%s", id, get_info_payload()))
      elseif op == "exec" then
        handle_exec(sender, id, payload)
      elseif op == "lua" then
        handle_lua(sender, id, payload)
      elseif op == "lua_chunk" then
        handle_lua_chunk(sender, id, payload)
      elseif op == "hw" then
        handle_hw(sender, id, payload)
      elseif op == "read" then
        handle_read(sender, id, payload)
      elseif op == "write" then
        handle_write(sender, id, payload)
      elseif op == "write_chunk" then
        handle_write_chunk(sender, id, payload)
      elseif op == "edit" then
        handle_edit(sender, id, payload)
      elseif op == "append" then
        handle_append(sender, id, payload)
      elseif op == "search" then
        handle_search(sender, id, payload)
      elseif op == "delete" then
        handle_delete(sender, id, payload)
      elseif op == "cancel" then
        handle_cancel(sender, id, payload)
      else
        send_reply(sender, string.format("v6|%s|%s|err|unknown op", id, escape(tostring(op))))
      end
    end
  elseif sig[1] == "interrupted" then
    print("Interrupted, exiting (rh_* 临时文件下次启动时清理)")
    break
  end
end
