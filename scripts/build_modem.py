#!/usr/bin/env python3
"""
build_modem.py — 把 src/shared/shared/*.lua 内联进 modem 单文件产物。

为什么需要（2026-11-24 内聚审计）
────────────────────────────────
协议原语（escape/unescape/split_envelope/split_first）此前在
modem/host/host.lua 与 modem/client/client.lua 里
**逐字重复**。抽成 src/shared/shared/wire.lua 后，两端必须仍能部署为
**单文件** —— 因为机器人的 package.path 缺 ./lib/?.lua（HANDOFF.md 记录），
运行时 require 不可靠。

做法：源码里写 `local wire = require("shared.wire")`，构建时把该 require
替换成内联的模块实现（`local wire = (function() ... end)()`）。

用法
────
    python3 scripts/build_modem.py            # 构建两个产物
    python3 scripts/build_modem.py --check    # 只校验，不写盘

产物
────
    dist/host.lua      ← modem/host/host.lua + 内联
    dist/client.lua    ← modem/client/client.lua + 内联

注意：产物是**部署用**的；仓库里的 modem/host/host.lua 等仍是
源码（含 require）。真机部署时推 dist/ 里的文件。
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHARED_DIR = os.path.join(ROOT, "src", "shared", "shared")
DIST_DIR = os.path.join(ROOT, "dist")

# 需要内联的共享模块（模块名 → 文件名）
SHARED_MODULES = {
    "shared.wire": "wire.lua",
    "shared.clock": "clock.lua",
    "shared.files": "files.lua",
    "shared.transport": "transport.lua",
    "shared.libs": "libs.lua",
}

# 构建目标：源文件 → 产物名
TARGETS = [
    ("modem/host/host.lua", "host.lua"),
    ("modem/client/client.lua", "client.lua"),
    ("modem/client/discover.lua", "discover.lua"),
]


def read_module(name):
    """读共享模块源码，剥掉 return M 之外的东西保留原样。"""
    path = os.path.join(SHARED_DIR, SHARED_MODULES[name])
    with open(path, encoding="utf-8") as f:
        src = f.read()
    return src


def inline_module(src, mod_name, mod_src):
    """把 `require("<mod_name>")` 替换成内联 IIFE。

    匹配形式：
        local X = require("shared.wire")
        local X = require('ocremote.wire')
    替换为：
        local X = (function() <mod_src> end)()
    """
    # 模块源码里已有 `local M = {}` 和 `return M`，直接包进 IIFE 即可
    pattern = re.compile(
        r'(local\s+(\w+)\s*=\s*)require\(\s*["\']' + re.escape(mod_name) + r'["\']\s*\)'
    )

    def repl(m):
        prefix, var = m.group(1), m.group(2)
        indented = "\n".join("  " + line if line.strip() else line
                             for line in mod_src.splitlines())
        return (f"{prefix}(function()\n"
                f"  -- ── inlined {mod_name} (build_modem.py) ──\n"
                f"{indented}\n"
                f"end)()")

    new_src, count = pattern.subn(repl, src)
    return new_src, count


def build_one(src_rel, out_name, check_only):
    src_path = os.path.join(ROOT, src_rel)
    with open(src_path, encoding="utf-8") as f:
        src = f.read()

    total = 0
    for mod_name in SHARED_MODULES:
        mod_src = read_module(mod_name)
        src, n = inline_module(src, mod_name, mod_src)
        total += n
        if n == 0:
            print(f"  WARN {src_rel}: no require(\"{mod_name}\") found", file=sys.stderr)

    # 校验语法（用 lua5.3 的 load，避免依赖 luac 路径）
    import subprocess
    proc = subprocess.run(
        ["lua5.3", "-e", "local f,e=load(io.read('a'),'=chunk'); if not f then io.stderr:write(e) os.exit(1) end"],
        input=src.encode("utf-8"), capture_output=True,
    )
    if proc.returncode != 0:
        print(f"  FAIL {src_rel}: syntax error after inline", file=sys.stderr)
        print(proc.stderr.decode("utf-8", "replace"), file=sys.stderr)
        return False

    if check_only:
        print(f"  OK   {src_rel}: {total} module(s) inlined, syntax valid")
        return True

    os.makedirs(DIST_DIR, exist_ok=True)
    out_path = os.path.join(DIST_DIR, out_name)
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    # 必须报**字节数**，不是字符数：源码含大量中文注释（1 字符 = 3 字节），
    # len(src) 给出的是字符数，比实际落地尺寸小 28%。
    # 2026-11-29 实测：host.lua 报 76,329 字符，实际 96,967 字节。
    nbytes = len(src.encode("utf-8"))
    print(f"  BUILT {out_name}: {nbytes} bytes, {total} module(s) inlined")
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="只校验，不写盘")
    args = ap.parse_args()

    print("build_modem: inlining shared modules")
    ok = True
    for src_rel, out_name in TARGETS:
        if not build_one(src_rel, out_name, args.check):
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
