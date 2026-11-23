#!/usr/bin/env python3
"""
ocvm_concurrent_test.py — 验证并发 exec 的真实行为。

背景（2026-11-24 ocvm 实测）：
  - 4 路并发 `shell.execute("sleep 1")` 总耗时 1.10s（不是 4s）→ 真并发
  - `MAX_EXECS=4` 限制并发槽位，第 5 个应被拒
  - `thread.kill()` 不杀子进程（已由 ocvm_cancel_test.py 覆盖）

本测试验证：
  T1 4 路并发真的并行（总耗时 ≈ 单任务耗时，不是 4 倍）
  T2 第 5 个并发被拒（busy）
  T3 并发完成后槽位释放（能再跑）

用法:
    python3 tools/ocvm_concurrent_test.py
"""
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
import fcntl

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VM_DIR = os.path.expanduser(os.environ.get("OCVM_DIR", "~/oc-test/ocvm"))
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]")

SERVER_SCRIPT = """local ok, err = pcall(dofile, "/remote_host.lua")
if not ok then print("HOST_FAIL:" .. tostring(err)) end
"""

CLIENT_SCRIPT = """package.path = "/?.lua;" .. package.path
local remote = dofile("/remote_client.lua")
local discover = dofile("/discover.lua")
local event = require("event")
local computer = require("computer")

local hosts = discover.scan({ timeout = 4 })
if not hosts or #hosts == 0 then print("NO_HOST") return end
local h = remote.connect(hosts[1].addr, { probe_timeout = 5 })
if not h then print("CONNECT_FAIL") return end
print("CONNECTED")

-- T1: 4 路并发，每个 sleep 2
local t0 = computer.uptime()
local ids = {}
for i = 1, 4 do
  local id = remote._v6.next_id(h)
  remote._v6.send(h, string.format("v6|%d|exec|%s", id, remote._v6.escape("sleep 2")))
  ids[i] = id
end

-- 等全部完成（收集 exec_done）
local done = 0
local deadline = computer.uptime() + 30
while done < 4 and computer.uptime() < deadline do
  local ev = table.pack(event.pull(0.5, "modem_message"))
  if ev.n > 0 and type(ev[6]) == "string" then
    if ev[6]:find("exec_done") then done = done + 1 end
  end
end
local elapsed = computer.uptime() - t0
print(string.format("T1_ELAPSED:%.2f done=%d", elapsed, done))

-- T2: 立刻发 5 个，看第 5 个是否 busy
local busy = false
local ids2 = {}
for i = 1, 5 do
  local id = remote._v6.next_id(h)
  remote._v6.send(h, string.format("v6|%d|exec|%s", id, remote._v6.escape("sleep 10")))
  ids2[i] = id
  event.pull(0.2)
end
deadline = computer.uptime() + 5
while computer.uptime() < deadline do
  local ev = table.pack(event.pull(0.5, "modem_message"))
  if ev.n > 0 and type(ev[6]) == "string" and ev[6]:find("busy") then
    busy = true
    print("T2_BUSY:" .. ev[6])
  end
end
print("T2_BUSY_SEEN:" .. tostring(busy))

-- 清理
for i = 1, 4 do h:cancel(ids2[i]) event.pull(0.2) end
event.pull(2)

-- T3: 槽位释放后能再跑
local r3 = h:exec("echo AFTER_CLEAN")
print("T3:" .. tostring(r3.ok) .. " out=" .. tostring(r3.out and r3.out:gsub("%s+$", "")))

h:close()
print("ALL_DONE")
"""


def find_hdd(env_name):
    base = os.path.join(VM_DIR, env_name)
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
    for name in ("tmp_ccA", "tmp_ccB"):
        p = os.path.join(VM_DIR, name)
        if os.path.isdir(p):
            shutil.rmtree(p)
        shutil.copytree(os.path.join(VM_DIR, "tmp_dev"), p)

    hdd_a = find_hdd("tmp_ccA")
    hdd_b = find_hdd("tmp_ccB")
    shutil.copy(os.path.join(REPO, "remote_debug/remote_host.lua"), hdd_a)
    for f in ("remote_client.lua", "discover.lua"):
        shutil.copy(os.path.join(REPO, "remote_client", f), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_b, "cctest.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_ccA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True); a.kill(); return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)

    print("=== 启动 B（测试）===", flush=True)
    b = Ocvm("tmp_ccB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True); a.kill(); b.kill(); return 1
    print("B BOOT OK", flush=True)
    b.send("lua /cctest.lua")
    b.pump(45)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-1800:], flush=True)

    t = b.text()
    m = re.search(r"T1_ELAPSED:([\d.]+) done=(\d+)", t)
    elapsed = float(m.group(1)) if m else None
    done = int(m.group(2)) if m else 0

    checks = {}
    # T1: 4 个 sleep 2 并发，总耗时应在 2-5s（不是 8s+）
    checks["T1 真并发（总耗时 < 5s）"] = elapsed is not None and elapsed < 5.0
    checks["T1 全部完成（4/4）"] = done == 4
    checks["T2 第 5 个被拒（busy）"] = "T2_BUSY_SEEN:true" in t
    checks["T3 槽位释放后可再跑"] = "T3:true out=AFTER_CLEAN" in t
    checks["DONE"] = "ALL_DONE" in t

    print("\n=== 检查项 ===", flush=True)
    if elapsed is not None:
        print(f"  4 路并发 sleep 2 总耗时: {elapsed:.2f}s", flush=True)
    for k, v in checks.items():
        print(f"  {k}: {'PASS' if v else 'FAIL'}", flush=True)
    ok = all(checks.values())
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill(); b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
