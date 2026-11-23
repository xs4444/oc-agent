#!/usr/bin/env python3
"""
ocvm_hw_test.py — 在 ocvm 双实例上验证结构化硬件 API（hw op）。

布局：
  实例 A = 被控机（跑新版 remote_host.lua，支持 hw op）
  实例 B = 主控机（用 remote_client 的 h:hw() 调 A 的组件）

测试项：
  1. h:hw("computer", "address")        → 拿 A 的 computer 地址
  2. h:hw("computer", "freeMemory")     → 拿 A 的可用内存
  3. h:hw("", "address")                → 简写 target（robot 不存在时回退）
  4. 错误路径：h:hw("nonexistent", "x") → 应返回 ok=false

用法:
    python3 tools/ocvm_hw_test.py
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

local hosts = discover.scan({ timeout = 4 })
if not hosts or #hosts == 0 then print("NO_HOST") return end
local addr = hosts[1].addr
print("TARGET:" .. addr)

local h, err = remote.connect(addr, { probe_timeout = 5 })
if not h then print("CONNECT_FAIL:" .. tostring(err)) return end
print("CONNECTED")

-- T1: computer.address
local r1 = h:hw("computer", "getArchitecture")
print("T1 ok=" .. tostring(r1.ok) .. " result=" .. tostring(r1.result))

-- T2: computer.freeMemory
local r2 = h:hw("computer", "totalMemory")
print("T2 ok=" .. tostring(r2.ok) .. " result=" .. tostring(r2.result))

-- T3: 简写 target（空串 → 找 robot，没有则报错）
local r3 = h:hw("", "forward")
print("T3 ok=" .. tostring(r3.ok) .. " err=" .. tostring(r3.err))

-- T4: 错误路径
local r4 = h:hw("nonexistent_component", "foo")
print("T4 ok=" .. tostring(r4.ok) .. " err=" .. tostring(r4.err))

-- T5: 带参数调用（computer.beep 需要两个数字参数）
local r5 = h:hw("computer", "beep", 440, 0.1)
print("T5 ok=" .. tostring(r5.ok) .. " result=" .. tostring(r5.result))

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
    for name in ("tmp_hwA", "tmp_hwB"):
        p = os.path.join(VM_DIR, name)
        if os.path.isdir(p):
            shutil.rmtree(p)
        shutil.copytree(os.path.join(VM_DIR, "tmp_dev"), p)

    hdd_a = find_hdd("tmp_hwA")
    hdd_b = find_hdd("tmp_hwB")
    shutil.copy(os.path.join(REPO, "remote_debug/remote_host.lua"), hdd_a)
    for f in ("remote_client.lua", "discover.lua"):
        shutil.copy(os.path.join(REPO, "remote_client", f), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_b, "hwtest.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_hwA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True); a.kill(); return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)
    print("A:", a.text()[-300:], flush=True)

    print("=== 启动 B（测试）===", flush=True)
    b = Ocvm("tmp_hwB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True); a.kill(); b.kill(); return 1
    print("B BOOT OK", flush=True)
    b.send("lua /hwtest.lua")
    b.pump(20)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-2000:], flush=True)

    t = b.text()
    checks = {
        "T1": "T1 ok=true" in t,
        "T2": "T2 ok=true" in t,
        "T3": "T3 ok=false" in t,   # 无 robot 组件，应报错
        "T4": "T4 ok=false" in t,
        "T5": "T5 ok=true" in t,
        "DONE": "ALL_DONE" in t,
    }
    print("\n=== 检查项 ===", flush=True)
    for k, v in checks.items():
        print(f"  {k}: {'PASS' if v else 'FAIL'}", flush=True)
    ok = all(checks.values())
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill(); b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
