#!/usr/bin/env python3
"""
check_deps.py — 模块边界检查（防回归）。

背景（2026-11-25 架构审计）
──────────────────────────
项目分三层，依赖方向必须单向：

    ocagent（L2 智能层，跑游戏机）
        ↓ 只允许依赖 shared
    ocremote（L3 远控层，跑机器人 + 游戏机）
        ↓ 只允许依赖 shared
    shared（wire / clock / files / transport）
        ↓ 不依赖任何上层

**禁止的依赖**：
  - ocremote → agent   （机器人上没有 agent，且会造成循环）
  - shared   → agent   （shared 必须是最底层）
  - shared   → ocremote 的非 shared 模块
  - agent    → ocremote 的非 shared 模块（agent 只能用 shared）

**允许的依赖**：
  - agent    → shared
  - ocremote → shared
  - shared   → 无（只用 OC 标准库）

用法:
    python3 scripts/check_deps.py          # 检查，违规则退出码 1
    python3 scripts/check_deps.py --verbose
"""
import argparse
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 各层的源码目录
LAYERS = {
    "agent": [os.path.join(ROOT, "src", "agent")],
    "ocremote": [
        os.path.join(ROOT, "remote_debug"),
        os.path.join(ROOT, "remote_client"),
    ],
    "shared": [os.path.join(ROOT, "src", "shared")],
}

# shared 模块的命名空间前缀
SHARED_PREFIX = "ocremote."

# 允许的依赖：层 → 可依赖的层
ALLOWED = {
    "agent": {"shared"},
    "ocremote": {"shared"},
    "shared": set(),
}

# require("xxx") 的正则
REQUIRE_RE = re.compile(r'require\s*\(\s*["\']([^"\']+)["\']\s*\)')


def classify(module_name):
    """把 require 的模块名归类到层。返回 None 表示外部/标准库。"""
    if module_name.startswith("agent."):
        return "agent"
    if module_name.startswith(SHARED_PREFIX):
        # 区分 shared 模块和 ocremote 的其它模块
        rest = module_name[len(SHARED_PREFIX):]
        if rest in ("wire", "clock", "files", "transport"):
            return "shared"
        return "ocremote"
    return None


def scan_file(path):
    """返回该文件 require 的模块名列表（去重）。"""
    try:
        with open(path, encoding="utf-8") as f:
            src = f.read()
    except (OSError, UnicodeDecodeError):
        return []
    # 去掉行注释和块注释，避免注释里的 require 误报
    src = re.sub(r"--\[\[.*?\]\]", "", src, flags=re.S)
    src = re.sub(r"--[^\n]*", "", src)
    return sorted(set(REQUIRE_RE.findall(src)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    violations = []
    checked = 0

    for layer, dirs in LAYERS.items():
        for d in dirs:
            if not os.path.isdir(d):
                continue
            for root, _, files in os.walk(d):
                for fn in files:
                    if not fn.endswith(".lua"):
                        continue
                    path = os.path.join(root, fn)
                    rel = os.path.relpath(path, ROOT)
                    checked += 1
                    for mod in scan_file(path):
                        target = classify(mod)
                        if target is None:
                            continue  # 外部/标准库
                        if target == layer:
                            continue  # 同层内部依赖，允许
                        if target not in ALLOWED[layer]:
                            violations.append((rel, mod, layer, target))
                        elif args.verbose:
                            print(f"  OK   {rel}: {layer} -> {target} ({mod})")

    print(f"checked {checked} lua files")
    if violations:
        print(f"\n{len(violations)} VIOLATION(S):")
        for rel, mod, src_layer, dst_layer in violations:
            print(f"  FAIL {rel}: {src_layer} -> {dst_layer}  (require \"{mod}\")")
        print("\n依赖方向必须单向：agent/ocremote -> shared，shared 不依赖上层。")
        return 1

    print("OK: dependency directions are clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
