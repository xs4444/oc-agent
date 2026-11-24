#!/usr/bin/env python3
"""
ocvm_tool_op_test.py — 在 ocvm 里验证 agent 的通用 `tool` op。

背景（2026-11-24 内聚审计）：
  此前 execute_op 只把 exec/read/write 三个 op 映射到 tool 层，agent 注册的
  12 个工具里**有 9 个远程不可达**（edit_file/append_file/search_files/
  web_search/web_fetch/ask_user/subagent_call/subagent_discover/
  compact_history）。为每个工具加一个 op 既冗长又易漏，故改为通用入口：

    {op = "tool", args = {name = "<工具名>", args = {...}}}

本测试在 ocvm 里直接加载 agent 的 remote 模块（_TEST_MODE），调用
execute_op 验证：
  T1 tool op 能调到 read_file
  T2 tool op 能调到 write_file
  T3 tool op 能调到 search_files（此前远程不可达）
  T4 tool op 能调到 edit_file（此前远程不可达）
  T5 未知工具名返回错误
  T6 缺 name 参数返回错误
  T7 原有 exec/read/write op 仍正常（回归）

用法:
    python3 tools/ocvm_tool_op_test.py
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

# 在 ocvm 里跑的测试脚本：加载 agent 模块树，直接调 execute_op
TEST_SCRIPT = r'''
package.path = "/agent/?.lua;/?.lua;" .. package.path
AGENT_DIR = "/agent"

-- _TEST_MODE 让 remote 暴露 _internal.execute_op
_G._TEST_MODE = true

local ok, remote = pcall(require, "agent.remote")
if not ok then print("LOAD_FAIL:" .. tostring(remote)) return end
local internal = remote._internal
if not internal then print("NO_INTERNAL") return end
local execute_op = internal.execute_op

-- opts 是 remote 的模块级变量（{url, token, deps}），默认 nil。
-- exec/read/write 的公共执行路径会读 opts.deps，故测试里必须先注入。
-- 用 set_url_token 钩子初始化（它内部 opts = opts or {}）。
internal.set_url_token("http://127.0.0.1:1", "test-token")

local function chk(tag, cond, detail)
  print(tag .. ":" .. (cond and "PASS" or "FAIL") .. (detail and (" " .. detail) or ""))
end

-- 准备一个测试文件
local f = io.open("/home/tooltest.txt", "w")
if f then f:write("hello tool op\nsecond line\n") f:close() end

-- T1: read_file
local r, e = execute_op({op = "tool", args = {name = "read_file", args = {path = "/home/tooltest.txt"}}})
chk("T1_read_file", r and r:find("hello tool op") ~= nil, "r=" .. tostring(r):sub(1, 60))

-- T2: write_file
r, e = execute_op({op = "tool", args = {name = "write_file", args = {path = "/home/toolwrite.txt", content = "written by tool op"}}})
local f2 = io.open("/home/toolwrite.txt", "r")
local content = f2 and f2:read("*a") or ""
if f2 then f2:close() end
chk("T2_write_file", content == "written by tool op", "content=" .. tostring(content))

-- T3: search_files（此前远程不可达）
r, e = execute_op({op = "tool", args = {name = "search_files", args = {pattern = "tooltest", path = "/home"}}})
chk("T3_search_files", r and r:find("tooltest") ~= nil, "r=" .. tostring(r):sub(1, 80))

-- T4: edit_file（此前远程不可达）
r, e = execute_op({op = "tool", args = {name = "edit_file", args = {path = "/home/tooltest.txt", old_string = "second line", new_string = "EDITED"}}})
local f3 = io.open("/home/tooltest.txt", "r")
local c3 = f3 and f3:read("*a") or ""
if f3 then f3:close() end
chk("T4_edit_file", c3:find("EDITED") ~= nil, "content=" .. tostring(c3):sub(1, 60))

-- T5: 未知工具
r, e = execute_op({op = "tool", args = {name = "nonexistent_tool_xyz", args = {}}})
chk("T5_unknown", e == true and r and r:find("Unknown tool") ~= nil, "r=" .. tostring(r):sub(1, 60))

-- T6: 缺 name
r, e = execute_op({op = "tool", args = {}})
chk("T6_no_name", e == true and r and r:find("args.name") ~= nil, "r=" .. tostring(r):sub(1, 60))

-- T7: 回归 —— 原有 op 仍正常
r, e = execute_op({op = "read", args = {path = "/home/tooltest.txt"}})
chk("T7_read_op", r and r:find("hello tool op") ~= nil, "r=" .. tostring(r):sub(1, 40))

-- 清理
os.remove("/home/tooltest.txt")
os.remove("/home/toolwrite.txt")

print("ALL_DONE")
'''


def find_hdd(env_name):
    base = os.path.join(VM_DIR, env_name)
    best, best_n = None, 0
    for name in os.listdir(base):
        p = os.path.join(base, name)
        if os.path.isdir(p) and len(os.listdir(p)) > best_n:
            best, best_n = p, len(os.listdir(p))
    return best


def fresh_instance(src_env, dst_env):
    """复制实例，并让通信相关组件（modem/screen/keyboard）重新生成地址。

    为什么必须做：ocvm 的 Component::initialize 在配置里 address 为空时会把
    随机生成的地址写回配置树，退出时持久化到实例的 client.cfg。于是从同一
    模板复制出的实例会继承相同的组件地址。

    ★ 只清 modem/screen/keyboard，绝不清 filesystem（它就是实例目录下的
      子目录名，清了 ocvm 会新建空盘、找不到 OpenOS → 退回只读 loot）。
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
    fresh_instance("tmp_dev", "tmp_toolA")
    hdd = find_hdd("tmp_toolA")

    # 部署 agent 模块树到 /agent/
    agent_dir = os.path.join(hdd, "agent")
    if os.path.isdir(agent_dir):
        shutil.rmtree(agent_dir)
    shutil.copytree(os.path.join(REPO, "src", "agent"), agent_dir)
    with open(os.path.join(hdd, "tooltest.lua"), "w") as f:
        f.write(TEST_SCRIPT)
    print(f"hdd={os.path.basename(hdd)}  agent modules={len(os.listdir(agent_dir))}", flush=True)

    print("=== 启动 ocvm ===", flush=True)
    vm = Ocvm("tmp_toolA")
    if vm.wait_for(["/home #", "kernel panic"], 90) is None:
        print("boot timeout", flush=True); vm.kill(); return 1
    print("BOOT OK", flush=True)

    vm.send("lua /tooltest.lua")
    vm.pump(25)
    print("=== 输出 ===", flush=True)
    print(vm.text()[-2500:], flush=True)

    t = vm.text()
    checks = {}
    for tag in ("T1_read_file", "T2_write_file", "T3_search_files",
                "T4_edit_file", "T5_unknown", "T6_no_name", "T7_read_op"):
        checks[tag] = (tag + ":PASS") in t
    checks["ALL_DONE"] = "ALL_DONE" in t

    print("\n=== 检查项 ===", flush=True)
    for k, v in checks.items():
        print(f"  {k}: {'PASS' if v else 'FAIL'}", flush=True)
    ok = all(checks.values())
    print(f"\n=== 结果: {'PASS' if ok else 'FAIL'} ===", flush=True)

    vm.kill()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
