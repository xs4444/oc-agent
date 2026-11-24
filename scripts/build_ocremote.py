#!/usr/bin/env python3
"""
build_ocremote.py — 把 src/shared/ocremote/*.lua 内联进 ocremote 单文件产物。

为什么需要（2026-11-24 内聚审计）
────────────────────────────────
协议原语（escape/unescape/split_envelope/split_first）此前在
remote_debug/remote_host.lua 与 remote_client/remote_client.lua 里
**逐字重复**。抽成 src/shared/ocremote/wire.lua 后，两端必须仍能部署为
**单文件** —— 因为机器人的 package.path 缺 ./lib/?.lua（HANDOFF.md 记录），
运行时 require 不可靠。

做法：源码里写 `local wire = require("ocremote.wire")`，构建时把该 require
替换成内联的模块实现（`local wire = (function() ... end)()`）。

用法
────
    python3 scripts/build_ocremote.py            # 构建两个产物
    python3 scripts/build_ocremote.py --check    # 只校验，不写盘

产物
────
    dist/remote_host.lua      ← remote_debug/remote_host.lua + 内联
    dist/remote_client.lua    ← remote_client/remote_client.lua + 内联

注意：产物是**部署用**的；仓库里的 remote_debug/remote_host.lua 等仍是
源码（含 require）。真机部署时推 dist/ 里的文件。
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHARED_DIR = os.path.join(ROOT, "src", "shared", "ocremote")
DIST_DIR = os.path.join(ROOT, "dist")

# 需要内联的共享模块（模块名 → 文件名）
SHARED_MODULES = {
    "ocremote.wire": "wire.lua",
    "ocremote.clock": "clock.lua",
    "ocremote.files": "files.lua",
    "ocremote.transport": "transport.lua",
}

# 构建目标：源文件 → 产物名
TARGETS = [
    ("remote_debug/remote_host.lua", "remote_host.lua"),
    ("remote_client/remote_client.lua", "remote_client.lua"),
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
        local X = require("ocremote.wire")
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
                f"  -- ── inlined {mod_name} (build_ocremote.py) ──\n"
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
    print(f"  BUILT {out_name}: {len(src)} bytes, {total} module(s) inlined")
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="只校验，不写盘")
    args = ap.parse_args()

    print("build_ocremote: inlining shared modules")
    ok = True
    for src_rel, out_name in TARGETS:
        if not build_one(src_rel, out_name, args.check):
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
