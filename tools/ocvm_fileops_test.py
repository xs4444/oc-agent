#!/usr/bin/env python3
"""
ocvm_fileops_test.py — 验证 ocremote 新增的 edit / append / search 三个 op。

背景（2026-11-24 内聚审计）
──────────────────────────
agent 有 edit_file / append_file / search_files，而 ocremote 只有
read/write/delete —— 机器人上做不了"精确替换一行"或"按模式找文件"，
只能整文件重写（1MB 内存下很贵）。

但 ocremote 跑在机器人、agent 跑在游戏机，是不同机器不同 VM，无法
require agent 的模块。故把三个纯文件操作抽到 src/shared/shared/files.lua，
两端各自内联。

本测试验证：
  T1 append 追加成功
  T2 edit 精确替换（唯一匹配）
  T3 edit 多处匹配时拒绝（除非 replace_all）
  T4 edit replace_all=true 全部替换
  T5 edit old_string 不存在 → 报错
  T6 search 按 glob 找到文件
  T7 search 无匹配 → 返回 "No matches"
  T8 写满盘时 write 返回值检查（用 /tmp 小盘模拟，若可用）

用法:
    python3 tools/ocvm_fileops_test.py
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
local h, cerr = remote.connect(hosts[1].addr, { probe_timeout = 5 })
if not h then print("CONNECT_FAIL:" .. tostring(cerr)) return end
print("CONNECTED")

local function chk(tag, cond, detail)
  print(tag .. ":" .. (cond and "PASS" or "FAIL") .. (detail and (" " .. detail) or ""))
end

local P = "/home/fileops_test.txt"

-- 准备：写一个已知内容的文件
local r = h:write(P, "line one\\nline two\\nline three\\n")
chk("T0_setup", r.ok, tostring(r.err))

-- T1: append
r = h:append(P, "appended line\\n")
chk("T1_append", r.ok, tostring(r.msg or r.err))
local rd = h:read(P)
chk("T1_verify", rd.ok and rd.content:find("appended line") ~= nil,
    "content=" .. tostring(rd.content and rd.content:gsub("\\n", "|")))

-- T2: edit 唯一匹配
r = h:edit(P, "line two", "LINE 2 REPLACED")
chk("T2_edit", r.ok, tostring(r.msg or r.err))
rd = h:read(P)
chk("T2_verify", rd.ok and rd.content:find("LINE 2 REPLACED") ~= nil
    and rd.content:find("line two") == nil, "")

-- T3: edit 多处匹配应拒绝（"line " 出现多次）
r = h:edit(P, "line ", "LINE ")
chk("T3_multi_reject", not r.ok, tostring(r.err))

-- T4: replace_all
r = h:edit(P, "line ", "LINE ", true)
chk("T4_replace_all", r.ok, tostring(r.msg or r.err))
rd = h:read(P)
local _, n = rd.content:gsub("LINE ", "")
chk("T4_verify", n >= 3, "count=" .. n)

-- T5: old_string 不存在
r = h:edit(P, "nonexistent_xyz_123", "x")
chk("T5_not_found", not r.ok, tostring(r.err))

-- T6: search 找到文件
r = h:search("fileops_test.txt", "/home")
chk("T6_search", r.ok and #r.matches > 0, "matches=" .. tostring(#r.matches))

-- T7: search 无匹配
r = h:search("nonexistent_pattern_xyz_*.lua", "/home")
chk("T7_no_match", r.ok and r.raw:find("No matches") ~= nil, tostring(r.raw))

-- T8: search_content 内容搜索（对齐 OC 的 grep.lua）
-- 先写一个含已知内容的文件
h:write("/home/content_probe.txt", "alpha beta\\ngamma DELTA_TARGET\\nomega\\n")
r = h:search_content("DELTA_TARGET", "/home", 10)
-- 断言要检查**内容**，不能只看数量：修复前 "No content matches" 也会被
-- 当成 matches[1]，#matches > 0 假阳性（2026-11-25 review 发现）。
chk("T8_content_search",
    r.ok and #r.matches > 0 and r.matches[1]:find("DELTA_TARGET") ~= nil
      and r.matches[1]:find("content_probe") ~= nil,
    "matches=" .. tostring(#r.matches) .. " first=" .. tostring(r.matches[1]))

-- T9: search_content 用 Lua 正则（OC grep 也是 Lua 正则，非 POSIX）
r = h:search_content("DELTA_%a+", "/home", 10)
chk("T9_content_regex",
    r.ok and #r.matches > 0 and r.matches[1]:find("DELTA_TARGET") ~= nil,
    "matches=" .. tostring(#r.matches) .. " first=" .. tostring(r.matches[1]))

-- T10: search_content 无匹配
r = h:search_content("NO_SUCH_CONTENT_XYZ", "/home", 10)
chk("T10_content_no_match", r.ok and r.raw:find("No content matches") ~= nil,
    tostring(r.raw):sub(1, 80))

-- 清理
h:delete("/home/content_probe.txt")
h:delete(P)
h:close()
print("ALL_DONE")
"""


def fresh_instance(src_env, dst_env):
    """复制实例，并让通信相关组件（modem/screen/keyboard）重新生成地址。

    详见 tools/ocvm_ops_test.py 的同名函数（含完整原因说明）。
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
    for name in ("tmp_foA", "tmp_foB"):
        fresh_instance("tmp_dev", name)

    hdd_a = find_hdd("tmp_foA")
    hdd_b = find_hdd("tmp_foB")
    shutil.copy(os.path.join(REPO, "dist/host.lua"), hdd_a)
    shutil.copy(os.path.join(REPO, "dist/client.lua"), hdd_b)
    shutil.copy(os.path.join(REPO, "modem/client/discover.lua"), hdd_b)
    with open(os.path.join(hdd_a, "srv.lua"), "w") as f:
        f.write(SERVER_SCRIPT)
    with open(os.path.join(hdd_b, "fotest.lua"), "w") as f:
        f.write(CLIENT_SCRIPT)
    print(f"A hdd={os.path.basename(hdd_a)}  B hdd={os.path.basename(hdd_b)}", flush=True)

    print("=== 启动 A（守护）===", flush=True)
    a = Ocvm("tmp_foA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("A boot timeout", flush=True); a.kill(); return 1
    print("A BOOT OK", flush=True)
    a.send("lua /srv.lua")
    a.pump(6)
    print("A:", a.text()[-250:], flush=True)

    print("=== 启动 B（测试）===", flush=True)
    b = Ocvm("tmp_foB")
    if b.wait_for(["/home #", "kernel panic"], 90) is None:
        print("B boot timeout", flush=True); a.kill(); b.kill(); return 1
    print("B BOOT OK", flush=True)
    b.send("lua /fotest.lua")
    b.pump(30)
    print("=== B 输出 ===", flush=True)
    print(b.text()[-2200:], flush=True)

    t = b.text()
    checks = {}
    for m in re.finditer(r"(T\d+_\w+):(PASS|FAIL)(.*)", t):
        checks[m.group(1)] = (m.group(2) == "PASS", m.group(3).strip())

    print("\n=== 检查项 ===", flush=True)
    for k, (ok, detail) in checks.items():
        print(f"  {k}: {'PASS' if ok else 'FAIL'} {detail}", flush=True)
    checks["ALL_DONE"] = ("ALL_DONE" in t, "")

    ok = all(v[0] for v in checks.values())
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    a.kill(); b.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
