#!/usr/bin/env python3
"""
ocvm_drive.py — 用 pty 驱动 ocvm 模拟器（启动 / 发命令 / 抓输出）。

为什么需要它：ocvm 用 raw tty 直接读写 stdin/stdout，没有 socket 接口。
要自动化就必须给一个伪终端，并且：
  1. 必须设置 pty 窗口大小，否则 GPU 报 `unsupported resolution` 直接 kernel panic；
  2. 必须**逐字符**发送并留间隔，否则 ocvm 的键盘驱动会把 "install" 拆成
     `i n s t a l l`（每个字符被当成独立按键事件）；
  3. 回车要发 `\\r` 而不是 `\\n`。

用法:
    python3 tools/ocvm_drive.py <env_name> [命令...]

    # 启动并执行一条命令
    python3 tools/ocvm_drive.py tmp_dev "ls /home"

    # 安装 OpenOS（会自动回答 [Y/n]）
    python3 tools/ocvm_drive.py tmp_dev "install" "Y"

环境变量:
    OCVM_DIR   ocvm 所在目录，默认 ~/oc-test/ocvm
    OCVM_BOOT_TIMEOUT  等待提示符的秒数，默认 90
"""
import os
import pty
import re
import select
import signal
import struct
import sys
import termios
import time
import fcntl

VM_DIR = os.path.expanduser(os.environ.get("OCVM_DIR", "~/oc-test/ocvm"))
BOOT_TIMEOUT = int(os.environ.get("OCVM_BOOT_TIMEOUT", "90"))
PROMPT_PATTERNS = ["/home #", "/home#", "no bootable", "kernel panic"]
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]")

buf = b""


def clean_text():
    return ANSI_RE.sub("", buf.decode("utf-8", "replace"))


def pump(seconds):
    """读 fd 若干秒，累积到 buf。"""
    global buf
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if not r:
            continue
        try:
            data = os.read(fd, 65536)
        except OSError:
            return False
        if not data:
            return False
        buf += data
    return True


def wait_for(patterns, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not pump(0.5):
            return None
        text = clean_text()
        for p in patterns:
            if p in text:
                return text
    return None


def send(text):
    """逐字符发送（ocvm 键盘驱动按字符处理），回车用 \\r。"""
    for ch in text:
        os.write(fd, ch.encode())
        time.sleep(0.05)
    time.sleep(0.3)
    os.write(fd, b"\r")


def main():
    global fd
    if len(sys.argv) < 2:
        print(__doc__)
        return 1

    env_name = sys.argv[1]
    cmds = sys.argv[2:]

    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(VM_DIR)
        os.execv("./ocvm", ["./ocvm", env_name])

    # 关键：设置 pty 窗口大小，否则 GPU 报 unsupported resolution
    winsize = struct.pack("HHHH", 50, 160, 0, 0)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)

    print("=== 等待 boot ===", flush=True)
    out = wait_for(PROMPT_PATTERNS, BOOT_TIMEOUT)
    if out is None:
        print("TIMEOUT: 未等到提示符", flush=True)
        os.kill(pid, signal.SIGKILL)
        return 1
    if "kernel panic" in out or "no bootable" in out:
        print("BOOT FAILED", flush=True)
        print(clean_text()[-2000:], flush=True)
        os.kill(pid, signal.SIGKILL)
        return 1
    print("BOOT OK", flush=True)

    for cmd in cmds:
        print(f"=== 发送: {cmd} ===", flush=True)
        send(cmd)
        pump(3)
        tail = clean_text()[-600:]
        if "[Y/n]" in tail or "[y/N]" in tail:
            print("=== 确认提示，回 Y ===", flush=True)
            send("Y")
            pump(5)

    print("=== 最终输出 ===", flush=True)
    print(clean_text()[-4000:], flush=True)

    os.kill(pid, signal.SIGKILL)
    return 0


if __name__ == "__main__":
    sys.exit(main())
