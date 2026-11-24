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
SERVER_SCRIPT = """local ok, err = pcall(dofile, "/host.lua")
if not ok then print("HOST_FAIL:" .. tostring(err)) end
"""

# 实例 B：扫描（验证移植后的结构化字段）
CLIENT_SCRIPT = """package.path = "/?.lua;" .. package.path
local discover = dofile("/discover.lua")
local hosts, err = discover.scan({ timeout = 4 })
if not hosts then print("SCAN_FAIL:" .. tostring(err)) return end
print("FOUND:" .. #hosts)
-- seq 递增：连续扫描都应成功（验证 pingid 校验不误伤）
local again = discover.scan({ timeout = 3 })
print("RESCAN:" .. (again and #again or -1))
for _, h in ipairs(hosts) do
  print("HOST:" .. h.addr)
  print("  name=" .. tostring(h.name))
  print("  type=" .. tostring(h.type))
  print("  port=" .. tostring(h.port))
  print("  ver=" .. tostring(h.ver))
  print("  mem=" .. tostring(h.mem))
end

-- 类型过滤：ocvm 无 robot 组件，应识别为 computer
local comps = discover.scan({ timeout = 3, type = "computer" })
print("FILTER_COMPUTER:" .. (comps and #comps or -1))
local robots = discover.scan({ timeout = 3, type = "robot" })
print("FILTER_ROBOT:" .. (robots and #robots or -1))

"""


def fresh_instance(src_env, dst_env):
    """复制实例，并让**通信相关组件**（modem/screen/keyboard）重新生成地址。

    为什么必须做（2026-11-24 实测）：ocvm 的 Component::initialize
    (component.cpp:29-35) 在配置里 address 为空时会把随机生成的地址**写回
    配置树**，退出时持久化到实例的 client.cfg。于是从同一模板复制出的实例
    会继承**相同的组件地址**（实测所有实例的 modem 都是
    f37423ab-8c3d-359f-a0e6-a0ef8820a351）。

    地址相同会让「过滤自己发的包」（对齐上游 WakeMessageAware.scala:36）
    误伤 —— 实例 A 把实例 B 的广播当成自己的包滤掉，主机发现直接失效。

    ★ 只清 modem/screen/keyboard，**绝不清 filesystem**：
      filesystem 的地址就是它在实例目录下的**子目录名**，清了之后 ocvm 会
      新建一个空盘，找不到 OpenOS → 退回只读 loot（实测表现为
      "Note: Your home directory is readonly"，且 /home 下写不了文件）。
      data 文件（boot 地址）同理不能动。
    """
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
        fresh_instance("tmp_dev", name)

    # 部署文件
    hdd_a = find_hdd("tmp_discA")
    hdd_b = find_hdd("tmp_discB")
    shutil.copy(os.path.join(REPO, "dist/host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "modem/client/discover.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "modem/client/client.lua"), hdd_b)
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
