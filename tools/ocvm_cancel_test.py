#!/usr/bin/env python3
"""
ocvm_cancel_test.py — 验证 cancel 真的杀掉 shell 子进程。

背景（2026-11-24 ocvm 实测）：
  `thread.kill()` 只把 Lua 协程标记为 dead，**shell.execute 启动的子进程
  完全不受影响**。实测 `sleep 5`：kill 前进程数 5 → kill 后仍 5 → 6 秒后
  仍 5。后果是 cancel 后 wget/install/sleep 继续吃 CPU 和内存（机器人只有
  1MB），且它们的 stdout 写到已被删除的临时文件。

修复：exec 启动前拍进程快照，cancel 时 close 掉「快照之后新增的」进程。

本测试验证：
  T1 长任务启动后进程数增加
  T2 cancel 后进程数回落到基线
  T3 cancel 后 3 秒内进程数保持低位（子进程没有复活/残留）
  T4 短任务正常完成（不误杀）

用法:
    python3 tools/ocvm_cancel_test.py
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

# 客户端测试：用底层 v6 原语发 exec，拿到 id 后 cancel
CLIENT_SCRIPT = """package.path = "/?.lua;" .. package.path
local remote = dofile("/remote_client.lua")
local discover = dofile("/discover.lua")
local process = require("process")
local event = require("event")
local computer = require("computer")

local function proc_count()
  local n = 0
  for _ in pairs(process.list) do n = n + 1 end
  return n
end

local hosts = discover.scan({ timeout = 4 })
if not hosts or #hosts == 0 then print("NO_HOST") return end
local h, err = remote.connect(hosts[1].addr, { probe_timeout = 5 })
if not h then print("CONNECT_FAIL:" .. tostring(err)) return end
print("CONNECTED")

-- 基线：让对端报一次进程数（用 exec 跑 lua 脚本）
local function remote_proc_count(tag)
  local r = h:exec("lua /count.lua")
  if r.ok then
    local n = r.out and r.out:match("PROCS:(%d+)")
    print(tag .. ":" .. tostring(n))
    return tonumber(n)
  end
  print(tag .. ":ERR " .. tostring(r.err))
  return nil
end

local base = remote_proc_count("BASE")

-- T1: 启动长任务（不等待完成），用底层原语拿 id
local id = remote._v6.next_id(h)
local ok = remote._v6.send(h, string.format("v6|%d|exec|%s", id, remote._v6.escape("sleep 30")))
print("T1_SENT:" .. tostring(ok) .. " id=" .. id)

-- 等 2 秒让子进程起来
local deadline = computer.uptime() + 2
while computer.uptime() < deadline do event.pull(0.3) end

local during = remote_proc_count("DURING")

-- T2: cancel
local c = h:cancel(id)
print("T2_CANCEL:" .. tostring(c.ok) .. " " .. tostring(c.err or c.cancelled))

-- 等 1 秒让清理生效
deadline = computer.uptime() + 1
while computer.uptime() < deadline do event.pull(0.3) end

local after = remote_proc_count("AFTER")

-- T3: 再等 3 秒确认没有残留
deadline = computer.uptime() + 3
while computer.uptime() < deadline do event.pull(0.5) end

local later = remote_proc_count("LATER")

-- T4: 短任务正常完成
local r4 = h:exec("echo SHORT_OK")
print("T4:" .. tostring(r4.ok) .. " out=" .. tostring(r4.out and r4.out:gsub("%s+$", "")))

h:close()
print("ALL_DONE")
"""

# 对端用来报进程数的脚本
COUNT_SCRIPT = """local process = require("process")
local n = 0
for _ in pairs(process.list) do n = n + 1 end
print("PROCS:" .. n)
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
    for name in ("tmp_cxA", "tmp_cxB"):
        fresh_instance("tmp_dev", name)

    hdd_a = find_hdd("tmp_cxA")
    hdd_b = find_hdd("tmp_cxB")
    shutil.copy(os.path.join(REPO, "dist/remote_host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "dist/remote_client.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "remote_client/discover.lua"), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_a, "count.lua"), "w") as f:
        f.write(COUNT_SCRIPT)
    with open(os.path.join(hdd_b, "cxtest.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_cxA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True); a.kill(); return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)
    print("A:", a.text()[-250:], flush=True)

    print("=== 启动 B（测试）===", flush=True)
    b = Ocvm("tmp_cxB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True); a.kill(); b.kill(); return 1
    print("B BOOT OK", flush=True)
    b.send("lua /cxtest.lua")
    b.pump(30)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-2000:], flush=True)

    t = b.text()
    vals = {}
    for tag in ("BASE", "DURING", "AFTER", "LATER"):
        m = re.search(tag + r":(\d+)", t)
        vals[tag] = int(m.group(1)) if m else None
    print("\n=== 进程数 ===", flush=True)
    for k, v in vals.items():
        print(f"  {k}: {v}", flush=True)

    checks = {}
    # T1: 长任务启动后进程数应增加
    checks["T1 长任务启动进程增加"] = (
        vals["BASE"] is not None and vals["DURING"] is not None
        and vals["DURING"] > vals["BASE"]
    )
    # T2: cancel 后应回落
    checks["T2 cancel 后进程回落"] = (
        vals["AFTER"] is not None and vals["BASE"] is not None
        and vals["AFTER"] <= vals["BASE"] + 1
    )
    # T3: 3 秒后仍保持低位
    checks["T3 无残留"] = (
        vals["LATER"] is not None and vals["BASE"] is not None
        and vals["LATER"] <= vals["BASE"] + 1
    )
    # T4: 短任务正常
    checks["T4 短任务正常"] = "T4:true out=SHORT_OK" in t
    checks["DONE"] = "ALL_DONE" in t

    print("\n=== 检查项 ===", flush=True)
    for k, v in checks.items():
        print(f"  {k}: {'PASS' if v else 'FAIL'}", flush=True)
    ok = all(checks.values())
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill(); b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
