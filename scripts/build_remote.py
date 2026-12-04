#!/usr/bin/env python3
"""
build_remote.py — 产出**完全独立**的单文件 remote 守护（dist/remote.lua）

## 为什么单独做一个

`remote.lua` 原本是 `agent` 的一个模块，靠 agent 进程内的线程跑。
agent 一 `/exit`，线程跟着死，远控就断了 —— 真机 2026-12-04 实测。

用户裁定：「remote 应该独立，不该绑在 agent 上」「部署独立」。

所以这里把 remote 需要的模块打成一个自包含文件，装到机器上就能跑，
不需要 agent 的任何其他文件。

## 打包哪些模块

从 remote.lua 的 require 出发，只取真正需要的：

    agent.remote      入口（协议 + op 分发）
    agent.json        JSON 编解码
    agent.execute     tool op 用（remote 里是 pcall 可选加载）
    agent.tools       execute 的依赖
    agent.tools.*     6 个工具模块
    agent.interrupt   Ctrl+C 标志（守护进程里恒为 false，但代码引用了）
    agent.patch       now() 时间函数
    shared.clock      patch.now 的底层

**不打包**：agent.config / session / chat / tui / subagent / selftest /
debug / wcwidth / http —— remote 一个都不 require。

## 与 agent.lua 的对比

    agent.lua    541 KB（全部模块）
    remote.lua   ~90 KB（只有远控需要的）

内存占用按 1.3-1.5 倍源码字节估算，约 120-135 KB chunk。

## 用法

    python3 scripts/build_remote.py            # 构建
    python3 scripts/build_remote.py --check    # 只校验不写盘

产物：dist/remote.lua
"""

import argparse
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "dist", "remote.lua")

# 打包顺序 = 依赖顺序（被依赖的在前）。package.preload 是惰性的，
# 顺序其实无关，但保持拓扑序便于人工核对。
AGENT_MODULES = [
    "agent.json",
    "agent.interrupt",
    "agent.patch",
    "agent.tools",
    "agent.tools.file",
    "agent.tools.search",
    "agent.tools.shell",
    "agent.tools.subagent",
    "agent.tools.question",
    "agent.tools.compact",
    "agent.execute",
    "agent.remote",
]

SHARED_MODULES = [
    "shared.clock",
]

# 入口：不内联 init.lua（那是 agent 的 TUI），而是 remote 自己的启动器。
ENTRY = r'''
-- ═══════════════════════════════════════════════════════════════
-- 启动器：解析参数 → 起守护 → 常驻
--
-- 为什么用 os.pullEventRaw 而不是 os.sleep 循环：
--   os.sleep 会周期性唤醒（每次都是一个 timer 事件），CPU 占用虽低但
--   不如 pullEventRaw 干净。pullEventRaw 阻塞到有事件才醒，且**不吞**
--   Ctrl+C（pullEvent 会吞），所以用户仍能中断。
--
-- 为什么必须常驻：
--   remote.start() 只起一个 thread，主脚本一 return 整个进程就结束，
--   线程随之消失。真机实测：agent /exit 后远控立即断。
-- ═══════════════════════════════════════════════════════════════

-- 参数来源：OpenOS 的 bin/lua.lua:23 是 `pcall(script, table.unpack(args, 2))`
-- —— 参数作为**变参**传入，不是全局 arg 表（标准 Lua 才有 arg）。
--
-- 坑（真机实测 2026-12-04）：shell.parse（lib/shell.lua:110-135）会把
-- 所有 `--xxx` 形式当选项吃掉，`--url X` 和 `--url=X` 都拿不到值：
--   lua remote.lua --url=HELLO --token=WORLD   -> vararg 0 个
--   lua remote.lua --url HELLO --token WORLD   -> vararg 2 个（HELLO WORLD，
--                                                 但 --url 变成 options.url=true）
-- 只有 `--` 分隔符或纯位置参数能拿到：
--   lua remote.lua -- --url=HELLO --token=WORLD  -> 2 个完整参数
-- 所以这里用**纯位置参数**：url 在前，token 在后。
local ARGV = {n = select("#", ...), ...}
if #ARGV == 0 and type(arg) == "table" then ARGV = arg end
local args, opts = {}, {}
do
  for i = 1, #ARGV do
    local a = tostring(ARGV[i])
    if a == "--help" or a == "-h" then
      print("用法: lua remote.lua <url> <token>")
      print("")
      print("  url    控制服务器地址（不带尾部 /）")
      print("  token  共享 token")
      print("")
      print("也可以把配置写进 /home/remote_config.txt（两行: url / token），")
      print("然后直接 lua remote.lua 启动。")
      print("")
      print("注意: 不要用 --url/--token 形式 —— OpenOS 的 shell.parse 会把")
      print("      它们当选项吃掉，脚本收不到值。")
      return
    else
      args[#args + 1] = a
    end
  end
  opts.url = args[1]
  opts.token = args[2]
end

-- 配置文件回退：/home/remote_config.txt 两行（url、token）
if not (opts.url and opts.token) then
  local f = io.open("/home/remote_config.txt", "r")
  if f then
    local u = f:read("*l")
    local t = f:read("*l")
    f:close()
    if u and u ~= "" then opts.url = opts.url or u end
    if t and t ~= "" then opts.token = opts.token or t end
  end
end

if not (opts.url and opts.token) then
  print("错误: 缺少 url 或 token")
  print("用法: lua remote.lua <url> <token>")
  print("或写 /home/remote_config.txt（第一行 url，第二行 token）")
  return
end

-- 强制 read_guarded 走同步路径。
--
-- 为什么：read_guarded（remote.lua:167）用 thread.create 起读线程 +
-- wait_thread 轮询。这在 agent 里没问题（主线程在 TUI 事件循环里让出），
-- 但独立守护的主线程阻塞在 event.pull 上时，子线程拿不到调度 ——
-- 真机实测：守护启动了、relay 却零 poll。
--
-- read_sync（remote.lua:119）是纯同步读，每 chunk os.sleep(0.02) 让出，
-- 在单线程守护里反而更可靠。
local remote = require("agent.remote")
if type(remote.set_read_mode) == "function" then
  remote.set_read_mode("sync")
end

local ok, err = remote.start({url = opts.url, token = opts.token})
if not ok then
  print("启动失败: " .. tostring(err))
  return
end

print("[remote] 守护已启动 -> " .. opts.url)
print("[remote] Ctrl+C 停止")

-- 常驻：阻塞等事件，不吞 Ctrl+C。
--
-- 坑（真机实测 2026-12-04）：`os.pullEventRaw` 是 CC: Tweaked 的 API，
-- OpenOS 没有 —— 调用得到 "attempt to call a nil value"，pcall 捕获后
-- 被误判成中断，守护立即退出。OpenOS 对应的是 `event.pull`（lib/event.lua:119）。
--
-- 用 event.pull 而不是 os.sleep 循环：pull 阻塞到有事件才醒，不空转。
local event = require("event")
while true do
  local ok_ev, ev = pcall(event.pull)
  if not ok_ev then
    print("")
    print("[remote] 事件循环异常: " .. tostring(ev))
    pcall(remote.shutdown, 3)
    print("[remote] 已停止")
    return
  end
  if ev == "interrupted" then
    print("")
    print("[remote] 收到中断，正在停止...")
    pcall(remote.shutdown, 3)
    print("[remote] 已停止")
    return
  end
end
'''


def read_lf(path):
    with open(path, "rb") as f:
        data = f.read()
    return data.replace(b"\r\n", b"\n").replace(b"\r", b"\n").decode("utf-8")


def module_source(name):
    rel = name.replace(".", "/") + ".lua"
    if name.startswith("shared."):
        path = os.path.join(ROOT, "src", "shared", rel)
    else:
        path = os.path.join(ROOT, "src", rel)
    if not os.path.exists(path):
        raise SystemExit("缺模块: %s (%s)" % (name, path))
    return read_lf(path).rstrip()


def build():
    out = []
    w = out.append

    w("-- ═══════════════════════════════════════════════════════════════")
    w("-- OC Agent — remote control daemon (standalone single-file build)")
    w("--")
    w("-- 由 scripts/build_remote.py 生成，请勿手改。")
    w("--")
    w("-- 这个文件**完全独立**：不依赖 agent 的任何其它文件。")
    w("-- 装到机器上直接 `lua remote.lua --url ... --token ...` 即可。")
    w("--")
    w("-- 为什么独立：remote 原本是 agent 进程内的线程，agent /exit 后")
    w("-- 线程随之消失，远控立即断（真机 2026-12-04 实测）。")
    w("-- ═══════════════════════════════════════════════════════════════")
    w("")

    # 跨版本 require shim。
    # 为什么不用 package.preload：那是 OpenOS 1.8.9（2024-04 的
    # dde833795）才加的，1.7.2 的 lib/package.lua 里 require 根本不查
    # preload 表。真机是 1.8.9，但 Java 测试 VM 是 1.7.2 —— 用 shim
    # 两边都能跑，且不依赖 OpenOS 内部实现。
    w("-- 跨版本 require shim（1.7.2 无 package.preload，1.8.9 有）")
    w("local __preload, __loaded = {}, {}")
    w("local __real_require = require")
    w("function require(name)")
    w("  local f = __preload[name]")
    w("  if f then")
    w("    if not __loaded[name] then __loaded[name] = f() end")
    w("    return __loaded[name]")
    w("  end")
    w("  return __real_require(name)")
    w("end")
    w("")

    for name in AGENT_MODULES + SHARED_MODULES:
        w("-- %s (embedded)" % name)
        w('__preload["%s"] = function()' % name)
        w(module_source(name))
        w("end")
        w("")

    w(ENTRY.strip())
    w("")

    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="只校验不写盘")
    args = ap.parse_args()

    src = build()

    # 语法校验：优先用 lua5.3，回退 lua
    lua = None
    for cand in ("lua5.3", "lua"):
        try:
            subprocess.run([cand, "-v"], capture_output=True, check=True)
            lua = cand
            break
        except (FileNotFoundError, subprocess.CalledProcessError):
            continue

    if lua:
        r = subprocess.run([lua, "-e", "local f,e=load(io.read('*a'),'=remote');"
                            "if not f then io.stderr:write(e) os.exit(1) end"],
                           input=src.encode(), capture_output=True)
        if r.returncode != 0:
            print("语法错误:\n" + r.stderr.decode()[:2000])
            return 1
        print("语法 OK (%s)" % lua)
    else:
        print("警告: 没找到 lua 解释器，跳过语法校验")

    n = len(src.encode("utf-8"))
    print("dist/remote.lua: %d 字节, %d 模块" % (n, len(AGENT_MODULES) + len(SHARED_MODULES)))

    if args.check:
        print("--check: 未写盘")
        return 0

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    print("已写入 " + OUT)
    return 0


if __name__ == "__main__":
    sys.exit(main())
