#!/usr/bin/env python3
"""
ocvm_net_test.py — 验证两个 ocvm 实例能否通过 modem 互通。

ocvm 的 modem 走 TCP：第一个实例连不上 127.0.0.1:56000 就自己起 server，
后续实例自动连上。所以两个实例天然组网。

注意：OpenOS 的 `lua` 命令**不支持 -e**，必须写脚本文件再执行。
本脚本通过宿主机直接往实例的 hdd 目录写 .lua 文件。

用法:
    python3 tools/ocvm_net_test.py
"""
import os
import pty
import re
import select
import signal
import struct
import sys
import termios
import time
import fcntl

VM_DIR = os.path.expanduser(os.environ.get("OCVM_DIR", "~/oc-test/ocvm"))
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]")

LISTENER = """local component = require("component")
local event = require("event")
local m = component.modem
m.open(8100)
print("A_LISTENING")
local _, _, from, port, _, msg = event.pull("modem_message")
print("A_GOT:" .. tostring(msg))
"""

SENDER = """local component = require("component")
local m = component.modem
m.broadcast(8100, "HELLO_FROM_B")
print("B_SENT")
"""


def fresh_instance(src_env, dst_env):
    """复制实例并清掉 client.cfg 里持久化的组件地址。

    为什么必须清（2026-11-24 实测）：ocvm 的 Component::initialize
    (component.cpp:29-35) 在配置里 address 为空时会把随机生成的地址**写回
    配置树**，退出时持久化到实例的 client.cfg。于是从同一模板复制出的实例
    会继承**相同的组件地址**（实测所有实例的 modem 都是
    f37423ab-8c3d-359f-a0e6-a0ef8820a351）。

    地址相同会让「过滤自己发的包」（对齐上游 WakeMessageAware.scala:36）
    误伤 —— 实例 A 把实例 B 的广播当成自己的包滤掉，主机发现直接失效。
    """
    dst = os.path.join(VM_DIR, dst_env)
    if os.path.isdir(dst):
        shutil.rmtree(dst)
    shutil.copytree(os.path.join(VM_DIR, src_env), dst)
    cfg = os.path.join(dst, "client.cfg")
    if os.path.isfile(cfg):
        with open(cfg) as f:
            text = f.read()
        # 把 {"type","<guid>",...} 里的 guid 换回 nil
        text = re.sub(r'(\{"[a-z_]+",)"[0-9a-f-]{36}"', r'\1nil', text)
        with open(cfg, "w") as f:
            f.write(text)
    return dst


def find_hdd(env_name):
    """找到实例里装了 OpenOS 的那个盘目录（文件数最多的）。"""
    base = os.path.join(VM_DIR, env_name)
    best, best_n = None, 0
    for name in os.listdir(base):
        p = os.path.join(base, name)
        if not os.path.isdir(p):
            continue
        n = len(os.listdir(p))
        if n > best_n:
            best, best_n = p, n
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
    # 准备两个实例（从已装好的 tmp_dev 复制）
    for name in ("tmp_netA", "tmp_netB"):
        p = os.path.join(VM_DIR, name)
        if os.path.isdir(p):
            os.system(f"rm -rf {p}")
        os.system(f"cp -r {VM_DIR}/tmp_dev {p}")

    # 往各自 hdd 写脚本
    for name, script, fname in (("tmp_netA", LISTENER, "listen.lua"),
                                ("tmp_netB", SENDER, "send.lua")):
        hdd = find_hdd(name)
        with open(os.path.join(hdd, fname), "w") as f:
            f.write(script)
        print(f"{name} hdd={os.path.basename(hdd)} -> {fname}", flush=True)

    print("=== 启动实例 A ===", flush=True)
    a = Ocvm("tmp_netA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True)
        a.kill()
        return 1
    print("A BOOT OK", flush=True)

    a.send("lua /listen.lua")
    a.pump(4)
    print("A:", a.text()[-300:], flush=True)

    print("=== 启动实例 B ===", flush=True)
    b = Ocvm("tmp_netB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True)
        a.kill(); b.kill()
        return 1
    print("B BOOT OK", flush=True)

    b.send("lua /send.lua")
    b.pump(4)
    print("B:", b.text()[-300:], flush=True)

    a.pump(10)
    print("=== A 最终 ===", flush=True)
    print(a.text()[-600:], flush=True)

    ok = "A_GOT:HELLO_FROM_B" in a.text()
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill()
    b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
