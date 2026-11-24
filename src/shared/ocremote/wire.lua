-- ═══════════════════════════════════════════════════════════════
-- ocremote.wire — ocremote 协议的线上格式原语（转义 + 信封切分）
--
-- 为什么单独成模块（2026-11-24 内聚审计）：
--   同一份 escape/unescape/split_envelope/split_first 此前在
--   remote_debug/remote_host.lua 与 remote_client/remote_client.lua
--   里**逐字重复**（只有函数名前缀不同：escape vs v6_escape）。
--   协议原语必须两端严格一致 —— 任何一侧单独改动都会造成静默的
--   解析错位（这类 bug 极难定位，因为帧看起来"正常"）。
--
-- 部署形态（重要）：
--   机器人/游戏机上的 ocremote 是**单文件**（remote_host.lua /
--   remote_client.lua），不能 require 外部模块（机器人的
--   package.path 缺 ./lib/?.lua，HANDOFF.md 有记录）。
--   故本模块由 scripts/build_ocremote.lua **内联**进单文件产物；
--   源码里 require("ocremote.wire")，构建后变成内联代码。
--
-- 转义规则（与 v5.2 write 一致，勿改）：
--   先 \\ 后 \|  —— 顺序要紧。反过来的话 "\\|" 会被误判为
--   "转义的反斜杠 + 分隔符"。
-- ═══════════════════════════════════════════════════════════════

local M = {}

-- 转义：\ → \\，| → \|
-- 用于把任意字符串安全放进 v6 信封的 payload 段。
function M.escape(s)
  return (s:gsub("\\", "\\\\"):gsub("|", "\\|"))
end

-- 反转义：\| → |，\\ → \
-- 用 \001 做中间占位，避免 "\\|" 被二次解释。
function M.unescape(s)
  return (s:gsub("\\|", "\001"):gsub("\\\\", "\\"):gsub("\001", "|"))
end

-- 信封切分：前 3 个未转义 '|' 为 v6|id|op，其余全部 = payload
-- （payload 内可含转义 '|' —— exec 管道 / write_chunk 内容）
-- 返回 {magic, id, op, payload}
function M.split_envelope(s)
  local parts, cur = {}, {}
  local i, n, splits = 1, #s, 0
  while i <= n do
    local ch = s:sub(i, i)
    if ch == "\\" and i < n and s:sub(i + 1, i + 1) == "|" then
      cur[#cur + 1] = ch
      cur[#cur + 1] = s:sub(i + 1, i + 1)
      i = i + 2
    elseif ch == "|" and splits < 3 then
      parts[#parts + 1] = table.concat(cur)
      cur = {}
      splits = splits + 1
      i = i + 1
    else
      cur[#cur + 1] = ch
      i = i + 1
    end
  end
  parts[#parts + 1] = table.concat(cur)
  return parts
end

-- 切第一个未转义 '|' → (a, b|nil)
-- 用于 payload 内部再分段（write: path|size；write_chunk: seq|data；
-- hw: target|method|args；exec_done: code=1|reason）。
function M.split_first(s)
  local i, n = 1, #s
  while i <= n do
    local ch = s:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif ch == "|" then
      return s:sub(1, i - 1), s:sub(i + 1)
    else
      i = i + 1
    end
  end
  return s, nil
end

-- 解析一帧 v6 回复 → {id, op, status, payload} | nil
-- 帧形如 v6|<id>|<op>|<status>|<payload...>
-- status 缺省为 "ok"（兼容 v6|id|pong 这种无 status 的短帧）。
function M.parse_frame(data)
  if type(data) ~= "string" or data:sub(1, 3) ~= "v6|" then
    return nil
  end
  local parts = M.split_envelope(data)
  if parts[1] ~= "v6" then
    return nil
  end
  local rest = parts[4] or ""
  local status, payload = M.split_first(rest)
  return {
    id = tonumber(parts[2]) or parts[2],
    op = parts[3] or "",
    status = status or "ok",
    payload = payload or "",
  }
end

return M
