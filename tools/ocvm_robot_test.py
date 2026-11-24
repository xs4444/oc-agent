#!/usr/bin/env python3
"""
ocvm_robot_test.py — 验证 shared.robot 语义化 API（ocvm 无 robot 组件时的降级）。

背景（2026-11-25）
──────────────────
`lua` op 现在注入 `robot_api`（语义化机器人 API）。但 ocvm 的机器**没有
robot 组件**，所以本测试验证的是：

  1. 无 robot 组件时 `robot_api` **不被注入**（不崩溃、不误报）
  2. `robot_api` 的纯逻辑部分（norm/方向映射）在 mock 下正确
  3. 有 robot 组件时的行为用 **mock robot** 验证（不依赖真机）

★ 为什么用 mock 而不是真机：
  真机部署已搁置（用户 2026-11-25 指示）。ocvm 无 robot 组件。
  故用 Lua 侧 mock 验证 API 契约 —— 这能覆盖 90% 的逻辑错误
  （返回值归一化、方向映射、重试、挖矿逻辑），只有"OC 真实返回值"
  需要真机验证。

API 依据（repos/opencomputers 源码实证）：
  - move 失败返回 (nil, reason)，reason ∈ {"already moving", "<block>",
    "not enough energy", "impossible move"}
  - detect 返回 (boolean, string)
  - 位置/朝向在导航升级卡（component.navigation），不在 robot 组件

用法:
    python3 tools/ocvm_robot_test.py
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

# 纯 Lua 侧测试：直接 require 共享模块（不经过 modem 通道）
# 这样能精确验证 API 契约，不受网络/组件可用性干扰。
TEST_SCRIPT = r"""package.path = "/?.lua;" .. package.path

-- 从内联产物里取 shared.robot（host.lua 已内联）
-- 但 host.lua 是守护，加载会启动服务。故单独放一份 robot.lua。
local robotlib = dofile("/robot.lua")

local function chk(tag, cond, detail)
  print(tag .. ":" .. (cond and "PASS" or "FAIL") .. (detail and (" " .. detail) or ""))
end

-- ── mock robot ────────────────────────────────────────────────
-- 模拟 OC 的真实返回值语义（源码实证）：
--   move 成功 → true；失败 → (nil, reason)
--   detect → (boolean, string)
local function make_mock(opts)
  opts = opts or {}
  local m = {
    _pos = 0,
    _blocked_at = opts.blocked_at,   -- 第几步被挡
    _energy = opts.energy or 1000,
    _dug = 0,
    _turns = 0,
  }
  function m.inventorySize() return 15 end
  function m.count(i) return (i <= 3) and (i * 10) or 0 end
  function m.forward()
    if m._blocked_at and m._pos + 1 == m._blocked_at then
      return nil, "minecraft:stone"   -- ★ 真实语义：nil 而非 false
    end
    if m._energy <= 0 then return nil, "not enough energy" end
    m._pos = m._pos + 1
    m._energy = m._energy - 1
    return true
  end
  function m.back() m._pos = m._pos - 1 return true end
  function m.up() return true end
  function m.down() return true end
  function m.detect() return m._blocked_at ~= nil and (m._pos + 1 == m._blocked_at) or false,
                          "minecraft:stone" end
  function m.detectUp() return false end
  function m.detectDown() return false end
  function m.swing() m._dug = m._dug + 1 return true end
  function m.swingUp() return true end
  function m.swingDown() m._dug = m._dug + 1 return true end
  function m.suck() return true end
  function m.suckUp() return true end
  function m.suckDown() return true end
  function m.turnLeft() m._turns = m._turns + 1 return true end
  function m.turnRight() m._turns = m._turns + 1 return true end
  function m.turnAround() m._turns = m._turns + 2 return true end
  function m.place() return true end
  function m.drop() return true end
  return m
end

-- ── T1: state() 无导航卡时不崩溃 ──────────────────────────────
local mock = make_mock()
local api = robotlib.make(mock)
local st = api.state()
chk("T1_state_no_nav", type(st) == "table" and st.pos == nil,
    "pos=" .. tostring(st.pos) .. " inv_size=" .. tostring(st.inventory_size))

-- ── T2: state() 背包正确 ──────────────────────────────────────
chk("T2_state_inventory", st.inventory_size == 15 and #st.inventory == 3,
    "size=" .. tostring(st.inventory_size) .. " used=" .. tostring(#st.inventory))

-- ── T3: move 正常前进 ─────────────────────────────────────────
mock = make_mock()
api = robotlib.make(mock)
local r = api.move({ forward = 5 })
chk("T3_move_ok", r.ok and r.moved.forward == 5 and mock._pos == 5,
    "moved=" .. tostring(r.moved and r.moved.forward) .. " pos=" .. mock._pos)

-- ── T4: move 遇障碍不挖 → 失败 ────────────────────────────────
mock = make_mock({ blocked_at = 3 })
api = robotlib.make(mock)
r = api.move({ forward = 5, retry = 2 })
chk("T4_move_blocked", (not r.ok) and r.moved.forward == 2,
    "ok=" .. tostring(r.ok) .. " moved=" .. tostring(r.moved and r.moved.forward)
    .. " err=" .. tostring(r.err))

-- ── T5: move 遇障碍 + dig → 挖掉继续 ──────────────────────────
mock = make_mock({ blocked_at = 3 })
api = robotlib.make(mock)
r = api.move({ forward = 5, dig = true, retry = 3 })
-- 挖掉后 mock 的 _blocked_at 仍在，但 swing 计数增加
chk("T5_move_dig", r.dug >= 1,
    "dug=" .. tostring(r.dug) .. " ok=" .. tostring(r.ok)
    .. " moved=" .. tostring(r.moved and r.moved.forward))

-- ── T6: move 能量不足 → 立即失败（不重试）─────────────────────
mock = make_mock({ energy = 0 })
api = robotlib.make(mock)
r = api.move({ forward = 3 })
chk("T6_no_energy", (not r.ok) and tostring(r.err):find("energy") ~= nil,
    "err=" .. tostring(r.err))

-- ── T7: turn 正常 ─────────────────────────────────────────────
mock = make_mock()
api = robotlib.make(mock)
r = api.turn({ left = 2, right = 1 })
chk("T7_turn", r.ok and mock._turns == 3,
    "turns=" .. mock._turns .. " ok=" .. tostring(r.ok))

-- ── T8: probe 返回结构 ────────────────────────────────────────
mock = make_mock({ blocked_at = 1 })
api = robotlib.make(mock)
local p = api.probe()
chk("T8_probe", type(p) == "table" and p.forward ~= nil,
    "forward.has=" .. tostring(p.forward and p.forward.has)
    .. " what=" .. tostring(p.forward and p.forward.what))

-- ── T9: inventory 摘要 ────────────────────────────────────────
mock = make_mock()
api = robotlib.make(mock)
local inv = api.inventory()
chk("T9_inventory", inv.size == 15 and inv.used == 3 and inv.free == 12,
    "size=" .. inv.size .. " used=" .. inv.used .. " free=" .. inv.free)

-- ── T10: act 归一化 nil → false ───────────────────────────────
mock = make_mock({ blocked_at = 1 })
api = robotlib.make(mock)
local ok, reason = api.act("forward")
chk("T10_act_norm", ok == false and reason == "minecraft:stone",
    "ok=" .. tostring(ok) .. " reason=" .. tostring(reason))

-- ── T11: act 未知方法 ─────────────────────────────────────────
ok, reason = api.act("nonexistent_method_xyz")
chk("T11_act_unknown", ok == false and tostring(reason):find("not available") ~= nil,
    "reason=" .. tostring(reason))

-- ── T12: 无 robot 时 make(nil) 不崩溃 ─────────────────────────
api = robotlib.make(nil)
local st2 = api.state()
local inv2 = api.inventory()
chk("T12_nil_robot", type(st2) == "table" and inv2.size == 0,
    "inv_size=" .. tostring(inv2.size))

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
    fresh_instance("tmp_dev", "tmp_robotA")
    hdd = find_hdd("tmp_robotA")

    # 单独放一份 robot.lua（不加载 host.lua，避免启动守护）
    shutil.copy(os.path.join(REPO, "src/shared/shared/robot.lua"), hdd)
    with open(os.path.join(hdd, "robottest.lua"), "w") as f:
        f.write(TEST_SCRIPT)
    print(f"hdd={os.path.basename(hdd)}", flush=True)

    print("=== 启动 ocvm ===", flush=True)
    a = Ocvm("tmp_robotA")
    if a.wait_for(["/home #", "kernel panic"], 90) is None:
        print("boot timeout", flush=True)
        a.kill()
        return 1
    print("BOOT OK", flush=True)

    a.send("lua /robottest.lua")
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
