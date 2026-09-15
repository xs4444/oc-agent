-- ═══════════════════════════════════════════════════════════════
-- agent.session — conversation history + compaction (Phase 2 split).
--
-- Verbatim move of the old agent.lua Section 6 history parts
-- (load/append/rebuild_history, trim_history, MAX_* constants) and
-- Section 5.5 compaction (summarize/compact/should_compact).
--
-- Dependencies: agent.json (message encode/decode), agent.config
-- (default history_path). chat is INJECTED via set_chat() (agent.lua
-- Section 5) because summarize_history routes its LLM call through the
-- shared chat client; it is nil-safe when not injected yet.
--
-- set_paths() replaces the old agent_test HISTORY_PATH rebinding hack:
-- the module owns its history path state.
-- ═══════════════════════════════════════════════════════════════

local json = require("agent.json")
local config_mod = require("agent.config")
-- 协作式让出闸门（OpenOS 看门狗）——见 agent.patch P4。
-- 真机实测（2026-08-09 两次独立测量）: **瓶颈是逐行读取，不是解码**——
--   · 单行 12784B 的 json.decode = 0.001s（解码几乎免费）
--   · 635 行 f:lines() 迭代 = 6.3s（逐行 ~87.4KB/s）；同数据 read("*a") 1.90s
-- ⇒ 550KB 会话单趟逐行读取 6.3s > 看门狗 system.timeout() 5s，必崩
--   "too long without yielding"。故闸门要盖在**读取循环**上（每行一次），
--   只盖解码处不够（encode 侧同理，整表 rebuild 也是一行一次）。
local patch_mod = require("agent.patch")

-- Injected by agent.lua's set_chat(chat) once Section 5 is defined.
local injected_chat
-- History path state: defaults to the config module's resolved path,
-- overridable via set_paths (used by tests).
local history_path = config_mod.history_path
-- Sessions dir state: 模块级局部（曾是全局自由变量——启动时无人初始化，
-- 真机 /resume 实证 get_sessions_dir()=nil → fs.list(nil) 报错被 pcall
-- 吞掉 → 归档全部不可见 → "No resumable sessions" 空列表）。
local sessions_dir = config_mod.sessions_dir

-- 历史/trim 预算（OC 内存约束）与压缩触发（模型窗口约束）:
--   - trim: 200KB / 60 条 —— 2MB 内存下历史+编码峰值 ~600KB，安全
--   - 压缩: 窗口比例驱动（估算 tokens ≥ 窗口 60%）+ 条数 48 兜底
-- 梯度保持: 压缩触发点 < trim 截断点。旧固定阈值（16条/40KB）导致每轮
-- 工具对话必压缩 → 每轮调 LLM 摘要 + 破坏缓存前缀。
-- 内存自适应缩放（2026-08-10 真机 4MB 升级 + 2026-09-03 256K 窗口目标）:
-- 硬常量按 config_mod.mem_scale（= totalMemory/2MB）的**平方**缩放——
-- 内存翻倍 → 可承载请求体 4 倍（4MB 机器 MAX_HISTORY=480 条/1.2MB
-- 历史表，配合 /context 256K 达成 256K 窗口；2MB 机器
-- scale=1 时 120 条/300KB——比旧 60 条/200KB 大，字节预算与编码峰值
-- 实测安全）。显式 config（mem_load_budget 等）仍优先——此处仅模块级
-- 硬常量。
local MEM_SCALE = config_mod.mem_scale or 1
local MEM_SCALE2 = MEM_SCALE * MEM_SCALE
local MAX_HISTORY = math.floor(120 * MEM_SCALE2)
local MAX_HISTORY_BYTES = math.floor(300000 * MEM_SCALE2)  -- ~300KB×scale²; 4MB=1.2MB 历史表（256K 窗口装载）
local MAX_TOOL_RESULT = 3000     -- per-tool-result cap (exported: agent.lua uses it in process_exchange)
-- head+tail 双保（reasonix 借鉴）: 超限结果保留前/后各 TOOL_RESULT_KEEP 字节，
-- 总预算与 MAX_TOOL_RESULT 一致（3000），中间部分以标记提示。
local TOOL_RESULT_KEEP = 1500

local COMPACT_KEEP = 4          -- 保留条数下限
local COMPACT_KEEP_MIN_TOKENS = 1500  -- 保留 token 保底（不足时向前补充，
                                      -- opencode-acp 的条数+token 双轨思路）
local COMPACT_KEEP_MAX = 8      -- 保留条数封顶（防小消息全保留、压缩无效）
local COMPACT_TRIGGER_COUNT = 48  -- 条数兜底（trim 60 条的 80%，防海量小消息退化）
local COMPACT_WINDOW_RATIO = 0.6  -- 主触发: 估算 tokens ≥ 窗口 × 0.6（tokens 上限阈值驱动）

-- 估算 token（唯一实现，init.lua 引用本模块导出）: 英文 ~4 字符/token，
-- 中文按 0.45 token/字节
local function estimate_tokens(s)
  if not s then return 0 end
  s = tostring(s)
  local ascii, non_ascii = 0, 0
  for i = 1, #s do
    if s:byte(i) < 128 then ascii = ascii + 1 else non_ascii = non_ascii + 1 end
  end
  return math.floor(ascii / 4 + non_ascii * 0.45)
end

-- 消息真实字节（唯一正确实现）: content + 每个 tool_call 的 arguments。
-- **不要**用 tostring(m.tool_calls) 估体积——Lua 的 tostring(table) 返回
-- "table: 0x..."（约 21 字节），会把 198KB 的 arguments 记成 300 字节级，
-- 低估 3~60 倍（真机 2026-09-12 OOM 根因: 640 条历史 est 仅 80,630 tok
-- 而非真实 128,000 tok，80% 硬保护与自动折叠全部静默漏过）。
local function msg_bytes(msg)
  local total = 0
  if type(msg.content) == "string" then total = total + #msg.content end
  if type(msg.tool_calls) == "table" then
    for _, tc in ipairs(msg.tool_calls) do
      if tc["function"] and type(tc["function"].arguments) == "string" then
        total = total + #tc["function"].arguments
      end
    end
  end
  return total
end

-- 消息真实字节 + JSON 结构开销估算（键名/引号/逗号/id 串等）。
-- 真机实测（640 条现场，554,904B JSONL）: msg_bytes 合计 457,463B
-- （content 258,704 + arguments 198,759），而 json.encode 产物 554,976B
-- → 结构开销 ≈ 97,513B（17.6%）。按条目数计: 每条消息骨架 ≈ 90B
-- （role/content/tool_call_id 键名 + 引号 + 逗号），每个 tool_call
-- 另有 id(43B) + type/function 键名(≈40B) ≈ 83B。
local STRUCT_PER_MSG = 90
local STRUCT_PER_CALL = 85
local function msg_bytes_json(msg)
  local total = msg_bytes(msg) + STRUCT_PER_MSG
  if type(msg.tool_calls) == "table" then
    total = total + STRUCT_PER_CALL * #msg.tool_calls
  end
  return total
end

-- 单条消息的 token 估算（**取代 estimate_tokens(tostring(m.tool_calls))**）。
-- 逐字节累加 content + 每个 tool_call 的 arguments（零分配——不拼接临时串，
-- 否则在 OOM 修复路径上反而制造新的大块分配），再套 estimate_tokens 的
-- 字节→token 比率（ascii/4 + non_ascii*0.45）。JSON 结构开销按估算字节
-- 补入 ascii 侧（键名/引号/id 全是 ASCII）。
-- 4 处历史累计点（force_trim / est_msgs / est_now / 400 重试）与
-- should_compact 统一改用本函数——真机实测该口径 130,134 tok 对 provider
-- 上报 128,000 tok 误差仅 +1.7%（旧 tostring 口径 80,630 tok，低 1.59x）。
local function msg_tokens(msg)
  local ascii, non_ascii = 0, 0
  local function add(s)
    for i = 1, #s do
      if s:byte(i) < 128 then ascii = ascii + 1 else non_ascii = non_ascii + 1 end
    end
  end
  if type(msg.content) == "string" then add(msg.content) end
  if type(msg.tool_calls) == "table" then
    for _, tc in ipairs(msg.tool_calls) do
      local fn = tc["function"]
      if fn and type(fn.arguments) == "string" then add(fn.arguments) end
      if type(tc.id) == "string" then add(tc.id) end
    end
    -- 每个 tool_call 的 {"id":"","type":"function","function":{"name":"","arguments":""}} 骨架
    ascii = ascii + STRUCT_PER_CALL * #msg.tool_calls
  end
  ascii = ascii + STRUCT_PER_MSG
  return math.floor(ascii / 4 + non_ascii * 0.45)
end

local function trim_history(messages)
  -- Cap by count first — 保留 messages[1]（首个 user 消息 = 前缀缓存锚点，
  -- 裁剪会破坏缓存前缀，锚定头部让命中跨裁剪存活）
  if #messages > MAX_HISTORY then
    local trimmed = {messages[1]}
    for i = #messages - MAX_HISTORY + 2, #messages do
      trimmed[#trimmed + 1] = messages[i]
    end
    messages = trimmed
  end
  -- Then cap by total bytes; 优先丢折叠段消息（已进摘要，删除无损——
  -- folded 分支保留为无害兼容，折叠段已由 compact_history 物理删除，
  -- 此路径实际不触发），其次从头丢；保留 messages[1] 与最近消息
  while #messages > 3 do  -- keep the first message + the last 2 (current exchange)
    local total = 0
    for _, m in ipairs(messages) do
      total = total + msg_bytes(m)
    end
    if total <= MAX_HISTORY_BYTES then break end
    local target = nil
    for i = 2, #messages - 2 do
      if messages[i].folded then target = i break end
    end
    table.remove(messages, target or 2)
  end
  return messages
end

-- 物理裁剪到字节预算（保内存优先，OC 2MB 内存约束）: 保留 messages[1]
-- （前缀缓存锚点），从第 2 条起无条件删除（folded 段也删——已进摘要，
-- 且本函数目的就是释放内存），直到总字节 ≤ budget 或只剩 MEM_MIN_KEEP 条。
-- 与 trim_history 的"优先丢折叠段"语义分层:
--   折叠（compact_history 字节阈值 / ensure_context_budget 窗口路径 /
--     模型 compact_history 工具）→ 物理删除折叠段（摘要承载内容），
--     缓存前缀随摘要位置变化 miss 一次——传统自动压缩语义（opencode 同）；
--   物理裁剪（mem_pressure 内存紧张 / load_history 加载上限）→ 无条件
--     释放内存，缓存前缀同样 miss——真机已 OOM 两次（v0.3.45 折叠不
--     释放内存是第二次根因，gist 10d45721），保命优先。
-- JSONL 文件不受影响（append-only 保留完整历史，只动内存表）。
-- 返回裁剪后总字节。
local MEM_MIN_KEEP = 5  -- 最低保留（锚点 + 最近 4 条，与 force_trim 一致）
local function trim_to_bytes(messages, budget)
  local total = 0
  for _, m in ipairs(messages) do total = total + msg_bytes(m) end
  local guard = 0
  while #messages > MEM_MIN_KEEP and total > budget and guard < 10000 do
    guard = guard + 1
    total = total - msg_bytes(messages[2])
    table.remove(messages, 2)
  end
  -- 只剩 MEM_MIN_KEEP 条仍超预算（个别超大消息）: 保锚点 + 最近消息兜底
  while #messages > 3 and total > budget and guard < 10000 do
    guard = guard + 1
    total = total - msg_bytes(messages[2])
    table.remove(messages, 2)
  end
  return total
end

-- 构建发送给摘要模型的 transcript，返回 {text, parts}——parts[i] 是 text
-- 第 i 行对应的原始消息（KEEP 展开时按行号找回原文）。纯函数:
-- compact_history 与 summarize_history 对同一批消息调用结果一致。
local function build_transcript(messages)
  local parts, text_parts = {}, {}
  for _, m in ipairs(messages) do
    local role = m.role or "?"
    local content = ""
    if m.content and m.content ~= "" then
      content = m.content
    elseif m.tool_calls then
      local names = {}
      for _, tc in ipairs(m.tool_calls) do
        names[#names + 1] = (tc["function"] and tc["function"].name) or "?"
      end
      content = "[tool_calls: " .. table.concat(names, ", ") .. "]"
    elseif m.role == "tool" then
      content = tostring(m.content):sub(1, 200)
    end
    if content ~= "" then
      parts[#parts + 1] = m
      text_parts[#text_parts + 1] = string.format("[%d] %s: %s", #parts, role, content)
    end
  end
  local text = table.concat(text_parts, "\n")
  -- Cap what we send to the summarizer
  if #text > 12000 then
    text = text:sub(1, 12000) .. "\n...[truncated]"
  end
  return {text = text, parts = parts}
end

-- Ask the LLM to summarize older messages. Independent minimal request
-- (no tools, no runtime block, no main system prompt — only the summary
-- instruction + transcript, via chat() opts) so it can't recurse into
-- compaction. Returns summary string or nil on failure (empty summary
-- after one retry, or transport error).
local function summarize_history(messages, config, previous_summary)
  local transcript = build_transcript(messages).text

  -- Anchored summary (opencode-style): when a previous summary exists, ask the
  -- model to UPDATE it instead of summarizing from scratch. Keeps older facts
  -- stable and saves tokens. KEEP/REF 指令（opencode-acp 移植）: KEEP 行号标记
  -- 嵌入关键原文，REF 行号标记做省 token 的引用指针；压缩后由
  -- expand_keep_markers 展开。七节骨架（reasonix compact 借鉴）。
  local sys_prompt = "You are a conversation summarizer for an AI agent running inside OpenComputers (Minecraft). Keep: user goals and questions, decisions, tool results that matter, file paths, component addresses, and any constraints. Preserve factual details. Output only the summary, no preamble.\n\nOrganize the summary with these sections: Standing facts（持续成立的事实）、Goal（当前目标）、Decisions（已做的决定及理由）、Files（涉及的文件与改动）、Commands（重要命令）、Errors（关键错误与教训）、Pending（未完成事项）。Omit sections that have nothing to report.\n\nTranscript lines are numbered [N]. If any message is critical to preserve VERBATIM (exact tool result, exact error text, exact user request), inline it in the summary with a marker: [[KEEP:N]] followed by the original text in quotes. For less critical messages, reference them cheaply with [[REF:N|简短描述]] instead of embedding the full text. Use at most 3 KEEP markers and at most 5 REF markers."
  local user_prompt
  if previous_summary and previous_summary ~= "" then
    sys_prompt = "You maintain an anchored summary for an AI agent conversation. Update the previous summary below using the new conversation history: keep still-true details, remove stale ones, merge new facts. Keep it concise. Output only the updated summary.\n\nOrganize the summary with these sections: Standing facts（持续成立的事实）、Goal（当前目标）、Decisions（已做的决定及理由）、Files（涉及的文件与改动）、Commands（重要命令）、Errors（关键错误与教训）、Pending（未完成事项）。Omit sections that have nothing to report.\n\nTranscript lines are numbered [N]. If any message is critical to preserve VERBATIM (exact tool result, exact error text, exact user request), inline it with a marker: [[KEEP:N]] followed by the original text in quotes. For less critical messages, reference them cheaply with [[REF:N|简短描述]] instead of embedding the full text. Use at most 3 KEEP markers and at most 5 REF markers."
    user_prompt = "<previous-summary>\n" .. previous_summary .. "\n</previous-summary>\n\n<new-history>\n" .. transcript .. "\n</new-history>\n\nUpdate the summary."
  else
    user_prompt = "Summarize this conversation:\n\n" .. transcript
  end

  -- Route through the injected chat() (set via set_chat) so session.lua does
  -- not need its own HTTP stack; chat is nil until agent.lua finishes Section 5.
  -- 摘要请求专用瘦身路径（opencode 裸摘要请求同款 + reasonix 'independent
  -- minimal request ... so it can't recurse into compaction' 防递归）:
  --   主请求带 ~5KB system + ~1KB runtime 尾块 + ~10KB tools 声明，摘要
  --   请求全部跳过 → 请求体只剩 [摘要指令 system + transcript user] ≈1KB；
  --   max_tokens 用摘要专用预算（config.summary_max_tokens 默认 16384）——
  --   deepseek 强思考模型下 opencode 的 4096 不够（reasoning 先吃大部分
  --   输出预算，可见摘要 content 被挤掉 → 摘要残缺 → 重复压缩）。
  -- 摘要响应**不持久化**（只提取 content 写摘要消息），128KB 响应体上限
  -- （response_body_limit）已保护——与主请求 8192（长 reasoning 进历史 →
  -- encode OOM）不同场景，专用大 max_tokens 无 OOM 风险。
  local chat = injected_chat
  if type(chat) ~= "function" then return nil end
  local summary_opts = {
    skip_system = true,
    skip_runtime = true,
    skip_tools = true,
    max_tokens = tonumber(config.summary_max_tokens) or 16384,
  }
  -- 请求一次摘要: 返回 (summary, fatal)。fatal=true = 传输/HTTP 失败
  -- （不重试）；fatal=nil + summary=nil = content 空/空白（thinking 模型
  -- reasoning 挤占输出预算的典型表现，可重试）。
  local function request_summary(hint)
    local prompt = user_prompt
    if hint then prompt = prompt .. "\n\n" .. hint end
    local response = chat({
      {role = "system", content = sys_prompt},
      {role = "user", content = prompt}
    }, config, summary_opts)
    if type(response) ~= "table" then return nil, true end
    if response.error then return nil, true end
    local s = response.content
    if not s or s:gsub("%s", "") == "" then return nil end
    return s
  end

  local summary, fatal = request_summary(nil)
  if not summary then
    if fatal then return nil end  -- 传输失败: 不重试（与空摘要区分）
    -- 空摘要兜底（v0.3.33 空回答重试网简化版，摘要专用一次重试）:
    -- thinking 模型 reasoning 挤占输出预算时 content 空/空白——注入
    -- "直接输出摘要"提示再调一次；仍空返回 nil → compact_history 走
    -- trim 兜底（force_trim/字节裁剪），不阻断压缩流程。
    print("[compact] 摘要为空（可能被 reasoning 挤占），重试一次...")
    summary, fatal = request_summary(
      "Please output the summary directly as plain text now. Do not output reasoning/thinking content.")
    if not summary then
      print("[compact] 摘要重试仍" .. (fatal and "失败" or "为空")
        .. "，放弃压缩（调用方走 trim 兜底）")
      return nil
    end
  end
  return summary
end

-- KEEP/REF 标记展开（opencode-acp keep-markers 移植）: 摘要里的 [[KEEP:N]]
-- 替换为对应消息原文（截断 KEEP_EMBED_MAX_CHARS）；[[REF:N|desc]] 只展开为
-- 引用指针 "[消息 N] desc"（描述来自摘要本身，不嵌入原文——省 token）。
-- 越界引用保留原样并警告（非阻塞质量门——引用解析率是压缩质量指标，
-- 失败不阻断压缩）。
local KEEP_PATTERN = "%[%[KEEP:(%d+)%]%]"
local REF_PATTERN = "%[%[REF:(%d+)%|([^%]]-)%]%]"
local KEEP_EMBED_MAX_CHARS = 1000

local function expand_keep_markers(summary, transcript_parts)
  summary = (summary:gsub(KEEP_PATTERN, function(idx_s)
    local idx = tonumber(idx_s)
    local m = transcript_parts and transcript_parts[idx]
    if not m then
      print("[compact] KEEP 引用越界: " .. idx_s)
      return "[[KEEP:" .. idx_s .. "]]"
    end
    local content = ""
    if type(m.content) == "string" then
      content = m.content
    elseif m.tool_calls then
      local names = {}
      for _, tc in ipairs(m.tool_calls) do
        names[#names + 1] = (tc["function"] and tc["function"].name) or "?"
      end
      content = "[tool_calls: " .. table.concat(names, ", ") .. "]"
    end
    if #content > KEEP_EMBED_MAX_CHARS then
      content = content:sub(1, KEEP_EMBED_MAX_CHARS)
        .. "\n...[truncated, " .. #content .. " chars total]"
    end
    local label = m.role or "?"
    return "\n--- [KEEP:" .. idx_s .. ": " .. label .. "] ---\n"
      .. content .. "\n--- end ---\n"
  end))
  -- REF 引用指针: 展开为 "[消息 N] desc"（不嵌原文）
  return (summary:gsub(REF_PATTERN, function(idx_s, desc)
    local idx = tonumber(idx_s)
    local m = transcript_parts and transcript_parts[idx]
    if not m then
      print("[compact] REF 引用越界: " .. idx_s)
      return "[[REF:" .. idx_s .. "|" .. desc .. "]]"
    end
    return "[消息 " .. idx .. "] " .. desc
  end))
end

-- 折叠段归档（2026-08-10 硬盘利用）: compact_history 物理删除折叠段前，
-- 先 append 到 <history_path>.archive.jsonl（磁盘冷存储，内存零成本）。
-- 用途: ①可追溯——被折叠的原文永久保留，模型需要旧消息时可 read_file
-- 读归档（JSONL 逐行，grep 定位）；②修正旧注释"JSONL append-only 完整
-- 保留"的谎言——compact 后调用方 rebuild_history 用内存表重写文件，
-- 折叠段从主文件消失，此前是彻底丢失。
-- 限制: 磁盘满时静默跳过（compact 主流程不受影响，内存优先）；归档只
-- 增不减，超限由 /relocate 换盘或手动清理承担（用户明确"尽可能利用
-- 硬盘"）。
-- archive.jsonl 冷存储封顶（2026-09-07 真机: 732KB 无上限增长是慢性元凶
-- ——/home 写满 → find_writable_base 漂移到 /tmp tmpfs → 重启历史丢失）。
-- 超 MAX_ARCHIVE_BYTES 时只保留后半（行对齐截断: JSONL 每行一条消息，
-- 跳过半数后丢弃首残行即从完整行开始）。峰值内存 ≈ 文件一半，
-- 4MB 机器安全（~500KB）。
local MAX_ARCHIVE_BYTES = 1000000

-- 归档路径解析（2026-09-16: 迁 swap 盘）: 归档进 config.archive_dir,
-- 文件名保留 <basename(history_path)>.archive.jsonl —— 主会话得
-- agent_history.txt.archive.jsonl, /resume 会话得
-- agent_history_<ts>.jsonl.archive.jsonl, 两者都可区分且 grep 仍可按旧
-- 名定位。**必须统一走本函数**: 真机上同时存在两份归档（主会话 +
-- resume 会话）, 只改一处会形成"读写分家"——读到的还是主盘旧归档,
-- 新写的进 swap 盘, 比不迁更隐蔽。
-- archive_dir 取不到（测试环境/未配置）→ 回退 history_path 原语义。
local function archive_path()
  local dir = config_mod.archive_dir
  if type(dir) ~= "string" or dir == "" then
    return history_path .. ".archive.jsonl"
  end
  local base = history_path:match("([^/]+)$") or history_path
  return dir .. "/" .. base .. ".archive.jsonl"
end

-- 归档目录不存在则建（首次写入/换盘后）。失败不抛错——由调用方按
-- "磁盘问题→跳过归档"处理（compact 主流程不受影响）。
local function ensure_archive_dir()
  local dir = config_mod.archive_dir
  if type(dir) ~= "string" or dir == "" then return end
  local fs = require("filesystem")
  local ok, exists = pcall(fs.exists, dir)
  if ok and not exists then pcall(fs.makeDirectory, dir) end
end

local function cap_archive()
  local p = archive_path()
  local f = io.open(p, "r")
  if not f then return end
  local size = f:seek("end") or 0
  f:close()
  if size <= MAX_ARCHIVE_BYTES then return end
  local f2 = io.open(p, "r")
  if not f2 then return end
  f2:seek("set", math.floor(size / 2))
  f2:read("*l")  -- 丢弃 seek 点所在的行（通常是不完整残行）
  local tail = f2:read("*a")
  f2:close()
  local f3 = io.open(p, "w")
  if not f3 then return end
  f3:write(tail)
  f3:close()
end
local function archive_folded(messages)
  if not messages or #messages == 0 then return end
  ensure_archive_dir()
  local f = io.open(archive_path(), "a")
  if not f then return end
  for _, m in ipairs(messages) do
    local ok_w, werr = pcall(f.write, f, json.encode(m), "\n")
    if not ok_w then break end
  end
  f:close()
  cap_archive()
end

-- 磁盘空间检查（用户要求: 历史会话进安装盘，存新归档前检查盘会不会满，会满
-- 就删最旧归档直到够）: /new 写归档前调用。archive_size = 新归档字节数（/new
-- 先 serialize 再传入精确值）。需腾出 = archive_size + 安全余量
-- （ARCHIVE_SPACE_MARGIN，防盘写满 100%，config.archive_space_margin 可覆盖）。
-- 不足时按时间戳从旧到新删 sessions 目录的 agent_history_*.txt 归档（.jsonl
-- 会话文件由 cleanup_sessions 管理，不动），直到够。free_space_fn 缺省读
-- 安装盘，测试可经 _internal.set_free_space_fn 注入 mock；无 computer 组件
-- （测试环境）返回 math.huge = 空间未知 → 不删（安全默认）。
-- 返回 (删除归档数, 释放字节)。
local ARCHIVE_SPACE_MARGIN = 256000  -- 256KB 安全余量
local function default_free_space()
  local ok_fs, fs = pcall(require, "filesystem")
  local ok_c, c = pcall(require, "computer")
  if not (ok_fs and ok_c and type(c.getBootAddress) == "function") then return math.huge end
  local ok_a, addr = pcall(c.getBootAddress)
  if not ok_a or not addr then return math.huge end
  local ok_p, disk = pcall(fs.proxy, addr)
  if not ok_p or type(disk) ~= "table" then return math.huge end
  -- GTNH fork 的磁盘代理方法 type 是 table（带 __call 元方法，调用返回
  -- number）而非 function——不能用 type 判可调用（真机 2026-09-08 实证:
  -- disk.spaceTotal type=table 但 pcall 调用正常），直接 pcall 调用并验 number。
  local ok_t, total = pcall(disk.spaceTotal)
  local ok_u, used = pcall(disk.spaceUsed)
  if not ok_t or not ok_u or type(total) ~= "number" or type(used) ~= "number" then return math.huge end
  return total - used
end
local free_space_fn = default_free_space
local function ensure_archive_space(archive_size)
  local margin = config_mod.archive_space_margin or ARCHIVE_SPACE_MARGIN
  local free = free_space_fn()
  if free == math.huge then return 0, 0 end  -- 空间未知 → 不删（安全默认）
  local needed = (archive_size or 0) + margin
  if free >= needed then return 0, 0 end
  local fs = require("filesystem")
  local archives = {}
  local ok_l, iter = pcall(fs.list, sessions_dir)
  if ok_l and type(iter) == "function" then
    for name in iter do
      local m = name:match("^agent_history_(%d+%.?%d*)%.txt$")
      if m then
        local path = sessions_dir .. "/" .. name
        local sz = 0
        local ok_s, s = pcall(fs.size, path)
        if ok_s and s then sz = s end
        archives[#archives + 1] = { name = name, size = sz, ts = tonumber(m) or 0 }
      end
    end
  end
  table.sort(archives, function(a, b) return a.ts < b.ts end)
  local deleted, freed = 0, 0
  for _, a in ipairs(archives) do
    if free >= needed then break end
    local path = sessions_dir .. "/" .. a.name
    local ok_rm, res = pcall(os.remove, path)
    if ok_rm and res == true then
      free = free + a.size
      freed = freed + a.size
      deleted = deleted + 1
    end
  end
  return deleted, freed
end

-- Compact（传统 opencode 自动压缩语义）: 折叠段消息**物理删除**——
-- （含 KEEP/REF 静态展开的原文，见下方 expand_keep_markers 调用点）已
-- 承载旧消息内容；折叠段不进请求体、对缓存无贡献，留在内存表纯占内存
-- （真机第二次 OOM 根因: 折叠不释放内存，93.6KB JSONL → 表 ~300KB
-- 驻留）。删除仅释放内存；**原文由 archive_folded 归档到
-- history.archive.jsonl（磁盘冷存储）承担可追溯**（旧注释称"JSONL
-- append-only 完整保留"与实际不符——compact 后 rebuild_history 用内存
-- 表重写主文件，折叠段会从主文件消失）。旧摘要消息被新摘要取代（锚定
-- 更新语义不变）。请求构造/估算的 folded 分支逻辑保留（无害兼容——
-- 折叠段已不存在，未来也不会再产生）。
local function compact_history(messages, config)
  if #messages <= COMPACT_KEEP + 1 then return nil end
  local keep = COMPACT_KEEP
  local est = 0
  for i = #messages, #messages - keep + 1, -1 do
    est = est + estimate_tokens(messages[i].content or "")
  end
  while keep < COMPACT_KEEP_MAX and est < COMPACT_KEEP_MIN_TOKENS
      and #messages - keep >= 1 do
    keep = keep + 1
    est = est + estimate_tokens(messages[#messages - keep + 1].content or "")
  end
  local previous_summary
  local old = {}
  for i = 1, #messages - keep do
    local m = messages[i]
    if m.role == "system" and type(m.content) == "string" then
      local s = m.content:match("^%[对话摘要%] (.*)$")
      if s then
        previous_summary = s
        -- drop the old summary message from the fold (it's passed separately)
      else
        old[#old + 1] = m
      end
    else
      old[#old + 1] = m
    end
  end
  local summary = summarize_history(old, config, previous_summary)
  if not summary then return nil end
  -- KEEP 标记展开（与 summarize 同源 transcript 序号）
  summary = expand_keep_markers(summary, build_transcript(old).parts)

  -- 折叠段**物理删除**（不标记、不驻留）: 旧摘要消息被新摘要取代直接
  -- 丢弃；其余折叠段内容已进摘要（KEEP/REF 展开），删除仅释放内存——
  -- 请求体本就是 [摘要 + 保留段]（folded 分支跳过），折叠段对缓存无
  -- 贡献，纯占内存。JSONL append-only 完整保留可追溯。
  -- 保留段首条不能是 role=tool（孤立 tool 消息缺陷，真机 gist 783a0f7
  -- 实证）: 若折叠边界恰落在 assistant(tool_calls) 与其 tool 结果之间，
  -- 保留段以孤立 tool 开头——OpenAI 规范要求 tool 消息必须对应前置
  -- assistant.tool_calls（部分端点直接 400，opencode.ai/zen 实测宽容
  -- 但这是请求合法性缺陷）。修复：首条是 tool 则向前多保留一条（其
  -- 前置 assistant），保证保留段以 user/assistant/system 开头。
  local first_keep = #messages - keep + 1
  while first_keep > 1 and messages[first_keep].role == "tool" do
    first_keep = first_keep - 1
  end
  -- 折叠段归档到磁盘（先于物理删除; old 含旧摘要以外的全部折叠消息。
  -- 磁盘满静默跳过——内存优先，compact 主流程不受影响）
  archive_folded(old)
  local result = {{role = "system", content = "[对话摘要] " .. summary}}
  for i = first_keep, #messages do
    result[#result + 1] = messages[i]
  end
  -- 就地替换（调用方持有同一表引用）
  for i = #messages, 1, -1 do messages[i] = nil end
  for i = 1, #result do messages[i] = result[i] end
  return messages
end

-- 压缩触发判定（tokens 上限阈值驱动，用户要求按 context_window 比例）:
--   估算 tokens ≥ 窗口 × COMPACT_WINDOW_RATIO → 压缩；条数 ≥
--   COMPACT_TRIGGER_COUNT 兜底（防海量小消息退化）。
-- window 缺省/为 0 时仅按条数。超限场景由 ensure_context_budget 的
-- 80% 窗口估算先行（压缩失败再 force_trim）。
local function should_compact(messages, window)
  if #messages <= COMPACT_KEEP + 1 then return false end
  if #messages >= COMPACT_TRIGGER_COUNT then return true end
  local w = tonumber(window) or 0
  if w <= 0 then return false end
  local est = 0
  for _, m in ipairs(messages) do
    if not m.folded then
      est = est + msg_tokens(m)
      if est >= w * COMPACT_WINDOW_RATIO then return true end
    end
  end
  return false
end

-- Append-only session log: each line is one JSON-encoded message.
-- Append per message (O(new) memory) instead of rewriting the whole history
-- (O(n) each call, O(n^2) cumulative). load_history replays + trims.
-- 写盘失败警告（真机 2026-08-10 现场: 数据盘满 → io.open("a") 失败原本
-- 静默——新消息只进内存不进文件，且会话继续积累最终 encode OOM;
-- json.lua:98 table.concat 是 encode 峰值点）。首次失败打印一次，
-- disk_warned 防止刷屏。
local disk_warned = false
local function warn_disk(label)
  if disk_warned then return end
  disk_warned = true
  print("[disk] 警告: " .. label .. " 写盘失败（数据盘可能已满）——"
    .. "新消息仅存内存，重启后丢失；请清理磁盘或 /new 归档后重试")
end
local function append_history(msg)
  local f = io.open(history_path, "a")
  if not f then
    warn_disk("history")
    return
  end
  f:write(json.encode(msg), "\n")
  f:close()
end

-- Full rewrite of the session log (after compaction / new session / reset).
-- 让出闸门: encode 与 decode 同量级（真机 ~106KB/s），整表重写 550KB 会话
-- 单趟 >5s 看门狗 → 每条让出一次（patch_mod.yield_gate 自带时间预算，
-- 快速路径只比较一个数，开销可忽略）。
local function rebuild_history(messages)
  local f = io.open(history_path, "w")
  if not f then
    warn_disk("history")
    return
  end
  for _, m in ipairs(messages) do
    f:write(json.encode(m), "\n")
    if patch_mod.yield_gate then patch_mod.yield_gate() end
  end
  f:close()
end

-- 加载 history 到内存表（有界）。流式逐行读取——真机 2026-08-10 OOM
-- 根因修复: 旧实现 f:read("*a") 一次性读全文件再逐行 decode，峰值 =
-- 文件全文 + 解析表 + decode 中间态，数据盘满（history 巨大）时 2MB
-- 内存必爆；且 /debug 的 collect 也走 load_history → gist 提交失败。
-- 现改为逐行读: 峰值 = 单行 + 有界表（MAX_LOAD_HISTORY 条 + 字节预算），
-- 与文件总大小解耦。legacy 迁移路径保留全读（旧格式一次性迁移，量小）。
local function load_history()
  local fs = require("filesystem")
  if not fs.exists(history_path) then return {} end
  local f = io.open(history_path, "r")
  if not f then return {} end

  -- 首行探测格式（原逻辑只依赖 content 首字符 + 引号 role 键）
  local first_line = f:read("*l")
  if not first_line then f:close() return {} end
  local line0 = first_line:gsub("\r$", "")
  local is_json_lines = line0:sub(1, 1) == "{" and line0:find('"role"', 1, true) ~= nil

  if not is_json_lines then
    -- Legacy format (whole-table serialization): migrate once to JSON-line
    -- format. 一次性迁移（旧格式文件通常远小于 JSONL 积累），全读可接受。
    f:close()
    local f2 = io.open(history_path, "r")
    if not f2 then return {} end
    local content = f2:read("*a")
    f2:close()
    if content == "" then return {} end
    local ser = require("serialization")
    local ok, data = pcall(ser.unserialize, content)
    if ok and type(data) == "table" and (data[1] or data.role) then
      local list = data.role and {data} or data
      rebuild_history(list)  -- migrate
      return trim_history(list)
    end
    return {}
  end

  -- JSON-line format: 流式逐行，跳过损坏行。
  local messages = {}
  -- 条数上限（内存表有界）: 超过 MAX_LOAD_HISTORY 条丢更早的——真机
  -- 93.6KB JSONL 全量解析后表 ~300KB（OOM 根因之一）。文件本身
  -- append-only 完整保留（可追溯），只限内存表。
  local MAX_LOAD_HISTORY = math.floor(120 * MEM_SCALE2)
  local function ingest(line)
    local ok2, msg = pcall(json.decode, line)
    if ok2 and type(msg) == "table" and msg.role then
      if #messages == MAX_LOAD_HISTORY then
        table.remove(messages, 1)
      end
      messages[#messages + 1] = msg
    end
    -- 让出闸门（见 patch P4）: 635 行/550KB 的 jsonl 整趟**逐行读取**真机
    -- 实测 6.3s（逐行 ~87.4KB/s；解码才 0.001s/行）> 看门狗 5s——必须每行
    -- 给一次让出机会。
    if patch_mod.yield_gate then patch_mod.yield_gate() end
  end
  ingest(line0)
  for line in f:lines() do
    ingest(line:gsub("\r$", ""))
  end
  f:close()
  -- 字节上限: 解析后表裁剪到 mem_load_budget（可配，默认 100KB）。
  -- 配置经 pcall 读取（真机/测试均安全，缺失/损坏回退默认值）。
  local ok_cfg, cfg = pcall(config_mod.load)
  local load_budget = tonumber(ok_cfg and cfg and cfg.mem_load_budget) or 100000
  trim_to_bytes(messages, load_budget)

  -- 磁盘防护（真机 2026-08-10 现场: 数据盘满 + history 文件巨大）:
  -- append-only 文件跨会话无限累积（内存表每次只取 ≤120 条/100KB，
  -- 但文件本身只增不减），盘小（OC 数据盘通常 <1MB）时最终写满——
  -- 磁盘满又导致 append 静默失败 → 会话内存膨胀 → encode OOM
  -- （json.lua:98）。修复: 文件超过 mem_history_max_bytes（默认 256KB）
  -- 时自动 rebuild 截断到内存表规模（早段仅文件里有，内存表本就不
  -- 加载它们，截断不丢任何已加载内容；可追溯性由 /new 归档承担）。
  -- 文件大小用标准库 io.open+seek 获取（OpenOS filesystem 库无 size，
  -- 组件 getSize 需 proxy 解析；标准库最稳，测试环境也可用）。
  local history_size = 0
  local hf = io.open(history_path, "r")
  if hf then
    history_size = hf:seek("end") or 0
    hf:close()
  end
  local max_file = tonumber(ok_cfg and cfg and cfg.mem_history_max_bytes)
    or math.floor(256000 * MEM_SCALE2)
  if history_size > max_file then
    print("[disk] history 文件 " .. history_size .. "B 超过上限 " .. max_file
      .. "B，自动截断到当前内存表（" .. #messages .. " 条）...")
    rebuild_history(messages)
  end
  return trim_history(messages)
end

-- Redirect history storage (replaces the old agent_test HISTORY_PATH
-- rebinding hack). Tests call agent_test.set_history_path → this.
-- **不落盘**（纯路径重定向，测试/内部用）——用户可见的会话切换一律走
-- switch_to（见下方活动会话持久化）。
local function set_paths(p)
  history_path = p
end

-- 当前会话文件路径（/hist 显示会话名用）
local function current_path()
  return history_path
end

-- ── 活动会话持久化（重启自动恢复上次会话）────────────────────────
-- 背景（用户报告 + 真机 2026-09-12 实证）: 会话切换（/session <name>、
-- /resume 恢复归档/命名会话）此前只改进程内 history_path，**进程退出即
-- 丢**——重启后 init.lua 的 load_history() 读的仍是默认
-- /home/agent_history.txt（/new 归档后为 0 字节）→ TUI 空屏，用户必须
-- 再敲一次 /resume。实证: 重启后 require("agent.session").current_path()
-- 恒为 /home/agent_history.txt（0 字节），而真正在用的
-- /home/sessions/agent_history_162903596.4.jsonl（554904B/640 条）无人读。
-- 语义对齐 opencode 的当前会话指针 / pi 的 --continue: 把活动会话写进
-- config（与 data_dir 引导复用同一份配置 → 跨重启生效），启动时
-- restore_active() 读回。
-- 主会话（config_mod.history_path）**不写指针**（它就是默认值）——顺带
-- 使 /new"归档后开新会话"能覆盖上次存的命名会话（否则重启又拉回旧会话）。
local function with_config(mutate)
  local ok_cfg, config_mod = pcall(require, "agent.config")
  if not ok_cfg or type(config_mod.load) ~= "function"
     or type(config_mod.save) ~= "function" then return false end
  local ok_l, cfg = pcall(config_mod.load)
  if not ok_l or type(cfg) ~= "table" then return false end
  local changed = mutate(cfg, config_mod)
  if not changed then return false end
  local ok_s = pcall(config_mod.save, cfg)
  return ok_s
end

-- 把当前 history_path 写进 config.last_session（主会话 → 清指针）。
-- 值与已存一致时**不写盘**（重启路径上 switch_to 只在真切换时调用，
-- 但 /resume 每次带参数都会走一遍——避免无谓的 config 重写）。
local function persist_active()
  with_config(function(cfg, config_mod)
    if history_path == config_mod.history_path then
      if cfg.last_session == nil then return false end
      cfg.last_session = nil
      return true
    end
    if cfg.last_session == history_path then return false end
    cfg.last_session = history_path
    return true
  end)
end

-- 清掉活动会话指针（/relocate 迁移用——旧盘路径在新盘上仍"存在"，
-- 不清理会让重启后的 restore_active 恢复旧盘会话并在那里续写，
-- 污染新盘主会话）。
local function clear_active()
  with_config(function(cfg)
    if cfg.last_session == nil then return false end
    cfg.last_session = nil
    return true
  end)
end

-- 切换活动会话 + 落盘（/session <name>、/resume、启动恢复用）。
-- persist=false 用于迁移/测试等"只改路径不记指针"的场景。
local function switch_to(p, persist)
  history_path = p
  if persist ~= false then persist_active() end
end

-- 启动时恢复活动会话路径。返回恢复到的路径；无指针/指针失效 → nil
-- （调用方保持默认主会话）。
-- **失效指针不 set_paths**——否则 load_history 读空文件、后续 append 会在
-- 死路径上重建空会话，静默顶掉用户的上次会话（比不恢复更糟）。
-- 失效判定 = 文件不存在（fs.exists）；主会话与命名会话同判据。
-- 指针 == 当前默认主会话（如 /relocate 后 config 引导已把默认切到该盘）
-- 时视为无需恢复，返回 nil。
local function restore_active()
  local ok_cfg, config_mod = pcall(require, "agent.config")
  if not ok_cfg or type(config_mod.load) ~= "function" then return nil end
  local ok_l, cfg = pcall(config_mod.load)
  if not ok_l or type(cfg) ~= "table" then return nil end
  local p = cfg.last_session
  if type(p) ~= "string" or p == "" then return nil end
  if p == config_mod.history_path then return nil end
  local ok_fs, fs = pcall(require, "filesystem")
  if not ok_fs or type(fs.exists) ~= "function" then return nil end
  local ok_e, e = pcall(fs.exists, p)
  if not ok_e or not e then return nil end
  history_path = p
  return p
end

-- 活动会话显示名（启动横幅/恢复提示用）: 主会话 → "default"，
-- 命名会话 → basename 去 .jsonl。
local function active_name()
  local ok_cfg, config_mod = pcall(require, "agent.config")
  local def = ok_cfg and config_mod.history_path or ""
  if history_path == def then return "default" end
  return (history_path:match("([^/]+)$") or history_path):gsub("%.jsonl$", "")
end

-- 会话列表（类 opencode /session）: 扫描目录下 *.jsonl 会话文件
--（/new 归档的 .txt 是归档而非会话，不列入）。dir 缺省用配置的
-- sessions 目录（测试可注入临时目录）。
-- 返回 {{name, count, modified}, ...} 按 modified 倒序。
local function list_sessions(dir)
  local fs = require("filesystem")
  local base = dir or sessions_dir
  -- pcall 兼容两环境: 真实 OC 对不存在路径抛错，测试 mock 返回空迭代器
  local ok_l, iter = pcall(fs.list, base)
  if not ok_l or type(iter) ~= "function" then return {} end
  local out = {}
  for name in iter do
    if name:sub(-6) == ".jsonl" then
      local path = base .. "/" .. name
      local count = 0
      local f = io.open(path, "r")
      if f then
        for _ in f:lines() do count = count + 1 end
        f:close()
      end
      local modified = 0
      local ok_m, m = pcall(fs.lastModified, path)
      if ok_m and m then modified = m end
      out[#out + 1] = {name = name:sub(1, -7), count = count, modified = modified}
    end
  end
  table.sort(out, function(a, b) return a.modified > b.modified end)
  return out
end

-- 运行时切换 sessions 目录（/relocate 迁移后立即生效；重启后由
-- config 的 data_dir 引导自动落到新盘）。
local function set_sessions_dir(p)
  sessions_dir = p
end

-- 当前 sessions 目录（disk 工具 list_storage 统计占用用）
local function get_sessions_dir()
  return sessions_dir
end

-- 磁盘清理（2026-08-10 新增，配合 /cleanup）: 删除非当前会话的旧
-- 会话文件（保留最近 keep 个，keep=0 仅保留当前）。当前会话按路径
-- 精确匹配（/session 切换后当前文件在 sessions 目录内）。返回
-- (删除数, 释放字节)。归档 .txt（/new 产物）不动——清理只针对
-- *.jsonl 会话文件；history 文件本体由 init.lua /cleanup 按
-- mem_history_max_bytes 截断。
local function cleanup_sessions(keep)
  local sessions = list_sessions()
  local current = current_path()
  local deleted, freed = 0, 0
  for i, s in ipairs(sessions) do
    if i > (keep or 0) then
      local path = sessions_dir .. "/" .. s.name .. ".jsonl"
      if path ~= current then
        local size = 0
        local f = io.open(path, "r")
        if f then
          size = f:seek("end") or 0
          f:close()
        end
        local ok_rm, res = pcall(os.remove, path)
        -- os.remove 成功返回 true（非 nil）；失败返回 nil + 错误信息。
        -- 曾误写 err==nil（成功时 err=true 恒不成立 → 永远删不掉，
        -- 2026-08-10 smoke 测试捕获）。
        if ok_rm and res == true then
          deleted = deleted + 1
          freed = freed + size
        end
      end
    end
  end
  return deleted, freed
end

-- Inject the chat client (agent.lua calls this after Section 5 defines
-- chat). Needed by summarize_history's LLM call.
local function set_chat(fn)
  injected_chat = fn
end

local M = {
  load_history = load_history,
  append_history = append_history,
  rebuild_history = rebuild_history,
  trim_history = trim_history,
  -- 物理字节裁剪（mem_pressure / load_history 上限共用，init.lua 引用）
  trim_to_bytes = trim_to_bytes,
  compact_history = compact_history,
  should_compact = should_compact,
  summarize_history = summarize_history,
  set_paths = set_paths,
  set_sessions_dir = set_sessions_dir,
  get_sessions_dir = get_sessions_dir,
  cleanup_sessions = cleanup_sessions,
  ensure_archive_space = ensure_archive_space,
  -- 归档真实路径（2026-09-16 迁 swap 盘后不再等于 history_path..'.archive.jsonl'）
  -- /relocate 迁移归档时必须用它, 不能再用 src..".archive.jsonl" 推导,
  -- 否则搬的是主盘旧位置的陈旧文件、真正在用的 swap 归档反而没搬（分家）。
  archive_path = archive_path,
  set_chat = set_chat,
  current_path = current_path,
  -- 活动会话持久化（重启自动恢复上次会话）——用户可见的切换走 switch_to
  switch_to = switch_to,
  restore_active = restore_active,
  clear_active = clear_active,
  active_name = active_name,
  list_sessions = list_sessions,
  -- Exported because agent.lua's process_exchange still uses this constant.
  MAX_TOOL_RESULT = MAX_TOOL_RESULT,
  -- head+tail 每半预算（init.lua 截断用）
  TOOL_RESULT_KEEP = TOOL_RESULT_KEEP,
  -- 单一 token 估算实现（init.lua 引用，避免重复定义）
  estimate_tokens = estimate_tokens,
  -- 单条消息口径（OOM 修复）: msg_tokens 取代
  -- estimate_tokens(tostring(m.tool_calls))；msg_bytes/msg_bytes_json 供
  -- chat.lua 守卫与 init.lua 字节预算复用，保证全仓库只有一套正确口径。
  msg_bytes = msg_bytes,
  msg_bytes_json = msg_bytes_json,
  msg_tokens = msg_tokens,
}
-- 测试钩子: _TEST_MODE 下暴露内部函数（run_tests.lua 断言用）
if _TEST_MODE then
  M._internal = {
    cap_archive = cap_archive,
    archive_folded = archive_folded,
    MAX_ARCHIVE_BYTES = MAX_ARCHIVE_BYTES,
    ensure_archive_space = ensure_archive_space,
    -- 注入 mock 空间读取（fn 返回自由字节数；nil 恢复缺省读盘逻辑）
    set_free_space_fn = function(fn) free_space_fn = fn or default_free_space end,
    ARCHIVE_SPACE_MARGIN = ARCHIVE_SPACE_MARGIN,
  }
end
return M
