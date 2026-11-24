#!/usr/bin/env python3
"""
verify.py — 一键验证（依赖方向 + 构建完整性 + 语法）。

用法:
    python3 scripts/verify.py            # 快速检查（不跑 ocvm 测试）
    python3 scripts/verify.py --full     # 含 ocvm 端到端测试

CI 应跑 --full。
"""
import argparse
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def run(cmd, desc):
    print(f"\n=== {desc} ===", flush=True)
    print(f"$ {' '.join(cmd)}", flush=True)
    p = subprocess.run(cmd, cwd=ROOT)
    if p.returncode != 0:
        print(f"FAIL: {desc}", file=sys.stderr)
        return False
    print(f"OK: {desc}", flush=True)
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--full", action="store_true", help="含 ocvm 端到端测试")
    args = ap.parse_args()

    ok = True

    # 1. 依赖方向
    ok &= run([sys.executable, "scripts/check_deps.py"], "依赖方向检查")

    # 2. ocremote 构建（内联 + 语法校验）
    ok &= run([sys.executable, "scripts/build_ocremote.py", "--check"],
              "ocremote 构建校验")

    # 3. agent 单文件构建（会写 agent.lua，但语法校验在脚本内部）
    ok &= run(["lua5.3", "scripts/build_single.lua"], "agent 单文件构建")

    # 4. 所有 lua 源文件语法
    print("\n=== Lua 语法检查 ===", flush=True)
    lua_files = []
    for d in ("src", "remote_debug", "remote_client"):
        for root, _, files in os.walk(os.path.join(ROOT, d)):
            for fn in files:
                if fn.endswith(".lua"):
                    lua_files.append(os.path.join(root, fn))
    bad = 0
    for f in lua_files:
        p = subprocess.run(["luac", "-p", f], capture_output=True)
        if p.returncode != 0:
            print(f"  FAIL {os.path.relpath(f, ROOT)}", file=sys.stderr)
            print(p.stderr.decode("utf-8", "replace"), file=sys.stderr)
            bad += 1
    if bad:
        print(f"FAIL: {bad} file(s) with syntax errors", file=sys.stderr)
        ok = False
    else:
        print(f"OK: {len(lua_files)} lua files")

    # 5. 端到端（可选）
    if args.full:
        tests = [
            "ocvm_ops_test.py",
            "ocvm_lua_test.py",
            "ocvm_fileops_test.py",
            "ocvm_disk_test.py",
            "ocvm_cancel_test.py",
            "ocvm_concurrent_test.py",
            "ocvm_hw_test.py",
            "ocvm_discover_test.py",
        ]
        for t in tests:
            path = os.path.join("tools", t)
            if not os.path.exists(os.path.join(ROOT, path)):
                print(f"  SKIP {t} (not found)", flush=True)
                continue
            ok &= run([sys.executable, path], f"端到端 {t}")

    print("\n" + ("=" * 50))
    print("RESULT: " + ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
