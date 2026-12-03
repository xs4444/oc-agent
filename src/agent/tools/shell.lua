-- ═══════════════════════════════════════════════════════════════
-- agent.tools.shell — shell_execute.
--
-- Module contract: exports {tools = {...}, exec = function(name, args,
-- deps)}. exec returns nil for tool names it does not handle. deps is
-- injected per call by agent.execute (unused here).
--
-- v0.3.126 (2026-12-04): 执行语义从 "io.popen 合并流" 改为 "原生分离流"。
-- 详见 src/shared/shared/exec.lua 的文件头（为什么 + 源码依据 + 坑）。
-- 本文件只负责：护栏 → 内存护栏 → 超时/线程编排 → 结果整形。
-- ═══════════════════════════════════════════════════════════════

-- 原生执行模块（src/shared/shared/exec.lua）。单文件构建由
-- scripts/build_single.lua 的 SHARED_MODULES 内联；多文件部署时随
-- src/shared/shared/ 一起落到 /lib/shared/。
--
-- 为什么 pcall 而不是直接 require：某些部署形态只拷 src/agent/（例如
-- tools/ocvm_tool_op_test.py 只部署 /agent/），此时 shared.exec 不存在。
-- 直接 require 会让整个 agent 加载失败——一个可选优化不该成为硬依赖。
-- 缺失时退回 io.popen（语义降级：stderr 合并、无退出码），与旧行为一致。
local exec_native
do
  local ok, mod = pcall(require, "shared.exec")
  if ok and type(mod) == "table" and type(mod.run) == "function" then
    exec_native = mod
  else
    -- 最小回退：只做 popen 合并流捕获，返回同形结果表。
    exec_native = {
      run = function(command, opts)
        local res = {native = false, ok = true, timed_out = false,
                     streamed = false, stdout = "", stderr = "",
                     code = nil, code_trusted = false,
                     dropped_stdout = 0, dropped_stderr = 0,
                     note = "shared.exec unavailable, using io.popen"}
        local handle = io.popen(command .. " 2>&1")
        if not handle then
          res.ok = false
          res.error = "io.popen failed"
          return res
        end
        local buf = {}
        while true do
          local chunk = handle:read(512)
          if chunk == nil or chunk == "" then break end
          buf[#buf + 1] = chunk
        end
        handle:close()
        res.stdout = table.concat(buf)
        return res
      end,
    }
  end
end

local tools = {
  {type="function", ["function"]={
    name="shell_execute",
    description="Run an OpenOS shell command",
    parameters={type="object", properties={
      command={type="string", description="Shell command to execute"},
      timeout={type="number", description="Timeout in seconds (default 60). Long-running or infinite-loop commands are killed when they exceed this."}
    }, required={"command"}}
  }},
}

-- ═══════════════════════════════════════════════════════════════
-- Unix-ism 护栏（工具层，替代 system prompt 大段指令——确定性拦截，
-- 不依赖模型遵守; 拒绝信息内含 OpenOS 等价做法，模型从错误中学习）。
-- 逐 | 管道分段检查。
-- v0.3.124: head/grep/wget 护栏已删——真机 OpenOS 1.8.9 实证这三个
-- 命令存在（59 命令集，grep 为 Wobbo 移植版支持 -r/-n/-i 等）；
-- 旧护栏基于错误的"OpenOS 无这些命令"假设，反而拦住可用命令。
-- ═══════════════════════════════════════════════════════════════
local GUARDS = {
  {pat = "^%s*uname", hint = "uname: not available in OpenOS. Use the `components` command for hardware, or read_file for system files."},
  {pat = "^%s*tail", hint = "tail: not available in OpenOS. Use read_file with offset=-N to read the last N lines."},
  {pat = "^%s*wc", hint = "wc: not available in OpenOS. Count lines with a lua script (write_file an io.lines loop that writes the count to a file, then `lua /tmp/cnt.lua; cat /tmp/cnt_out.txt`) or estimate via read_file offset/limit."},
  {pat = "^%s*curl", hint = "curl: not available in OpenOS. OpenOS has `wget <url> [-O file]` for HTTP; or use web_search for web info."},
}

-- 已退役的 v5 远控端口 (8001)。v5 (remote_debug.lua) 已删除, 该端口永不
-- 应答 —— 命中此模式的命令会永久静默, 是"对端无响应"误判的高频来源。
-- 只拦"显式打到 8001"的字面量, 不误伤其它含 8001 的数字。
local RETIRED_PORT_HINT = "port 8001 is RETIRED (the v5 remote_debug.lua daemon was deleted) "
  .. "and will never reply — probing it just hangs. The live remote-control port is 8100 "
  .. "(v6). Use the client library instead of hand-written modem code: "
  .. "`local client = dofile(\"/home/client.lua\")` then "
  .. "`client.connect(<modem addr>, {modem=<your modem addr>, port=8100})`. "
  .. "Also: NEVER use os.clock() as a timeout (it freezes while event.pull waits) — use computer.uptime()."

local function guard_command(cmd)
  if type(cmd) ~= "string" then return nil, "command must be a string" end
  local stripped = cmd:gsub("%s*#.*$", "")
  if stripped:match("^%s*luac?%s*$") then
    return nil, "rejected by guard: bare 'lua' starts an interactive REPL that blocks forever waiting for stdin. Always pass a script FILE (the lua wrapper has no -e flag — its first arg is always a filename): e.g. 'lua /tmp/script.lua'."
  end
  for seg in (cmd .. "|"):gmatch("(.-)|") do
    for _, g in ipairs(GUARDS) do
      if seg:match(g.pat) then
        return nil, "rejected by guard: " .. g.hint .. " (command: " .. cmd:sub(1, 120) .. ")"
      end
    end
  end
  -- 退役端口: 匹配 `8001` 前后为非数字边界 (避免命中 18001 等)
  if cmd:match("%f[%d]8001%f[%D]") then
    return nil, "rejected by guard: " .. RETIRED_PORT_HINT .. " (command: " .. cmd:sub(1, 120) .. ")"
  end
  return true
end

-- ═══════════════════════════════════════════════════════════════
-- 结果整形：把 shared.exec 的结构化结果压成 chat 路径消费的字符串。
--
-- 兼容性契约（不能破）：
--   · 返回值仍是 (text, is_err)，agent.execute / chat 路径不变。
--   · 单流输出时 text 就是纯输出（旧行为逐字一致——run_tests 与
--     remote_pit_test 大量断言依赖它）。
--   · 只有 stderr 非空时才加 "--- stderr ---" 分隔段（新增信息，
--     旧路径把 stderr 混在 stdout 里，模型本来也能看到）。
--   · 退出码只在非 0 且可信时追加一行（旧路径没有，属新增）。
--
-- 第三个返回值 meta 是**新增**的结构化字段（remote op 用）：
--   {native, stdout, stderr, code, code_trusted, timed_out, streamed}
-- chat 路径只取前两个返回值，不受影响。
-- ═══════════════════════════════════════════════════════════════
local function shape(res, command, timeout)
  local meta = {
    native = res.native and true or false,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
    code = res.code,
    code_trusted = res.code_trusted and true or false,
    timed_out = res.timed_out and true or false,
    streamed = res.streamed and true or false,
  }

  if res.error then
    return "Error: " .. tostring(res.error), true, meta
  end

  local out = res.stdout or ""
  local err = res.stderr or ""

  if res.timed_out then
    -- 超时消息格式被 agent.remote 的 clean_err / 前缀嗅探依赖，
    -- 不能改（"shell_execute timeout after Ns (command killed): ..."）。
    local partial = out
    if err ~= "" then
      partial = partial .. (partial ~= "" and "\n" or "") .. err
    end
    return "shell_execute timeout after " .. timeout .. "s (command killed): "
      .. tostring(command)
      .. (partial ~= "" and ("\n--- partial output before kill ---\n" .. partial)
                        or "\n(no output was captured before the kill)"), true, meta
  end

  local text
  if err == "" then
    text = out
  elseif out == "" then
    text = err
  else
    text = out .. "\n--- stderr ---\n" .. err
  end

  if text == "" then text = "(no output)" end

  -- 退出码注记：只在"非 0 且可信"时加，避免污染正常输出。
  -- code_trusted=false（经 bin/lua.lua）时明确说明不可信——见
  -- shared/exec.lua 文件头坑③。
  if res.code ~= nil and res.code ~= 0 then
    if res.code_trusted then
      text = text .. "\n[exit code " .. res.code .. "]"
    else
      text = text .. "\n[exit code " .. res.code
        .. " — untrusted: commands run through bin/lua.lua always report 0"
        .. " because that wrapper drops the code]"
    end
  end

  if res.dropped_stdout and res.dropped_stdout > 0 then
    text = text .. "\n[stdout truncated: dropped " .. res.dropped_stdout
      .. " oldest bytes]"
  end
  if res.dropped_stderr and res.dropped_stderr > 0 then
    text = text .. "\n[stderr truncated: dropped " .. res.dropped_stderr
      .. " oldest bytes]"
  end

  -- is_err 语义（与旧路径保持一致，不因退出码变化而变）：
  -- 旧路径 is_err 只在"工具自身崩溃/超时"时为 true，命令非 0 退出
  -- 仍是 false（模型从输出里自己判断）。保持——否则
  -- `cat /nonexistent` 这类探针会从"有输出"变成"工具失败"，
  -- 破坏 remote_pit_test 的 exec_stderr_merge 等用例。
  return text, false
end

local function exec(name, args, deps)
  if name == "shell_execute" then
    local ok_guard, guard_err = guard_command(args.command)
    if not ok_guard then
      return guard_err, true
    end

    -- 执行前内存护栏（真机第四次 OOM 根因，gist 59379f，free=35KB）:
    -- OpenOS 所有进程共享同一块内存（2MB 内存条）——shell_execute 启动的
    -- 子进程（探针脚本 require 模块 + HTTP 请求响应缓冲）运行期间的峰值
    -- 内存主进程无法复查（enforce_memory 只在 chat() 前检查，覆盖不到
    -- 工具执行中）。且 v0.3.50 重启后新进程 uptime 255s 即崩：子进程
    -- require 双份模块 + 大响应体 → 与主进程驻留叠加超 2MB。
    -- 护栏: 执行前测 freeMemory，低于 mem_exec_min_free（默认 500KB，
    -- 略高于 mem_pressure 的 400KB——先拒重活再裁历史）拒绝执行，
    -- 提示先压缩历史；普通轻命令（ls/version 等）不受影响。
    local ok_c, computer = pcall(require, "computer")
    if ok_c and computer and computer.freeMemory then
      local ok_f, free = pcall(computer.freeMemory)
      if ok_f and type(free) == "number" then
        local cfg = (deps and deps.load_config and deps.load_config()) or {}
        local min_free = tonumber(cfg.mem_exec_min_free) or 500000
        if free < min_free then
          return "Error: 空闲内存 " .. free .. "B < " .. min_free .. "B（shell 执行护栏）。OpenOS 所有进程共享 2MB 内存，子进程运行期峰值无法复查，此时执行重命令（探针脚本/HTTP 请求/大输出）会 OOM 崩进程。请先调用 compact_history 压缩历史释放内存，或改用 read_file/search_files 等轻量工具，或用 write_file 把脚本写成文件后分小段处理。", true
        end
      end
    end

    local timeout = tonumber(args.timeout) or 60
    -- v0.3.125r3: 结构化错误标志 (text, is_err)——内层各返回点自带语义，
    -- 远程通道不再靠字符串前缀猜（消除 "Error: ..." 合法输出的假阳性）。
    -- v0.3.126: 第三个返回值 meta 是新增的结构化字段（remote op 消费），
    -- chat 路径只取前两个，不受影响。
    local ok, result, is_err, meta = pcall(function()
      local thread_ok, thread = pcall(require, "thread")
      if not thread_ok or type(thread) ~= "table"
        or type(thread.create) ~= "function" then
        -- 无 thread 库（mock/legacy）：内联执行。原生路径内部仍会
        -- coroutine.yield，但 mock 环境的 process 缺失 → 自动走 popen。
        return shape(exec_native.run(args.command, {timeout = timeout}),
                     args.command, timeout)
      end

      -- 子线程跑原生执行（内部 coroutine.yield 必须发生在子线程里，
      -- 否则会把 agent 主协程挂起）。box 承载结果，父线程轮询。
      local box = {}
      local t = thread.create(function()
        local okr, res = pcall(exec_native.run, args.command, {timeout = timeout})
        if okr then
          box.res = res
        else
          box.crash = tostring(res)
        end
        box.done = true
      end)

      -- 等待：thread.waitForAll 在 ocvm 上长超时不可靠（remote.lua 已
      -- 实证并改用 wait_thread 轮询），这里同样用 os.sleep 轮询。
      -- 余量 +5s：原生路径自带 deadline（在子进程让出点检查），外层
      -- 只是兜底——子进程卡在不让出的紧循环里时内层永远看不到 deadline。
      local cap = timeout + 5
      local waited = 0
      while not box.done and waited < cap do
        if os.sleep then os.sleep(0.2) end
        waited = waited + 0.2
      end

      if not box.done then
        pcall(t.kill, t)
        return "shell_execute timeout after " .. timeout .. "s (command killed): "
          .. tostring(args.command)
          .. "\n(no output was captured before the kill)", true,
          {native = false, stdout = "", stderr = "", code = nil,
           code_trusted = false, timed_out = true, streamed = false}
      end
      if box.crash then
        return "Error: " .. box.crash, true,
          {native = false, stdout = "", stderr = "", code = nil,
           code_trusted = false, timed_out = false, streamed = false}
      end
      return shape(box.res, args.command, timeout)
    end)
    if not ok then
      return "Error: " .. tostring(result), true
    end
    return result, is_err, meta
  end

  return nil  -- not handled by this module
end

return {tools = tools, exec = exec}
