#!/usr/bin/env python3
"""
ocvm_lua_test.py — 验证 ocremote 的新增 `lua` op（同进程脚本执行）。

背景（2026-11-24）
──────────────────
agent 侧早有 `lua` op（src/agent/remote.lua:382），ocremote 却没有 ——
同一项目能力倒退。而 `exec` **不能替代**：它走 shell.execute 起子进程，
子进程有独立 Lua VM，拿不到守护进程的组件绑定。

没有它，机器人操作只能一次一个 op（每次 modem 往返 ~50ms 游戏 tick）：
    h:hw("robot","forward") × 100 = 100 次往返 = 5 秒
有它之后一次往返跑完循环。

本测试验证：
  T1 小脚本单包（≤3800B）返回值回传
  T2 脚本内访问 component（机器人操作前提）
  T3 脚本内循环/局部变量（Code Mode 的核心价值）
  T4 大脚本（>3800B）走分块：lua_start + lua_chunk×N + 空块结束
  T5 运行时错误 → lua_err 含错误消息
  T6 语法错误 → lua_err 含 "load failed"
  T7 大小上限按可用内存动态算（超限脚本被拒，且报错含字节数）
  T8 空脚本 → lua_err
  T9 超长返回值被截断（结果上限同源）
  T10 lua 与 exec 隔离（exec 子进程看不到 lua 设的全局）
  T11 分块传输的超时清理（发 lua 空包但不发 lua_chunk，等 gap timeout）

用法:
    python3 tools/ocvm_lua_test.py
"""
import fcntl
import os
import pty
import re
import select
import shutil
import signal
import struct
import sys
import termios
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VM_DIR = os.path.expanduser(os.environ.get("OCVM_DIR", "~/oc-test/ocvm"))
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]")

SERVER_SCRIPT = """local ok, err = pcall(dofile, "/remote_host.lua")
if not ok then print("HOST_FAIL:" .. tostring(err)) end
"""

CLIENT_SCRIPT = r"""package.path = "/?.lua;" .. package.path
local remote = dofile("/remote_client.lua")
local discover = dofile("/discover.lua")

local hosts = discover.scan({ timeout = 4 })
if not hosts or #hosts == 0 then print("NO_HOST") return end
local h, cerr = remote.connect(hosts[1].addr, { probe_timeout = 5 })
if not h then print("CONNECT_FAIL:" .. tostring(cerr)) return end
print("CONNECTED")

local function chk(tag, cond, detail)
  print(tag .. ":" .. (cond and "PASS" or "FAIL") .. (detail and (" " .. detail) or ""))
end

-- T1: 小脚本单包
local r = h:lua("return 1 + 2")
chk("T1_simple", r.ok and r.result == "3", tostring(r.result or r.err))

-- T2: 访问 component（机器人操作前提）
-- 验证脚本内能访问 component（机器人操作的前提）。
-- 用 "computer" 伪组件：ocvm 的机器没有 cpu/memory 独立组件（真机有），
-- 但 computer 一定在（ocvm_hw_test.py 同样用它）。
r = h:lua([[
  local ok, res = pcall(function()
    return component.computer.totalMemory()
  end)
  if not ok then return "no computer: " .. tostring(res) end
  return "totalMem=" .. tostring(res)
]])
chk("T2_component", r.ok and tostring(r.result):find("totalMem=") ~= nil,
    tostring(r.result or r.err))

-- T3: 循环 + 局部变量
r = h:lua([[
  local n = 0
  for i = 1, 100 do n = n + i end
  return n
]])
chk("T3_loop", r.ok and r.result == "5050", tostring(r.result or r.err))

-- T4: 大脚本走分块（构造 > 3800 字节）
local body = { "local acc = 0" }
for i = 1, 200 do
  body[#body + 1] = string.format(
    "acc = acc + %d  -- padding line %d xxxxxxxxxxxxxxxxxxxxxx", i, i)
end
body[#body + 1] = "return acc"
local big = table.concat(body, "\n")
r = h:lua(big)
-- 1+2+...+200 = 20100
chk("T4_chunked", r.ok and r.result == "20100",
    "len=" .. #big .. " got=" .. tostring(r.result or r.err))

-- T5: 运行时错误
r = h:lua("error('boom from script')")
chk("T5_runtime_err", (not r.ok) and tostring(r.err):find("boom") ~= nil,
    tostring(r.err))

-- T6: 语法错误
r = h:lua("this is not valid lua !!!")
chk("T6_syntax_err", (not r.ok) and tostring(r.err):find("load failed") ~= nil,
    tostring(r.err))

-- T7: 大小上限按可用内存动态算。
-- 4MB 机器上限 = min(free/8, 256KB)。free≈3MB → 上限 256KB。
-- 故构造 300KB 脚本（超 256KB 上限）验证被拒。
-- 注意：300KB / 3800B ≈ 81 块，每块 50ms 间隔 ≈ 4s，可接受。
local huge = "return 1 -- " .. string.rep("x", 300 * 1024)
r = h:lua(huge)
chk("T7_size_limit", (not r.ok) and tostring(r.err):find("too large") ~= nil,
    "ok=" .. tostring(r.ok) .. " err=" .. tostring(r.err):sub(1, 100))

-- T8: 空脚本
r = h:lua("")
chk("T8_empty", not r.ok, tostring(r.err))

-- T9: 超长返回值被截断
r = h:lua("return string.rep('A', 300000)")
chk("T9_truncate", r.ok and tostring(r.result):find("truncated") ~= nil,
    "len=" .. (r.ok and #tostring(r.result) or 0))

-- T10: lua 与 exec 隔离（exec 是子进程，看不到 lua 设的全局）
h:lua("SOME_GLOBAL_XYZ = 12345 return 'set'")
r = h:exec("lua /probe_global.lua")
local seen = tostring(r.out or "")
chk("T10_isolation", r.ok and (seen:find("nil") ~= nil or seen:find("UNSET") ~= nil),
    "exec out=" .. seen:gsub("\n", "|"):sub(1, 40))

-- T11: 分块超时清理（发 lua 空包开个分块会话，然后不管它）
-- 服务端应在 gap timeout 后回 lua_err。这里只验证不会永久占内存：
-- 用 raw 发一个 lua 空包，然后立刻发一个小脚本（不同 id），确认仍能执行。
local raw_send = remote._v6.send
raw_send(h, string.format("v6|%d|lua|", 99001))
os.sleep(0.5)
r = h:lua("return 'after_orphan'")
chk("T11_orphan_ok", r.ok and r.result == "after_orphan", tostring(r.result or r.err))

h:close()
print("ALL_DONE")
"""


def fresh_instance(src_env, dst_env):
    """复制实例，让 modem/screen/keyboard 重新生成地址（避免地址撞车）。"""
    dst = os.path.join(VM_DIR, dst_env)
    if os.path.isdir(dst):
        shutil.rmtree(dst)
    shutil.copytree(os.path.join(VM_DIR, src_env), dst)
    cfg = os.path.join(dst, "client.cfg")
    if not os.path.isfile(cfg):
        return dst
    RESET_TYPES = {"modem", "screen", "keyboard"}
    with open(cfg) as f:
        lines = f.readlines()
    out = []
    for line in lines:
        m = re.match(r'(\s*\{")([a-z_]+)(",)"[0-9a-f-]{36}"(.*)$', line)
        if m and m.group(2) in RESET_TYPES:
            head, ctype, mid, tail = m.groups()
            line = f'{head}{ctype}{mid}nil{tail}'
            if ctype == "keyboard":
                line = re.sub(r',"[0-9a-f-]{36}"', ',nil', line)
        out.append(line)
    with open(cfg, "w") as f:
        f.writelines(out)
    return dst


def find_hdd(env_name):
    """找**启动盘**（含 init.lua 的那个），不是文件最多的那个。

    2026-11-24 实证：tmp_dev 模板里除启动盘外还有别的盘（如 test_comp.lua
    所在的软盘），按"文件数最多"会选错 —— 脚本被拷到非启动盘，OpenOS
    的 /home 看不到，报 "file not found"。
    """
    base = os.path.join(VM_DIR, env_name)
    for name in os.listdir(base):
        p = os.path.join(base, name)
        if os.path.isdir(p) and os.path.isfile(os.path.join(p, "init.lua")):
            return p
    # 回退：文件最多
    best, best_n = None, 0
    for name in os.listdir(base):
        p = os.path.join(base, name)
        if os.path.isdir(p) and len(os.listdir(p)) > best_n:
            best, best_n = p, len(os.listdir(p))
    return best


class Ocvm:
    def __init__(self, env_name):
        self.env = env_name
        self.buf = b""
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(VM_DIR)
            os.execv("./ocvm", ["./ocvm", env_name])
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 160, 0, 0))

    def text(self):
        return ANSI_RE.sub("", self.buf.decode("utf-8", "replace"))

    def pump(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            r, _, _ = select.select([self.fd], [], [], 0.2)
            if not r:
                continue
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                return False
            if not data:
                return False
            self.buf += data
        return True

    def wait_for(self, patterns, timeout=90):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self.pump(0.5):
                return None
            t = self.text()
            for p in patterns:
                if p in t:
                    return t
        return None

    def send(self, text):
        for ch in text:
            os.write(self.fd, ch.encode())
            time.sleep(0.05)
        time.sleep(0.3)
        os.write(self.fd, b"\r")

    def kill(self):
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def main():
    for name in ("tmp_luaA", "tmp_luaB"):
        fresh_instance("tmp_dev", name)

    hdd_a = find_hdd("tmp_luaA")
    hdd_b = find_hdd("tmp_luaB")
    shutil.copy(os.path.join(REPO, "dist/remote_host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "dist/remote_client.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "remote_client/discover.lua"), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_a, "probe_global.lua"), "w") as f:
        f.write('print(tostring(SOME_GLOBAL_XYZ))\n')
    with open(os.path.join(hdd_b, "luatest.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_luaA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True)
        a.kill()
        return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)
    print("A:", a.text()[-200:], flush=True)

    print("=== 启动 B（测试）===", flush=True)
    b = Ocvm("tmp_luaB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True)
        a.kill()
        b.kill()
        return 1
    print("B BOOT OK", flush=True)

    b.send("lua /luatest.lua")
    # T4 传大脚本 + T7 传 400KB 被拒 + T9 300KB 返回，给足时间
    out = b.wait_for(["ALL_DONE"], 240)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-4000:] if out is None else out[-4000:], flush=True)

    a.kill()
    b.kill()

    txt = b.text()
    fails = [ln for ln in txt.splitlines() if ":FAIL" in ln]
    passes = [ln for ln in txt.splitlines() if ":PASS" in ln]
    print("\n=== 汇总 ===", flush=True)
    for ln in passes + fails:
        print("  " + ln.strip(), flush=True)
    ok = "ALL_DONE" in txt and not fails
    print("=== 结果: %s ===" % ("PASS" if ok else "FAIL"), flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
