-- ═══════════════════════════════════════════════════════════════
-- OC Agent — remote control daemon (standalone single-file build)
--
-- 由 scripts/build_remote.py 生成，请勿手改。
--
-- 这个文件**完全独立**：不依赖 agent 的任何其它文件。
-- 装到机器上直接 `lua remote.lua --url ... --token ...` 即可。
--
-- 为什么独立：remote 原本是 agent 进程内的线程，agent /exit 后
-- 线程随之消失，远控立即断（真机 2026-12-04 实测）。
-- ═══════════════════════════════════════════════════════════════

-- 跨版本 require shim（1.7.2 无 package.preload，1.8.9 有）
local __preload, __loaded = {}, {}
local __real_require = require
function require(name)
  local f = __preload[name]
  if f then
    if not __loaded[name] then __loaded[name] = f() end
    return __loaded[name]
  end
  return __real_require(name)
end

-- agent.json (embedded)
__preload["agent.json"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.json — JSON codec (Phase 2 split).
--
-- Verbatim move of the old agent.lua Section 1. Note: the original
-- code assigns the GLOBAL `json` table and refers to `json.encode`
-- recursively from inside the codec; that is preserved exactly so
-- behavior (and the global for tests) is unchanged. The module also
-- returns the same table, so `require("agent.json")` is usable.
-- ═══════════════════════════════════════════════════════════════

json = {}

-- JSON 字符串转义（模块级映射，避免每次 encode 重建表）
-- 除 \ " \n \r \t 外，所有控制字符（\x00-\x1f、\x7f）必须转义为 \u00XX，
-- 否则裸控制字符产出非法 JSON，服务端解析失败返回 HTTP 400
local ESCAPES = {
  ["\\"] = "\\\\",
  ['"'] = '\\"',
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

-- 缓冲式 encode（内存优化：P0 OOM 修复的治本——旧实现每层 json.encode()
-- 产生完整子串存 parts + 顶层 table.concat 再复制一次，且每个字符串
-- '"'..s..'"' 强制拼接副本；纯文本消息（无转义字符）时 gsub 返回原字符串
-- 引用（零复制），但拼接强制复制。新实现把片段直接 append 进 out 表：
--   1) 无转义的字符串零复制（gsub 无匹配返回原引用），仅最终 concat 一次
--   2) 数组/对象递归 append，不再产生每层子串
-- 峰值从 ~3x 文本降到 ~1.2x（输入原串已存在 + 最终结果一次分配），
-- 真机 55K tokens≈190KB 文本场景 encode 峰值 ~230KB 而非 ~570KB）
local function json_encode_to(out, val)
  local t = type(val)
  if val == nil then
    out[#out + 1] = "null"
  elseif t == "boolean" then
    out[#out + 1] = val and "true" or "false"
  elseif t == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      out[#out + 1] = "null"
    else
      out[#out + 1] = tostring(val)
    end
  elseif t == "string" then
    -- 无转义字符时 gsub 返回原字符串引用（零复制）——直接进缓冲；
    -- 引号/反斜杠/控制字符才产生转义副本（\u00XX 转义规则不变）。
    -- v0.3.125r7: 控制字符用显式范围 %z\1-\31\127 而**不用 %c 类**——
    -- 真机 GTNH fork 原生 C Lua 的 %c 类对长串（≥~450B）高字节误判
    -- （0xB1 被当控制字符，实证: 9KB 中文 encode 后每个 B1 变 \u00b1，
    -- decode 还原成 C2 B1，写文件静默损坏；短串/纯 %c 小字节不受影响，
    -- 400B 干净 500B 起坏）。显式类语义对低控制字符完全一致（实证
    -- \1/\9/\127 转义集合相同），高字节原样透传（RFC 8259 合法 raw
    -- UTF-8）。
    out[#out + 1] = '"'
    out[#out + 1] = val:gsub("[\\\"%z\1-\31\127]", function(c)
      local esc = ESCAPES[c]
      if esc then return esc end
      return string.format("\\u%04x", c:byte())
    end)
    out[#out + 1] = '"'
  elseif t == "table" then
    local is_array = true
    local max_idx = 0
    local has_string_keys = false
    for k in pairs(val) do
      if type(k) == "string" then
        has_string_keys = true
        is_array = false
        break
      end
      if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
        is_array = false
      end
      if k > max_idx then max_idx = k end
    end
    if is_array and max_idx == #val and not has_string_keys then
      out[#out + 1] = "["
      for i = 1, #val do
        if i > 1 then out[#out + 1] = "," end
        json_encode_to(out, val[i])
      end
      out[#out + 1] = "]"
    else
      out[#out + 1] = "{"
      local first = true
      for k, v in pairs(val) do
        if type(k) == "string" then
          if not first then out[#out + 1] = "," end
          first = false
          json_encode_to(out, k)
          out[#out + 1] = ":"
          json_encode_to(out, v)
        end
      end
      out[#out + 1] = "}"
    end
  else
    error("json: cannot encode type " .. t)
  end
end

function json.encode(val)
  local out = {}
  json_encode_to(out, val)
  return table.concat(out)
end

function json.decode(str)
  local pos = 1
  local n = #str

  -- byte-based 跳过空白（兼容 Lua %s 全集: 空格/Tab/LF/FF/CR/VT——
  -- 与旧版 str:find("^[%s]*") 行为一致）
  local function skip_ws()
    while pos <= n do
      local b = str:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 11 or b == 12 or b == 13 then
        pos = pos + 1
      else
        break
      end
    end
  end

  local function parse_string()
    pos = pos + 1  -- skip opening quote
    local result = {}
    while pos <= n do
      local b = str:byte(pos)
      if b == 34 then  -- closing quote
        pos = pos + 1
        return table.concat(result)
      elseif b == 92 then  -- backslash escape
        pos = pos + 1
        local esc = str:sub(pos, pos)
        if esc == "n" then result[#result+1] = "\n"
        elseif esc == "r" then result[#result+1] = "\r"
        elseif esc == "t" then result[#result+1] = "\t"
        elseif esc == '"' then result[#result+1] = '"'
        elseif esc == "\\" then result[#result+1] = "\\"
        elseif esc == "/" then result[#result+1] = "/"
        elseif esc == "u" then
          local hex = str:sub(pos+1, pos+4)
          pos = pos + 4
          local code = tonumber(hex, 16)
          local combined = false
          if code then
            -- surrogate pair 合并（v0.3.125r2）: 高代理 \uD800-\uDBFF 后
            -- 紧跟低代理 \uDC00-\uDFFF → 合并成 >0xFFFF 码元 → 4 字节
            -- UTF-8（emoji 等，RFC 8259 surrogate pair 形式）。旧版无
            -- 合并：孤立代理走 3 字节路径产出无效 UTF-8（实证坑: Python
            -- json.dumps 默认 ensure_ascii=True 把 🌍 编成
            -- \uD83C\uDF0D，agent 解码成 6 字节乱码，回传 decode
            -- (replace) 显示 "??????"）。控制服务器/LLM 端点的代理对
            -- 形式自此可解。孤立代理（无后续低代理）仍走原 3 字节路径
            -- （与旧行为一致，容错不抛错）。
            if code >= 0xD800 and code <= 0xDBFF
              and str:sub(pos+1, pos+2) == "\\u" then
              local code2 = tonumber(str:sub(pos+3, pos+6), 16)
              if code2 and code2 >= 0xDC00 and code2 <= 0xDFFF then
                local cp = 0x10000 + (code - 0xD800) * 0x400 + (code2 - 0xDC00)
                result[#result+1] = string.char(
                  240 + math.floor(cp / 262144),
                  128 + math.floor(cp / 4096) % 64,
                  128 + math.floor(cp / 64) % 64,
                  128 + cp % 64)
                pos = pos + 6  -- 吃掉第二半 \uXXXX（外层 +1 过其末位）
                combined = true
              end
            end
            if not combined then
              if code < 128 then
                result[#result+1] = string.char(code)
              elseif code < 2048 then
                result[#result+1] = string.char(192 + math.floor(code/64), 128 + code%64)
              else
                result[#result+1] = string.char(224 + math.floor(code/4096), 128 + math.floor(code/64)%64, 128 + code%64)
              end
            end
          end
        else
          result[#result+1] = esc
        end
        pos = pos + 1
      else
        -- 批量收集普通字符段（byte 定位边界，一次 sub 取整段——
        -- 替代逐字符 sub，消除每字符 1 个临时字符串对象）
        local start = pos
        while pos <= n do
          local b2 = str:byte(pos)
          if b2 == 34 or b2 == 92 then break end
          pos = pos + 1
        end
        result[#result+1] = str:sub(start, pos - 1)
      end
    end
    error("json: unterminated string")
  end

  local function parse_number()
    local start = pos
    if str:byte(pos) == 45 then pos = pos + 1 end  -- '-'
    while pos <= n do
      local b = str:byte(pos)
      -- 0-9 e E + - .（与旧版 c:match("[0-9eE+%.%-]") 一致）
      if (b >= 48 and b <= 57) or b == 101 or b == 69 or b == 43 or b == 45 or b == 46 then
        pos = pos + 1
      else
        break
      end
    end
    return tonumber(str:sub(start, pos - 1))
  end

  local parse_value

  local function parse_array()
    pos = pos + 1
    local arr = {}
    skip_ws()
    if str:byte(pos) == 93 then pos = pos + 1; return arr end  -- ']'
    while true do
      arr[#arr + 1] = parse_value()
      skip_ws()
      local c = str:byte(pos)
      if c == 93 then pos = pos + 1; return arr end
      if c ~= 44 then error("json: expected ',' or ']' at " .. pos) end  -- ','
      pos = pos + 1
      skip_ws()
    end
  end

  local function parse_object()
    pos = pos + 1
    local obj = {}
    skip_ws()
    if str:byte(pos) == 125 then pos = pos + 1; return obj end  -- '}'
    while true do
      skip_ws()
      if str:byte(pos) ~= 34 then error("json: expected key string at " .. pos) end  -- '"'
      local key = parse_string()
      skip_ws()
      if str:byte(pos) ~= 58 then error("json: expected ':' at " .. pos) end  -- ':'
      pos = pos + 1
      skip_ws()
      obj[key] = parse_value()
      skip_ws()
      local c = str:byte(pos)
      if c == 125 then pos = pos + 1; return obj end
      if c ~= 44 then error("json: expected ',' or '}' at " .. pos) end
      pos = pos + 1
    end
  end

  parse_value = function()
    skip_ws()
    local c = str:byte(pos)
    if c == 34 then return parse_string()      -- '"'
    elseif c == 123 then return parse_object()  -- '{'
    elseif c == 91 then return parse_array()    -- '['
    -- 关键字必须完整匹配（byte 只验证首字节，后续仍需校验——
    -- 否则 "tru"/"f"/"n" 会被错误接受）
    elseif c == 116 and str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
    elseif c == 102 and str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
    elseif c == 110 and str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
    elseif c == 45 or (c >= 48 and c <= 57) then return parse_number()
    else error("json: unexpected char at " .. pos) end
  end

  local result = parse_value()
  skip_ws()
  if pos <= #str then error("json: trailing data at " .. pos) end
  return result
end

return json
end

-- agent.interrupt (embedded)
__preload["agent.interrupt"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.interrupt — Ctrl+C 中断支持（v0.3.86）
--
-- 痛点: 非 Ready 状态（chat 请求 / 工具执行 / 重试退避 / subagent
-- 等待）时 Ctrl+C 无效——OpenOS 的 os.sleep 内部 event.pull("timer")
-- 带过滤，interrupted 事件不匹配被丢弃; http 读循环 / wait_modem_message
-- 同理。事件到不了处理代码。
--
-- 方案: 可中断 os.sleep 补丁——无过滤轮询改为多过滤 pull
-- ("timer","interrupted","modem_message")，interrupted 匹配时设置标志
-- 提前返回; modem_message 转发给注册 handler（文件服务——chat 期间
-- explorer 请求实时处理，不排队不丢）。所有阻塞点 yield 后检查标志。
--
-- 阻塞点接入清单:
--   http.lua     读循环每 chunk + 重试退避（yield 后检查 interrupt.poll）
--   subagent.lua wait_modem_message 多过滤 + interrupted 检测
--   init.lua     process_exchange 工具循环 + chat 错误处理
-- ═══════════════════════════════════════════════════════════════

local event = require("event")
local computer = require("computer")

local FLAG = false

local M = {}

M.set = function() FLAG = true end
M.clear = function() FLAG = false end
M.poll = function() return FLAG end

-- 消费式读取: 返回并清除标志（process_exchange 每轮工具循环用）
M.consume = function()
  local v = FLAG
  FLAG = false
  return v
end

-- 注册: sleep 期间收到的 modem_message 转发（main() 注入文件服务 hook）
M.forward = nil

M.installed = false

-- 可中断 os.sleep 补丁（替换 OpenOS 原版）。幂等。
-- 原版内部 event.pull("timer") 单过滤——Ctrl+C 的 interrupted 被丢弃。
-- 多过滤 ("timer","interrupted","modem_message"): interrupted 设标志
-- 提前返回（调用方检测 poll 终止阻塞）; modem_message 转发 handler
-- （文件服务）; timer 忽略（agent 不用 event.timer）。其他事件（key_down
-- 等）仍被丢弃——chat 期间本就不应接受输入，语义合理。
M.install = function()
  if M.installed then return end
  os.sleep = function(t)
    -- 基准用 computer.uptime()（v0.3.88 热修复）: os.clock() 在 OC/ocvm
    -- 是 CPU 时间——空闲不前进，os.sleep(t>0) 的 deadline 永不达到 →
    -- while true 死循环挂起（probe_interrupt3 实证: os.sleep(2) 挂死,
    -- probe_clock 实证: sleep 2s clock 只走 0.024s）。uptime 是墙钟。
    local deadline = computer.uptime() + (t or 0)
    while true do
      -- 先拉事件再检查超时（v0.3.87 修复）: OpenOS internet.request
      -- 迭代器等待数据时调 os.sleep(0)（yield 让出）——原实现先检查
      -- remaining<=0 直接 return，t=0 时从不 event.pull，Ctrl+C 的
      -- interrupted 永远收不到（probe_interrupt 实证: 等待期注入
      -- interrupted 补丁未触发）。改为先 pull(0)（非阻塞让出 + 消费
      -- pending 事件）再检查超时，os.sleep(0) 也能捕获中断。
      local remaining = deadline - computer.uptime()
      local wait = remaining > 0 and math.min(0.1, remaining) or 0
      -- 无过滤 pull + 自判事件名（v0.3.89 修复）: OpenOS 的
      -- event.pull(wait, "a","b","c") 语义是"事件名 match 'a' 且 参数1
      -- =='b' 且 参数2=='c'"（AND 位置匹配），不是匹配多个事件名——
      -- 多过滤用法下 interrupted 事件永远被拒（probe_pullmulti 实证:
      -- 单过滤/无过滤都能收到 interrupted，多过滤 nil）。改用无过滤
      -- pull，非目标事件忽略继续循环。
      local sig = {event.pull(wait)}
      if sig[1] == "interrupted" then
        FLAG = true
        return
      elseif sig[1] == "modem_message" then
        local h = M.forward
        if h then pcall(h, sig) end
      end
      -- 其他事件: 忽略继续循环; 超时（sig[1]==nil）由 remaining 兜底
      if remaining <= 0 then return end
    end
  end
  M.installed = true
end

return M
end

-- agent.patch (embedded)
__preload["agent.patch"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.patch — OpenOS 运行时补丁层（v0.3.99）
--
-- 基于 OpenOS 底层架构勘察（GTNH fork，源码行号实测）的运行时修补。
-- 不碰模组 jar（重编译不现实、改 jar 内 Lua 会被模组更新覆盖），
-- 随 agent 分发，GTNH 真机 + ocvm 双环境生效——agent 构建基于
-- OpenOS 架构的落地。
--
-- 统一安装入口 patch.install()，一次修补:
--   P0  可中断 os.sleep          → 复用 agent.interrupt（正式化）:
--        OpenOS 原版 os.sleep 用无过滤 event.pull（boot/02_os.lua:25-31），
--        Ctrl+C 的 interrupted 被消费不中断 sleep → 非 Ready 状态无法中断
--   P1  internet.request 连接超时 → thread + waitForAll 兜底:
--        InternetCard.scala:511 DNS 无超时 + setReadTimeout 仅 POST（:521）
--        + requestTimeout:0 默认无限 → 连接挂起时 Lua 层不运行
--   P2  墙钟工具 now()           → computer.uptime() 优先（世界墙钟），
--        回退 os.clock——http.lua 的 deadline 用 os.clock（CPU 时间），
--        等待网络/退避期间 CPU 不走 → 超时失效（v0.3.88 教训残留）
--   P3  event.pull_any           → 多事件名匹配包装:
--        OpenOS event.pull 多参 = 位置匹配（事件名 match 参数1 且
--        参数N 匹配事件第 N 参数），不是多事件名（v0.3.89 踩过）
--
-- 所有补丁幂等（重复 install 安全），失败静默（无对应环境不破坏）。
-- ═══════════════════════════════════════════════════════════════

local event = require("event")

-- 连接阶段超时（秒）: OC internet.request 连接（DNS+握手）无超时——
-- 包装用 thread + waitForAll 兜底，超时抛错（调用方 pcall 捕获走
-- 错误路径，如 http.lua 的 connection failed）。
local CONNECT_TIMEOUT = 30

local M = {}

-- ── P2: 墙钟 ──────────────────────────────────────────────────
-- computer.uptime() = 游戏世界墙钟（Machine.upTime，世界暂停不走）;
-- os.clock() = CPU 时间（machine.lua sandbox 透传），等待期间不走。
-- 回退顺序: uptime → realTime（GTNH 新增真实墙钟）→ os.clock。
-- 测试环境（oc_mock）的 computer.uptime() 已随时间前进（v0.3.88 修）。
-- 2026-11-24 内聚审计: 回退链抽到 src/shared/ocremote/clock.lua，
-- 与 ocremote 两端同源（此前三处各写一份，agent 有 realTime 回退而
-- ocremote 没有 —— 已统一为 agent 的完整链）。
-- 单文件构建时由 scripts/build_single.lua 内联；多文件布局直接 require。
local clock = require("shared.clock")
M.now = clock.now

-- ── P4: 协作式让出闸门（OpenOS 看门狗）────────────────────────
-- 背景（真机 2026-08-09 实证）: machine.lua:1519 每轮 resume 设
--   deadline = computer.realTime() + system.timeout()（默认 5s），
-- 由 debug count hook（checkDeadline, machine.lua:45-53）在**不被打断的
-- 纯 CPU 段**超时后 error "too long without yielding"。
-- ⚠️ 该错误的 traceback 无诊断价值: machine.lua:836 用
--   pcall(msgh, tostring(tooLongWithoutYielding))
-- 在**栈已展开之后**调用 message handler → handler 里的 debug.traceback()
-- 只能看到 handler 自己的栈（实测真机: init:56 → pcall → machine:836 →
-- init:53 → bios:61，没有任何 agent 帧）→ 真正的崩溃点要在候选路径上逐段
-- 计时找。
-- 真机成本画像（两次独立测量，决定闸门该盖在哪里）:
--   · 逐行读取  ~87.4 KB/s（635 行/550707B = 6.3s）← 会话文件路径的主成本
--   · read("*a") ~290 KB/s（同数据 1.90s，单次调用，<5s 可接受）
--   · json.decode 0.001s/12.7KB 行（几乎免费——曾误判它是瓶颈，改错过一轮）
--   ⇒ 闸门要盖在**读取/迭代循环**上（每行一次），只盖解码处不够。
-- 让出 = os.sleep/event.pull（sysyield）→ 主循环重设 deadline。
-- 用 realTime（**与看门狗同一个钟**）而非 uptime: uptime 是世界时间，
-- 世界停摆时不走，会让闸门误判"还没到点"→ 让出太晚仍崩。
local YIELD_BUDGET = 0.7
local YIELD_SLEEP = 0.05   -- 一个 tick; 不用 0（OC #3779 os.sleep(0) 曾不
                           -- 保证让出——正数才确定重置看门狗）
local REALNOW = nil
local function resolve_realnow()
  local ok_c, comp = pcall(require, "computer")
  if ok_c and comp then
    if comp.realTime then return function() return comp.realTime() end end
    if comp.uptime then return function() return comp.uptime() end end
  end
  return os.clock
end
-- 看门狗同源钟（真实墙钟）。与 M.now() 的区别: now() 优先 uptime（世界
-- 墙钟，供重试/超时预算用），realnow() 优先 realTime（供让出闸门用）。
M.realnow = function()
  if not REALNOW then REALNOW = resolve_realnow() end
  return REALNOW()
end

local gate_last = nil
local gate_off = false
local NOW_FN = nil
-- 时钟探测只做一次（热路径每行都调这个闸门，不能每次都 pcall 组件调用）
local function ensure_clock()
  if NOW_FN then return true end
  local ok, fn = pcall(resolve_realnow)
  if not ok or type(fn) ~= "function" then return false end
  local ok2, v = pcall(fn)
  if not ok2 or type(v) ~= "number" then return false end
  NOW_FN = fn
  return true
end
-- 让出闸门: 在"单次迭代成本可观"的循环体内每轮调一次（per 行/条）。
-- 累计 ~YIELD_BUDGET 秒未让出则让出一次。别放进逐字符内循环——realTime
-- 是组件调用，比迭代本身贵。无 os.sleep/无钟的环境（部分测试）自动降级
-- 为空操作（闸门关，行为与修复前一致）。
M.yield_gate = function()
  if gate_off then return end
  if not NOW_FN and not ensure_clock() then gate_off = true return end
  local now = NOW_FN()
  if gate_last == nil then gate_last = now return end
  if (now - gate_last) < YIELD_BUDGET then return end
  gate_last = now
  if type(os.sleep) ~= "function" then gate_off = true return end
  -- pcall: os.sleep 被 interrupt 补丁包装过（Ctrl+C 时抛 interrupted，
  -- 此处不吞掉用户中断的语义由外层命令循环处理——与既有 loadHistory
  -- 的 pcall(os.sleep, ...) 一致）
  pcall(os.sleep, YIELD_SLEEP)
end

-- 供测试断言: 闸门状态与预算（真机路径不得依赖它们的值）。
M.YIELD_BUDGET = YIELD_BUDGET

-- 测试缝隙: 注入虚拟钟。oc_mock 下真实钟不前进，毫秒级跑完的测试永远
-- 攒不满预算 → 单测需要可控时间轴（watchdog_yield_test.lua 用虚拟钟 +
-- 模拟看门狗 hook 复现真机崩溃类）。传 nil 恢复真实钟。
M._set_clock = function(fn)
  NOW_FN = fn
  gate_last = nil
  gate_off = false
end

-- ── P3: 多事件名匹配 pull ─────────────────────────────────────
-- OpenOS event.pull(timeout, "a", "b") 语义是"事件名 match a 且
-- 参数1==b"（位置匹配）——想要"匹配多个事件名"必须无过滤 pull + 自判
-- （v0.3.89 interrupt 修复同模式）。本包装收敛该模式为直观 API。
-- 返回事件签名（sig[1]=事件名, sig[2]=参数1...），超时返回 nil。
-- 不匹配的事件被消费（与 OpenOS 行为一致——pull 即消费）。
M.pull_any = function(timeout, events)
  local deadline = M.now() + (timeout or 0)
  while true do
    local remaining = deadline - M.now()
    if remaining <= 0 then return nil end
    local sig = {event.pull(remaining)}
    if not sig[1] then return nil end
    for _, e in ipairs(events) do
      if sig[1] == e then
        return table.unpack(sig)
      end
    end
    -- 不匹配: 忽略继续
  end
end

-- ── P1: internet.request 连接超时包装 ─────────────────────────
-- 原版连接阶段无超时（DNS 可挂数分钟）。thread 包装: 创建请求在
-- 线程里跑，waitForAll 超时兜底——超时抛错（调用方 pcall 捕获），
-- 线程后台继续（连接最终由响应迭代 deadline 兜底）。
-- 注意: thread 不可用（精简环境/测试）时回退原版（不破坏）。
local wrapped_request = false
local function wrap_internet_request()
  if wrapped_request then return end
  local ok_i, internet = pcall(require, "internet")
  if not ok_i or not internet or type(internet.request) ~= "function" then return end
  local ok_th, thread = pcall(require, "thread")
  if not ok_th or not thread or not thread.create or not thread.waitForAll then
    wrapped_request = true  -- 不可用也标记（幂等）
    return
  end
  local orig = internet.request
  internet.request = function(url, data, headers, method)
    local result = {}
    local t = thread.create(function()
      -- 线程内 pcall: orig 连接失败抛错会杀死线程——捕获转 err，
      -- 主线程拿 err 明确报"连接失败"而非迭代 nil 崩溃。
      local ok_r, h = pcall(orig, url, data, headers, method)
      if ok_r then
        result.handle = h
      else
        result.err = tostring(h)
      end
    end)
    local ok_w, werr = pcall(thread.waitForAll, {t}, CONNECT_TIMEOUT)
    if not ok_w or not werr then
      -- 超时: 抛错让 pcall 调用方走错误路径（如 http.lua
      -- "connection failed"）。线程后台继续，不阻塞主流程。
      error("connection timeout after " .. CONNECT_TIMEOUT .. "s", 0)
    end
    if result.err then
      error("connection failed: " .. result.err, 0)
    end
    return result.handle
  end
  wrapped_request = true
end

-- ── install: 统一安装（幂等）──────────────────────────────────
M.install = function()
  -- P0: 可中断 os.sleep（agent.interrupt，install 本身幂等）
  local ok_i, interrupt = pcall(require, "agent.interrupt")
  if ok_i and interrupt and interrupt.install then
    interrupt.install()
  end
  -- P1: internet.request 连接超时
  wrap_internet_request()
  return true
end

M.CONNECT_TIMEOUT = CONNECT_TIMEOUT

return M
end

-- agent.tools (embedded)
__preload["agent.tools"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.tools — tool registry for the OC Agent (Phase 1 plugin split).
--
-- Loads every tool module under this module's own tools/ directory
-- (src/agent/tools/*.lua) and registers its declarations. Each module
-- exports {tools = {<tool decls>}, exec = function(name, args, deps)}.
--
-- Self-bootstrapping extension point: an LLM can write a new module
-- into the tools/ directory via write_file; on the next start it is
-- auto-registered here (no agent.lua edit needed).
--
-- NOTE (plugin bootstrap): writing a custom tool module to tools/ works
-- in multi-file mode; the single-file build embeds modules via
-- package.preload and cannot require new files.
--
-- Directory enumeration falls back to the builtin module list when the
-- filesystem cannot be scanned (e.g. host-side test env without a real
-- filesystem). Both paths are exercised by the test harness.
-- ═══════════════════════════════════════════════════════════════

local fs = require("filesystem")

-- name → exec function (name, args, deps)
local REGISTRY = {}
-- name → raw declaration table ({type="function", ["function"]={...}})
local DECLS = {}
-- ordered declaration list returned by list()
local ORDER = {}

-- Builtin core tool modules, always loaded (canonical order).
-- v0.3.124: data.lua (json_query/calc/text_ops) 与 component.lua
-- (component_list/doc/invoke) 已删——模型自身能算数/解析 JSON/处理
-- 字符串; OC 组件操作用 shell_execute + `components` 命令 / lua -e。
local BUILTIN = {
  "agent.tools.file",
  "agent.tools.search",
  "agent.tools.shell",
  "agent.tools.subagent",
  "agent.tools.question",
  "agent.tools.compact",
}

-- Names already loaded by the BUILTIN loop (below). scan_dir skips these
-- so the directory scan does not re-require the six core modules.
-- This is a per-instance local table, NOT package.loaded: ocvm tests
-- clear package.loaded and re-require the registry fresh, giving the
-- reload semantics we want without double-loading builtins.
local loaded_names = {}

-- Resolve this module's own directory from the loader source, never cwd.
-- Prefer AGENT_DIR exported by init.lua (entry script — its source is an
-- absolute path under OpenOS). Fall back to debug.getinfo for direct
-- require scenarios where the source lacks the "@" prefix.
local base = AGENT_DIR
if not base or base == "" then
  local src = debug.getinfo(1, "S").source or ""
  base = src:match("^@(.*)[/\\][^/\\]+$")
end
if not base or base == "" then base = "." end
local TOOLS_DIR = base .. "/tools"

local function register(name, decl, exec)
  if type(name) ~= "string" or type(decl) ~= "table" or type(exec) ~= "function" then
    return
  end
  REGISTRY[name] = exec
  if not DECLS[name] then
    DECLS[name] = decl
    ORDER[#ORDER + 1] = decl
  end
end

local function register_module(mod)
  if type(mod) ~= "table" or type(mod.exec) ~= "function" then return end
  for _, decl in ipairs(mod.tools or {}) do
    local def = decl["function"]
    local tname = def and def.name
    if tname then register(tname, decl, mod.exec) end
  end
end

local function require_module(req_name)
  local ok, mod = pcall(require, req_name)
  if ok and type(mod) == "table" then
    register_module(mod)
    return true
  end
  print("[tools] warning: failed to load module " .. tostring(req_name)
    .. ": " .. tostring(mod))
  return false
end

-- Enumerate *.lua module names in a directory, as require names.
-- Returns an ordered list; {} when enumeration fails or finds nothing.
local function collect_dir_names(dir)
  local names = {}
  local ok, it = pcall(fs.list, dir)
  if not ok or type(it) ~= "function" then return names end
  local guard = 0
  for entry in it do
    guard = guard + 1
    if guard > 1000 then break end  -- safety against runaway iterators
    if type(entry) == "string" and entry:match("%.lua$") then
      names[#names + 1] = "agent.tools." .. entry:gsub("%.lua$", "")
    end
  end
  return names
end

-- Scan a tools directory and register every module found there.
-- `names_override` lets callers (e.g. tests) supply the module file
-- names (e.g. "hello.lua", as fs.list would return) without relying on
-- a real filesystem enumeration.
-- loaded_names (populated by the BUILTIN loop) is skipped here: the six
-- core modules were already required, so the directory scan only loads
-- genuinely new/custom modules. register() dedupes on name so ORDER
-- stays stable across rescans.
local function scan_dir(dir, names_override)
  local scanned = names_override or collect_dir_names(dir)
  for _, entry in ipairs(scanned) do
    -- accept file names ("hello.lua") or full require names
    local req_name = entry
    if type(entry) == "string" and entry:match("%.lua$") and not entry:match("^agent%.") then
      req_name = "agent.tools." .. entry:gsub("%.lua$", "")
    end
    if type(req_name) == "string" and not loaded_names[req_name] then
      require_module(req_name)
      loaded_names[req_name] = true
    end
  end
end

-- Core load: builtin modules first (deterministic), then any custom
-- modules discovered by the directory scan. Builtins are recorded in
-- loaded_names so scan_dir does not re-require them; register() still
-- dedupes on name so ORDER stays stable on re-scan/reload.
for _, req_name in ipairs(BUILTIN) do
  require_module(req_name)
  loaded_names[req_name] = true
end
scan_dir(TOOLS_DIR)

return {
  list = function() return ORDER end,
  register = register,
  register_module = register_module,
  registry = function() return REGISTRY end,
  scan_dir = scan_dir,
  tools_dir = TOOLS_DIR,
}
end

-- agent.tools.file (embedded)
__preload["agent.tools.file"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.tools.file — file tools: read_file / edit_file / append_file
-- / write_file / search_files.
--
-- search_files is ported from oc-ai lib/cmn-utils/grep.lua (recursive
-- directory search + line numbers + literal/Lua pattern + glob filter
-- + max results/line length caps).
--
-- v0.3.124: list_directory / glob 已删——真机 OpenOS 1.8.9 自带
-- ls / find 命令（59 命令实证），shell_execute 即可覆盖，工具层不重复。
--
-- Module contract: exports {tools = {...}, exec = function(name, args,
-- deps)}. exec returns nil for tool names it does not handle. deps is
-- injected per call by agent.execute (via agent.lua's execute_tool).
-- ═══════════════════════════════════════════════════════════════

local tools = {
  {type="function", ["function"]={
    name="read_file",
    description="Read file contents. Optional offset (1-based line number) and limit (max lines) read a slice of a large file instead of the whole thing; negative offset counts from the end (tail). When offset is given, lines are prefixed with their number. Omit both to read the whole file.",
    parameters={type="object", properties={path={type="string", description="File path"}, offset={type="number", description="Start line (1-based); negative = from end (e.g. -5 = last 5 lines)"}, limit={type="number", description="Max lines to read (after offset)"}}, required={"path"}}
  }},
  {type="function", ["function"]={
    name="edit_file",
    description="Edit a file by replacing an exact string match. The old_string must be unique unless replace_all is true. Use read_file first to see the exact text. For large files or appending, prefer append_file. Rejects files over 20KB.",
    parameters={type="object", properties={path={type="string", description="File path"}, old_string={type="string", description="Exact text to find (must be unique unless replace_all)"}, new_string={type="string", description="Replacement text"}, replace_all={type="boolean", description="Replace all occurrences (default false)"}}, required={"path", "old_string", "new_string"}}
  }},
  {type="function", ["function"]={
    name="append_file",
    description="Append content to the end of a file (creates it if missing). O(1) memory regardless of file size — use for logs, growing records, or adding to large files without reading them first.",
    parameters={type="object", properties={path={type="string", description="File path"}, content={type="string", description="Content to append"}}, required={"path", "content"}}
  }},
  {type="function", ["function"]={
    name="write_file",
    description="Write content to a file",
    parameters={type="object", properties={path={type="string", description="File path"}, content={type="string", description="Content to write"}}, required={"path", "content"}}
  }},
  {type="function", ["function"]={
    name="search_files",
    description="Search file contents for a pattern, returning matching lines as 'path:line: content' (one per line). Recurses directories. pattern is a Lua pattern by default; set literal=true to match a literal string. path is the file or directory to search (default: current directory). glob restricts which files are searched (e.g. '*.lua'). max_results caps the number of matches (default 50); max_line_length truncates long lines (default 200).",
    parameters={type="object", properties={
      pattern={type="string", description="Pattern to search for (Lua pattern unless literal=true)"},
      path={type="string", description="File or directory to search (default: current directory)"},
      glob={type="string", description="Only search files matching this glob pattern (e.g. '*.lua')"},
      literal={type="boolean", description="Treat pattern as a literal string (default false)"},
      max_results={type="number", description="Maximum number of results (default 50)"},
      max_line_length={type="number", description="Maximum line length to return (default 200)"}
    }, required={"pattern"}}
  }},
}

-- ═══════════════════════════════════════════════════════════════
-- search_files — grep 风格文件内容搜索 (ported from oc-ai
-- lib/cmn-utils/grep.lua).
--
-- Path handling is deliberately portable: io.open works in every
-- environment (real OpenOS, host mock, tests), so it is the primary
-- file/dir discriminator; fs.isDirectory / fs.list are used as
-- fallbacks for hosts whose isDirectory is unreliable (e.g. oc_mock
-- returns false always). fs.concat/fs.name are not used because the
-- mock lacks them — plain string ops instead.
-- ═══════════════════════════════════════════════════════════════

-- Escape Lua pattern magic characters for literal search
local function escape_literal(str)
  return (str:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

-- UTF-8 安全截断: 取前 n 字节，回退到字符边界（不劈裂多字节字符）。
-- 续字节 = 0x80-0xBF；单字节 < 0x80；起始字节 0xC0+。
local function utf8_cut(s, n)
  if not s or #s <= n then return s end
  local cut = n
  while cut < #s and cut >= 1 do
    local b = s:byte(cut + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    cut = cut - 1
  end
  if cut < 0 then cut = 0 end
  return s:sub(1, cut)
end

-- Simple name glob match ('*' = anything), used for the search_files
-- glob filter on file names (e.g. '*.lua'). Returns true when no
-- filter is given.
local function glob_match(name, pattern)
  if not pattern then return true end
  local pat = pattern
  pat = (pat:gsub("([%^%$%(%)%%%.%[%]%+%-%?])", "%%%1"))
  pat = (pat:gsub("%*", ".*"))
  return name:match("^" .. pat .. "$") ~= nil
end

-- Last path component (portable fs.name)
local function path_name(p)
  local name = p:match("([^/\\]+)[/\\]*$")
  return name or p
end

-- Classify a path: "file", "dir" or "missing". io.open first (works
-- everywhere — opening a directory fails), then fs.isDirectory, then
-- fs.list (for hosts whose isDirectory always returns false).
local function classify_path(path, fs)
  local f = io.open(path, "r")
  if f then
    f:close()
    return "file"
  end
  if fs and fs.isDirectory then
    local ok, r = pcall(fs.isDirectory, path)
    if ok and r then return "dir" end
  end
  if fs and fs.list then
    local ok, it = pcall(fs.list, path)
    if ok and type(it) == "function" then
      if it() then return "dir" end
    end
  end
  return "missing"
end

-- search_files: recursive content search.
-- args: pattern, path, glob, literal, max_results, max_line_length.
-- Returns one 'path:line: content' line per match.
local function search_files_code(args)
  local ok_fs, fs = pcall(require, "filesystem")
  local pattern = args.pattern
  if type(pattern) ~= "string" or pattern == "" then
    error("pattern must be a non-empty string")
  end
  local base = (args.path ~= nil and args.path ~= "") and args.path or "."
  local max_results = tonumber(args.max_results) or 50
  local max_line_length = tonumber(args.max_line_length) or 200
  local glob_filter = args.glob

  local pat = pattern
  if args.literal then
    pat = escape_literal(pat)
  end

  local results = {}
  local truncated = false

  -- Search one file; returns true when the result cap is reached.
  local function search_file(full_path, rel_path)
    local f = io.open(full_path, "r")
    if not f then return false end
    local line_num = 0
    for line in f:lines() do
      line_num = line_num + 1
      local ok_find, found = pcall(line.find, line, pat)
      if ok_find and found then
        local shown = line
        -- 超长行: UTF-8 安全截断 + 显式标记（pi 风格，不静默丢内容）
        if #shown > max_line_length then
          shown = utf8_cut(shown, max_line_length)
            .. " ... [line truncated at " .. max_line_length .. "]"
        end
        results[#results + 1] = rel_path .. ":" .. line_num .. ": " .. shown
        if #results >= max_results then
          truncated = true
          f:close()
          return true
        end
      end
    end
    f:close()
    return false
  end

  local stopped = false
  local function walk(dir, prefix)
    if stopped then return end
    local kind = classify_path(dir, fs)
    if kind == "file" then
      -- Single-file target: glob filter applies to the file name
      if glob_match(path_name(dir), glob_filter) then
        if search_file(dir, prefix) then stopped = true end
      end
      return
    end
    if kind ~= "dir" then return end
    local ok_list, it = pcall(function() return fs.list(dir) end)
    if not ok_list or type(it) ~= "function" then return end
    for entry in it do
      if stopped then return end
      local full = dir .. "/" .. entry
      local rel = prefix == "" and entry or (prefix .. "/" .. entry)
      local sub = classify_path(full, fs)
      if sub == "dir" then
        walk(full, rel)
      elseif sub == "file" then
        if glob_match(entry, glob_filter) then
          if search_file(full, rel) then
            stopped = true
            return
          end
        end
      end
    end
  end

  local base_kind = classify_path(base, fs)
  local prefix = base_kind == "file" and path_name(base) or ""
  walk(base, prefix)

  if #results == 0 then
    return "No matches for '" .. tostring(args.pattern) .. "' in " .. base
  end
  local out = {("Match " .. #results .. " for '" .. tostring(args.pattern)
    .. "' in " .. base .. ":")}
  for i = 1, #results do
    out[#out + 1] = results[i]
  end
  if truncated then
    out[#out + 1] = "(results truncated at " .. max_results .. ")"
  end
  return table.concat(out, "\n")
end

local function exec(name, args, deps)
  if name == "read_file" then
    local ok, result = pcall(function()
      local f = io.open(args.path, "r")
      if not f then error("file not found: " .. args.path) end
      local offset = args.offset
      local limit = args.limit
      -- 无 offset/limit 的默认读: 有行/字节上限，避免大文件全量回传。
      -- 上限与 edit_file 的 20KB 预算一致; 超限时尾注给出续读指引。
      local READ_MAX_LINES = 400
      local READ_MAX_BYTES = 20000
      if offset == nil and limit == nil then
        local parts = {}
        local n = 0
        local total_bytes = 0
        for line in f:lines() do
          n = n + 1
          total_bytes = total_bytes + #line + 1
          if n > READ_MAX_LINES or total_bytes > READ_MAX_BYTES then
            f:close()
            -- 截断: 返回已收集的行 + 尾注（提示用 offset 续读）
            local out = table.concat(parts, "\n")
            local shown = #parts
            return out .. "\n...(truncated: showing first " .. shown
              .. " lines; use read_file with offset=" .. (shown + 1)
              .. " to continue)"
          end
          parts[#parts + 1] = line
        end
        f:close()
        return table.concat(parts, "\n")
      end
      -- Line-slice mode: count lines first (needed for negative offset / tail)
      local total = 0
      for _ in f:lines() do total = total + 1 end
      f:close()
      local start = offset or 1
      if start < 0 then start = total + start + 1 end  -- e.g. -5 -> total-4
      if start < 1 then start = 1 end
      -- Re-open and collect the slice (O(target lines) memory)
      local f2 = io.open(args.path, "r")
      if not f2 then error("cannot reopen: " .. args.path) end
      local parts = {}
      local n = 0
      local collected = 0
      for line in f2:lines() do
        n = n + 1
        if n >= start then
          collected = collected + 1
          parts[#parts + 1] = n .. ". " .. line
          if limit and collected >= limit then break end
        end
      end
      f2:close()
      if #parts == 0 then
        return "no lines (file has " .. total .. " lines; offset " .. tostring(offset or 1) .. ")"
      end
      local out = table.concat(parts, "\n")
      -- 切片结果仍超上限（limit 参数过大）: 同样尾注
      if #out > READ_MAX_BYTES then
        out = out:sub(1, READ_MAX_BYTES)
          .. "\n...(truncated: slice output exceeds " .. READ_MAX_BYTES
          .. " bytes; use read_file with a smaller limit to continue)"
      end
      return out
    end)
    return ok and result or ("Error: " .. tostring(result)), not ok

  elseif name == "edit_file" then
    local ok, result = pcall(function()
      local f = io.open(args.path, "r")
      if not f then error("file not found: " .. args.path) end
      local content = f:read("*a")
      f:close()
      if #content > 20000 then
        error("file too large for edit_file (" .. #content .. " bytes, max 20000). Use read_file with offset/limit + append_file.")
      end
      local old = args.old_string
      if old == nil or old == "" then error("old_string must be non-empty") end
      local new = args.new_string or ""
      -- Count occurrences (plain text, no patterns)
      local count = 0
      local pos = 1
      while true do
        local found = content:find(old, pos, true)
        if not found then break end
        count = count + 1
        pos = found + 1
      end
      if count == 0 then
        error("old_string not found in file")
      end
      if count > 1 and not args.replace_all then
        error("old_string found " .. count .. " times; use replace_all=true or a longer unique match")
      end
      local newContent
      if args.replace_all then
        -- literal replace-all: escape magic chars in pattern and % in replacement.
        -- NOTE: wrap inner gsub calls in parens — gsub returns (result, count),
        -- and a bare call as an argument would expand both values.
        local pat = (old:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
        local repl = (new:gsub("%%", "%%%%"))
        newContent = content:gsub(pat, repl)
      else
        local idx = content:find(old, 1, true)
        newContent = content:sub(1, idx - 1) .. new .. content:sub(idx + #old)
      end
      local fw = io.open(args.path, "w")
      if not fw then error("cannot write: " .. args.path) end
      -- v0.3.125r7: 检查写返回值——真机实证容量受限盘（GTNH fork /tmp=64KB
      -- tmpfs, application.conf tmpSize:64）写满时 f:write 返回 (nil,
      -- "not enough space") 不抛错，不检查则谎报 "Replaced/Written to"
      -- 静默丢数据。
      local wok, werr = fw:write(newContent)
      if not wok then error("write failed: " .. tostring(werr)) end
      fw:close()
      return "Replaced " .. (args.replace_all and count or 1) .. " occurrence(s) in " .. args.path
    end)
    return ok and result or ("Error: " .. tostring(result)), not ok

  elseif name == "append_file" then
    local ok, result = pcall(function()
      local f = io.open(args.path, "a")
      if not f then error("cannot open for append: " .. args.path) end
      local wok, werr = f:write(args.content or "")
      if not wok then error("write failed: " .. tostring(werr)) end
      f:close()
      return "Appended " .. (#(args.content or "") ) .. " bytes to " .. args.path
    end)
    return ok and result or ("Error: " .. tostring(result)), not ok

  elseif name == "write_file" then
    local ok, result = pcall(function()
      local f = io.open(args.path, "w")
      if not f then error("cannot open for writing: " .. args.path) end
      local wok, werr = f:write(args.content)
      if not wok then error("write failed: " .. tostring(werr)) end
      f:close()
      return "Written to " .. args.path
    end)
    return ok and result or ("Error: " .. tostring(result)), not ok

  elseif name == "search_files" then
    local ok, result = pcall(search_files_code, args)
    return ok and result or ("Error: " .. tostring(result)), not ok
  end

  return nil  -- not handled by this module
end

return {tools = tools, exec = exec}
end

-- agent.tools.search (embedded)
__preload["agent.tools.search"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.tools.search — web_search + web_fetch.
--
-- web_search 后端（按序）:
--   1. Tavily（config.tavily_key，/tavily <key>）— 通用+中文
--   2. Bing 抓取（无 key、通用+中文；真机出口可达，2026-09 实证
--      Cloudflare 系/DDG 不可达而 bing.com 可达且返回中文页）
--   3. Hacker News Algolia（无 key 技术内容兜底）
-- web_fetch: 抓 URL → HTML 转可读文本，封顶截断。OpenOS internet
-- 组件不跟随重定向——检测到 301/302/meta-refresh 时提示直连目标 URL。
--
-- 真机注意: 模式类里禁用 %c（C Lua %c 对长串 0xB1 高字节误判，r7b
-- 事故），一律用显式类 [\z\1-\31\127]。
--
-- Module contract: exports {tools = {...}, exec = function(name, args,
-- deps)}. exec returns nil for tool names it does not handle. deps is
-- injected per call by agent.execute: json + load_config come from
-- agent.lua (never referenced as globals here).
-- ═══════════════════════════════════════════════════════════════

local tools = {
  {type="function", ["function"]={
    name="web_search",
    description="Search the web. Returns titles, URLs and snippets. Backends in order: Tavily (if /tavily key set), Bing (general + Chinese, keyless), Hacker News Algolia (last resort). Find pages here, then read one with web_fetch.",
    parameters={type="object", properties={query={type="string", description="Search query"}, limit={type="number", description="Max results (1-10, default 5)"}}, required={"query"}}
  }},
  {type="function", ["function"]={
    name="web_fetch",
    description="Fetch a URL and return its content as readable text (HTML tags stripped, entities decoded). OpenOS internet does NOT follow redirects — if the result says 'redirected', fetch the target URL directly. Default cap 32KB; max_bytes up to 65536. GitHub raw/gist/issues/pull URLs are auto-rewritten to reachable equivalents (cdn.jsdelivr.net / api.github.com) when this machine's egress filters github 443 (GFW) — the result then starts with a 'GFW rewrite:' note.",
    parameters={type="object", properties={url={type="string", description="http(s) URL to fetch"}, max_bytes={type="number", description="Max bytes returned (1024-65536, default 32768)"}}, required={"url"}}
  }},
}

-- ── 纯函数辅助（可单测，_TEST_MODE 下经 _internal 暴露）────────────

-- GitHub GFW 改写（真机实测 2026-09-07: github.com/gist/raw 的 443 被 SNI 级
-- 黑洞[直连 ~25% 通、每次失败白等 ~21s]，而 api.github.com 与 cdn.jsdelivr.net
-- 100% 通）。把有确定等价物的 URL 形态改写到可达端点：
--   raw.githubusercontent.com/U/R/BR/PATH → cdn.jsdelivr.net/gh/U/R@BR/PATH
--   github.com/U/R/raw/BR/PATH            → cdn.jsdelivr.net/gh/U/R@BR/PATH
--   gist.github.com/[U/]ID[/...]           → api.github.com/gists/ID（JSON 含 files 内容）
--   github.com/U/R/issues/N | pull/N      → api.github.com/repos/U/R/issues(N|pull_requests/N)
-- 其余 github.com HTML 页面无确定等价物 → 返回 nil（直连，~25% 通）。
local function rewrite_github(url)
  local u, r, br, p = url:match("^https://raw%.githubusercontent%.com/([^/]+)/([^/]+)/([^/]+)/(.+)$")
  if u then return "https://cdn.jsdelivr.net/gh/" .. u .. "/" .. r .. "@" .. br .. "/" .. p end
  u, r, br, p = url:match("^https://github%.com/([^/]+)/([^/]+)/raw/([^/]+)/(.+)$")
  if u then return "https://cdn.jsdelivr.net/gh/" .. u .. "/" .. r .. "@" .. br .. "/" .. p end
  -- 带用户名模式必须先试：匿名模式的 ([0-9a-fA-F]+) 会吃掉十六进制前缀的
  -- 用户名（alice → "a"），且无尾锚
  local g = url:match("^https://gist%.github%.com/[^/]+/([0-9a-fA-F]+)")
  if g then return "https://api.github.com/gists/" .. g end
  g = url:match("^https://gist%.github%.com/([0-9a-fA-F]+)")
  if g then return "https://api.github.com/gists/" .. g end
  u, r, n = url:match("^https://github%.com/([^/]+)/([^/]+)/issues/([0-9]+)")
  if u then return "https://api.github.com/repos/" .. u .. "/" .. r .. "/issues/" .. n end
  u, r, n = url:match("^https://github%.com/([^/]+)/([^/]+)/pull/([0-9]+)")
  if u then return "https://api.github.com/repos/" .. u .. "/" .. r .. "/pull_requests/" .. n end
  return nil
end

local ENTITIES = {
  amp="&", lt="<", gt=">", quot='"', apos="'", nbsp=" ",
  ensp="\226\128\130",   -- U+2002，Bing 摘要日期分隔符高频
  mdash="\194\172\145", ndash="\194\172\173", hellip="\194\183\164",
  ldquo="\194\172\147", rdquo="\194\172\148", lsquo="\194\184\161", rsquo="\194\184\162",
  copy="\194\174\169", reg="\194\174\184", trade="\194\174\188",
}

local function utf8_char(n)
  if n < 0x80 then return string.char(n) end
  if n < 0x800 then
    return string.char(0xC0 + math.floor(n / 64), 0x80 + (n % 64))
  end
  if n < 0x10000 then
    return string.char(0xE0 + math.floor(n / 4096),
      0x80 + (math.floor(n / 64) % 64), 0x80 + (n % 64))
  end
  return nil
end

local function decode_entities(s)
  -- Lua 模式无 | 交替运算符（| 是字面量）——命名实体与数字实体
  -- 合并进一个字符类 [%w#] 解决。
  return (s:gsub("&([%w#]+);", function(tok)
    if tok:sub(1, 1) == "#" then
      local n = tonumber(tok:sub(2))
      if n and n > 0 then
        local c = utf8_char(n)
        return c or ("&" .. tok .. ";")
      end
      return "&" .. tok .. ";"
    end
    return ENTITIES[tok] or ("&" .. tok .. ";")
  end))
end

local function strip_tags(s)
  s = s:gsub("<script.-</script>", " ")
  s = s:gsub("<style.-</style>", " ")
  s = s:gsub("<[^>]*>", " ")
  return s
end

local BLOCK_TAGS = {
  "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6",
  "tr", "table", "section", "article", "ul", "ol", "pre", "blockquote",
}

local function html_to_text(s)
  s = s:gsub("<script.-</script>", " ")
  s = s:gsub("<style.-</style>", " ")
  for _, tag in ipairs(BLOCK_TAGS) do
    s = s:gsub("</" .. tag .. ">", "\n")
  end
  s = s:gsub("<br%s*/%s*>", "\n")
  s = s:gsub("<[^>]*>", " ")
  s = decode_entities(s)
  s = s:gsub("[%z\1-\9\11-\31\127]", "")   -- 控制字符（保留 \n=\10）
  s = s:gsub("[%z\1-\9\11-\31\127\t\r ]+", " ")  -- 横向空白折叠（排除 \n）
  s = s:gsub(" ?\n ?", "\n")
  s = s:gsub("\n\n+", "\n\n")
  return (s:match("^%s*(.-)%s*$") or "")
end

local function urlencode(s)
  return (s:gsub("([^%w%-%.%_%~])", function(c)
    return string.format("%%%02X", c:byte())
  end))
end

local function parse_bing(body, limit)
  local out = {}
  for block in body:gmatch('<li class="b_algo[^"]*"[^>]*>.-</li>') do
    if #out >= limit then break end
    local url, title = block:match('h2[^>]*>.-<a[^>]*href="([^"]+)"[^>]*>(.-)</a>')
    if not (url and title) then
      url, title = block:match('<a[^>]*href="([^"]+)"[^>]*>(.-)</a>')
    end
    -- Lua 模式无交替：bing 站内链用三次 find 覆盖三种前缀
    local is_internal = url:find("^https?://bing%.com")
      or url:find("^https?://www%.bing%.com")
      or url:find("^https?://login%.bing%.com")
    if url and title and url:find("^https?://") and not is_internal then
      local title_txt = (title:gsub("<[^>]*>", ""))
      title_txt = decode_entities(title_txt):gsub("%s+", " ")
      title_txt = title_txt:match("^%s*(.-)%s*$") or title_txt
      local snip = block:match("<p[^>]*>(.-)</p>")
      local snip_txt = ""
      if snip then
        snip_txt = decode_entities(strip_tags(snip)):gsub("%s+", " ")
        snip_txt = snip_txt:match("^%s*(.-)%s*$") or snip_txt
      end
      out[#out + 1] = {title = title_txt, url = url, snippet = snip_txt}
    end
  end
  return out
end

-- ── exec ───────────────────────────────────────────────────────

local function exec(name, args, deps)
  if name == "web_search" then
    local ok, result = pcall(function()
      local json = deps.json
      local query = tostring(args.query or "")
      local limit = math.floor(tonumber(args.limit) or 5)
      if limit < 1 then limit = 1 end
      if limit > 10 then limit = 10 end
      if query == "" then return "Error: query is required" end
      local internet = require("internet")
      local config_table = deps.load_config and deps.load_config() or {}
      local tavily_key = config_table.tavily_key

      local function read_all(handle)
        local chunks = {}
        local ok_iter, err_iter = pcall(function()
          -- Yield on EVERY chunk: http.lua warns that otherwise the
          -- computer crashes with "too long without yielding".
          for chunk in handle do
            chunks[#chunks + 1] = chunk
            os.sleep(0.02)
          end
        end)
        if not ok_iter then
          error("read failed: " .. tostring(err_iter))
        end
        return table.concat(chunks)
      end

      if tavily_key and tavily_key ~= "" then
        -- Tavily: general web search with Chinese support
        local body = json.encode({query = query, api_key = tavily_key, max_results = limit, search_depth = "basic"})
        local headers = {["Content-Type"] = "application/json"}
        local okr, handle = pcall(function()
          return internet.request("https://api.tavily.com/search", body, headers)
        end)
        if not okr then return "Tavily error: " .. tostring(handle) end
        local resp = read_all(handle)
        local data, err = json.decode(resp)
        if not data then return "Tavily parse error: " .. tostring(err) end
        local results = data.results or {}
        local out = {}
        for i, r in ipairs(results) do
          if i > limit then break end
          out[#out + 1] = string.format("%d. %s\n   %s\n   %s", i, tostring(r.title or ""), tostring(r.url or ""), tostring(r.content or ""))
        end
        if #out == 0 then return "(no results from Tavily)" end
        return table.concat(out, "\n")
      end

      -- 后端 2: Bing 抓取（真机出口可达；解析失败/无结果时落到 HN）
      local bing_err
      local items
      do
        local burl = "https://www.bing.com/search?q=" .. urlencode(query) .. "&count=" .. limit
        local okr, handle = pcall(function() return internet.request(burl) end)
        if okr then
          local resp = read_all(handle)
          items = parse_bing(resp, limit)
          if #items == 0 then bing_err = "no parseable results" end
        else
          bing_err = tostring(handle)
        end
      end
      if items and #items > 0 then
        local out = {}
        for i, r in ipairs(items) do
          out[#out + 1] = string.format("%d. %s\n   %s\n   %s", i, r.title, r.url, r.snippet)
        end
        return table.concat(out, "\n")
      end

      -- 后端 3: Hacker News Algolia 兜底
      local url = "https://hn.algolia.com/api/v1/search?query=" .. query:gsub(" ", "+") .. "&hitsPerPage=" .. limit .. "&tags=story"
      local okr, handle = pcall(function()
        return internet.request(url)
      end)
      if not okr then
        return "Error: all search backends failed (Bing: " .. tostring(bing_err) .. "; HN: " .. tostring(handle) .. ")"
      end
      local resp = read_all(handle)
      local data, err = json.decode(resp)
      if not data then
        return "HN parse error: " .. tostring(err) .. " (Bing: " .. tostring(bing_err) .. ")"
      end
      local hits = data.hits or {}
      local out = {}
      for i, h in ipairs(hits) do
        if i > limit then break end
        local title = h.title or h.story_title or ""
        local hurl = h.url or ("https://news.ycombinator.com/item?id=" .. tostring(h.objectID or ""))
        out[#out + 1] = string.format("%d. %s\n   %s", i, tostring(title), tostring(hurl))
      end
      if #out == 0 then
        return "(no results: Bing " .. tostring(bing_err) .. ", Hacker News empty)"
      end
      return "(Bing unavailable/empty — " .. tostring(bing_err) .. "; Hacker News fallback)\n" .. table.concat(out, "\n")
    end)
    return ok and result or ("Error: " .. tostring(result))
  end

  if name == "web_fetch" then
    local ok, result = pcall(function()
      local url = tostring(args.url or "")
      if not url:match("^https?://") then
        return "Error: url must start with http:// or https://"
      end
      local max_bytes = math.floor(tonumber(args.max_bytes) or 32768)
      if max_bytes < 1024 then max_bytes = 1024 end
      if max_bytes > 65536 then max_bytes = 65536 end
      -- GitHub GFW 改写（见 rewrite_github）——命中则改道可达端点
      local rw = rewrite_github(url)
      local note = rw and ("GFW rewrite: " .. rw .. "\n") or ""
      if rw then url = rw end
      local internet = require("internet")
      local okr, handle = pcall(function() return internet.request(url) end)
      if not okr then return "fetch error: " .. tostring(handle) end

      local chunks, total = {}, 0
      local ok_iter, err_iter = pcall(function()
        for chunk in handle do
          chunks[#chunks + 1] = chunk
          total = total + #chunk
          if total >= max_bytes then break end
          os.sleep(0.02)
        end
      end)
      if not ok_iter then return "fetch read failed: " .. tostring(err_iter) end
      local body = table.concat(chunks)

      -- 重定向检测（OpenOS internet 组件不跟随）
      local redir_target
      if body:find("Moved Permanently") or body:find("301") and body:find("<title>301")
         or body:find("302 Found") then
        redir_target = body:match('<a href="([^"]+)"')
      end
      if not redir_target then
        redir_target = body:match('<meta[^>]*refresh[^>]*url="?([^"& ]+)')
      end
      if redir_target then
        return "redirected (OpenOS internet does not follow redirects) to: "
          .. redir_target .. " — fetch that URL directly."
      end

      local text = html_to_text(body)
      if text == "" then return note .. "(empty page)" end
      local truncated = #body > max_bytes
      text = text:sub(1, max_bytes)
      if truncated then
        text = text .. "\n…[truncated at " .. max_bytes .. " bytes of " .. #body .. "]"
      end
      return note .. text
    end)
    return ok and result or ("Error: " .. tostring(result))
  end

  return nil  -- not handled by this module
end

local M = {tools = tools, exec = exec}
if _TEST_MODE then
  M._internal = {
    urlencode = urlencode, decode_entities = decode_entities,
    html_to_text = html_to_text, strip_tags = strip_tags, parse_bing = parse_bing,
    utf8_char = utf8_char, rewrite_github = rewrite_github,
  }
end
return M
end

-- agent.tools.shell (embedded)
__preload["agent.tools.shell"] = function()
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
end

-- agent.tools.subagent (embedded)
__preload["agent.tools.subagent"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.tools.subagent — subagent_call (modem network delegation).
--
-- Module contract: exports {tools = {...}, exec = function(name, args,
-- deps)}. exec returns nil for tool names it does not handle. deps is
-- injected per call by agent.execute (from agent.lua's locals):
--   json, wait_modem_message, subagent_listen_port,
--   subagent_reply_port, subagent_timeout.
-- ═══════════════════════════════════════════════════════════════

local tools = {
  {type="function", ["function"]={
    name="subagent_call",
    description="Delegate a task to another OpenComputers computer running agent.lua in --subagent mode, connected via the modem network. Provide the target computer's modem address (get it from subagent_discover — the broadcast discovery tool — or from the address the subagent printed at startup; NOTE: the `components` shell command only shows LOCAL components, remote modems are NOT listed there), a clear task description, and optionally a role (scout/researcher/planner/worker/reviewer/oracle/delegate/explorer), a session id to continue a previous conversation on that subagent (same id = context preserved; omit for a fresh session), and background context. The subagent runs the full agent loop (own memory, own tools) and returns its final answer. Timeout 240s. Use for heavy compute, large file processing, or parallel research. EXPLORER ROLE (v0.3.84): read-only reconnaissance — the subagent gets ONLY read-only tools, and its read_file/search_files are proxied over the modem to the MASTER computer, letting it read the master's hard drive (code/docs) over the LAN without any write access.",
    parameters={type="object", properties={address={type="string", description="Target modem address (use subagent_discover to find it; NOT from the `components` command — remote modems are invisible there)"}, task={type="string", description="Task description for the subagent"},     role={type="string", description="Optional role hint: scout, researcher, planner, worker, reviewer, oracle, delegate, explorer (explorer = read-only; file tools proxied to the master)"}, session={type="string", description="Optional session id: same id continues the previous conversation on that subagent; omit for fresh context"}, context={type="string", description="Optional background context to pass to the subagent"}, timeout={type="number", description="Optional reply timeout in seconds (default 240)"}}, required={"address", "task"}}
  }},
  {type="function", ["function"]={
    name="subagent_discover",
    description="Broadcast a discovery ping on the modem network to find online subagents (computers running agent.lua --subagent, listening on the task port). Each online subagent replies with its modem address and model. Returns a list of found subagents (address + model), or 'none found'. Call this BEFORE subagent_call to obtain the target address — remote modem addresses cannot be obtained from the `components` shell command (that only lists local components). Discovery window is 5 seconds.",
    -- 无参数工具: 不声明空 properties/required——OC json.lua 把空表 {}
    -- 编码为 []（数组），端点严格校验 properties=[] 直接 400（2026-08-11
    -- ocvm probe 实证: properties=[] → 400, 省略 → 200）。省略合法:
    -- OpenAI 规范 parameters.properties 为 optional。
    parameters={type="object"}
  }},
}

local function exec(name, args, deps)
  if name == "subagent_discover" then
    -- 广播发现（v0.3.78）: broadcast {v=1, op="discover"} 到任务端口，
    -- 收集 5 秒内各在线子代理的 discover_reply（含地址 + 模型）。
    -- 注意: 远端 modem 不在 `components` 命令输出（OC 组件只列本机可见），
    -- 广播发现是唯一可靠寻址方式。
    local ok, result = pcall(function()
      local json = deps.json
      local wait_modem_message = deps.wait_modem_message
      local SUBAGENT_LISTEN_PORT = deps.subagent_listen_port
      local SUBAGENT_REPLY_PORT = deps.subagent_reply_port

      local comp = require("component")
      local modem = comp.modem
      if not modem then error("no modem (network card) component") end

      local m_ok = pcall(modem.open, SUBAGENT_REPLY_PORT)
      if not m_ok then error("cannot open reply port " .. SUBAGENT_REPLY_PORT) end

      local sent = pcall(modem.broadcast, SUBAGENT_LISTEN_PORT,
        json.encode({v = 1, op = "discover"}))
      if not sent then
        pcall(modem.close, SUBAGENT_REPLY_PORT)
        error("modem.broadcast failed")
      end

      -- 收集窗口 5s: 反复拉消息直到超时（wait_modem_message 单次超时
      -- 返回 nil；循环直到累计窗口耗尽）
      local deadline = os.clock() + 5
      local found = {}
      local seen = {}
      while true do
        local remain = deadline - os.clock()
        if remain <= 0 then break end
        local sender, port, payload = wait_modem_message(remain, SUBAGENT_REPLY_PORT)
        if not sender then break end
        local ok_json, reply = pcall(json.decode, payload or "")
        if ok_json and type(reply) == "table" and reply.op == "discover_reply"
            and reply.address and not seen[reply.address] then
          seen[reply.address] = true
          found[#found + 1] = {address = reply.address,
            model = reply.model or "?"}
        end
      end
      pcall(modem.close, SUBAGENT_REPLY_PORT)

      if #found == 0 then
        return "no subagents found (none running agent.lua --subagent on the network, or out of range)"
      end
      local lines = {}
      for _, f in ipairs(found) do
        lines[#lines + 1] = f.address .. "  (model: " .. tostring(f.model) .. ")"
      end
      return "found " .. #found .. " subagent(s):\n" .. table.concat(lines, "\n")
    end)
    return ok and result or ("Error: " .. tostring(result))

  elseif name == "subagent_call" then
    local ok, result = pcall(function()
      local json = deps.json
      local wait_modem_message = deps.wait_modem_message
      local SUBAGENT_LISTEN_PORT = deps.subagent_listen_port
      local SUBAGENT_REPLY_PORT = deps.subagent_reply_port
      local SUBAGENT_TIMEOUT = deps.subagent_timeout

      local comp = require("component")
      local modem = comp.modem
      if not modem then error("no modem (network card) component") end
      local addr = args.address
      if not addr or addr == "" then error("address is required") end
      -- allow abbreviated address: resolve to full modem address
      if #addr < 32 then
        local full
        for a, t in comp.list("modem") do
          if a:sub(1, #addr) == addr then
            full = a
            break
          end
        end
        if not full then error("no modem component matches address: " .. addr) end
        addr = full
      end

      local request_tbl = {
        v = 1,
        id = string.format("%x", (os.clock and math.floor(os.clock() * 1e6)) or math.random(1, 1e9)),
        role = args.role or "delegate",
        task = args.task or "",
        session = args.session or "",
        context = args.context or ""
      }
      local request = json.encode(request_tbl)
      -- Cap request to fit the 8192-byte modem packet limit
      if #request > 7800 then
        request = json.encode({v = 1, id = request_tbl.id, role = request_tbl.role,
          task = request_tbl.task:sub(1, 7000), context = request_tbl.context:sub(1, 500)})
      end

      -- listen for reply first, then send (avoids race: reply port must be open)
      local m_ok = pcall(modem.open, SUBAGENT_REPLY_PORT)
      if not m_ok then error("cannot open reply port " .. SUBAGENT_REPLY_PORT) end

      local sent = pcall(modem.send, addr, SUBAGENT_LISTEN_PORT, request)
      if not sent then error("modem.send failed (target reachable?)") end

      local timeout = tonumber(args.timeout) or SUBAGENT_TIMEOUT
      local sender, port, payload = wait_modem_message(timeout, SUBAGENT_REPLY_PORT)
      pcall(modem.close, SUBAGENT_REPLY_PORT)
      if not sender then
        -- v0.3.86: 中断（Ctrl+C）→ 返回 "interrupted"，不是超时
        local interrupt = require("agent.interrupt")
        if interrupt.poll() then
          interrupt.clear()
          return "subagent_call interrupted by user"
        end
        return "subagent timeout after " .. timeout .. "s (no reply from " .. addr .. ")"
      end
      local ok_json, reply = pcall(json.decode, payload or "")
      if not ok_json or type(reply) ~= "table" then
        return "subagent reply decode failed: " .. tostring(payload):sub(1, 200)
      end
      if reply.ok then
        return tostring(reply.result or "")
      end
      return "subagent error: " .. tostring(reply.error or "unknown")
    end)
    return ok and result or ("Error: " .. tostring(result))
  end

  return nil  -- not handled by this module
end

return {tools = tools, exec = exec}
end

-- agent.tools.question (embedded)
__preload["agent.tools.question"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.tools.question — ask_user 工具（仿 opencode question）。
--
-- LLM 在对话过程中向用户提问（澄清需求/提供选项），REPL 模式下
-- 阻塞等待用户输入（io.read），答案作为 tool 结果喂回 LLM。
-- subagent 模式无终端，返回不可用错误。
--
-- 实现要点：真正的读输入逻辑由 init.lua 注入（deps.ask_user），
-- 因为只有 REPL 主循环知道当前是否有终端；本模块只负责声明和
-- 转发。deps.ask_user(args) 返回字符串答案。
-- ═══════════════════════════════════════════════════════════════

local tools = {
  {type="function", ["function"]={
    name="ask_user",
    description="Ask the user a question during the conversation. Use when you need to clarify requirements, get decisions on choices, or offer options before proceeding. Options are shown as a numbered list; the user picks one or more numbers (or types a custom answer). Returns the user's answer as text.",
    parameters={type="object", properties={
      question={type="string", description="Complete question to ask"},
      options={type="array", items={type="string"}, description="Optional numbered choices to present"},
      multiple={type="boolean", description="Allow selecting multiple options (default false)"}
    }, required={"question"}}
  }},
}

local function exec(name, args, deps)
  if name == "ask_user" then
    local ask = deps and deps.ask_user
    if not ask then
      return "Error: ask_user unavailable (no terminal in this mode)"
    end
    local ok, res = pcall(ask, args)
    if ok then return res end
    return "Error: " .. tostring(res)
  end

  return nil  -- not handled by this module
end

return {tools = tools, exec = exec}
end

-- agent.tools.compact (embedded)
__preload["agent.tools.compact"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.tools.compact — 压缩工具（v0.3.47 起: 传统自动压缩为主，本工具为
-- 模型主动压缩的辅助路径）。opencode 传统模式: 表字节超 mem_prefold_bytes
-- 时 process_exchange 请求前系统自动折叠（不依赖模型调用本工具）；本
-- 工具保留给模型想主动压缩时使用（上下文占用仍注入运行时尾部块），
-- 80% 窗口硬保护（防 400/超限）与 trim 内存保护不变。
--
-- deps 注入（agent.execute → init.lua DEPS）:
--   json, load_config, compact_history, get_context, rebuild_current
-- get_context/rebuild_current 由 process_exchange 每次调用注入。
-- ═══════════════════════════════════════════════════════════════

local tools = {
  {type = "function", ["function"] = {
    name = "compact_history",
    description = "Compress conversation history: replace old messages with an LLM summary, keeping recent messages verbatim. Call this when your context usage (shown in runtime status) is >=60% of the model window, or the history contains many stale tool results. Critical tool results and errors are preserved inline in the summary via KEEP markers.",
    parameters = {type = "object", properties = {topic = {type = "string", description = "Optional topic hint to focus the summary on"}}},
  }},
}

local function exec(name, args, deps)
  if name ~= "compact_history" then return nil end
  local get_context = deps.get_context
  if type(get_context) ~= "function" then
    return "compact_history unavailable: no session context"
  end
  local messages = get_context()
  if not messages or #messages <= 6 then
    return "history too short to compact (" .. tostring(messages and #messages or 0) .. " messages)"
  end
  local config = deps.load_config and deps.load_config() or {}
  local old_count = #messages
  local compacted = deps.compact_history(messages, config)
  if not compacted then
    return "compaction failed (summarizer unavailable or error)"
  end
  -- 传统自动压缩（opencode 模式）: compact_history 已就地完成——折叠段
  -- **物理删除** + 头部插入摘要，messages 与 compacted 是同一表，无需
  -- 替换。折叠段从内存表释放（释放内存是压缩的核心目的之一——折叠段
  -- 不进请求体、对缓存无贡献，纯占内存）；JSONL append-only 完整保留
  -- 历史可追溯。
  local deleted = old_count - #messages  -- 物理删除条数
  local kept = #messages - 1              -- 摘要之外的保留条数
  local rebuild = deps.rebuild_current
  if type(rebuild) == "function" then
    local ok, err = pcall(rebuild, messages)
    if not ok then print("[compact] rebuild failed: " .. tostring(err)) end
  end
  return string.format(
    "history compacted: %d old messages folded into an LLM summary and removed from memory (session log keeps full history); %d messages kept verbatim.",
    deleted, kept)
end

return {tools = tools, exec = exec}
end

-- agent.execute (embedded)
__preload["agent.execute"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.execute — tool execution dispatcher (Phase 1 plugin split).
--
-- Equivalent of the old Section 4 execute_tool body: parses the LLM's
-- (possibly sloppy) JSON arguments with the same salvage logic, then
-- dispatches to the registered tool implementation from agent.tools.
--
-- deps is injected by agent.lua's execute_tool wrapper: {json=...,
-- http_post=..., load_config=..., wait_modem_message=...,
-- subagent_listen_port=..., subagent_reply_port=...,
-- subagent_timeout=...}. Tool modules receive the same deps table.
-- ═══════════════════════════════════════════════════════════════

local tools = require("agent.tools")
local REGISTRY = tools.registry()

-- execute_lua was removed in a previous version; keep the old guard
-- message (run_tests asserts it) without any actual executor.
local EXECUTE_LUA_GUARD =
  "Error: execute_lua has been removed. Do math/JSON/text work yourself; for exact arithmetic write a script with write_file that writes the answer to a file, then run `lua /tmp/v.lua; cat /tmp/v_out.txt` via shell_execute (the lua wrapper has no -e flag)."

local M = {}

-- 返回 (text, is_err, meta)：
--   text   — 工具结果字符串（成功输出或错误信息，chat 路径消费这个）
--   is_err — 结构化错误标志：本层判定的错误（参数解析失败 / execute_lua
--            护栏 / Unknown tool / 工具 pcall 崩溃）= true；工具层自带的
--            标志（file/shell 模块返回）透传；工具未提供（插件等）= nil，
--            调用方可回退字符串前缀判定。
--   meta   — v0.3.126 新增：工具的结构化附加字段（目前只有
--            shell_execute 提供 {native, stdout, stderr, code,
--            code_trusted, timed_out, streamed}）。chat 路径忽略它；
--            agent.remote 的 exec op 用它回传分离流与真实退出码。
function M.run(name, args_str, deps)
  deps = deps or {}
  local json = deps.json

  -- LLM-provided arguments can be sloppy JSON; never let decode errors kill us.
  local args
  local ok, decoded = pcall(json.decode, args_str or "{}")
  if ok and type(decoded) == "table" then
    args = decoded
  else
    -- Try to salvage: strip surrounding whitespace/quotes
    local cleaned = tostring(args_str or "{}"):gsub("^%s*", ""):gsub("%s*$", "")
    local ok2, decoded2 = pcall(json.decode, cleaned)
    if ok2 and type(decoded2) == "table" then
      args = decoded2
    else
      args = {}
    end
    -- Diagnose: expose raw args + error for debugging
    local err_info
    if ok and type(decoded) ~= "table" then
      -- decode actually succeeded, but the result wasn't an object —
      -- don't report it as a decode failure
      err_info = "decoded to " .. type(decoded) .. ", expected object"
    elseif ok then
      err_info = tostring(ok2 and decoded2 or decoded)
    else
      err_info = tostring(decoded)
    end
    return "Error parsing arguments (decode failed: " .. err_info .. "): " .. tostring(cleaned):sub(1, 200), true
  end

  if name == "execute_lua" then
    return EXECUTE_LUA_GUARD, true
  end

  local exec = REGISTRY[name]
  if not exec then
    return "Unknown tool: " .. tostring(name), true
  end

  local ok_run, result, tool_err, tool_meta = pcall(exec, name, args, deps)
  if not ok_run then
    return "Error: " .. tostring(result), true
  end
  return result, tool_err, tool_meta
end

return M
end

-- agent.remote (embedded)
__preload["agent.remote"] = function()
-- ═══════════════════════════════════════════════════════════════
-- agent.remote — 远程控制守护（v0.3.125）。
--
-- 后台线程经 internet 卡 long-poll 外部控制服务器（tools/
-- remote_server.py），取命令 → 用现有工具注册表执行（ping/exec/
-- read/write/list/lua/fetch，护栏随 execute.run 生效）→ 回传
-- 结果。让外部
-- 自动化（DSH）无需在游戏内交互即可对真机做基础读写执行。
--
-- 配置（agent_config.txt）: remote_url = "http://host:port"（不带
-- 尾部路径）, remote_token = "..."。两者齐备时 main() 引导自启；
-- TUI: /remote | /remote on | /remote off | /remote url <u> |
-- /remote token <t>。
--
-- 协议（与 tools/remote_server.py 对应）:
--   GET  /poll?token=T        服务器 hold ≤12s；{"id","op","args"}
--                             或 {"op":"noop"}
--   POST /report?token=T&id=I  body {"ok":bool,"result":"..."}
--
-- 硬约束与对策:
--   - OC 网卡只能主动发 HTTP（不能监听）→ 轮询方向必须是 agent→服务器
--   - long-poll hold（12s）< 客户端读 deadline（30s）< patch P1 的
--     internet.request 包装无冲突（localhost 连接瞬时）；真机 JVM
--     internet GET 无 read timeout（patch.lua 注释实证），hold 安全
--   - 结果截断 MAX_RESULT（64KB）——读大文件用 read 的 offset/limit 分页
--   - 失败退避 2s→60s 封顶；成功即复位
--   - 中断（Ctrl+C 给 TUI 的）对守护 = clear + continue（守护必须
--     活过 TUI 的 Ctrl+C，与 http.lua 的中断即终止不同语义）
--   - print 只打状态迁移（started/stopped/error 首报+每 10 次）——
--     TUI 模式下 print 进内容区，高频打会刷屏
-- ═══════════════════════════════════════════════════════════════

local json = require("agent.json")
local execute_mod = require("agent.execute")
local interrupt = require("agent.interrupt")
local patch = require("agent.patch")
local now = patch.now

local POLL_TIMEOUT = 30      -- poll 读 deadline（秒）: 连接后 30s 无响应判超时
local REPORT_TIMEOUT = 10    -- report 读 deadline（秒）: 短于 poll 的 30s——
                             -- 实证坑: report POST 卡满 30s 占用单线程守护
                             -- （期间不 poll、off 不响应）；失败进 pending
                             -- 延迟队列，不值得卡 30s
local MAX_PENDING = 10       -- report 延迟队列: 条数上限（最旧淘汰）
local MAX_PENDING_BYTES = 131072 -- report 延迟队列: payload 总量上限（128KB）
local BACKOFF_BASE = 2       -- 失败退避基数（秒）
local BACKOFF_CAP = 60       -- 退避封顶（秒）
local MAX_RESULT = 65536     -- 回传结果块大小（字节）: 64KB（首块与 fetch 续块）
local MAX_RESULT_HELD = 262144 -- v0.3.125r5: 大结果分页缓存上限（字节）: 256KB
                               -- （4MB 机安全；超过的部分不可取回，meta.held
                               --  < meta.total 即标志截断）
local RESULT_TTL = 600       -- v0.3.125r5: 分页缓存有效期（秒）；过期 fetch 报
                             -- expired 并清槽
local MAX_POLL_BODY = 131072 -- poll 响应体上限（字节）: 命令 JSON 应远小于此
local MAX_EXEC_HARD_CAP = 600 -- v0.3.125r6: exec/lua 命令超时硬帽（秒）
local WATCHDOG_MARGIN = 30    -- 看门狗余量（秒）: 外层 cap = 工具超时 + 余量
                              -- 必须严格大于内层（shell 自带 timeout 先触发，
                              -- 外层只是内层失灵的兜底）

-- 状态表（/remote 命令透出）
local state = {
  running = false,
  thread = nil,
  stop_flag = false,
  polls = 0,
  cmds = 0,
  errors = 0,
  report_errors = 0,
  last_op = nil,
  last_ok = nil,
  last_err = nil,
  backoff = BACKOFF_BASE,
  -- v0.3.125r4: 当前 poll 的 internet handle——shutdown() 用它立即解除
  -- 阻塞（close → 读迭代器 EOF）。read_guarded 返回后清除。
  active_handle = nil,
  -- v0.3.125r5: 大结果分页缓存（单槽 {rid,text,total,held,ts}；新的大
  -- 结果整体替换旧的——fetch 拿旧 rid 会报 unknown or replaced）
  result_cache = nil,
  result_seq = 0,
}

local opts = nil  -- {url, token, deps}
-- v0.3.125r3: report 延迟队列——report 发送失败（10s 超时/重试仍败）的
-- payload 暂存于此，poll 成功（=服务器可达）后逐条冲刷。守护进程崩溃
-- 丢失的窗口由 /result 端 lost 标记兜底（服务器侧）。
local pending = {}

local function url_encode(s)
  return (tostring(s):gsub("[^%w%-%_%.%~]", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

-- ── HTTP 小客户端（internet 卡；模式同 http.lua，不做重试——退避在
-- 守护循环层，poll 本身幂等）─────────────────────────────────────
--
-- v0.3.125r2（2026-09-04 坑位排查修复）:
-- ① 零 chunk 挂起: 旧读循环的 deadline 检查在 `for chunk in handle`
--    循环体内——服务器中途死掉（RST/半开连接）时首个 next() 永久
--    阻塞，超时永不触发，守护单点挂死（ocvm 实证: 杀服务器后守护
--    12min+ 零请求零输出）。现改 P1 看门狗模式（patch.lua 连接超时
--    同款）: 读循环放子线程 + thread.waitForAll(deadline)——超时
--    主上下文返回，不再依赖"有 chunk 才检查超时"。
-- ② 连接泄漏: 旧版所有退出路径（超时/过大/中断/读失败）都弃置
--    handle 不 close——每次泄漏 1 个 OC 连接，~50 次后触顶
--    "too many open connections"（machine.lua:1085），通道死亡直到
--    进程重启（ocvm 实证: 旧守护 22000+ 错误后触顶自旋）。现所有
--    路径 pcall(handle.close)。
-- ③ thread 库不可用（mock/精简环境）时回退原同步读循环（不破坏
--    run_tests 的 oc_mock 环境——其 internet mock 无 thread 语义）。
-- ④ v0.3.125r6: 等待机制从 thread.waitForAll 改为 wait_thread 轮询——
--    ocvm 实证 waitForAll 内部单次 event.pull(deadline) 长超时注册
--    不触发（看门狗 cap=35s 后守护 100s+ 零 poll，直到 TUI 事件
--    碰巧唤醒才恢复；0.1s 分片 os.sleep 则可靠，r2b 退避节奏
--    2/4/8/16/32s 实测准确）。子线程置 box.done + 父线程
--    os.sleep(0.5) 轮询（P0 补丁版可被 Ctrl+C 打断）。

-- 同步读循环（fallback 用；与 v0.3.125r1 行为一致）
local function read_sync(handle, limit, timeout)
  timeout = timeout or POLL_TIMEOUT
  local chunks = {}
  local total = 0
  local aborted = nil
  local deadline = now() + timeout
  local ok_it, err_it = pcall(function()
    for chunk in handle do
      if interrupt.poll() then aborted = "interrupted" return end
      if now() >= deadline then aborted = "read timeout after " .. timeout .. "s" return end
      total = total + #chunk
      if total > limit then aborted = "response too large" return end
      chunks[#chunks + 1] = chunk
      os.sleep(0.02)  -- 每 chunk yield: OC 调度器看到进展
    end
  end)
  if not ok_it then return nil, "http read failed: " .. tostring(err_it) end
  if aborted then return nil, aborted end
  if total == 0 then
    return nil, "empty response (zero chunks — connection dropped)"
  end
  return table.concat(chunks), nil
end

-- v0.3.125r6: 线程 join 超时实现（取代 thread.waitForAll）。
-- ocvm 源码级根因（components/computer.cpp 机器循环 + system/machine.lua
-- 单系统协程 + thread.lua 注册表共享）: 子线程 op 执行期间，父线程冻结
-- 在共享 handlers 表的事件派发循环里（机器 resume 始终进最内层
-- yield 源）——有限 op 完成即恢复（实证: 子 op 8s 期间 ping 在 op
-- 结束后 ~1s 处理）；无限循环子线程则父线程永久冻结，Lua 层看门狗
-- 无从下手（实证: os.sleep(0) 死循环 cap=35s 后守护 100s+ 零 poll）。
-- waitForAll 的同型长超时 event.pull 更不可靠。真机 Java OC 机器
-- 逐 process 拉取，无此冻结——本设计（子线程+轮询）在真机完整生效。
-- 子线程置 box.done，父线程 os.sleep(0.5) 轮询（P0 版 0.1s 分片，
-- 可被打断，Ctrl+C 不堵）。
-- 返回 true=完成 / false=超时（调用方负责 t:kill）。
local function wait_thread(box, timeout)
  local waited = 0
  while not box.done and waited < timeout do
    if os.sleep then os.sleep(0.5) end
    waited = waited + 0.5
  end
  return box.done
end

-- 读模式：默认 "guarded"（子线程 + wait_thread 轮询）。
--
-- "sync" 强制走 read_sync（纯同步读，每 chunk os.sleep(0.02) 让出）。
-- 为什么需要：独立守护（dist/remote.lua）的主线程阻塞在 event.pull 上时，
-- 子线程拿不到调度 —— 真机实测 2026-12-04：守护启动了、relay 却零 poll。
-- agent 里没这问题（主线程在 TUI 事件循环里让出）。
local READ_MODE = "guarded"

-- 看门狗读: 子线程读 + wait_thread 轮询；任何路径都 close handle。
-- 返回 body, err。timeout 可覆盖（report 用 10s 短超时）。
local function read_guarded(handle, limit, timeout)
  if READ_MODE == "sync" then
    local body, err = read_sync(handle, limit, timeout)
    pcall(function() handle:close() end)
    return body, err
  end
  timeout = timeout or POLL_TIMEOUT
  local ok_th, thread = pcall(require, "thread")
  if not ok_th or not thread or type(thread.create) ~= "function" then
    local body, err = read_sync(handle, limit, timeout)
    pcall(function() handle:close() end)
    return body, err
  end
  local chunks = {}
  local total = 0
  local box = {aborted = nil}
  local reader = thread.create(function()
    pcall(function()
      for chunk in handle do
        if interrupt.poll() then box.aborted = "interrupted" return end
        total = total + #chunk
        if total > limit then box.aborted = "response too large" return end
        chunks[#chunks + 1] = chunk
        os.sleep(0.02)
      end
    end)
    box.done = true
  end)
  if not wait_thread(box, timeout) then
    pcall(reader.kill, reader)  -- 硬杀读线程（卡 C++ 阻塞时下一让出点生效）
  end
  pcall(function() handle:close() end)  -- 所有路径 close（防泄漏+尽力解阻塞）
  if not box.done then
    if box.aborted then return nil, box.aborted end
    return nil, "read timeout after " .. timeout .. "s"
  end
  if box.aborted then return nil, box.aborted end
  if total == 0 then
    -- v0.3.125r2b: 零 chunk 干净 EOF（连接被 RST/服务器死掉）——
    -- 必须按错误处理: 服务器总回 JSON（noop 也非空），空响应只可能是
    -- 连接被中途丢弃。旧判定 `if body then` 里 "" 为真 → 空 body 走
    -- 成功分支 → 退避被复位 + polls 虚增 + else 分支的退避睡眠永不
    -- 执行 → 守护以纯请求开销空转（ocvm 实证: polls≈errs 同速爬升，
    -- 退避恒 2s，杀服务器后 2min 900+ 错误）。
    return nil, "empty response (zero chunks — connection dropped)"
  end
  return table.concat(chunks), nil
end

-- GET: 返回 body, err。不依赖状态码（服务器总回 JSON；解析失败按
-- 错误处理）。
local function http_get(url)
  local ok_i, internet = pcall(require, "internet")
  if not ok_i then return nil, "no internet module" end
  local ok, handle = pcall(function() return internet.request(url) end)
  if not ok then return nil, "connection failed: " .. tostring(handle) end
  state.active_handle = handle
  local body, err = read_guarded(handle, MAX_POLL_BODY)
  state.active_handle = nil
  return body, err
end

-- POST: 返回 err（nil=成功）。timeout 可覆盖（report 用 10s 短超时）。
local function http_post(url, body, timeout)
  local ok_i, internet = pcall(require, "internet")
  if not ok_i then return "no internet module" end
  local ok, handle = pcall(function() return internet.request(url, body) end)
  if not ok then return "connection failed: " .. tostring(handle) end
  state.active_handle = handle
  local _resp, err = read_guarded(handle, 16384, timeout)
  state.active_handle = nil
  return err
end

-- ── v0.3.125r6: 硬帽看门狗（"命令卡死守护"防护）─────────────────
--
-- 实证坑: RemoteOC 客户端 `while true do end` 永久卡死单线程轮询
-- （无租约/TTL，通道永久死，唯一恢复=重启 VM）；同形坑在我们通道
-- = 某个 op 永不返回 → 守护单线程循环停摆 → 后续命令全部静默堵死
-- （本机实证 10h 堵单槽队列）。工具层 shell_execute 自带 60s 超时+
-- 子线程 kill，但 (a) kill 对卡死在 C++ 阻塞里的线程未必即时生效，
-- (b) lua op（r5 任意脚本）原本完全没有超时——守护活性无保证。
--
-- 对策: 再套一层外层看门狗——op 放子线程执行 + wait_thread 轮询 cap，
-- 超时 thread-kill 子线程。无论内层机制是否生效，外层 cap 保证守护
-- 循环必然释放（不变量: "守护永不被单个命令永久占用"）。
-- cap = 工具超时 + 余量，硬帽 MAX_EXEC_HARD_CAP。
--
-- 已知边界: OC 调度是协作式——子线程若跑无 os.sleep 的紧密死循环，
-- kill 只在其让出点生效；看门狗保证守护释放，不保证子线程立即停
-- （其占用资源持续到自愿让出）。下发脚本必须含 os.sleep。
local function watchdog_cap(timeout_arg)
  local t = tonumber(timeout_arg)
  if not t or t <= 0 then t = 60 end  -- 与 shell_execute 默认一致
  return math.min(t, MAX_EXEC_HARD_CAP) + WATCHDOG_MARGIN
end

-- fn 返回 (s, is_err[, meta])；超时/kill 失败返回 (timeout_msg, true)。
-- 无 thread 库环境（mock/测试）回退内联执行。
-- v0.3.125r6: 等待改 wait_thread 轮询（ocvm 实证 waitForAll 长超时
-- event.pull 不触发——cap=35s 实测卡 100s+，守护活性不变量失守）。
-- v0.3.126: 透传第三个返回值 meta（exec 的分离流/退出码结构化字段）。
local function run_guarded(fn, cap, timeout_msg)
  local ok_t, thread = pcall(require, "thread")
  if not ok_t or type(thread) ~= "table" or type(thread.create) ~= "function" then
    local ok_r, s, is_err, meta = pcall(fn)
    if not ok_r then return "tool crash: " .. tostring(s), true end
    return s, is_err, meta
  end
  local box = {}
  local t = thread.create(function()
    local ok_r, s, is_err, meta = pcall(fn)
    if not ok_r then s, is_err, meta = "tool crash: " .. tostring(s), true, nil end
    box.s, box.e, box.m, box.done = s, is_err, meta, true
  end)
  if not wait_thread(box, cap) then
    pcall(t.kill, t)  -- 硬杀子线程（卡 C++ 阻塞时在下一让出点生效）
    return timeout_msg, true
  end
  return box.s, box.e, box.m
end

-- v0.3.125r6: 错误信息清洗——单文件构建的 pcall 错误带内部路径
-- （实证 cosmetic 坑: "Error: /mnt/14e/agent.lua:6104: file not found:
-- /tmp/nope" 泄漏部署路径）。只剥 "xxx.lua:NNN: " 一段，普通 Error
-- 文本与合法输出不动。
local function clean_err(s)
  if type(s) ~= "string" then return s end
  return (s:gsub("^Error: [^:]+%.lua:[0-9]+: ", "Error: "))
end

-- ── 命令执行 ────────────────────────────────────────────────────

local function sh_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- 返回 (result_str, is_err)
local function execute_op(cmd)
  local op = cmd.op
  local args = (type(cmd.args) == "table") and cmd.args or {}
  if op == "ping" then
    local data = {}
    local ok_c, comp = pcall(require, "computer")
    if ok_c and comp and comp.uptime then
      local ok2, up = pcall(comp.uptime)
      if ok2 and type(up) == "number" then data.uptime = math.floor(up + 0.5) end
    end
    local ok_u, cmod = pcall(require, "component")
    if ok_u and cmod then
      local ok3, mem = pcall(function()
        return cmod.invoke(cmod.list("memory")(), "freeMemory")
      end)
      if ok3 and type(mem) == "number" then data.free_mem = mem end
      local ok4, tot = pcall(function()
        return cmod.invoke(cmod.list("memory")(), "totalMemory")
      end)
      if ok4 and type(tot) == "number" then data.total_mem = tot end
    end
    data.os = _G._OSVERSION or "?"
    local ok5, enc = pcall(json.encode, {data = data})
    if ok5 then return enc, false end
    return "ping encode failed: " .. tostring(enc), true
  end
  local tool, tool_args, guard_cap
  if op == "exec" then
    if type(args.command) ~= "string" then
      return "exec: args.command must be a string", true
    end
    tool = "shell_execute"
    tool_args = {command = args.command}
    if args.timeout then tool_args.timeout = args.timeout end
    -- v0.3.125r6: 硬帽看门狗（shell 自带超时失灵的兜底——10h 堵队列实证）
    guard_cap = watchdog_cap(args.timeout)
  elseif op == "read" then
    if type(args.path) ~= "string" then
      return "read: args.path must be a string", true
    end
    tool = "read_file"
    tool_args = {path = args.path}
    if args.offset then tool_args.offset = args.offset end
    if args.limit then tool_args.limit = args.limit end
  elseif op == "write" then
    if type(args.path) ~= "string" or type(args.content) ~= "string" then
      return "write: args.path and args.content must be strings", true
    end
    tool = "write_file"
    tool_args = {path = args.path, content = args.content}
  elseif op == "list" then
    if type(args.path) ~= "string" then
      return "list: args.path must be a string", true
    end
    -- v0.3.125r2: 纯 Lua filesystem.list（免 shell）——实证坑: `ls -la`
    -- 走 OpenOS full_ls.lua，4MB 机低内存下崩溃（"attempt to index a
    -- nil value (field '?')"，提示 "try using `list` instead"），连
    -- 空闲 ~317KB 时 `ls -la /` 都崩。filesystem.list 是纯迭代器，
    -- 无 shell 无额外进程。500 项封顶防超大目录撑爆回传。
    local ok_fs, fs = pcall(require, "filesystem")
    if not ok_fs or not fs then
      return "list: no filesystem module", true
    end
    -- 存在性检查用 fs.exists（ocvm 的 filesystem 无 isPath，pcall 必失败
    -- 导致 list 全拒——首次真机验证即现形）。目录/文件都放行给
    -- fs.list：对文件 list 抛错走下方 "list failed" 路径。
    local ok_p, p_ok = pcall(fs.exists, args.path)
    if not ok_p or not p_ok then
      return "Error: cannot access " .. args.path .. ": No such file or directory", true
    end
    local entries = {}
    local ok_l, l_err = pcall(function()
      for name in fs.list(args.path) do
        entries[#entries + 1] = name
        if #entries >= 500 then break end
      end
    end)
    if not ok_l then
      return "Error: list failed: " .. tostring(l_err), true
    end
    table.sort(entries)
    local s = table.concat(entries, "\n")
    if s == "" then s = "(empty)" end
    return s, false
  elseif op == "lua" then
    if type(args.code) ~= "string" then
      return "lua: args.code must be a string", true
    end
    -- v0.3.125r5: 执行服务器下发的 Lua 脚本（借鉴 RemoteOC 裸 Lua 模式——
    -- 真机调试跑任意脚本不必拼 exec 命令串）。print 进 TUI（与 exec
    -- `lua script` 同一泄漏行为），return 值即结果。信任边界同 exec
    -- （token 保护通道），不加沙箱。
    -- v0.3.125r6b: 看门狗从子线程+kill 改为「内联执行+deadline 注入」。
    -- 子线程方案在 ocvm 两次实证失败: ①waitForAll 长超时不可靠（守护
    -- 卡 100s+）②os.sleep 自旋版仍卡——thread.create 子线程跑
    -- `while true do os.sleep(0) end` 紧循环时 ocvm 调度器饿死全部
    -- 其他线程（守护+TUI 同冻结，t.kill 无机会生效，TUI mem 行 3s 不
    -- 刷新实证）。OC 协作式调度下 sleepless 紧循环本就不可杀
    -- （平台约束，RemoteOC 砖机同形），唯一可靠锚点是脚本自己的
    -- sleep 调用 → 包装注入的 os.sleep/computer.sleep，sleep 内精确
    -- 到期即 error 杀（无超调）。无 sleep 的脚本=冻结机器（文档化，
    -- 与 exec 子进程 C++ 层 kill 不同，lua 脚本跑在守护线程里）。
    local cap = watchdog_cap(args.timeout)
    local deadline = now() + cap
    local function kill_at_deadline(s, real_sleep)
      s = s or 0
      local rem = deadline - now()
      if rem < s then
        if rem > 0 then os.sleep(rem) end
        error("deadline exceeded after " .. cap .. "s (killed at sleep)", 0)
      end
      real_sleep(s)
    end
    local loadfn = load or loadstring  -- Lua 5.2+ / 5.1 兼容
    -- v0.3.125r6: 注入常用全局——守护线程上下文无 computer/internet
    -- 全局（实证: attempt to index a nil value (global 'computer')；
    -- internet 同形），调试脚本直接写 computer.uptime()/
    -- internet.request() 最顺手。信任边界不变（两模块对任何 OC
    -- 程序本就可用）。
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
    local ok_i, inet = pcall(require, "internet")
    if ok_i and type(inet) == "table" then injected.internet = inet end
    -- v0.3.125r7: component 同形（守护线程上下文无 component 全局，实证
    -- "attempt to index a nil value (local 'comp')"）——容量查询
    -- (fs.spaceTotal/spaceUsed)、组件调试都要用
    local ok_k, komp = pcall(require, "component")
    if ok_k and type(komp) == "table" then injected.component = komp end
    local script_env = setmetatable(injected, {__index = _G})
    local f, lerr = loadfn(args.code, "remote-script", nil, script_env)
    if not f then
      return "lua: load failed: " .. tostring(lerr), true
    end
    local ok_r, r = pcall(f)
    if not ok_r then
      return "lua: " .. tostring(r), true
    end
    if r == nil then return "(no return value)", false end
    return tostring(r), false
  elseif op == "tool" then
    -- v0.3.126: 通用 tool 调用 —— 一个 op 解锁全部已注册工具。
    --
    -- 为什么需要（2026-11-24 内聚审计）：此前 execute_op 只把 exec/read/
    -- write 三个 op 映射到 tool 层，agent 注册的 12 个工具里**有 9 个远程
    -- 不可达**（edit_file/append_file/search_files/web_search/web_fetch/
    -- ask_user/subagent_call/subagent_discover/compact_history）。为每个
    -- 工具加一个 op 既冗长又易漏，故改为通用入口。
    --
    -- 参数: args.name = 工具名, args.args = 工具参数表（可选）
    -- 返回: 工具结果字符串（与 execute.run 的返回同形）
    --
    -- 信任边界同 exec/lua（token 保护通道），不加沙箱 —— 这些工具本就是
    -- agent 自己能调的，远程调用不扩大权限面。
    if type(args.name) ~= "string" or args.name == "" then
      return "tool: args.name must be a non-empty string", true
    end
    local tool_args = args.args
    if tool_args == nil then tool_args = {} end
    if type(tool_args) ~= "table" then
      return "tool: args.args must be a table", true
    end
    local ok_ex, execute = pcall(require, "agent.execute")
    if not ok_ex or type(execute) ~= "table" then
      return "tool: cannot load agent.execute: " .. tostring(execute), true
    end
    -- execute.run 期望 args_str 是 JSON 字符串（LLM 传的就是字符串）。
    -- 这里已经是表，故编码回 JSON 再交给它，避免绕过它的参数校验路径。
    local ok_enc, args_str = pcall(json.encode, tool_args)
    if not ok_enc then
      return "tool: cannot encode args: " .. tostring(args_str), true
    end
    local ok_run, result, is_err = pcall(execute.run, args.name, args_str, {json = json})
    if not ok_run then
      return "tool: " .. tostring(result), true
    end
    if result == nil then result = "(no output)" end
    return tostring(result), is_err and true or false
  elseif op == "fetch" then
    -- v0.3.125r5: 大结果续取（report 首块 64KB + meta {rid,total,held,
    -- more}；此处按 rid+offset 取下一块，块大小 MAX_RESULT）。offset 为
    -- 0 基起始位置——首块已覆盖 0..MAX_RESULT-1，通常 offset=65536。
    -- 客户端据 meta.held 自行判断终止（held < total = 截断）。
    local rc = state.result_cache
    if not rc or rc.rid ~= tostring(args.rid) then
      return "fetch: unknown or replaced result id: " .. tostring(args.rid), true
    end
    if now() - rc.ts > RESULT_TTL then
      state.result_cache = nil
      return "fetch: result " .. rc.rid .. " expired (TTL " .. RESULT_TTL .. "s)", true
    end
    local offset = tonumber(args.offset) or 0
    if offset < 0 or offset >= rc.held then
      return "fetch: offset " .. tostring(offset) .. " out of range (held "
        .. rc.held .. ")", true
    end
    local chunk = rc.text:sub(offset + 1, offset + MAX_RESULT)
    if chunk == "" then return "(end of held result)", false end
    return chunk, false
  else
    return "unknown op: " .. tostring(op), true
  end
  local ok_a, encoded = pcall(json.encode, tool_args)
  if not ok_a then return "args encode failed: " .. tostring(encoded), true end
  local function do_run()
    -- opts.deps 由 start() 注入（默认 {json = json}）。直接调 execute_op 的
    -- 场景（测试钩子 / 未来内联调用）可能没有 opts，故兜底 —— 否则
    -- execute.run 里 `local json = deps.json` 会 index nil 崩溃
    -- （2026-11-24 ocvm 实证: "tool crash: execute.lua:36: attempt to index"）。
    local deps = (opts and opts.deps) or {json = json}
    local ok_r, result, tool_is_err, tool_meta =
      pcall(execute_mod.run, tool, encoded, deps)
    if not ok_r then return "tool crash: " .. tostring(result), true end
    local s = tostring(result)
    -- v0.3.125r3: 结构化错误标志——file/shell 工具层直接返回 (text, is_err)，
    -- 不再靠字符串前缀猜（实证假阳: cat error.log 等合法输出以 "Error:"
    -- 开头被误判失败）。is_err=true 的合法场景: 工具 pcall 崩溃、参数解析
    -- 失败、Unknown tool、guard 拒绝、内存护栏、超时杀进程、文件错误。
    if type(tool_is_err) == "boolean" then
      return clean_err(s), tool_is_err, tool_meta
    end
    -- 工具未提供标志（插件工具等）: 回退三前缀判定。
    -- v0.3.125r2: 护栏拒绝与超时杀进程也以错误语义回传——实证坑:
    -- "rejected by guard: ..." 与 "shell_execute timeout after Ns
    -- (command killed): ..." 均不以 Error 开头 → 旧判定 ok=true（假阴）。
    local is_err = s:match("^Error") ~= nil
      or s:match("^rejected by guard") ~= nil
      or s:match("^shell_execute timeout") ~= nil
    return clean_err(s), is_err, tool_meta
  end
  if guard_cap then
    -- v0.3.125r6: exec 走外层看门狗（内层 shell 超时 +30s 余量兜底）
    return run_guarded(do_run, guard_cap,
      "exec: watchdog timeout after " .. guard_cap .. "s (command killed)")
  end
  return do_run()
end

-- ── 回传（v0.3.125r3: 10s 短超时 + pending 延迟队列 + 崩溃持久化）──
--
-- 实证坑（内存风暴期）: report POST 卡满 30s 读 deadline → 单线程守护
-- 被占（期间不 poll、off 不响应），命令结果丢失（服务器端永远
-- pending，客户端只见到期超时）。对策:
-- ① report 读 deadline 10s（REPORT_TIMEOUT）——不值得卡满 poll 的 30s
-- ② 失败立即重试一次（幂等 upsert），仍败入 pending 延迟队列
--    （≤10 条/128KB，最旧淘汰），poll 成功后逐条冲刷——poll 成功
--    = 服务器可达，是最佳重发窗口
-- ③ 守护崩溃窗口: pending 条目同时落盘（data_dir/remote_pending/
--    <id>.json），守护启动时回载入队列，首次 poll 成功冲刷——覆盖
--    "重命令执行后 agent OOM/崩溃，结果无人重发"的最坏窗口
-- ④ 全部丢失时由服务器 /result 的 lost 标记兜底（客户端可判死）

local MAX_DISK_PENDING = 50   -- 磁盘 pending 上限（ts 序最旧淘汰）

local function safe_name(id)
  return (tostring(id):gsub("[^%w%-_%.]", "_"))
end

-- 目录可用性: fs.list 能列即真; 失败则 shell mkdir -p 一次重试
-- （OpenOS 无 fs.mkdir）。全程不可用 → nil（静默禁用持久化——
-- 持久化是增强，不能成为新故障源）。
local function pending_dir_available(dir)
  local ok_fs, fs = pcall(require, "filesystem")
  if not ok_fs or not fs then return nil end
  local function listable()
    local ok_l, iter = pcall(fs.list, dir)
    return (ok_l and type(iter) == "function") and true or false
  end
  if listable() then return dir end
  local ok_s, shell = pcall(require, "shell")
  if ok_s and shell and shell.execute then
    pcall(shell.execute, "mkdir -p " .. dir)
  end
  if listable() then return dir end
  return nil
end

local function persist_to_disk(id, payload)
  if not opts.pending_dir then return end
  local ok_e, obj = pcall(json.encode, {id = id, ts = now(), payload = payload})
  if not ok_e then return end
  local path = opts.pending_dir .. "/" .. safe_name(id) .. ".json"
  local f = io.open(path, "w")
  if not f then
    -- 目录可能消失（换盘/清理）: 重建一次，仍失败则禁用持久化
    if pending_dir_available(opts.pending_dir) then
      f = io.open(path, "w")
    else
      opts.pending_dir = nil
    end
  end
  if f then
    pcall(f.write, f, obj)
    f:close()
  end
end

local function delete_pending_file(id)
  if not opts.pending_dir then return end
  pcall(os.remove, opts.pending_dir .. "/" .. safe_name(id) .. ".json")
end

-- 守护启动: 磁盘 pending 回载（ts 序，>MAX_DISK_PENDING 的视为过旧删除）
local function load_pending_from_disk()
  local dir = pending_dir_available(opts.pending_dir)
  if not dir then
    opts.pending_dir = nil
    return
  end
  local ok_fs, fs = pcall(require, "filesystem")
  local items = {}
  for name in fs.list(dir) do
    if name:match("%.json$") then
      local f = io.open(dir .. "/" .. name, "r")
      if f then
        local raw = f:read("*a")
        f:close()
        local ok_d, obj = pcall(json.decode, raw)
        if ok_d and type(obj) == "table" and type(obj.payload) == "string" then
          items[#items + 1] = {
            name = name,
            id = tostring(obj.id or (name:gsub("%.json$", ""))),
            ts = tonumber(obj.ts) or 0,
            payload = obj.payload,
          }
        else
          pcall(os.remove, dir .. "/" .. name)  -- 垃圾文件清掉
        end
      end
    end
  end
  table.sort(items, function(a, b) return a.ts < b.ts end)
  local drop = #items - MAX_DISK_PENDING
  for i = 1, math.max(drop, 0) do
    pcall(os.remove, dir .. "/" .. items[i].name)
  end
  for i = math.max(drop, 0) + 1, #items do
    pending[#pending + 1] = {id = items[i].id, payload = items[i].payload}
  end
  if #pending > 0 then
    print("[remote] restored " .. #pending .. " pending report(s) from disk")
  end
end

local function send_report(id, payload)
  local url = opts.url .. "/report?token=" .. url_encode(opts.token)
    .. "&id=" .. url_encode(tostring(id))
  local err = http_post(url, payload, REPORT_TIMEOUT)
  if err then
    os.sleep(2)  -- P0 补丁（可中断）
    err = http_post(url, payload, REPORT_TIMEOUT)
  end
  return err  -- nil = 成功
end

-- poll 成功后冲刷延迟队列: 按入队顺序单发（10s 超时，不做二次重试——
-- 失败留在队列，下轮 poll 再试）。最坏 10×10s 阻塞仅发生在服务器
-- 收连接但全部吞 report 的病态场景。
local function flush_pending()
  local i = 1
  while i <= #pending and not state.stop_flag do
    local p = pending[i]
    local url = opts.url .. "/report?token=" .. url_encode(opts.token)
      .. "&id=" .. url_encode(tostring(p.id))
    local err = http_post(url, p.payload, REPORT_TIMEOUT)
    if not err then
      table.remove(pending, i)
      delete_pending_file(p.id)  -- 送达即删盘（幂等: 重发无副作用）
    else
      i = i + 1
    end
  end
end

-- v0.3.125r5: 大结果分页（借鉴 RemoteOC 分块上报，改为"客户端按需拉取"
-- —— 比 128B 小块上传简单，且只在需要时才有额外流量）:
--   结果 > 64KB → 缓存前 256KB（MAX_RESULT_HELD），回传首块 64KB +
--   meta {rid, total, held, more}；外部驱动用 fetch op 按 offset 续取。
--   单槽缓存: 新的大结果替换旧的；TTL 600s 过期清槽。
--   held < total 时驱动知道结果被截断（4MB 机内存安全优先）。
-- v0.3.126: extra 是工具的结构化附加字段（目前只有 exec 提供
-- {native, stdout, stderr, code, code_trusted, timed_out, streamed}）。
-- 作为**新增**的 payload 字段回传——旧客户端只读 result，不受影响；
-- 新客户端（ssh_relay / remote_server client）据此分离流与真实退出码。
-- 注意：分页（rid/total/held/more）只作用于合并后的 result 字符串，
-- extra 里的 stdout/stderr 是**未分页**的（受 shared.exec 的环形缓冲
-- 上限约束，默认每流 128KB），故只在 result 未超限时附带，避免
-- 双份大字段撑爆 poll 响应。
local function report(id, s, is_err, extra)
  local total = #s
  local meta = nil
  local out = s
  if total > MAX_RESULT then
    local held = math.min(total, MAX_RESULT_HELD)
    state.result_seq = state.result_seq + 1
    local rid = "r" .. state.result_seq
    state.result_cache = {
      rid = rid, text = s:sub(1, held),
      total = total, held = held, ts = now(),
    }
    meta = {rid = rid, total = total, held = held,
            more = held > MAX_RESULT}
    out = s:sub(1, MAX_RESULT)
  end
  local payload = {id = id, ok = not is_err, result = out}
  if meta then
    payload.rid = meta.rid
    payload.total = meta.total
    payload.held = meta.held
    payload.more = meta.more
  end
  -- 结构化字段：只在未分页时附带（见上方注释）。
  -- 再加一道体积闸：stdout+stderr 合计超过 MAX_RESULT 时只带退出码，
  -- 不带两路原文——否则 payload 可能逼近服务器 _read_body 的 512KB 上限
  -- 而被静默丢弃（返回 None → "bad json" → 结果永久 pending）。
  if type(extra) == "table" and not meta then
    local so = extra.stdout or ""
    local se = extra.stderr or ""
    local fits = (#so + #se) <= MAX_RESULT
    if extra.native ~= nil then payload.native = extra.native end
    if fits then
      if extra.stdout ~= nil then payload.stdout = so end
      if extra.stderr ~= nil then payload.stderr = se end
    else
      payload.streams_omitted = #so + #se
    end
    if extra.code ~= nil then payload.code = extra.code end
    if extra.code_trusted ~= nil then payload.code_trusted = extra.code_trusted end
    if extra.timed_out ~= nil then payload.timed_out = extra.timed_out end
    if extra.streamed ~= nil then payload.streamed = extra.streamed end
  end
  local ok_e, payload_enc = pcall(json.encode, payload)
  if not ok_e then
    state.report_errors = state.report_errors + 1
    state.last_err = "report encode failed: " .. tostring(payload_enc)
    return
  end
  local err = send_report(id, payload_enc)
  if not err then return end
  -- 入延迟队列; 超上限（条数/总字节）淘汰最旧（盘上同步删）
  pending[#pending + 1] = {id = id, payload = payload_enc}
  persist_to_disk(id, payload_enc)
  local pbytes = 0
  for _, p in ipairs(pending) do pbytes = pbytes + #p.payload end
  while #pending > MAX_PENDING or pbytes > MAX_PENDING_BYTES do
    local ev = table.remove(pending, 1)
    delete_pending_file(ev.id)
    pbytes = 0
    for _, p in ipairs(pending) do pbytes = pbytes + #p.payload end
  end
  state.report_errors = state.report_errors + 1
  state.last_err = "report failed (queued, " .. #pending
    .. " pending): " .. tostring(err)
end

-- ── 守护循环 ────────────────────────────────────────────────────

local function loop()
  while not state.stop_flag do
    if interrupt.poll() then interrupt.clear() end
    local url = opts.url .. "/poll?token=" .. url_encode(opts.token)
    local body, err = http_get(url)
    if body then
      state.backoff = BACKOFF_BASE
      state.polls = state.polls + 1
      -- v0.3.125r3: poll 成功 = 服务器可达，先冲刷延迟 report 队列
      flush_pending()
      local ok_j, cmd = pcall(json.decode, body)
      if not ok_j or type(cmd) ~= "table" or type(cmd.op) ~= "string" then
        state.errors = state.errors + 1
        state.last_err = "bad poll body: " .. tostring(tostring(body):sub(1, 120))
      elseif cmd.op == "noop" then
        -- 无事发生（服务器 hold 期满后空回）
      else
        state.cmds = state.cmds + 1
        state.last_op = cmd.op
        local s, is_err, meta = execute_op(cmd)
        state.last_ok = not is_err
        report(cmd.id, s, is_err, meta)
      end
    else
      state.errors = state.errors + 1
      state.last_err = tostring(err)
      if state.errors == 1 or state.errors % 10 == 0 then
        print("[remote] poll error: " .. tostring(err)
          .. "（" .. state.errors .. " 次，退避 " .. state.backoff .. "s）")
      end
      local sleep_s = state.backoff
      state.backoff = math.min(state.backoff * 2, BACKOFF_CAP)
      -- 可打断退避睡眠
      for _ = 1, math.ceil(sleep_s / 0.5) do
        if state.stop_flag then break end
        os.sleep(0.5)
      end
    end
  end
  state.running = false
  state.thread = nil
  print("[remote] stopped")
end

-- ── 对外接口 ────────────────────────────────────────────────────

-- start({url=, token=, deps={json=, load_config=}}) → ok, err
local function start(o)
  if state.running then return false, "already running" end
  if type(o) ~= "table" or type(o.url) ~= "string" or o.url == "" then
    return false, "url required"
  end
  if type(o.token) ~= "string" or o.token == "" then
    return false, "token required"
  end
  local ok_t, thread = pcall(require, "thread")
  if not ok_t or type(thread) ~= "table" or type(thread.create) ~= "function" then
    return false, "no thread library (headless/test env)"
  end
  opts = {
    url = o.url:gsub("/+$", ""),
    token = o.token,
    deps = o.deps or {json = json},
    -- v0.3.125r3: 崩溃持久化目录（data_dir/remote_pending）——未提供或
    -- 不可用时静默禁用（回载函数会置 nil）
    pending_dir = (type(o.data_dir) == "string" and o.data_dir ~= "")
      and (o.data_dir .. "/remote_pending") or nil,
  }
  if opts.pending_dir then
    load_pending_from_disk()
  end
  state.stop_flag = false
  state.running = true
  state.thread = thread.create(loop)
  print("[remote] started → " .. tostring(opts.url))
  return true, nil
end

local function stop()
  if not state.running then return false, "not running" end
  state.stop_flag = true
  -- 线程在当前 poll（≤30s）结束后自行退出并打印 stopped
  return true, nil
end

-- v0.3.125r4: /exit 安全网（2026-09-05 r3 真机实证）: 守护 active 时
-- 直接 /exit——进程退出把守护线程杀在半途 poll，PipedCommand 从未
-- close() → 孤儿 wget + ocvm 主循环在坏管道上自旋（97% CPU 用户态，
-- wchan=0）+ shell 彻底冻结（/exit 后无提示符、按键无回显）。
-- stop() 只设标志（等当前 ≤30s poll 自然结束才退出——/exit 等不起）;
-- shutdown() 额外: 立即 close 活动 handle（wget 被 SIGKILL、管道 EOF、
-- 读迭代器解阻塞）+ 有界等待守护线程真正退出后再让调用方继续。
-- timeout_s 内线程未退出（如正执行长命令）则放弃等待直接返回——
-- /exit 的提示性优先于完美回收（罕见窗口残留旧风险，文档已注）。
local function shutdown(timeout_s)
  if not state.running then return false, "not running" end
  state.stop_flag = true
  local h = state.active_handle
  state.active_handle = nil
  if h then
    pcall(function() h:close() end)
  end
  local ok_t, thread = pcall(require, "thread")
  local th = state.thread
  if ok_t and type(thread) == "table" and thread.waitForAll and th then
    pcall(thread.waitForAll, {th}, timeout_s or 3)
  end
  return true, nil
end

local function is_running()
  return state.running
end

local function status()
  return {
    running = state.running,
    polls = state.polls,
    cmds = state.cmds,
    errors = state.errors,
    report_errors = state.report_errors,
    pending = #pending,
    last_op = state.last_op,
    last_ok = state.last_ok,
    last_err = state.last_err,
    url = opts and opts.url or nil,
  }
end

return {
  start = start,
  stop = stop,
  -- 独立守护用：强制同步读（见 READ_MODE 注释）。
  set_read_mode = function(mode)
    if mode == "sync" or mode == "guarded" then READ_MODE = mode return true end
    return false, "mode must be 'sync' or 'guarded'"
  end,
  shutdown = shutdown,
  is_running = is_running,
  status = status,
  -- 测试钩子（_TEST_MODE 才暴露）
  _internal = _TEST_MODE and {
    execute_op = execute_op,
    sh_quote = sh_quote,
    -- v0.3.125r5: report 测试钩子 + URL 注入（mock internet 只对特定
    -- URL 应答；测试环境 start() 走不到真实配置）
    report = report,
    set_url_token = function(u, t)
      opts = opts or {}
      opts.url = u:gsub("/+$", "")
      opts.token = t
    end,
    -- v0.3.125r4: shutdown 测试用（状态表引用——只读检查+合成状态注入）
    _state = state,
    -- v0.3.125r6: 看门狗 cap 计算 + 错误清洗（纯函数单测）
    watchdog_cap = watchdog_cap,
    clean_err = clean_err,
    _persist = {
      safe_name = safe_name,
      persist_to_disk = persist_to_disk,
      delete_pending_file = delete_pending_file,
      load_pending_from_disk = load_pending_from_disk,
      set_pending_dir = function(d) opts = opts or {}; opts.pending_dir = d end,
      get_pending = function() return pending end,
      clear_pending = function() pending = {} end,
    },
  } or nil,
}
end

-- shared.clock (embedded)
__preload["shared.clock"] = function()
-- ═══════════════════════════════════════════════════════════════
-- ocremote.clock — 墙钟辅助
--
-- 为什么单独成模块（2026-11-24 内聚审计）：
--   `computer.uptime()` 的包装此前散落在 remote_host.lua /
--   remote_client.lua / src/agent/patch.lua 三处，各自 pcall 兜底，
--   且**回退链不一致**（agent 有 realTime 回退，ocremote 没有）。
--
-- 硬规则（docs/REMOTE_PROTOCOL.md §8 实证坑清单）：
--   所有 deadline 必须用**墙钟**，**绝不可用 os.clock()** ——
--   它是 CPU 时间。等回复时线程挂起、CPU 时间不走 → deadline
--   永不触发 → 探测线程永久挂起（c110 事故：机器人没电，主控侧
--   探测线程挂死到世界重载）。
--
-- 回退链（与 src/agent/patch.lua 逐字一致，勿分叉）：
--   computer.uptime()  → 游戏世界墙钟（Machine.upTime，世界暂停不走）
--   computer.realTime() → GTNH 新增真实墙钟（世界暂停也走）
--   os.clock()          → CPU 时间（仅测试环境兜底）
--
-- 部署形态：由 scripts/build_ocremote.py 内联进单文件产物。
-- ═══════════════════════════════════════════════════════════════

local M = {}

local NOW = nil

local function resolve_now()
  local ok_c, comp = pcall(require, "computer")
  if ok_c and comp and comp.uptime then
    return function() return comp.uptime() end
  end
  if ok_c and comp and comp.realTime then
    return function() return comp.realTime() end
  end
  return os.clock
end

-- 墙钟秒数（浮点）。首次调用时解析一次并缓存。
function M.now()
  if not NOW then NOW = resolve_now() end
  return NOW()
end

-- 是否已过 deadline（now() >= deadline）
function M.expired(deadline)
  return M.now() >= deadline
end

-- 剩余秒数（可为负）
function M.remaining(deadline)
  return deadline - M.now()
end

return M
end

-- ═══════════════════════════════════════════════════════════════
-- 启动器：解析参数 → 起守护 → 常驻
--
-- 为什么用 os.pullEventRaw 而不是 os.sleep 循环：
--   os.sleep 会周期性唤醒（每次都是一个 timer 事件），CPU 占用虽低但
--   不如 pullEventRaw 干净。pullEventRaw 阻塞到有事件才醒，且**不吞**
--   Ctrl+C（pullEvent 会吞），所以用户仍能中断。
--
-- 为什么必须常驻：
--   remote.start() 只起一个 thread，主脚本一 return 整个进程就结束，
--   线程随之消失。真机实测：agent /exit 后远控立即断。
-- ═══════════════════════════════════════════════════════════════

-- 参数来源：OpenOS 的 bin/lua.lua:23 是 `pcall(script, table.unpack(args, 2))`
-- —— 参数作为**变参**传入，不是全局 arg 表（标准 Lua 才有 arg）。
--
-- 坑（真机实测 2026-12-04）：shell.parse（lib/shell.lua:110-135）会把
-- 所有 `--xxx` 形式当选项吃掉，`--url X` 和 `--url=X` 都拿不到值：
--   lua remote.lua --url=HELLO --token=WORLD   -> vararg 0 个
--   lua remote.lua --url HELLO --token WORLD   -> vararg 2 个（HELLO WORLD，
--                                                 但 --url 变成 options.url=true）
-- 只有 `--` 分隔符或纯位置参数能拿到：
--   lua remote.lua -- --url=HELLO --token=WORLD  -> 2 个完整参数
-- 所以这里用**纯位置参数**：url 在前，token 在后。
local ARGV = {n = select("#", ...), ...}
if #ARGV == 0 and type(arg) == "table" then ARGV = arg end
local args, opts = {}, {}
do
  for i = 1, #ARGV do
    local a = tostring(ARGV[i])
    if a == "--help" or a == "-h" then
      print("用法: lua remote.lua <url> <token>")
      print("")
      print("  url    控制服务器地址（不带尾部 /）")
      print("  token  共享 token")
      print("")
      print("也可以把配置写进 /home/remote_config.txt（两行: url / token），")
      print("然后直接 lua remote.lua 启动。")
      print("")
      print("注意: 不要用 --url/--token 形式 —— OpenOS 的 shell.parse 会把")
      print("      它们当选项吃掉，脚本收不到值。")
      return
    else
      args[#args + 1] = a
    end
  end
  opts.url = args[1]
  opts.token = args[2]
end

-- 配置文件回退：/home/remote_config.txt 两行（url、token）
if not (opts.url and opts.token) then
  local f = io.open("/home/remote_config.txt", "r")
  if f then
    local u = f:read("*l")
    local t = f:read("*l")
    f:close()
    if u and u ~= "" then opts.url = opts.url or u end
    if t and t ~= "" then opts.token = opts.token or t end
  end
end

if not (opts.url and opts.token) then
  print("错误: 缺少 url 或 token")
  print("用法: lua remote.lua <url> <token>")
  print("或写 /home/remote_config.txt（第一行 url，第二行 token）")
  return
end

-- 强制 read_guarded 走同步路径。
--
-- 为什么：read_guarded（remote.lua:167）用 thread.create 起读线程 +
-- wait_thread 轮询。这在 agent 里没问题（主线程在 TUI 事件循环里让出），
-- 但独立守护的主线程阻塞在 event.pull 上时，子线程拿不到调度 ——
-- 真机实测：守护启动了、relay 却零 poll。
--
-- read_sync（remote.lua:119）是纯同步读，每 chunk os.sleep(0.02) 让出，
-- 在单线程守护里反而更可靠。
local remote = require("agent.remote")
if type(remote.set_read_mode) == "function" then
  remote.set_read_mode("sync")
end

local ok, err = remote.start({url = opts.url, token = opts.token})
if not ok then
  print("启动失败: " .. tostring(err))
  return
end

print("[remote] 守护已启动 -> " .. opts.url)
print("[remote] Ctrl+C 停止")

-- 常驻：阻塞等事件，不吞 Ctrl+C。
--
-- 坑（真机实测 2026-12-04）：`os.pullEventRaw` 是 CC: Tweaked 的 API，
-- OpenOS 没有 —— 调用得到 "attempt to call a nil value"，pcall 捕获后
-- 被误判成中断，守护立即退出。OpenOS 对应的是 `event.pull`（lib/event.lua:119）。
--
-- 用 event.pull 而不是 os.sleep 循环：pull 阻塞到有事件才醒，不空转。
local event = require("event")
while true do
  local ok_ev, ev = pcall(event.pull)
  if not ok_ev then
    print("")
    print("[remote] 事件循环异常: " .. tostring(ev))
    pcall(remote.shutdown, 3)
    print("[remote] 已停止")
    return
  end
  if ev == "interrupted" then
    print("")
    print("[remote] 收到中断，正在停止...")
    pcall(remote.shutdown, 3)
    print("[remote] 已停止")
    return
  end
end
