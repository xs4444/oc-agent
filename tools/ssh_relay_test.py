#!/usr/bin/env python3
"""
ssh_relay_test.py — SSH 前端 e2e（SSH 客户端 → ssh_relay → relay → 假游戏端）

## 为什么不走 ocvm

ocvm 的 `internet` 是 mock：`drivers/internet_http.cpp` 287 行**没有任何
socket 调用**（`grep socket|connect|SOCK_` 零匹配），`internet.connect` 直接
返回 "tcp connections are unavailable"（`components/internet.cpp:51`）。
所以 ocvm 里跑不了真实的 HTTP 长轮询，无法与 relay 对接。

## 因此：在 Python 侧伪造游戏端

`ssh_relay` 只依赖 relay 的 HTTP API（/cmd + /result），不关心另一端是谁在
轮询。所以本测试用一个 MockAgent 冒充游戏机：
  - 轮询 /poll 取命令
  - 在临时目录上执行 op（exec 用 subprocess，read/write/list 用文件系统）
  - POST /report 回结果

这样能完整验证：SSH 认证、exec channel、sftp 子系统、我们的 op 映射。

## 测试项

  T1  SSH 认证（错误密码被拒）
  T2  exec channel 返回命令输出
  T3  exec 失败时退出码为真实值（7）
  T3b stdout / stderr 走分离的 channel 流
  T4  sftp list_folder
  T5  sftp 下载文件（read op）
  T6  sftp 上传文件（write op）
  T7  sftp mkdir / rename / remove
  T8  sftp 递归目录列表
  T9  交互式 shell 被拒但给出横幅
"""

import io
import os
import shutil
import socket
import sys
import tempfile
import threading
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

import paramiko  # noqa: E402

import remote_server  # noqa: E402
import ssh_relay  # noqa: E402


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def wait_port(port, timeout=10):
    end = time.time() + timeout
    while time.time() < end:
        try:
            s = socket.create_connection(("127.0.0.1", port), 0.5)
            s.close()
            return True
        except OSError:
            time.sleep(0.05)
    return False


# ── 假游戏端 ────────────────────────────────────────────────────────


class MockAgent(threading.Thread):
    """冒充游戏机：轮询 relay、执行 op、回报结果。"""

    daemon = True

    def __init__(self, base, token, root):
        super().__init__(daemon=True)
        self.base = base.rstrip("/")
        self.token = token
        self.root = root
        self.stop = False
        self.done = 0

    def _p(self, path):
        # 把 OC 的绝对路径映射到临时目录，防测试写坏宿主机
        p = path if path.startswith("/") else "/" + path
        return os.path.join(self.root, p.lstrip("/"))

    def run(self):
        while not self.stop:
            try:
                cmd = remote_server.http_json(
                    "%s/poll?token=%s" % (self.base, self.token), timeout=5)
            except Exception:
                time.sleep(0.05)
                continue
            if not cmd or cmd.get("op") in (None, "noop"):
                continue
            rid, op, args = cmd.get("id"), cmd.get("op"), cmd.get("args") or {}
            ok, result = True, ""
            extra = {}
            try:
                got = self.handle(op, args)
                if len(got) == 3:
                    ok, result, extra = got
                else:
                    ok, result = got
            except Exception:
                ok, result = False, traceback.format_exc()
            payload = {"ok": ok, "result": result}
            payload.update(extra or {})
            try:
                remote_server.http_json(
                    "%s/report?token=%s&id=%s" % (self.base, self.token, rid),
                    payload, timeout=5)
            except Exception:
                pass
            self.done += 1

    def handle(self, op, args):
        if op == "ping":
            return True, "pong"
        if op == "exec":
            import subprocess
            cmd = args.get("command", "")
            # 让 /tmp 之类的路径落在临时目录里
            env = dict(os.environ)
            p = subprocess.run(["sh", "-c", cmd.replace("/home", self.root + "/home")],
                               capture_output=True, text=True, timeout=30, env=env)
            # v0.3.126: 模拟 agent 侧 shared.exec 的结构化回传——
            # 分离流 + 真实退出码。ssh_relay 据此走 sendall_stderr 与
            # send_exit_status(真实码)。
            merged = p.stdout + p.stderr
            extra = {
                "native": True,
                "stdout": p.stdout,
                "stderr": p.stderr,
                "code": p.returncode,
                "code_trusted": True,
                "timed_out": False,
                "streamed": False,
            }
            return p.returncode == 0, merged, extra
        if op == "read":
            fp = self._p(args["path"])
            if not os.path.exists(fp):
                return False, "Error: no such file"
            with open(fp, "r", encoding="utf-8", errors="surrogateescape") as f:
                return True, f.read()
        if op == "write":
            fp = self._p(args["path"])
            os.makedirs(os.path.dirname(fp), exist_ok=True)
            with open(fp, "w", encoding="utf-8", errors="surrogateescape") as f:
                f.write(args.get("content", ""))
            return True, "ok"
        if op == "list":
            dp = self._p(args["path"])
            if not os.path.isdir(dp):
                return False, "Error: not a directory"
            return True, "\n".join(sorted(os.listdir(dp)))
        if op == "lua":
            return self.handle_lua(args.get("code", ""))
        return False, "unknown op: %s" % op

    def handle_lua(self, code):
        """只模拟 ssh_relay 实际用到的那几个 lua 片段。"""
        import re
        # 从 lua 片段里取所有以 / 开头的字符串字面量（跳过 "filesystem" 这类）
        paths = [x.replace("\\\\", "\\")
                 for x in re.findall(r'"(.*?)"', code)
                 if x.startswith("/")]
        if not paths:
            return False, "mock: no path literal in lua"
        path = paths[0]
        if "ENOENT" in code and "fs.list" in code:
            dp = self._p(path)
            if not os.path.exists(dp):
                return True, "ENOENT"
            lines = []
            for name in sorted(os.listdir(dp)):
                full = os.path.join(dp, name)
                isd = os.path.isdir(full)
                sz = 0 if isd else os.path.getsize(full)
                lines.append("%s\t%s\t%d" % (name, "d" if isd else "f", sz))
            return True, "OK\n" + "\n".join(lines)
        if "ENOENT" in code and "fs.size" in code:
            dp = self._p(path)
            if not os.path.exists(dp):
                return True, "ENOENT"
            isd = os.path.isdir(dp)
            sz = 0 if isd else os.path.getsize(dp)
            return True, "%s\t%d" % ("d" if isd else "f", sz)
        if "fs.makeDirectory" in code:
            try:
                os.makedirs(self._p(path), exist_ok=True)
                return True, "true"
            except Exception:
                return True, "false"
        if "fs.rename" in code:
            if len(paths) < 2:
                return False, "mock: rename needs 2 paths"
            try:
                os.rename(self._p(paths[0]), self._p(paths[1]))
                return True, "true"
            except Exception:
                return True, "false"
        if "fs.remove" in code:
            dp = self._p(path)
            try:
                if os.path.isdir(dp) and "for n in fs.list" in code:
                    shutil.rmtree(dp)
                elif os.path.isdir(dp):
                    os.rmdir(dp)
                else:
                    os.remove(dp)
                return True, "true"
            except Exception:
                return True, "false"
        return False, "mock: unhandled lua"


# ── 测试驱动 ────────────────────────────────────────────────────────


def main():
    results = []

    def chk(name, ok, detail=""):
        results.append((name, bool(ok), detail))
        print("  %-28s %s %s" % (name, "PASS" if ok else "FAIL", detail[:90]),
              flush=True)

    tmp = tempfile.mkdtemp(prefix="sshrelay_")
    token = "testsecret123"
    http_port = free_port()
    ssh_port = free_port()

    # relay
    state = remote_server.State(token, hold=2, allow_emoji=True)
    from http.server import ThreadingHTTPServer
    httpd = ThreadingHTTPServer(("127.0.0.1", http_port),
                                remote_server.make_handler(state))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % http_port

    # 假游戏端
    agent = MockAgent(base, token, tmp)
    agent.start()

    # 造几个文件供 sftp 测试
    os.makedirs(os.path.join(tmp, "home", "subdir"), exist_ok=True)
    with open(os.path.join(tmp, "home", "hello.txt"), "w") as f:
        f.write("hello from mock oc\n")
    with open(os.path.join(tmp, "home", "subdir", "nested.txt"), "w") as f:
        f.write("nested content\n")

    # SSH 前端
    hk = os.path.join(tmp, "hostkey")
    sock, _ = ssh_relay.serve(base, token, ssh_port, None, "oc",
                              "127.0.0.1", hk)
    if not wait_port(ssh_port):
        print("SSH 端口没起来", flush=True)
        return 1

    def connect(password=token):
        c = paramiko.SSHClient()
        c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        c.connect("127.0.0.1", port=ssh_port, username="oc",
                  password=password, allow_agent=False, look_for_keys=False,
                  timeout=10)
        return c

    # T1 认证
    try:
        connect(password="wrong")
        chk("T1_bad_password_rejected", False, "错误密码竟然通过了")
    except paramiko.AuthenticationException:
        chk("T1_bad_password_rejected", True)
    except Exception as e:
        chk("T1_bad_password_rejected", False, repr(e)[:60])

    # T2 exec
    try:
        c = connect()
        _in, out, _err = c.exec_command("echo ssh-works", timeout=30)
        body = out.read().decode("utf-8", "replace")
        rc = out.channel.recv_exit_status()
        chk("T2_exec_output", "ssh-works" in body,
            "body=%r rc=%d" % (body.strip()[:40], rc))
        c.close()
    except Exception as e:
        chk("T2_exec_output", False, repr(e)[:80])

    # T3 exec 失败 → **真实**退出码 7（v0.3.126 起不再是 0/1 上限）
    try:
        c = connect()
        _in, out, _err = c.exec_command("exit 7", timeout=30)
        out.read()
        rc = out.channel.recv_exit_status()
        chk("T3_exec_exit_status", rc == 7, "rc=%d (期望真实退出码 7)" % rc)
        c.close()
    except Exception as e:
        chk("T3_exec_exit_status", False, repr(e)[:80])

    # T3b 分离流：stdout 与 stderr 走不同 channel 流
    try:
        c = connect()
        _in, out, err = c.exec_command(
            "echo TO-STDOUT; echo TO-STDERR 1>&2", timeout=30)
        so = out.read().decode("utf-8", "replace")
        se = err.read().decode("utf-8", "replace")
        chk("T3b_separated_streams",
            "TO-STDOUT" in so and "TO-STDERR" not in so
            and "TO-STDERR" in se,
            "stdout=%r stderr=%r" % (so.strip()[:40], se.strip()[:40]))
        c.close()
    except Exception as e:
        chk("T3b_separated_streams", False, repr(e)[:80])

    # T4-T8 sftp
    try:
        c = connect()
        sftp = c.open_sftp()

        names = sftp.listdir("/home")
        chk("T4_sftp_list", "hello.txt" in names and "subdir" in names,
            "names=%s" % names)

        with sftp.open("/home/hello.txt", "r") as f:
            f.prefetch()
            got = f.read().decode("utf-8", "replace")
        chk("T5_sftp_read", got == "hello from mock oc\n", "got=%r" % got[:30])

        with sftp.open("/home/uploaded.txt", "w") as f:
            f.write(b"uploaded via sftp\n")
        disk = open(os.path.join(tmp, "home", "uploaded.txt")).read()
        chk("T6_sftp_write", disk == "uploaded via sftp\n", "disk=%r" % disk[:30])

        sftp.mkdir("/home/newdir")
        made = os.path.isdir(os.path.join(tmp, "home", "newdir"))
        sftp.rename("/home/uploaded.txt", "/home/renamed.txt")
        renamed = os.path.exists(os.path.join(tmp, "home", "renamed.txt"))
        sftp.remove("/home/renamed.txt")
        removed = not os.path.exists(os.path.join(tmp, "home", "renamed.txt"))
        chk("T7_sftp_mkdir_rename_remove", made and renamed and removed,
            "mkdir=%s rename=%s remove=%s" % (made, renamed, removed))

        sub = sftp.listdir("/home/subdir")
        st = sftp.stat("/home/subdir/nested.txt")
        chk("T8_sftp_nested", "nested.txt" in sub and st.st_size == 15,
            "sub=%s size=%s" % (sub, st.st_size))
        c.close()
    except Exception as e:
        chk("T4-T8_sftp", False, repr(e)[:120])
        traceback.print_exc()

    # T9 交互式 shell 被拒但给横幅
    try:
        c = connect()
        tr = c.get_transport()
        chan = tr.open_session()
        chan.get_pty()
        chan.invoke_shell()
        buf = b""
        end = time.time() + 8
        while time.time() < end:
            if chan.recv_ready():
                buf += chan.recv(4096)
            if chan.exit_status_ready() and b"oc-agent SSH relay" in buf:
                break
            time.sleep(0.1)
        text = buf.decode("utf-8", "replace")
        chk("T9_shell_gives_banner", "oc-agent SSH relay" in text,
            "len=%d" % len(text))
        c.close()
    except Exception as e:
        chk("T9_shell_gives_banner", False, repr(e)[:80])

    agent.stop = True
    sock.close()
    httpd.shutdown()
    shutil.rmtree(tmp, ignore_errors=True)

    passed = sum(1 for _n, ok, _d in results if ok)
    print("\n=== 结果: %s (%d/%d) ==="
          % ("PASS" if passed == len(results) else "FAIL", passed, len(results)),
          flush=True)
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
