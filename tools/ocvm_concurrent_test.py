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

SERVER_SCRIPT = """local ok, err = pcall(dofile, "/host.lua")
if not ok then print("HOST_FAIL:" .. tostring(err)) end
"""

CLIENT_SCRIPT = """package.path = "/?.lua;" .. package.path
local remote = dofile("/client.lua")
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
--
-- 2026-11-25 review 修正：此前用 `ev[6]:find("exec_done")` 计数，
-- 有三个缺陷：
--   1. 没按 id 过滤 —— 任何含该子串的消息都计数（含别的 op 的）
--   2. 没检查 op 位置 —— exec_chunk 的输出里若含 "exec_done" 字样也误计
--   3. 没去重 —— 同一条消息重复到达会多计
-- 后果：done 可能提前到 4，elapsed 是假的，测试偶发失败。
-- 现在按 `^v6|<id>|exec_done|` 精确匹配 + 只认自己发的 4 个 id + 去重。
local want = {}
for i = 1, 4 do want[ids[i]] = true end
local got = {}
local done = 0
local deadline = computer.uptime() + 30
while done < 4 and computer.uptime() < deadline do
  local ev = table.pack(event.pull(0.5, "modem_message"))
  if ev.n > 0 and type(ev[6]) == "string" then
    local mid, mop = ev[6]:match("^v6|(%d+)|([^|]+)|")
    if mop == "exec_done" and mid then
      local n = tonumber(mid)
      if want[n] and not got[n] then
        got[n] = true
        done = done + 1
      end
    end
  end
end
local elapsed = computer.uptime() - t0
print(string.format("T1_ELAPSED:%.2f done=%d", elapsed, done))

-- T2: 发「并发上限 + 1」个，看最后一个是否 busy。
-- ★ 上限是**动态的**（transport.lua: max_execs = 4 × sqrt(内存倍数)）。
--   1MB 机器 → 4，4MB 机器 → 8。故不能写死 5 个。
--   从 info 的 freeMem 反推上限，与 transport.lua 的公式一致。
local free_mem = 0
local inf = h:info()
if inf.ok and inf.freeMem then free_mem = tonumber(inf.freeMem) or 0 end
local mult = free_mem / 1048576
if mult < 1 then mult = 1 end
if mult > 8 then mult = 8 end
local cap = math.max(2, math.floor(4 * math.sqrt(mult)))
print(string.format("T2_CAP:%d free_mem=%d", cap, free_mem))

local busy = false
local ids2 = {}
for i = 1, cap + 1 do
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

-- 清理（取消所有已发的）
for i = 1, #ids2 do h:cancel(ids2[i]) event.pull(0.2) end
event.pull(2)

-- T3: 槽位释放后能再跑
local r3 = h:exec("echo AFTER_CLEAN")
print("T3:" .. tostring(r3.ok) .. " out=" .. tostring(r3.out and r3.out:gsub("%s+$", "")))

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
    for name in ("tmp_ccA", "tmp_ccB"):
        fresh_instance("tmp_dev", name)

    hdd_a = find_hdd("tmp_ccA")
    hdd_b = find_hdd("tmp_ccB")
    shutil.copy(os.path.join(REPO, "dist/host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "dist/client.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "modem/client/discover.lua"), hdd_b)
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
    # T1: 4 个 sleep 2 并发。
    #
    # 2026-11-25 review 修正：此前断言 `elapsed < 5.0` 是**绝对阈值**，
    # 受宿主机负载影响（ocvm 跑在宿主机上，宿主机忙时 4 个 exec 可能
    # 超过 5 秒），导致偶发失败。
    #
    # 改为**相对断言**：串行跑 4 个 sleep 2 需要 8 秒，真并发约 2 秒。
    # 断言 elapsed < 4.0（即比串行快一倍以上）—— 这是架构性质，
    # 不受宿主机负载影响。同时要求 done == 4（全部完成）。
    SERIAL_BASELINE = 4 * 2.0   # 4 个 sleep 2 串行 = 8 秒
    checks["T1 真并发（< 串行一半）"] = (
        elapsed is not None and elapsed < SERIAL_BASELINE * 0.5)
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
