#!/usr/bin/env python3
"""
ocvm_discover_test.py — 在 ocvm 双实例上验证主机发现（discover.lua）。

布局：
  实例 A = 被控机（跑 remote_host.lua 守护，监听 8100）
  实例 B = 主控机（跑 discover.lua 广播扫描）

用法:
    python3 tools/ocvm_discover_test.py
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

# 实例 A：起守护
SERVER_SCRIPT = """local ok, err = pcall(dofile, "/remote_host.lua")
if not ok then print("HOST_FAIL:" .. tostring(err)) end
"""

# 实例 B：扫描
CLIENT_SCRIPT = """package.path = "/?.lua;" .. package.path
local discover = dofile("/discover.lua")
local hosts, err = discover.scan({ timeout = 4 })
if not hosts then print("SCAN_FAIL:" .. tostring(err)) return end
print("FOUND:" .. #hosts)
for _, h in ipairs(hosts) do
  print("HOST:" .. h.addr .. " status=" .. tostring(h.status))
end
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
    # 准备两个实例
    for name in ("tmp_discA", "tmp_discB"):
        p = os.path.join(VM_DIR, name)
        if os.path.isdir(p):
            shutil.rmtree(p)
        shutil.copytree(os.path.join(VM_DIR, "tmp_dev"), p)

    # 部署文件
    hdd_a = find_hdd("tmp_discA")
    hdd_b = find_hdd("tmp_discB")
    shutil.copy(os.path.join(REPO, "remote_debug/remote_host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "remote_client/discover.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "remote_client/remote_client.lua"), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_b, "scan.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_discA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True); a.kill(); return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)
    print("A:", a.text()[-400:], flush=True)

    print("=== 启动 B（扫描）===", flush=True)
    b = Ocvm("tmp_discB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True); a.kill(); b.kill(); return 1
    print("B BOOT OK", flush=True)
    b.send("lua /scan.lua")
    b.pump(12)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-1200:], flush=True)

    ok = "FOUND:1" in b.text() or "FOUND:2" in b.text()
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill(); b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
