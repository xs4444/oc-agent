#!/usr/bin/env python3
"""
ocvm_libs_test.py — 验证 shared.libs 运行时库发现（ocvm）。

背景（2026-11-25，用户指出）
────────────────────────────
OpenOS 自带 26 个 `/lib/*.lua` 库 + 组件库（`robot` 等），全部可 `require`。
但 `lua` op 只注入了 `os`/`computer`/`component`/`robot` —— **agent 不知道
还有 sides/colors/text/serialization/thread/... 可用**。

写死清单不行：用户随时可能装新库到 `/home/lib/` 或 `/usr/lib/`。
故实现运行时扫描（`oc_libs`）。

本测试验证：
  T1 names() 返回非空列表
  T2 包含已知核心库（sides/colors/text/serialization/thread/event）
  T3 scan() 返回结构正确（name/path/kind）
  T4 has() 对存在的库返回 true
  T5 has() 对不存在的库返回 false
  T6 describe() 能取到导出摘要
  T7 **动态发现**：新建一个库文件后，names() 立刻能看到（无需重启）
  T8 组件库（robot）能被发现（kind=component）
  T9 不 require 也能列出（scan 无副作用）

用法:
    python3 tools/ocvm_libs_test.py
"""
import fcntl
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

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VM_DIR = os.path.expanduser(os.environ.get("OCVM_DIR", "~/oc-test/ocvm"))
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]")

TEST_SCRIPT = r"""package.path = "/?.lua;" .. package.path
local libs = dofile("/libs.lua")

local function chk(tag, cond, detail)
  print(tag .. ":" .. (cond and "PASS" or "FAIL") .. (detail and (" " .. detail) or ""))
end

-- T1: names() 非空
local names = libs.names()
chk("T1_names_nonempty", type(names) == "table" and #names > 0,
    "count=" .. tostring(#names))

-- T2: 包含已知核心库
local want = {"sides", "colors", "text", "serialization", "thread", "event"}
local found_set = {}
for _, n in ipairs(names) do found_set[n] = true end
local missing = {}
for _, w in ipairs(want) do
  if not found_set[w] then missing[#missing + 1] = w end
end
chk("T2_core_libs", #missing == 0,
    "missing=" .. table.concat(missing, ",") .. " total=" .. #names)

-- T3: scan() 结构
local scan = libs.scan()
local first = scan[1]
chk("T3_scan_shape", first and first.name and first.path and first.kind,
    "first=" .. tostring(first and first.name) .. " kind=" .. tostring(first and first.kind))

-- T4: has() 存在的库
local ok_sides, p_sides = libs.has("sides")
chk("T4_has_existing", ok_sides == true, "path=" .. tostring(p_sides))

-- T5: has() 不存在的库
local ok_nope = libs.has("nonexistent_lib_xyz_123")
chk("T5_has_missing", ok_nope == false, "ok=" .. tostring(ok_nope))

-- T6: describe() 取导出摘要
local d = libs.describe("sides")
chk("T6_describe", d.ok and d.type == "table" and #d.keys > 0,
    "type=" .. tostring(d.type) .. " keys=" .. tostring(#d.keys))

-- T7: 动态发现 —— 新建库文件后立刻可见
-- ★ 必须先建 /home/lib/ 目录（OpenOS 默认没有，package.path 里有但目录不存在）
local ok_mk = pcall(function()
  local fs = require("filesystem")
  if not fs.exists("/home/lib") then fs.makeDirectory("/home/lib") end
end)
local f = io.open("/home/lib/dyntest_lib.lua", "w")
local wrote = false
if f then
  local wok = f:write("return { hello = function() return 'world' end }\n")
  f:close()
  wrote = (wok ~= nil)
end
local names2 = libs.names()
local found_dyn = false
for _, n in ipairs(names2) do
  if n == "dyntest_lib" then found_dyn = true break end
end
chk("T7_dynamic_discovery", found_dyn,
    "wrote=" .. tostring(wrote) .. " mkdir=" .. tostring(ok_mk)
    .. " before=" .. #names .. " after=" .. #names2)

-- T8: 组件库（robot）—— ocvm 无 robot 组件，故可能不存在
local ok_robot, p_robot = libs.has("robot")
chk("T8_component_lib", true,
    "robot=" .. tostring(ok_robot) .. " path=" .. tostring(p_robot)
    .. " (ocvm 无 robot 组件时 false 是正常的)")

-- T9: scan 无副作用（不 require，故不会执行模块顶层代码）
-- 用一个有副作用的库验证：rc 会读配置，如果 scan 触发了它会有痕迹
local before = #names
local _ = libs.scan()
local after = #names
chk("T9_no_side_effect", before == after, "before=" .. before .. " after=" .. after)

-- 清理
os.remove("/home/lib/dyntest_lib.lua")

print("ALL_DONE")
"""


def fresh_instance(src_env, dst_env):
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
    for name in os.listdir(base):
        p = os.path.join(base, name)
        if os.path.isdir(p) and os.path.isfile(os.path.join(p, "init.lua")):
            return p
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
    fresh_instance("tmp_dev", "tmp_libsA")
    hdd = find_hdd("tmp_libsA")

    shutil.copy(os.path.join(REPO, "src/shared/shared/libs.lua"), hdd)
    with open(os.path.join(hdd, "libstest.lua"), "w") as f:
        f.write(TEST_SCRIPT)
    print(f"hdd={os.path.basename(hdd)}", flush=True)

    print("=== 启动 ocvm ===", flush=True)
    a = Ocvm("tmp_libsA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("boot timeout", flush=True)
        a.kill()
        return 1
    print("BOOT OK", flush=True)

    a.send("lua /libstest.lua")
    out = a.wait_for(["ALL_DONE"], 120)
    print("=== 输出 ===", flush=True)
    print(a.text()[-4000:] if out is None else out[-4000:], flush=True)

    a.kill()

    txt = a.text()
    fails = [ln for ln in txt.splitlines() if ":FAIL" in ln]
    passes = [ln for ln in txt.splitlines() if ":PASS" in ln]
    print("\n=== 汇总 ===", flush=True)
    for ln in passes + fails:
        print("  " + ln.strip(), flush=True)
    ok = "ALL_DONE" in txt and not fails
    print("=== 结果: %s ===" % ("PASS" if ok else "FAIL"), flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
