#!/usr/bin/env python3
"""清理测试进程，绝不误杀自己或父进程。

踩过的坑：`pkill -f <pattern>` / `pgrep -f <pattern>` 会匹配到**发起命令的
那个 shell 自己**（因为它的 argv 里就含 pattern），于是命令自杀、返回
SIGTERM，后续步骤静默不执行。实测在本项目里犯了三次。

所以清理一律走本脚本：按 argv 精确匹配，并排除自身 PID 与父链。
"""
import os
import signal
import sys


def ancestors(pid):
    out = set()
    while pid and pid != 1:
        out.add(pid)
        try:
            with open("/proc/%d/stat" % pid) as f:
                parts = f.read().split()
            pid = int(parts[3])
        except Exception:
            break
    return out


def main():
    pats = sys.argv[1:]
    if not pats:
        print("用法: kill_test_procs.py <pattern> [pattern...]")
        return 2
    me = os.getpid()
    safe = ancestors(me) | {me}
    killed = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid in safe:
            continue
        try:
            with open("/proc/%d/cmdline" % pid, "rb") as f:
                argv = f.read().replace(b"\x00", b" ").decode("utf-8", "replace")
        except Exception:
            continue
        # 跳过本脚本自己的命令行
        if "kill_test_procs" in argv:
            continue
        if any(p in argv for p in pats):
            try:
                os.kill(pid, signal.SIGTERM)
                killed.append((pid, argv[:70]))
            except OSError:
                pass
    for pid, argv in killed:
        print("killed %d  %s" % (pid, argv))
    if not killed:
        print("nothing to kill")
    return 0


if __name__ == "__main__":
    sys.exit(main())
