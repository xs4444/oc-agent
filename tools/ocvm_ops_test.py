#!/usr/bin/env python3
"""
ocvm_ops_test.py — 全 op 覆盖测试，重点验证「广播回环」不再发生。

背景（2026-11-24）：
  ocvm 的 modem 不做 `source != self` 过滤（上游 OpenComputers 有：
  WakeMessageAware.scala:36 `if (packet.source != node.address && ...)`）。
  于是守护发出的每一条回复都会被自己收到。若回复的 op 名与某个请求 op
  同名（或不在 REPLY_OPS 白名单里），守护会把它当成新请求处理 → 回
  "unknown op" → 再收到 → 无限递归。

  已修的三处：
    hw      → hw_ok / hw_err
    cancel  → cancel_ok / cancel_err
    delete  → delete_ok / delete_err
  并补齐白名单：file_done / write_start 之前漏了。

本测试逐个调用所有客户端 API，并检查：
  T1 每个 op 都返回预期结果（功能正常）
  T2 服务端日志里没有 "unknown op"（无回环）
  T3 服务端日志行数在合理范围（无指数增长）

用法:
    python3 tools/ocvm_ops_test.py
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
local h, cerr = remote.connect(hosts[1].addr, { probe_timeout = 5 })
if not h then print("CONNECT_FAIL:" .. tostring(cerr)) return end
print("CONNECTED")

local function chk(tag, cond, detail)
  print(tag .. ":" .. (cond and "PASS" or "FAIL") .. (detail and (" " .. detail) or ""))
end

-- 1. ping
local r = h:ping()
chk("OP_ping", r.ok)

-- 2. info
r = h:info()
chk("OP_info", r.ok, "ok=" .. tostring(r.ok) .. " err=" .. tostring(r.err) .. " host=" .. tostring(r.host) .. " info=" .. tostring(r.info):sub(1, 80))

-- 3. exec
r = h:exec("echo EXEC_OK")
chk("OP_exec", r.ok and r.out and r.out:find("EXEC_OK") ~= nil, "out=" .. tostring(r.out and r.out:gsub("%s+$", "")))

-- 4. write
r = h:write("/home/opstest.txt", "hello ops test")
chk("OP_write", r.ok, tostring(r.err))

-- 5. read
r = h:read("/home/opstest.txt")
chk("OP_read", r.ok and r.content == "hello ops test", "content=" .. tostring(r.content))

-- 6. delete
r = h:delete("/home/opstest.txt")
chk("OP_delete", r.ok, tostring(r.err))

-- 7. delete 不存在的文件（错误路径）
r = h:delete("/home/nonexistent_xyz.txt")
chk("OP_delete_err", not r.ok, tostring(r.err))

-- 8. hw
r = h:hw("computer", "getArchitecture")
chk("OP_hw", r.ok, "result=" .. tostring(r.result))

-- 9. hw 错误路径
r = h:hw("nonexistent_xyz", "foo")
chk("OP_hw_err", not r.ok, tostring(r.err))

-- 10. cancel（先起长任务）
local id = remote._v6.next_id(h)
remote._v6.send(h, string.format("v6|%d|exec|%s", id, remote._v6.escape("sleep 20")))
require("event").pull(1)
r = h:cancel(id)
chk("OP_cancel", r.ok, tostring(r.err or r.cancelled))

-- 11. cancel 不存在的 id（错误路径）
r = h:cancel(99999)
chk("OP_cancel_err", not r.ok, tostring(r.err))

-- 12. who / alive
chk("OP_who", h:who() ~= nil, tostring(h:who()))
chk("OP_alive", h:alive() == true, tostring(h:alive()))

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
    for name in ("tmp_opA", "tmp_opB"):
        fresh_instance("tmp_dev", name)

    hdd_a = find_hdd("tmp_opA")
    hdd_b = find_hdd("tmp_opB")
    shutil.copy(os.path.join(REPO, "dist/remote_host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "dist/remote_client.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "remote_client/discover.lua"), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_b, "opstest.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_opA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True); a.kill(); return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)
    print("A:", a.text()[-300:], flush=True)

    print("=== 启动 B（测试）===", flush=True)
    b = Ocvm("tmp_opB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True); a.kill(); b.kill(); return 1
    print("B BOOT OK", flush=True)
    b.send("lua /opstest.lua")
    b.pump(35)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-2200:], flush=True)

    t = b.text()
    # 收集所有 OP_ 检查项
    ops = {}
    for m in re.finditer(r"(OP_\w+):(PASS|FAIL)(.*)", t):
        ops[m.group(1)] = (m.group(2) == "PASS", m.group(3).strip())

    print("\n=== 功能检查 ===", flush=True)
    for k, (ok, detail) in ops.items():
        print(f"  {k}: {'PASS' if ok else 'FAIL'} {detail}", flush=True)

    # 回环检查：服务端输出里不应有 unknown op
    a_text = a.text()
    loopback = "unknown op" in a_text
    # 统计服务端输出行数（回环会指数增长）
    a_lines = len([l for l in a_text.splitlines() if l.strip()])

    print("\n=== 回环检查 ===", flush=True)
    print(f"  服务端出现 'unknown op': {loopback}", flush=True)
    print(f"  服务端输出行数: {a_lines}", flush=True)

    checks = dict(ops)
    checks["无 unknown op（无回环）"] = (not loopback, "")
    checks["服务端输出行数正常（<200）"] = (a_lines < 200, f"{a_lines} 行")
    checks["ALL_DONE"] = ("ALL_DONE" in t, "")

    print("\n=== 汇总 ===", flush=True)
    for k, v in checks.items():
        ok = v[0] if isinstance(v, tuple) else v
        print(f"  {k}: {'PASS' if ok else 'FAIL'}", flush=True)
    ok = all((v[0] if isinstance(v, tuple) else v) for v in checks.values())
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill(); b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
