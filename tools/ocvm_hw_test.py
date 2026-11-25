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

SERVER_SCRIPT = """local ok, err = pcall(dofile, "/host.lua")
if not ok then print("HOST_FAIL:" .. tostring(err)) end
"""

CLIENT_SCRIPT = """package.path = "/?.lua;" .. package.path
local remote = dofile("/client.lua")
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

-- T6: hw_list（复用 OC 官方 component.methods + component.doc）
local r6 = h:hw_list("computer")
print("T6 ok=" .. tostring(r6.ok) .. " count=" .. tostring(r6.count))
if r6.ok and r6.methods then
  local names = {}
  for i = 1, math.min(5, #r6.methods) do
    names[#names + 1] = r6.methods[i].name
  end
  print("T6 methods=" .. table.concat(names, ","))
  -- 验证 doc 非空（component.doc 有返回）
  local with_doc = 0
  for _, m in ipairs(r6.methods) do
    if m.doc and m.doc ~= "" then with_doc = with_doc + 1 end
  end
  print("T6 with_doc=" .. with_doc)
end

-- T7: hw_doc（单方法文档）
local r7 = h:hw_doc("computer", "getArchitecture")
print("T7 ok=" .. tostring(r7.ok) .. " doc_len=" .. tostring(r7.result and #tostring(r7.result) or 0))

-- T8: info 含 arch / robot 字段
local r8 = h:info()
print("T8 ok=" .. tostring(r8.ok))
if r8.ok and r8.info then
  local arch = tostring(r8.info):match("arch=([^|]*)")
  local robot = tostring(r8.info):match("robot=([^|]*)")
  print("T8 arch=" .. tostring(arch) .. " robot=" .. tostring(robot))
end

h:close()
print("ALL_DONE")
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
    for name in ("tmp_hwA", "tmp_hwB"):
        fresh_instance("tmp_dev", name)

    hdd_a = find_hdd("tmp_hwA")
    hdd_b = find_hdd("tmp_hwB")
    shutil.copy(os.path.join(REPO, "dist/host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "dist/client.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "modem/client/discover.lua"), hdd_b)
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
    print("A_FULL:", a.text()[-3000:], flush=True)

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
