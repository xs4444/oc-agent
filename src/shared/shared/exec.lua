-- ═══════════════════════════════════════════════════════════════
-- shared.exec — 原生命令执行（分离 stdout/stderr + 真实退出码 + 增量流）
--
-- 为什么需要（2026-12-04）
-- ────────────────────────
-- 旧路径 `io.popen(cmd .. " 2>&1")` 有三个结构性缺陷：
--   1. 退出码丢失 —— `pipe.popen`（lib/pipe.lua:179-224）只接线 io 并返回
--      一个 buffer，**丢弃**子进程协程的返回值；`handle:close()` 也不返回
--      退出码。所以旧路径只能给 0/1（"有没有输出 / 有没有抛错"）。
--   2. stderr 被 `2>&1` 合并进 stdout —— 无法区分"程序输出"与"程序报错"。
--   3. 无增量接口 —— 只能 `read("*a")` 或分块读句柄；超时被杀时靠父线程
--      已读到的字节数碰运气。
--
-- 做法（源码依据：repos/opencomputers .../loot/openos）
-- ────────────────────────────────────────────────────
-- `lib/core/full_shell.lua:8-15` 的 `shell.execute` 本身就是
--   process.load(sh, nil, nil, command) + process.internal.continue(proc, env, command)
-- 并且**返回**协程的返回值。`lib/core/full_filesystem.lua:349-351` 的
-- `os.exit(code)` 是 `error({reason="terminated", code=code}, 0)`；
-- `lib/process.lua:67-71` 的 xpcall 处理器把它还原成 `msg.code or 0`
-- —— 所以协程返回值就是真实退出码。`lib/sh.lua:193-214` 的 `sh.execute`
-- 把它记进 `sh.internal.ec.last`（`sh.getLastExitCode()` 可读）。
--
-- 所以本模块不重写 shell，只做三件事：
--   ① 自己 `process.load` 拿到子进程协程（`shell.execute` 内部创建，外部
--      拿不到句柄），把 `process.info(proc).data.io[1]`/`[2]` 换成 sink 表；
--   ② 自己跑 `process.internal.continue` 的等价循环，每步把 sink 增量抽走；
--   ③ 在子进程协程内部、`sh.execute` 返回的**同一拍**读 `sh.getLastExitCode()`
--      （中间无 yield，不会被并发命令覆盖）。
--
-- 调用约定（源码依据 lib/core/full_shell.lua:8-15 + bin/sh.lua）
-- ──────────────────────────────────────────────────────────────
-- `shell.execute(command, env, ...)` 把 `(env, command, ...)` 交给 shell
-- 脚本；`bin/sh.lua` 非交互分支是 `return sh.execute(...)`，即
-- `sh.execute(env, command, ...)`（lib/sh.lua:193）。所以包装函数签名必须
-- 是 `function(env, cmd, ...)`，且 env 传 nil 时子进程继承父进程环境
-- （与 `pipe.popen` 的 `shell.execute(prog, env)` 行为一致）。
--
-- 并发隔离（源码依据）
-- ────────────────────
-- `lib/process.lua:106-108` 给每个子进程 `io.dup(fd)` 复制父进程的 io 表，
-- 所以替换子进程的 `data.io[1]`/`[2]` **不会**影响父进程或其它并发命令。
-- 不需要任何锁。
--
-- 重要坑（必须记住）
-- ──────────────────
-- ① sink 的 `write` **绝不能 yield**。它是在子进程协程里被 `print` /
--    `io.write` 同步调用的；一旦 yield，`process.internal.continue` 会把
--    这个 yield 当成"子进程请求事件"转发出去，语义彻底错乱。所以 write
--    只做内存追加（环形缓冲 + 增量队列）。
-- ② 协作式调度下，子进程不让出时父进程拿不到增量
--    （`for i=1,1e6 do print(i) end` 全程无 yield）。环形缓冲的上限就是
--    为此存在的内存保险 —— 超限丢最旧，`dropped` 记账。
-- ③ `bin/lua.lua` 吞退出码：它 `pcall(script)` 后只 `os.exit(false)`，
--    `{reason="terminated", code=7}` 的 `code` 字段被丢掉 → 任何经
--    `lua xxx.lua` 跑出来的命令退出码恒为 0。这是 `bin/lua.lua` 的实现
--    问题，**不是**框架限制（`cat`/`ls` 等真程序退出码准确）。本模块用
--    `code_trusted=false` 标注这类命令，调用方不得据此判失败。
-- ④ 超时后子进程无法强杀（协作式调度，与 io.popen 路径同形）：本模块
--    只在子进程的让出点检查 deadline，关掉 sink 防止污染结果，并
--    `process.internal.close` 摘掉进程表条目（防 process.list 泄漏）。
-- ═══════════════════════════════════════════════════════════════

local M = {}

-- 每流环形缓冲上限（字节）。默认 128KB —— 与 agent.remote 的
-- MAX_RESULT_HELD(256KB) 同量级，但两流合计不超过 256KB，
-- 4MB 机（真机 2MB 内存条）上留足余量。
local DEFAULT_LIMIT = 131072

-- ── 环形缓冲 sink ────────────────────────────────────────────────
-- 只实现子进程真正会调用的方法。调用点（源码依据）：
--   boot/00_base.lua:32-42  print → io.stdout:write(...) 然后 :flush()
--   lib/io.lua:117-119      io.write → io.output():write(...)
--   boot/03_io.lua:20-27    io.stderr → io.error() → data.io[2]
--   lib/buffer.lua:...      buffer:close → self.stream:close()
--
-- 两套数据：
--   chunks/head/len  —— 环形缓冲，`peek()` 取完整结果（超限丢最旧）
--   pending          —— 增量队列，`poll()` 取走自上次以来的新字节
-- 两者互不影响：流式消费不会让最终结果变空。
local sink = {}
sink.__index = sink

function sink:write(...)
  if self.closed then return nil, "bad file descriptor" end
  local n = select("#", ...)
  for i = 1, n do
    local v = select(i, ...)
    -- 与 lib/buffer.lua:write 一致：数字转字符串；其它类型宽松 tostring
    -- （buffer 用 checkArg 抛错，这里宽松处理——写日志不该因类型崩命令）
    if type(v) ~= "string" then v = tostring(v) end
    self:push(v)
  end
  return self
end

function sink:push(s)
  local n = #s
  if n == 0 then return end
  self.total = self.total + n

  -- 增量队列（流式出口）
  self.pending[#self.pending + 1] = s
  self.pending_len = self.pending_len + n

  -- 环形缓冲（最终结果）
  local chunks = self.chunks
  chunks[#chunks + 1] = s
  self.len = self.len + n
  while self.len > self.limit and self.head < #chunks do
    local h = chunks[self.head]
    self.len = self.len - #h
    self.dropped = self.dropped + #h
    self.head = self.head + 1
  end
  -- 压缩：head 前进太多时把存活块搬到新数组（避免数组无界增长）
  if self.head > 32 then
    local kept = {}
    for i = self.head, #chunks do kept[#kept + 1] = chunks[i] end
    self.chunks = kept
    self.head = 1
  end
  -- 单块就超限：只留尾部 limit 字节（不切碎 UTF-8 序列——按字节切，
  -- 可能切在多字节字符中间，但只在极端单块超限时发生）
  if self.len > self.limit then
    local h = self.chunks[self.head]
    local keep = self.limit
    self.dropped = self.dropped + (#h - keep)
    self.chunks[self.head] = h:sub(#h - keep + 1)
    self.len = keep
  end
end

function sink:flush()
  return self
end

function sink:close()
  self.closed = true
  return true
end

function sink:setvbuf(mode, size)
  if mode then self.bufmode = mode end
  if size then self.bufsize = size end
  return self.bufmode, self.bufsize
end

-- 增量接口（pull 语义）：取走自上次 poll 以来累积的新字节并清空队列。
-- 这是"流式输出"的唯一出口 —— 调用方在子进程让出点之间拉取。
function sink:poll()
  if self.pending_len == 0 then return "" end
  local s = table.concat(self.pending)
  self.pending = {}
  self.pending_len = 0
  return s
end

-- 只读快照：环形缓冲里现存的全部内容（不清空）。
function sink:peek()
  local chunks = self.chunks
  local parts = {}
  for i = self.head, #chunks do parts[#parts + 1] = chunks[i] end
  return table.concat(parts)
end

function M.new_sink(name, limit)
  return setmetatable({
    name = name or "stdout",
    limit = tonumber(limit) or DEFAULT_LIMIT,
    chunks = {},
    head = 1,
    len = 0,
    total = 0,
    dropped = 0,
    pending = {},
    pending_len = 0,
    closed = false,
    -- 子进程可能查这两个字段（bin/sh.lua:14 `if io.stdin.tty and
    -- io.stdout.tty`）—— 管道语义下不是终端，必须为 false，
    -- 否则交互式 shell 分支会被误触发。
    tty = false,
    mode = {w = true},
    bufmode = "no",
    bufsize = 0,
  }, sink)
end

-- ── 环境探测 ────────────────────────────────────────────────────

-- `computer.uptime()` 是唯一可靠的墙钟（os.clock 是 CPU 时间，event.pull
-- 期间不走 —— 项目已三次踩坑）。取不到就返回 nil，调用方跳过 deadline。
local function uptime()
  local ok, computer = pcall(require, "computer")
  if not ok or type(computer) ~= "table" then return nil end
  local ok2, t = pcall(computer.uptime)
  if ok2 and type(t) == "number" then return t end
  return nil
end

-- 原生路径需要 process + shell + sh 三件套。任一缺失（mock 测试环境、
-- 受限 ocvm 环境）返回 nil，调用方退回 io.popen。
local function native_modules()
  local ok_p, process = pcall(require, "process")
  if not ok_p or type(process) ~= "table"
    or type(process.load) ~= "function"
    or type(process.info) ~= "function"
    or type(process.internal) ~= "table"
    or type(process.internal.continue) ~= "function" then
    return nil
  end
  local ok_s, shell = pcall(require, "shell")
  if not ok_s or type(shell) ~= "table" or type(shell.getShell) ~= "function" then
    return nil
  end
  local ok_h, sh = pcall(require, "sh")
  if not ok_h or type(sh) ~= "table" or type(sh.getLastExitCode) ~= "function" then
    return nil
  end
  return process, shell, sh
end

-- 命令里是否有 lua/luac 作为命令词（见文件头坑③）。
-- 按 ; & | 切段，取每段第一个词。引号内的分隔符会误判——只影响
-- code_trusted 标注，不影响执行。
local function uses_lua_wrapper(command)
  for seg in (command .. ";"):gmatch("(.-)[;&|]") do
    local w = seg:match("^%s*(%S+)")
    if w == "lua" or w == "luac" then return true end
  end
  return false
end

-- ── 原生执行 ────────────────────────────────────────────────────

-- 成功返回 true；失败返回 nil, reason（调用方退回 popen）。
-- 结果写进 res（timed_out / code / code_trusted）。
local function run_native(process, shell, sh, command, out, err, opts, res)
  local shellfn, reason = shell.getShell()
  if not shellfn then
    return nil, "cannot resolve shell: " .. tostring(reason)
  end

  -- 复位退出码：`sh.execute` 对注释命令（`^%s*#`）和空命令直接 return，
  -- 不写 ec.last —— 不复位会读到上一条命令的残留值。
  if type(sh.internal) == "table" and type(sh.internal.ec) == "table" then
    sh.internal.ec.last = 0
  end

  -- 包装 shell 脚本以在**子进程协程内部**捕获退出码（见文件头做法③）。
  -- 中间无 yield，并发命令无法覆盖这个值。
  local captured
  local proc = process.load(function(env, cmd, ...)
    local r = shellfn(env, cmd, ...)
    captured = sh.getLastExitCode()
    return r
  end, nil, nil, command)
  if not proc then return nil, "process.load returned no thread" end
  local info = process.info(proc)
  if not info or type(info.data) ~= "table" or type(info.data.io) ~= "table" then
    return nil, "process metadata unavailable"
  end
  -- 关键：只换子进程自己的 io 表（process.lua:106-108 已 io.dup 隔离）
  info.data.io[1] = out
  info.data.io[2] = err

  local deadline
  local timeout = tonumber(opts.timeout)
  if timeout and timeout > 0 then
    local t0 = uptime()
    if t0 then deadline = t0 + timeout end
  end

  local on_chunk = opts.on_chunk
  local function drain()
    if not on_chunk then return end
    local o = out:poll()
    if o ~= "" then on_chunk("stdout", o) end
    local e = err:poll()
    if e ~= "" then on_chunk("stderr", e) end
  end

  -- process.internal.continue 的等价循环，多两件事：抽增量 + 查 deadline。
  -- 必须跑在 thread.create 里（agent.tools.shell 负责），否则
  -- `coroutine.yield` 会把 agent 主协程挂起。
  local result = {}
  -- 首次 resume 的参数 = shell.execute 传给 shell 脚本的 (env, command)。
  -- env 传 nil → 子进程继承父进程环境（与 pipe.popen 的
  -- `shell.execute(prog, env)` 一致）。table.pack 保留 nil 洞，必须用
  -- table.unpack(args, 1, args.n) 展开，不能用 #args。
  local args = table.pack(nil, command)
  while coroutine.status(proc) ~= "dead" do
    result = table.pack(coroutine.resume(proc, table.unpack(args, 1, args.n)))
    drain()
    if deadline then
      local t = uptime()
      if t and t > deadline then
        res.timed_out = true
        break
      end
    end
    if coroutine.status(proc) ~= "dead" then
      args = table.pack(coroutine.yield(table.unpack(result, 2, result.n)))
    elseif not result[1] then
      -- 与 process.internal.continue 一致：协程崩溃时把错误写进 stderr
      err:push(tostring(result[2]))
    end
  end
  drain()

  if res.timed_out then
    -- 子进程仍在 process.list 里（协作式调度无法强杀）。关掉 sink，
    -- 让它后续的写入变成空操作，不再污染已取走的结果；再摘掉进程表
    -- 条目，避免 process.list 无界增长。
    out:close()
    err:close()
    pcall(process.internal.close, proc, {false, "exec timeout"})
    return true
  end

  -- 退出码优先级：子进程内捕获的 sh 退出码 > os.exit 的数字返回值。
  -- `process.lua:67-71` 把 os.exit(n) 变成 {reason="terminated",code=n}，
  -- xpcall 处理器还原成 n —— 所以 result[2] 是数字时就是 os.exit 的码。
  local code = captured
  if type(code) ~= "number" then
    if type(result[2]) == "number" then code = result[2] end
  end
  if type(code) == "number" then
    res.code = code
    res.code_trusted = not uses_lua_wrapper(command)
  end
  return true
end

-- ── io.popen 回退 ───────────────────────────────────────────────
-- 受限环境（无 process/shell/sh）或原生路径自身失败时使用。
-- 语义降级：stderr 合并进 stdout（2>&1），退出码不可得。
local function run_popen(command, out, err, opts)
  local handle = io.popen(command .. " 2>&1")
  if not handle then return nil, "io.popen failed" end
  local CHUNK = 512
  local on_chunk = opts.on_chunk
  while true do
    local chunk = handle:read(CHUNK)
    if chunk == nil or chunk == "" then break end
    out:push(chunk)
    if on_chunk then
      local o = out:poll()
      if o ~= "" then on_chunk("stdout", o) end
    end
  end
  handle:close()
  return true
end

-- ── 公开接口 ────────────────────────────────────────────────────

-- 原生路径是否可用（测试/诊断用）。
function M.available()
  return native_modules() ~= nil
end

-- run(command, opts) → 结果表
--   opts.timeout  秒；在子进程让出点检查（协作式调度，见坑④）
--   opts.limit    每流环形缓冲上限（字节）
--   opts.on_chunk function(stream, text) —— 流式 tap（增量，不清空最终结果）
--
-- 返回 {native, ok, timed_out, streamed, stdout, stderr, code,
--       code_trusted, dropped_stdout, dropped_stderr, note, error}
--   native        true = 走 process.load 原生路径；false = io.popen 回退
--   ok            code==0（回退路径无法判定，恒 true）
--   code          真实退出码；回退路径为 nil
--   code_trusted  false = 命令经 bin/lua.lua，退出码不可信（坑③）
function M.run(command, opts)
  opts = opts or {}
  local res = {
    native = false, ok = false, timed_out = false, streamed = false,
    stdout = "", stderr = "", code = nil, code_trusted = false,
    dropped_stdout = 0, dropped_stderr = 0, note = nil, error = nil,
  }
  if type(command) ~= "string" then
    res.error = "command must be a string"
    return res
  end
  local limit = tonumber(opts.limit) or DEFAULT_LIMIT
  local out = M.new_sink("stdout", limit)
  local err = M.new_sink("stderr", limit)
  res.streamed = type(opts.on_chunk) == "function"

  local process, shell, sh = native_modules()
  if process then
    local okn, why = run_native(process, shell, sh, command, out, err, opts, res)
    if okn then
      res.native = true
    else
      res.note = "native exec failed (" .. tostring(why) .. "), fell back to io.popen"
      out:poll()
      err:poll()
    end
  else
    res.note = "native exec unavailable (no process/shell/sh), using io.popen"
  end

  if not res.native then
    local okp, perr = run_popen(command, out, err, opts)
    if not okp then
      res.error = tostring(perr)
      return res
    end
  end

  res.stdout = out:peek()
  res.stderr = err:peek()
  res.dropped_stdout = out.dropped
  res.dropped_stderr = err.dropped
  if res.timed_out then
    res.ok = false
  elseif res.code ~= nil then
    res.ok = (res.code == 0)
  else
    -- 回退路径拿不到退出码 —— 不能据此判失败（旧行为：恒 is_err=false）
    res.ok = true
  end
  return res
end

M._internal = {
  new_sink = M.new_sink,
  uses_lua_wrapper = uses_lua_wrapper,
  native_modules = native_modules,
  DEFAULT_LIMIT = DEFAULT_LIMIT,
}

return M
