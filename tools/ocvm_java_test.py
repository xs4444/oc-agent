#!/usr/bin/env python3
"""
ocvm_java_test.py — 在**真正的 OpenComputers 虚拟机**里跑我们的代码

## 为什么需要它

项目里原有的 `ocvm`（C++）**没有真实网络**：`drivers/internet_http.cpp` 287 行
零 socket 调用，`components/internet.cpp:51` 直接返回
"tcp connections are unavailable"。所以 HTTP 那条路（`remote.lua` ⇄ relay ⇄
SSH 前端）一直只能用 Python 伪造游戏端来测。

本机 `~/oc-test/OpenComputersVM.jar` 是另一套 VM（Java），它的
`vm/computer/components/Internet.class` 用真正的
`java.net.HttpURLConnection` + `java.net.Socket`，所以能跑真实 HTTP。

## 它的关键特性（都实测过）

- Lua 5.2（LuaJ），OpenOS 1.7.2 —— 生产是 Lua 5.3 / OpenOS 1.8.9，见"差异"
- 2 台机器，各带 gpu/screen/computer/filesystem/eeprom/keyboard/modem/tunnel/internet
- **硬盘是宿主机目录**：`Machines/MachineN/HDD/` 可以直接读写
- GUI（JavaFX），默认关机

## 怎么自动化

1. **开机**：不用点鼠标。`vm.computer.Machine.boot()` 是 public，守卫只有
   `if (started) return`。`AutoPower.java` 继承 `vm.Main`，在 `start()` 之后
   自动对每台机器调 `boot()`，并给窗口设标题 `OCVM-M<i>`。
   （实测 `powerButton.fire()` **只改按钮视觉状态，机器不启动**——别用。）
2. **输入**：`xdotool type --window <id>` 打进机器窗口，合成事件能到 JavaFX。
3. **输出**：让机器把结果写进硬盘文件，宿主机直接读——不依赖截屏/OCR。

## 用法

    python3 tools/ocvm_java_test.py            # 跑全部
    python3 tools/ocvm_java_test.py --keep     # 跑完不关 VM

前置：`/tmp/jfx` 指向系统 JavaFX 11 jar（见 ensure_javafx），

## 差异（重要，别把结论套到生产上）

| | 本 VM | 生产（GTNH 2.9.1） |
|---|---|---|
| Lua | 5.2（LuaJ） | 5.3 |
| OpenOS | 1.7.2 | 1.8.9 |

我们的 Lua 源码没有 5.3 专用语法（无 `//`、无位运算、无 `utf8.`），
所以 `remote.lua` 能在这个 5.2 环境里原样跑起来——**但这不能替代真机验证**。
"""

import argparse
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

OC_TEST = os.path.expanduser("~/oc-test")
VM_HOME = os.path.expanduser("~/OpenComputersVM")
DEFAULT_JAR = os.path.join(OC_TEST, "OpenComputersVM_patched.jar")
JFX_DIR = "/tmp/jfx"


def log(msg):
    print("[%s] %s" % (time.strftime("%H:%M:%S"), msg), flush=True)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def wait_for(fn, timeout, interval=0.3, desc=""):
    end = time.time() + timeout
    while time.time() < end:
        try:
            v = fn()
        except Exception:
            v = None
        if v:
            return v
        time.sleep(interval)
    return None


def sh(cmd, **kw):
    return subprocess.run(cmd, shell=isinstance(cmd, str),
                          capture_output=True, text=True, **kw)


def ensure_autopower(jar):
    """编译 tools/ocvm_java/AutoPower.java（继承 vm.Main，自动开机）。

    源码入库、class 不入库：class 依赖具体 jar 且 Java 版本敏感。
    已经比源码新就跳过。
    """
    src = os.path.join(HERE, "ocvm_java", "AutoPower.java")
    out = os.path.join(HERE, "ocvm_java", "classes")
    cls = os.path.join(out, "AutoPower.class")
    if os.path.exists(cls) and os.path.getmtime(cls) > os.path.getmtime(src):
        return out
    os.makedirs(out, exist_ok=True)
    r = sh(["javac", "--module-path", JFX_DIR,
            "--add-modules",
            "javafx.controls,javafx.fxml,javafx.graphics,javafx.media",
            "-cp", jar, "-d", out, src])
    if r.returncode != 0:
        raise RuntimeError("AutoPower 编译失败:\n%s" % (r.stderr or r.stdout)[:800])
    log("AutoPower 已编译 -> %s" % out)
    return out


def ensure_javafx():
    """Java 21 不自带 JavaFX；系统装的 JavaFX 11 在 /usr/share/java，
    但那里同时有 javafx-media.jar 和 javafx-media-11.jar，
    直接当 module-path 会 "Two versions of module javafx.media found"。
    所以建一个只含 -11 的目录。"""
    os.makedirs(JFX_DIR, exist_ok=True)
    for m in ("base", "controls", "graphics", "fxml", "media"):
        src = "/usr/share/java/javafx-%s-11.jar" % m
        dst = os.path.join(JFX_DIR, "javafx-%s-11.jar" % m)
        if os.path.exists(src) and not os.path.exists(dst):
            os.symlink(src, dst)
    return all(os.path.exists(os.path.join(JFX_DIR, f))
               for f in os.listdir(JFX_DIR))


class JavaOCVM:
    """驱动一台 Java 版 OpenComputers 虚拟机。"""

    def __init__(self, jar=DEFAULT_JAR, display=":77", machine=1,
                 vm_home=VM_HOME, delay=5.0):
        self.jar = jar
        self.display = display
        self.machine = machine
        self.vm_home = vm_home
        self.delay = delay
        self.hdd = os.path.join(vm_home, "Machines", "Machine%d" % machine, "HDD")
        self.proc = None
        self.win = None

    # ── 生命周期 ──

    def start(self):
        ensure_javafx()
        ap_classes = ensure_autopower(self.jar)
        env = dict(os.environ, DISPLAY=self.display)
        cmd = ["java",
               "--module-path", JFX_DIR,
               "--add-modules", "javafx.controls,javafx.fxml,javafx.graphics,javafx.media",
               "-cp", "%s:%s" % (self.jar, ap_classes),
               "AutoPower", "--delay", str(self.delay),
               "--only", str(self.machine)]
        self.logf = open("/tmp/ocvm_java.log", "w")
        self.proc = subprocess.Popen(cmd, cwd=OC_TEST, env=env,
                                     stdout=self.logf, stderr=subprocess.STDOUT)
        log("VM 启动中 (pid %d, machine %d, DISPLAY %s)"
            % (self.proc.pid, self.machine, self.display))

    def wait_boot(self, timeout=90):
        """等机器开机并出现 shell：靠窗口标题 + 屏幕非全黑判定。"""
        title = "OCVM-M%d" % self.machine

        def find_win():
            r = sh(["xdotool", "search", "--name", title],
                   env=dict(os.environ, DISPLAY=self.display))
            ids = [x for x in r.stdout.split() if x.strip()]
            return ids[-1] if ids else None

        self.win = wait_for(find_win, timeout, desc=title)
        if not self.win:
            return False, "找不到窗口 %s" % title
        # 等屏幕出现文字（OpenOS 启动横幅）
        def screen_has_text():
            png = "/tmp/_ocvm_probe.png"
            sh(["import", "-window", self.win, png],
               env=dict(os.environ, DISPLAY=self.display))
            r = sh(["convert", png, "-colorspace", "Gray",
                    "-format", "%[fx:maxima]", "info:"])
            try:
                return float(r.stdout.strip()) > 0.5
            except ValueError:
                return False

        ok = wait_for(screen_has_text, timeout, 1.0)
        if not ok:
            return False, "窗口存在但屏幕一直是黑的（可能没开机）"
        return True, self.win

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        try:
            self.logf.close()
        except Exception:
            pass

    # ── 文件（硬盘就是宿主机目录）──

    def path(self, vm_path):
        return os.path.join(self.hdd, vm_path.lstrip("/"))

    def put(self, vm_path, content):
        p = self.path(vm_path)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            f.write(content)

    def get(self, vm_path, default=None):
        p = self.path(vm_path)
        if not os.path.exists(p):
            return default
        with open(p, encoding="utf-8", errors="replace") as f:
            return f.read()

    # ── 在机器里执行 ──

    def type_cmd(self, text, enter=True):
        """往机器窗口打字。用 --window 定向，避免串到别的窗口。"""
        env = dict(os.environ, DISPLAY=self.display)
        sh(["xdotool", "windowfocus", self.win], env=env)
        # 先点一下屏幕中央让键盘焦点进屏幕节点
        sh(["xdotool", "mousemove", "--window", self.win, "300", "200"], env=env)
        sh(["xdotool", "click", "1"], env=env)
        time.sleep(0.4)
        r = sh(["xdotool", "type", "--window", self.win,
                "--delay", "25", text], env=env)
        if r.returncode != 0:
            raise RuntimeError("xdotool type 失败: %s" % r.stderr[:200])
        if enter:
            time.sleep(0.3)
            sh(["xdotool", "key", "--window", self.win, "Return"], env=env)

    def run_lua(self, code, timeout=120, tag="h"):
        """把 Lua 代码写进硬盘 -> 在机器里跑 -> 读回输出。

        完成判定用哨兵文件，不靠屏幕轮询也不会和上一条命令串。
        """
        done = "/home/_%s.done" % tag
        out = "/home/_%s.out" % tag
        for f in (done, out):
            try:
                os.remove(self.path(f))
            except OSError:
                pass
        self.put("/home/_%s.lua" % tag, code)
        self.type_cmd("lua /home/_%s.lua > %s 2>&1; echo ok > %s"
                      % (tag, out, done))
        got = wait_for(lambda: os.path.exists(self.path(done)), timeout, 0.4)
        if not got:
            return None, "超时（%ds）；已有输出: %r" % (
                timeout, (self.get(out) or "")[:300])
        return self.get(out, ""), None


# ── 测试 ────────────────────────────────────────────────────────────


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true", help="跑完不关 VM")
    ap.add_argument("--display", default=":77")
    ap.add_argument("--machine", type=int, default=1)
    ap.add_argument("--jar", default=DEFAULT_JAR)
    args = ap.parse_args()

    results = []

    def chk(name, ok, detail=""):
        results.append((name, bool(ok)))
        print("  %-30s %s  %s"
              % (name, "PASS" if ok else "FAIL", str(detail)[:100]), flush=True)

    if not os.path.exists(args.jar):
        print("缺 VM jar: %s" % args.jar)
        return 2

    vm = JavaOCVM(jar=args.jar, display=args.display, machine=args.machine)
    relay = None
    httpd = None
    ssh_sock = None
    http_port = free_port()
    relay_port = free_port()
    ssh_port = free_port()
    tmp_http = tempfile.mkdtemp(prefix="ocvm_http_")

    try:
        # ── 起宿主 HTTP 服务（给 internet 测试用）──
        with open(os.path.join(tmp_http, "index.html"), "w") as f:
            f.write("HELLO-FROM-HOST")
        httpd = subprocess.Popen(
            [sys.executable, "-m", "http.server", str(http_port),
             "--bind", "127.0.0.1"], cwd=tmp_http,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_for(lambda: _port_open(http_port), 10)

        # ── 起 VM ──
        vm.start()
        ok, info = vm.wait_boot(120)
        chk("T1_boot_opensos", ok, info)
        if not ok:
            return _summary(results)

        # ── T2 真实 internet ──
        code = '''
local internet = require("internet")
local ok, h = pcall(function() return internet.request("http://127.0.0.1:%d/") end)
if not ok then print("REQ_ERR " .. tostring(h)) return end
local body = ""
for chunk in h do body = body .. chunk end
print("BODY=" .. body)
''' % http_port
        out, err = vm.run_lua(code, 90, "net")
        chk("T2_real_internet", out and "HELLO-FROM-HOST" in out, err or out)

        # ── 把我们的模块放进 VM ──
        # 注意目录深度：src/shared/shared/*.lua 里的模块名是 "shared.clock"，
        # 要落到 /lib/shared/clock.lua。直接 copytree(src/shared) 会变成
        # /lib/shared/shared/clock.lua —— require("shared.clock") 找不到。
        pairs = [("src/agent", "/lib/agent"), ("src/shared/shared", "/lib/shared")]
        for src_rel, vm_dst in pairs:
            src = os.path.join(ROOT, src_rel)
            dst = vm.path(vm_dst)
            if os.path.isdir(src):
                shutil.rmtree(dst, ignore_errors=True)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.copytree(src, dst)
        for f in ("tools.lua",):
            s = os.path.join(ROOT, "src", "agent", f)
            if os.path.exists(s):
                shutil.copy(s, vm.path("/lib/agent/" + f))

        # ── 起 relay（带 SSH 前端）──
        import remote_server
        import threading
        from http.server import ThreadingHTTPServer
        token = "vmtok"
        state = remote_server.State(token, hold=3, allow_emoji=True)
        srv = ThreadingHTTPServer(("127.0.0.1", relay_port),
                                  remote_server.make_handler(state))
        srv.daemon_threads = True
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        relay = srv
        import ssh_relay
        ssh_sock, _ = ssh_relay.serve(
            "http://127.0.0.1:%d" % relay_port, token, ssh_port, None, "oc",
            "127.0.0.1", os.path.join(tempfile.gettempdir(), "_ocvm_hostkey"))

        # ── T3 remote.lua 起来并对 relay 轮询 ──
        code = '''
local ok, remote = pcall(dofile, "/lib/agent/remote.lua")
if not ok then print("LOAD_ERR " .. tostring(remote)) return end
local started, err = remote.start({url = "http://127.0.0.1:%d", token = "%s"})
print("START=" .. tostring(started) .. " ERR=" .. tostring(err))
-- 保持进程活着，否则线程一起死
for i = 1, 600 do os.sleep(0.5) end
''' % (relay_port, token)
        vm.put("/home/_remote_boot.lua", code)
        try:
            os.remove(vm.path("/home/_remote_boot.out"))
        except OSError:
            pass
        vm.type_cmd("lua /home/_remote_boot.lua > /home/_remote_boot.out 2>&1")
        # 等它真的开始轮询（或报错）
        wait_for(lambda: (vm.get("/home/_remote_boot.out") or "").strip(),
                 20, 0.5)
        boot_out = vm.get("/home/_remote_boot.out", "")
        if "START=true" not in boot_out:
            chk("T3_remote_start", False, boot_out[:200] or "(无输出)")
            return _summary(results)

        ok_ping, pong = _relay_call("http://127.0.0.1:%d" % relay_port, token,
                                    "ping", {}, 60)
        chk("T3_remote_ping", ok_ping and pong and "OpenOS" in str(pong),
            pong if ok_ping else "")

        # ── T4 各 op ──
        vm.put("/home/_probe.txt", "PROBE-CONTENT-123")
        ok_r, r = _relay_call("http://127.0.0.1:%d" % relay_port, token,
                              "read", {"path": "/home/_probe.txt"}, 60)
        chk("T4a_read", ok_r and "PROBE-CONTENT-123" in str(r), r)

        ok_w, w = _relay_call("http://127.0.0.1:%d" % relay_port, token,
                              "write", {"path": "/home/_w.txt",
                                        "content": "WRITTEN"}, 60)
        chk("T4b_write", ok_w and vm.get("/home/_w.txt", "") == "WRITTEN",
            vm.get("/home/_w.txt", ""))

        ok_e, e = _relay_call("http://127.0.0.1:%d" % relay_port, token,
                              "exec", {"command": "echo EXEC-OK"}, 60)
        chk("T4c_exec", ok_e and "EXEC-OK" in str(e), str(e)[:80])

        ok_l, l = _relay_call("http://127.0.0.1:%d" % relay_port, token,
                              "list", {"path": "/home"}, 60)
        chk("T4d_list", ok_l and "_probe.txt" in str(l), str(l)[:80])

        # ── T5 SSH exec 打真 VM ──
        import paramiko
        try:
            c = paramiko.SSHClient()
            c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
            c.connect("127.0.0.1", port=ssh_port, username="oc",
                      password=token, allow_agent=False, look_for_keys=False,
                      timeout=20)
            _i, o, _e = c.exec_command("echo SSH-TO-REAL-OC", timeout=90)
            body = o.read().decode("utf-8", "replace")
            chk("T5_ssh_exec", "SSH-TO-REAL-OC" in body, body.strip()[:60])

            # ── T6 SSH sftp 打真 VM ──
            sftp = c.open_sftp()
            names = sftp.listdir("/home")
            with sftp.open("/home/_probe.txt", "r") as f:
                f.prefetch()
                got = f.read().decode("utf-8", "replace")
            chk("T6_ssh_sftp", "_probe.txt" in names and "PROBE-CONTENT" in got,
                "names=%d got=%r" % (len(names), got[:30]))
            c.close()
        except Exception as ex:
            chk("T5_ssh_exec", False, repr(ex)[:90])
            chk("T6_ssh_sftp", False, repr(ex)[:90])

    except Exception:
        traceback.print_exc()
    finally:
        if ssh_sock:
            try:
                ssh_sock.close()
            except Exception:
                pass
        if relay:
            relay.shutdown()
        if httpd:
            httpd.terminate()
        if not args.keep:
            vm.stop()
        shutil.rmtree(tmp_http, ignore_errors=True)

    return _summary(results)


def _port_open(port):
    try:
        s = socket.create_connection(("127.0.0.1", port), 0.5)
        s.close()
        return True
    except OSError:
        return False


def _relay_call(base, token, op, args, timeout=60):
    """走 relay 的 HTTP 接口下发一个 op 并等结果（复用 remote_server 的原语）。"""
    import remote_server
    from urllib.parse import quote
    try:
        r = remote_server.http_json("%s/cmd?token=%s" % (base, quote(token)),
                                    {"op": op, "args": args})
    except Exception as e:
        return False, "relay 不可达: %s" % e
    rid = r.get("id")
    if not rid:
        return False, r.get("error") or "no id"
    deadline = time.time() + timeout + 30
    rec = remote_server.wait_result(base, quote(token), rid, deadline)
    if not rec:
        return False, "超时"
    if rec.get("lost"):
        return False, "lost"
    return bool(rec.get("ok", True)), remote_server.fetch_all(
        base, quote(token), rec, deadline)


def _summary(results):
    if not results:
        print("\n没有结果")
        return 1
    passed = sum(1 for _n, ok in results if ok)
    print("\n=== 结果: %s (%d/%d) ==="
          % ("PASS" if passed == len(results) else "FAIL", passed, len(results)))
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
