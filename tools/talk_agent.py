#!/usr/bin/env python3
"""talk_agent.py — 与运行中的游戏机 agent 对话（注入消息 + 读回回复）。

背景（2026-09-17 真机实证）
────────────────────────────────────────────────────────────
游戏机 agent 的远程通道（tools/remote_server.py 的 lua op）**跑在与 agent
同一个 Lua VM 里** —— 实测 `package.loaded["agent.tui"]` 可达，
`tui.isRunning()` 返回 true。由此获得一条双向对话通道：

  写入：`tui.setInputBuffer(text)` 把文本放进 TUI 输入行
        → `event.push("key_down", address, char, code, ...)` 触发 Enter 提交
  读取：`component.gpu.get(x, y)` 逐格抓屏（含状态栏）
        或读活跃会话文件 `/home/sessions/agent_history_*.jsonl`

为什么不用 `exec`：exec 走 io.popen 起**新 shell 子进程**，与 agent 进程
无关；`lua` op 才是同进程上下文（这是本项目反复踩过的机器/进程混淆）。

★ GTNH fork 陷阱：`gpu.get` 是 **callable table** 而非 function，
  `type(gpu.get) == "function"` 判定会失败 —— 必须直接 pcall 调用。

用法
────
  # 看 agent 当前状态（不打扰它）
  python3 tools/talk_agent.py status

  # 抓屏（默认底部若干行 = 状态栏/输入行；--lines N 抓全部有内容行）
  python3 tools/talk_agent.py screen
  python3 tools/talk_agent.py screen --lines 12

  # 发一条消息并等回复（会真的触发 LLM 请求，消耗 token）
  python3 tools/talk_agent.py say "你好，请报告你的磁盘与 beemaster 状态"

  # 只注入不等待（长任务用，之后用 tail 轮询）
  python3 tools/talk_agent.py say "..." --no-wait

  # 读活跃会话尾部（不触发 LLM，最省）
  python3 tools/talk_agent.py tail
  python3 tools/talk_agent.py tail --bytes 4000

环境变量：OC_REMOTE_BASE（游戏机 agent 控制服务器地址）、token 从
.oc-remote-token 读（可用 --token 覆盖）。
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REMOTE_SERVER = ROOT / "tools" / "remote_server.py"


def lua_quote(s: str) -> str:
    """把 Python 字符串转成 Lua 字面量。

    ★ 不能用 json.dumps：它把非 ASCII 转成 `\\uXXXX`，而 **Lua 不认 `\\u`**
      （Lua 5.3 只支持 `\\ddd` 十进制、`\\xHH`、以及标准单字符转义）。
      真机实测报错：`missing '{' near '"\\u8'`。
    做法：按 **UTF-8 字节** 逐字节转义 —— 可打印 ASCII 原样保留，
    `"` 与 `\\` 转义，其余（含所有多字节 UTF-8 字节 0x80-0xFF）写成 `\\ddd`。
    Lua 字符串是字节串，故 `\\228\\184\\173` 等与原文 UTF-8 完全等价。
    另防 `\\r`/`\\n`/`\\0`（输入行不支持多行，换行已在上层转空格）。
    """
    out = []
    for b in s.encode("utf-8"):
        if b == 0x22:            # "
            out.append('\\"')
        elif b == 0x5C:          # backslash
            out.append("\\\\")
        elif 32 <= b < 127:      # 可打印 ASCII
            out.append(chr(b))
        else:                    # 控制符与所有多字节 UTF-8 字节
            out.append("\\%d" % b)
    return '"' + "".join(out) + '"'


def _base(args):
    base = args.base or os.environ.get("OC_REMOTE_BASE", "")
    if not base:
        sys.exit("错误: 未提供 --base，也未设置 OC_REMOTE_BASE")
    return base


def _token(args):
    if args.token:
        return args.token
    p = ROOT / ".oc-remote-token"
    if p.exists():
        return p.read_text().strip()
    sys.exit("错误: 未找到 .oc-remote-token，请用 --token 提供")

# ── 在游戏机上执行的 Lua 片段 ────────────────────────────────────────
# 全部通过 remote_server.py 的 lua op 下发（同进程上下文）。

# ★ 活跃会话路径不是 session.current_path()（那返回默认主会话
#   `/home/agent_history.txt`，可能是 0 B）。**活跃会话由
#   `config.last_session` 决定**（`/resume` 后指向 sessions/ 下的 jsonl）。
#   真机实证 2026-09-17：current_path()=/home/agent_history.txt (0 B) 而
#   config.last_session=/home/sessions/agent_history_162903596.4.jsonl (383212 B)。
#   取不到 last_session 时回退"最大的 sessions 文件"。
LUA_ACTIVE_SESSION = r'''
local function active_session()
  local okc, cfgmod = pcall(require, "agent.config")
  local sp
  if okc then
    local okl, cfg = pcall(cfgmod.load)
    if okl and type(cfg) == "table" and type(cfg.last_session) == "string"
       and cfg.last_session ~= "" then
      sp = cfg.last_session
    end
  end
  if sp then
    local f = io.open(sp, "rb")
    if f then f:close(); return sp end
  end
  -- 回退: sessions/ 下最大文件 (活跃会话通常最大)
  local fs = require("filesystem")
  local best, bs = nil, -1
  if fs.exists("/home/sessions") then
    for n in fs.list("/home/sessions") do
      local p = "/home/sessions/" .. n
      local f = io.open(p, "rb")
      if f then local s = f:seek("end"); f:close()
        if s > bs then best, bs = p, s end end
    end
  end
  if best then return best end
  -- 最后回退 current_path()
  local oks, sess = pcall(require, "agent.session")
  if oks and sess.current_path then return sess.current_path() end
  return nil
end
'''

LUA_STATUS = r'''
local out = {}
local tui = require("agent.tui")
local ok, running = pcall(tui.isRunning)
out[#out+1] = "tui.isRunning = " .. tostring(ok and running)
local okb, buf = pcall(tui.debug_input_buffer)
out[#out+1] = "input_buffer = [" .. tostring(buf) .. "]"
''' + LUA_ACTIVE_SESSION + r'''
local cfg = require("agent.config")
out[#out+1] = "writable_base = " .. tostring(cfg.writable_base)
local sp = active_session()
out[#out+1] = "session = " .. tostring(sp)
if sp then
  local f = io.open(sp, "rb")
  if f then local s = f:seek("end"); f:close()
    out[#out+1] = "session_bytes = " .. s end
end
-- 屏幕状态栏（最后两行）
local component = require("component")
local okg, gpu = pcall(function() return component.gpu end)
if okg and gpu then
  local okr, w, h = pcall(function() return gpu.getResolution() end)
  if okr then
    out[#out+1] = "resolution = " .. tostring(w) .. "x" .. tostring(h)
    local function row(y)
      local r = {}
      for x = 1, w do
        local ok2, ch = pcall(function() return gpu.get(x, y) end)
        if not ok2 or ch == nil then ch = " " end
        ch = tostring(ch); if ch == "nil" then ch = " " end
        r[#r+1] = ch
      end
      return (table.concat(r):gsub("%s+$", ""))
    end
    out[#out+1] = "status_bar = |" .. row(h-1):sub(1,120) .. "|"
    out[#out+1] = "input_line = |" .. row(h):sub(1,120) .. "|"
  end
end
return table.concat(out, "\n")
'''

LUA_SCREEN = r'''
local out = {}
local component = require("component")
local gpu = component.gpu
local okr, w, h = pcall(function() return gpu.getResolution() end)
if not okr then return "gpu 不可读" end
local MAXL = tonumber("__LINES__") or 0
local rows = {}
for y = 1, h do
  local r, any = {}, false
  for x = 1, w do
    local ok2, ch = pcall(function() return gpu.get(x, y) end)
    if not ok2 or ch == nil then ch = " " end
    ch = tostring(ch); if ch == "nil" then ch = " " end
    if ch ~= " " then any = true end
    r[#r+1] = ch
  end
  if any then rows[#rows+1] = string.format("%2d|%s", y, (table.concat(r):gsub("%s+$", "")):sub(1,140)) end
end
out[#out+1] = "resolution " .. w .. "x" .. h .. "  非空行 " .. #rows
if MAXL > 0 then
  local start = math.max(1, #rows - MAXL + 1)
  for i = start, #rows do out[#out+1] = rows[i] end
else
  for _, l in ipairs(rows) do out[#out+1] = l end
end
return table.concat(out, "\n")
'''

# 注入: setInputBuffer + push key_down(Enter)。
# Enter 在 tui.lua 里判定 ch == 13。
LUA_SAY = r'''
local tui = require("agent.tui")
local event = require("event")
local computer = require("computer")
local text = __TEXT__
local okr, running = pcall(tui.isRunning)
if not (okr and running) then
  return "ERR: tui 未运行（agent 可能不是 TUI 模式，或未启动）"
end
-- 忙闲检查: 有输入缓冲内容说明上一轮还没提交
tui.setInputBuffer(text)
event.push("key_down", computer.address(), 13, 13, "talk_agent")
return "SENT"
'''

LUA_TAIL = LUA_ACTIVE_SESSION + r'''
local sp = active_session()
if not sp then return "ERR: 取不到活跃会话路径" end
local f = io.open(sp, "rb")
if not f then return "ERR: 打开失败 " .. tostring(sp) end
local s = f:seek("end")
local back = math.min(tonumber("__BYTES__") or 3000, s)
f:seek("set", s - back)
local d = f:read("*a")
f:close()
local lines = {}
for l in d:gmatch("[^\n]+") do lines[#lines+1] = l end
local out = { string.format("%s = %d B; 读末 %d B, %d 行", sp, s, back, #lines) }
local start = math.max(1, #lines - (tonumber("__COUNT__") or 4) + 1)
for i = start, #lines do out[#out+1] = string.format("[%d] %s", i, (lines[i] or ""):sub(1, 400)) end
return table.concat(out, "\n")
'''

# 记下活跃会话字节数 + 消息数, 供轮询判断"回复是否到来"
LUA_MARKER = LUA_ACTIVE_SESSION + r'''
local sp = active_session()
if not sp then return "0\t0" end
local f = io.open(sp, "rb")
if not f then return "0\t0" end
local d = f:read("*a"); f:close()
local n = 0
for _ in d:gmatch("\n") do n = n + 1 end
return tostring(#d) .. "\t" .. tostring(n)
'''


def lua_call(args, code, wait=120, quiet=False):
    """经 remote_server.py client --lua 在游戏机 agent 进程内执行 Lua。"""
    cmd = [
        sys.executable, str(REMOTE_SERVER), "client",
        "--base", _base(args), "--token", _token(args),
        "--lua", code, "--wait", str(wait),
    ]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=wait + 60)
    out = (p.stdout or "") + (p.stderr or "")
    # 剥掉 remote_server 的回显行（"[cmd ...] 已入队..." 等）
    lines = [l for l in out.splitlines()
             if not re.match(r"^\[cmd [0-9a-f]+\]", l)]
    text = "\n".join(lines).strip()
    if not quiet and not text:
        print("(无输出)", file=sys.stderr)
    return text


def cmd_status(args):
    print(lua_call(args, LUA_STATUS))


def cmd_screen(args):
    code = LUA_SCREEN.replace("__LINES__", str(args.lines or 0))
    print(lua_call(args, code))


def cmd_tail(args):
    code = (LUA_TAIL
            .replace("__BYTES__", str(args.bytes))
            .replace("__COUNT__", str(args.count)))
    print(lua_call(args, code))


def _marker(args):
    """返回 (字节数, 消息数)；解析失败返回 (None, None)。"""
    raw = lua_call(args, LUA_MARKER, quiet=True).strip()
    m = re.search(r"(\d+)\s+(\d+)", raw)
    if not m:
        return None, None
    return int(m.group(1)), int(m.group(2))


def cmd_say(args):
    before_b, before_n = (None, None)
    if not args.no_wait:
        before_b, before_n = _marker(args)
        print(f"[注入前] 会话 {before_b} B, {before_n} 条消息")

    code = LUA_SAY.replace("__TEXT__", lua_quote(args.text))
    res = lua_call(args, code)
    print(f"[注入结果] {res}")
    if res.strip() != "SENT":
        return 1

    if args.no_wait:
        print("（--no-wait：之后用 `talk_agent.py tail` 或 `status` 轮询）")
        return 0

    # 轮询: 消息数增长 + 连续两次不再变化 → 视为回复完成
    deadline = time.time() + args.timeout
    last_n, stable = before_n, 0
    while time.time() < deadline:
        time.sleep(args.interval)
        b, n = _marker(args)
        print(f"  ... {b} B, {n} 条消息")
        if n is None:
            continue
        if last_n is not None and n > last_n:
            stable = 0
        elif last_n is not None and n == last_n and n > (before_n or 0):
            stable += 1
            if stable >= args.stable_rounds:
                print(f"[回复完成] 消息数稳定在 {n}")
                break
        last_n = n
    else:
        print(f"[超时] {args.timeout}s 内未见稳定回复（长任务可再跑 tail）")

    print("\n=== 会话尾部 ===")
    tail_args = argparse.Namespace(**{**vars(args), "bytes": 8000, "count": 3})
    cmd_tail(tail_args)
    return 0


def main():
    ap = argparse.ArgumentParser(
        description="与运行中的游戏机 agent 对话（注入 + 读回）")
    ap.add_argument("--base", help="控制服务器地址（或 OC_REMOTE_BASE）")
    ap.add_argument("--token", help="覆盖 .oc-remote-token")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status", help="agent 状态（tui/会话/状态栏），不打扰它")

    sp = sub.add_parser("screen", help="抓屏")
    sp.add_argument("--lines", type=int, default=0, help="只显示末尾 N 个非空行")

    st = sub.add_parser("tail", help="读活跃会话尾部（不触发 LLM）")
    st.add_argument("--bytes", type=int, default=3000)
    st.add_argument("--count", type=int, default=4)

    sy = sub.add_parser("say", help="发一条消息并等回复")
    sy.add_argument("text")
    sy.add_argument("--no-wait", action="store_true", help="只注入不等待")
    sy.add_argument("--timeout", type=int, default=240, help="等待回复上限（秒）")
    sy.add_argument("--interval", type=int, default=8, help="轮询间隔（秒）")
    sy.add_argument("--stable-rounds", type=int, default=2,
                    help="消息数连续 N 轮不变即视为回复完成（默认 2）")

    args = ap.parse_args()
    handlers = {"status": cmd_status, "screen": cmd_screen,
                "tail": cmd_tail, "say": cmd_say}
    sys.exit(handlers[args.cmd](args) or 0)


if __name__ == "__main__":
    main()
