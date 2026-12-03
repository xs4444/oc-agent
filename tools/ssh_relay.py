#!/usr/bin/env python3
"""
ssh_relay.py — SSH 前端：标准 SSH 客户端 → relay → ocremote → 游戏机

## 为什么做（参考 turtleshell 的分层，2026-11-29）

turtleshell（CC 的同类项目）的结构是：
    游戏内 client.lua --WebSocket--> 中继(JVM) --SSH--> 你的 SSH 客户端

关键点：**SSH 不在游戏里跑，在中继上跑**。游戏侧只讲一个简单协议。
加密、密钥交换、终端协商全部发生在中继（真 CPU）上，游戏机完全不知道
"SSH"是什么。

我们复刻这个分层：
    游戏内 remote.lua --HTTP 长轮询--> relay(Python) --SSH--> 你的 SSH 客户端
                                        ↑
                                   本文件（新）

## 能做什么 / 不能做什么（基于实测，不是推测）

能：
  - 标准 SSH 客户端接入（PuTTY / Termius / iTerm / OpenSSH）
  - `ssh -p 2222 oc@host "命令"` 脚本化
  - **SFTP 文件传输**（`sftp` 客户端、WinSCP、VS Code Remote 都能用）
  - 本地/远程端口转发（不走游戏，纯 SSH 隧道能力）
  - **分离的 stdout / stderr**（v0.3.126，走 SSH extended data 流）
  - **真实退出码**（v0.3.126，真程序如 `cat`/`ls` 准确）

不能（限制来自上游 OpenOS 和 ocremote，不是本文件能修的）：
  - **经 `bin/lua.lua` 的命令退出码恒 0**：该包装器 `pcall(script)` 后
    只 `os.exit(false)`，`{reason="terminated", code=7}` 的 `code` 字段
    被丢掉。这是 `bin/lua.lua` 的实现问题，**不是**框架限制——`cat`/
    `ls` 等真程序退出码准确（源码：lib/core/full_filesystem.lua:349-351
    的 `os.exit` + lib/process.lua:67-71 的 xpcall 还原）。
  - **流式输出**：ocremote 是请求-响应（`exec` 返回完整文本），
    SSH channel 只能"跑完再一次性写出"。agent 侧 `shared.exec` 已有
    增量接口（`sink:poll()`），但 relay 的 `/result` 是整包回传。
  - **交互式 shell / PTY**：ocremote 没有终端模型
  - **真正的 scp**（`scp` 走 exec 跑 `scp -t` 协议，我们跑不了）；
    文件传输请用 **sftp**（本文件实现了完整的 sftp 子系统）

## 用法

    # 1. 先起 relay（对游戏那侧）
    python3 tools/remote_server.py serve --token SECRET

    # 2. 同一个进程里再起 SSH（推荐，见 --ssh-port）
    python3 tools/remote_server.py serve --token SECRET --ssh-port 2222

    # 或者单独起（连已有 relay）
    python3 tools/ssh_relay.py --base http://127.0.0.1:8765 --token SECRET \\
        --port 2222

    # 3. 用
    ssh -p 2222 oc@127.0.0.1 "ls /home"
    sftp -P 2222 oc@127.0.0.1

密码默认 = relay 的 token（一个密钥够用）。要分开就用 --password。
主机密钥首次运行自动生成到 `.ssh_host_key`（不进 git）。
"""

import argparse
import json
import os
import socket
import sys
import threading
import time

try:
    import paramiko
except ImportError:
    print("需要 paramiko: pip install paramiko", file=sys.stderr)
    sys.exit(1)

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

# 复用 relay 的 HTTP 原语：走 HTTP 而不是绕过它，是为了白拿 /cmd 上的
# 三道校验（exec 单行、4 字节 UTF-8、线上大小上限）——它们是踩坑换来的。
from remote_server import http_json, wait_result, fetch_all  # noqa: E402

DEFAULT_HOST_KEY = os.path.join(HERE, os.pardir, ".ssh_host_key")
DEFAULT_PORT = 2222

# ocremote 的 exec 默认超时（与 relay 的 /cmd 校验一致）
EXEC_TIMEOUT = 60
OP_TIMEOUT = 30


def log(msg):
    ts = time.strftime("%H:%M:%S")
    print("[%s] [ssh] %s" % (ts, msg), file=sys.stderr, flush=True)


# ── ocremote 调用封装 ────────────────────────────────────────────────


class Ops:
    """把一个 op 发给 relay 并等结果。所有 SSH/SFTP 动作最终落到这里。"""

    def __init__(self, base, token):
        self.base = base.rstrip("/")
        self.token = token

    def call(self, op, args, timeout=OP_TIMEOUT):
        """返回 (ok, text)。ok=False 时 text 是错误信息。"""
        ok, text, _rec = self.call_full(op, args, timeout)
        return ok, text

    def call_full(self, op, args, timeout=OP_TIMEOUT):
        """返回 (ok, text, rec)。rec 是 /result 的完整记录（含 v0.3.126
        的 exec 结构化字段 native/stdout/stderr/code/code_trusted）。"""
        try:
            r = http_json("%s/cmd?token=%s"
                          % (self.base, _q(self.token)),
                          {"op": op, "args": args})
        except Exception as e:
            return False, "relay 不可达: %s" % e, None
        rid = r.get("id")
        if not rid:
            return False, r.get("error") or "relay 未返回 id", None
        if args.get("timeout"):
            timeout = max(int(args["timeout"]), 5)
        deadline = time.time() + timeout + 30  # relay 侧还有 lost_grace
        rec = wait_result(self.base, _q(self.token), rid, deadline)
        if not rec:
            return False, "等待结果超时（%ds）" % timeout, None
        if rec.get("lost"):
            return False, "命令结果丢失（agent 掉线/崩溃/重启）", None
        text = fetch_all(self.base, _q(self.token), rec, deadline)
        return bool(rec.get("ok", True)), text, rec

    # 常用 op 的薄封装

    def ping(self):
        return self.call("ping", {}, 15)

    def exec(self, command, timeout=EXEC_TIMEOUT):
        return self.call("exec", {"command": command, "timeout": timeout},
                         timeout)

    def exec_full(self, command, timeout=EXEC_TIMEOUT):
        """返回 (ok, text, rec)。rec 含分离流与真实退出码（v0.3.126）。"""
        return self.call_full("exec", {"command": command, "timeout": timeout},
                              timeout)

    def read(self, path, offset=0, limit=0):
        args = {"path": path}
        if offset:
            args["offset"] = offset
        if limit:
            args["limit"] = limit
        return self.call("read", args)

    def write(self, path, content):
        return self.call("write", {"path": path, "content": content},
                         EXEC_TIMEOUT)

    def lua(self, code, timeout=OP_TIMEOUT):
        return self.call("lua", {"code": code, "timeout": timeout}, timeout)

    def listdir(self, path):
        """一次往返拿到 name/type/size —— 不用 list op（它只给名字，
        判断类型要 N 次往返）。"""
        code = (
            'local fs = require("filesystem")\n'
            'local p = %s\n'
            'local ok, exists = pcall(fs.exists, p)\n'
            'if not ok or not exists then return "ENOENT" end\n'
            'local out = {}\n'
            'local ok2 = pcall(function()\n'
            '  for name in fs.list(p) do\n'
            '    local full = (p == "/" and "/" or p .. "/") .. name\n'
            '    local isd = false\n'
            '    pcall(function() isd = fs.isDirectory(full) end)\n'
            '    local sz = 0\n'
            '    if not isd then pcall(function() sz = fs.size(full) or 0 end) end\n'
            '    out[#out+1] = name .. "\\t" .. (isd and "d" or "f") .. "\\t" .. sz\n'
            '  end\n'
            'end)\n'
            'if not ok2 then return "EIO" end\n'
            'return "OK\\n" .. table.concat(out, "\\n")\n'
        ) % _lua_str(path)
        ok, text = self.lua(code)
        if not ok:
            return False, text
        if text == "ENOENT":
            return False, "ENOENT"
        if text == "EIO":
            return False, "EIO"
        if not text.startswith("OK\n"):
            return False, "unexpected: %s" % text[:120]
        entries = []
        body = text[3:]
        if body:
            for line in body.split("\n"):
                if not line:
                    continue
                parts = line.split("\t")
                if len(parts) < 3:
                    continue
                try:
                    size = int(parts[2])
                except ValueError:
                    size = 0
                entries.append((parts[0], parts[1] == "d", size))
        return True, entries

    def stat(self, path):
        code = (
            'local fs = require("filesystem")\n'
            'local p = %s\n'
            'local ok, exists = pcall(fs.exists, p)\n'
            'if not ok or not exists then return "ENOENT" end\n'
            'local isd = false\n'
            'pcall(function() isd = fs.isDirectory(p) end)\n'
            'local sz = 0\n'
            'if not isd then pcall(function() sz = fs.size(p) or 0 end) end\n'
            'return (isd and "d" or "f") .. "\\t" .. sz\n'
        ) % _lua_str(path)
        ok, text = self.lua(code)
        if not ok:
            return False, text
        if text == "ENOENT":
            return False, "ENOENT"
        parts = text.split("\t")
        if len(parts) < 2:
            return False, "unexpected: %s" % text[:120]
        try:
            size = int(parts[1])
        except ValueError:
            size = 0
        return True, (parts[0] == "d", size)

    def _lua_bool(self, code):
        ok, text = self.lua(code)
        if not ok:
            return False, text
        return text.strip() == "true", text

    def mkdir(self, path):
        return self._lua_bool(
            'local fs = require("filesystem")\n'
            'local ok, r = pcall(fs.makeDirectory, %s)\n'
            'return tostring(ok and r ~= false)\n' % _lua_str(path))

    def remove(self, path, recursive=False):
        if not recursive:
            return self._lua_bool(
                'local fs = require("filesystem")\n'
                'local ok, r = pcall(fs.remove, %s)\n'
                'return tostring(ok and r ~= false)\n' % _lua_str(path))
        code = (
            'local fs = require("filesystem")\n'
            'local root = %s\n'
            'local function rm(p)\n'
            '  local isd = false\n'
            '  pcall(function() isd = fs.isDirectory(p) end)\n'
            '  if isd then\n'
            '    local kids = {}\n'
            '    pcall(function() for n in fs.list(p) do kids[#kids+1] = n end end)\n'
            '    for _, n in ipairs(kids) do rm(p .. "/" .. n) end\n'
            '  end\n'
            '  pcall(fs.remove, p)\n'
            'end\n'
            'rm(root)\n'
            'local ok, still = pcall(fs.exists, root)\n'
            'return tostring(not (ok and still))\n'
        ) % _lua_str(path)
        return self._lua_bool(code)

    def rename(self, old, new):
        return self._lua_bool(
            'local fs = require("filesystem")\n'
            'local ok, r = pcall(fs.rename, %s, %s)\n'
            'return tostring(ok and r ~= false)\n' % (_lua_str(old), _lua_str(new)))


def _q(s):
    import urllib.parse
    return urllib.parse.quote(s)


def _lua_str(s):
    """Python 字符串 → Lua 字符串字面量。"""
    return '"%s"' % (s.replace("\\", "\\\\").replace('"', '\\"')
                     .replace("\n", "\\n").replace("\r", "\\r"))


# ── SFTP ────────────────────────────────────────────────────────────


class _Handle(paramiko.SFTPHandle):
    """读：首次 read 时把整个文件拉进内存（OC 盘 ≤4MB，可接受）。
    写：全程缓冲，close 时一次 write op 落盘（避免每写一次都往返）。"""

    def __init__(self, ops, path, flags):
        self.ops = ops
        self.path = path
        self.flags = flags
        self._content = None      # 读模式已取内容
        self._wbuf = None         # 写模式缓冲
        super().__init__(flags)

    def stat(self):
        ok, info = self.ops.stat(self.path)
        if not ok:
            return paramiko.SFTPError(paramiko.SFTP_NO_SUCH_FILE, self.path)
        isdir, size = info
        attr = paramiko.SFTPAttributes()
        attr.st_size = size
        attr.st_mode = 0o040755 if isdir else 0o100644
        attr.filename = os.path.basename(self.path)
        return attr

    def read(self, offset, length):
        if self._content is None:
            ok, text = self.ops.read(self.path)
            if not ok:
                return paramiko.SFTPError(paramiko.SFTP_FAILURE, text[:200])
            self._content = text.encode("utf-8", "surrogateescape")
        return self._content[offset:offset + length]

    def write(self, offset, data):
        if self._wbuf is None:
            self._wbuf = bytearray()
            if not (self.flags & os.O_APPEND):
                # 截断写入：不预取旧内容（SFTP 客户端要改文件会先读再整写）
                pass
        if offset > len(self._wbuf):
            self._wbuf.extend(b"\x00" * (offset - len(self._wbuf)))
        self._wbuf[offset:offset + len(data)] = data
        return paramiko.SFTP_OK

    def close(self):
        if self._wbuf is not None:
            text = bytes(self._wbuf).decode("utf-8", "surrogateescape")
            ok, msg = self.ops.write(self.path, text)
            if not ok:
                log("写入 %s 失败: %s" % (self.path, msg[:200]))
        self._content = None
        self._wbuf = None
        return paramiko.SFTP_OK


class OcRemoteSFTP(paramiko.SFTPServerInterface):
    def __init__(self, server, *largs, **kwargs):
        # paramiko 构造方式是 sftp_si(server, *args, **kwargs)
        # （sftp_server.py:128 `self.server = sftp_si(server, *args, **kwargs)`），
        # 这里的 server 是 RelaySSH 实例，ops 挂在它上面。
        self.ops = server.ops
        super().__init__(server, *largs, **kwargs)

    def _err(self, kind, path):
        return paramiko.SFTPError(kind, path)

    def list_folder(self, path):
        ok, entries = self.ops.listdir(path)
        if not ok:
            return self._err(paramiko.SFTP_NO_SUCH_FILE
                             if entries == "ENOENT" else paramiko.SFTP_FAILURE,
                             path)
        out = []
        for name, isd, size in entries:
            a = paramiko.SFTPAttributes()
            a.filename = name
            a.st_size = size
            a.st_mode = 0o040755 if isd else 0o100644
            out.append(a)
        return out

    def stat(self, path):
        ok, info = self.ops.stat(path)
        if ok:
            isd, size = info
            a = paramiko.SFTPAttributes()
            a.st_size = size
            a.st_mode = 0o040755 if isd else 0o100644
            a.filename = os.path.basename(path)
            return a
        # 根目录等：用 list_folder 兜底判断存在性
        ok2, _ = self.ops.listdir(path)
        if ok2:
            a = paramiko.SFTPAttributes()
            a.st_size = 0
            a.st_mode = 0o040755
            a.filename = os.path.basename(path) or "/"
            return a
        return self._err(paramiko.SFTP_NO_SUCH_FILE, path)

    def lstat(self, path):
        return self.stat(path)

    def open(self, path, flags, attr):
        # 只读存在性检查：读不存在的文件直接报错，别等 read 时才失败
        if not (flags & (os.O_WRONLY | os.O_RDWR)):
            ok, _ = self.ops.stat(path)
            if not ok:
                return self._err(paramiko.SFTP_NO_SUCH_FILE, path)
        return _Handle(self.ops, path, flags)

    def remove(self, path):
        ok, msg = self.ops.remove(path, recursive=False)
        return paramiko.SFTP_OK if ok else self._err(
            paramiko.SFTP_PERMISSION_DENIED, msg[:200])

    def rename(self, oldpath, newpath):
        ok, msg = self.ops.rename(oldpath, newpath)
        return paramiko.SFTP_OK if ok else self._err(
            paramiko.SFTP_FAILURE, msg[:200])

    def mkdir(self, path, attr):
        ok, msg = self.ops.mkdir(path)
        return paramiko.SFTP_OK if ok else self._err(
            paramiko.SFTP_PERMISSION_DENIED, msg[:200])

    def rmdir(self, path):
        ok, msg = self.ops.remove(path, recursive=False)
        return paramiko.SFTP_OK if ok else self._err(
            paramiko.SFTP_PERMISSION_DENIED, msg[:200])

    def chattr(self, path, attr):
        # OC 没有权限/时间戳概念；当成成功，别让客户端卡住
        return paramiko.SFTP_OK

    def canonicalize(self, path):
        if not path.startswith("/"):
            path = "/" + path.lstrip("./")
        while "//" in path:
            path = path.replace("//", "/")
        if len(path) > 1 and path.endswith("/"):
            path = path.rstrip("/") or "/"
        return path


# ── SSH 服务端 ──────────────────────────────────────────────────────

BANNER = """\
oc-agent SSH relay (paramiko) — 已连接。

支持:
  ssh -p {port} {user}@<host> "命令"    执行一条命令（OpenOS shell）
  sftp -P {port} {user}@<host>          文件传输（完整支持）

v0.3.126 起:
  - 分离的 stdout / stderr（走 SSH 的 extended data 流）
  - 真实退出码（真程序如 cat/ls 准确；经 bin/lua.lua 的命令恒 0，
    因为该包装器 pcall 后只 os.exit(false)，丢掉了 code 字段）

仍不支持（上游限制）:
  - 交互式 shell / PTY（ocremote 没有终端模型）
  - 流式输出（请求-响应模型，跑完才一次性返回；agent 侧已有增量
    接口，但 relay 的 /result 是整包回传）
  - scp（走 exec 跑 scp -t 协议）；请用 sftp
"""


class RelaySSH(paramiko.ServerInterface):
    def __init__(self, ops, password, port, user):
        self.ops = ops
        self.password = password
        self.port = port
        self.user = user
        self.exec_cmd = None
        self.want_sftp = False
        self.want_shell = False
        self.event = threading.Event()

    # 认证：只有密码（与 turtleshell 一致——它也是 publickeyAuthenticator=null）
    def check_auth_password(self, username, password):
        if username != self.user:
            log("认证失败: 用户名 %r" % username)
            return paramiko.AUTH_FAILED
        if password != self.password:
            log("认证失败: 密码错误")
            return paramiko.AUTH_FAILED
        log("认证通过: %s" % username)
        return paramiko.AUTH_SUCCESSFUL

    def check_auth_publickey(self, username, key):
        return paramiko.AUTH_FAILED

    def get_allowed_auths(self, username):
        return "password"

    def check_channel_request(self, kind, chanid):
        if kind == "session":
            return paramiko.OPEN_SUCCEEDED
        return paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_pty_request(self, channel, term, width, height,
                                  pixelwidth, pixelheight, modes):
        # 接受但忽略（2026-11-29 实测：返回 False 会让客户端在 shell 请求
        # 之前就失败，用户看到的是 "Channel closed" 而不是我们的横幅）。
        # 我们没有终端模型，界面由 check_channel_shell_request 的横幅代替。
        return True

    def check_channel_shell_request(self, channel):
        # 接受但立刻打横幅并关——比"连接被拒"友好。
        # 实际发送交给 handle_connection（统一出口，避免双线程抢同一 channel）。
        self.want_shell = True
        self.event.set()
        return True

    def check_channel_exec_request(self, channel, command):
        try:
            self.exec_cmd = command.decode("utf-8", "replace")
        except Exception:
            self.exec_cmd = str(command)
        self.event.set()
        return True

    def check_channel_subsystem_request(self, channel, name):
        # 不能自己 return True 了事：paramiko 的默认实现会顺带把
        # SFTPServer 构造并 start 起来（server.py:383-389）。
        # 覆盖时先调 super，再记账。
        ok = super().check_channel_subsystem_request(channel, name)
        if ok:
            self.want_sftp = True
            self.event.set()
        return ok


def _serve_exec(chan, ops, command):
    """执行一条命令，把 stdout/stderr 写回**分离的** channel 流。

    v0.3.126: 从"合并流 + 固定 0/1"改为"分离流 + 真实退出码"。
    数据来源是 agent 侧 shared.exec 的结构化回传（report 的
    stdout/stderr/code 字段，经 remote_server 的 /result 透传）。

    兼容性：agent 侧若走 io.popen 回退（native=false），stdout 里已含
    合并后的 stderr、stderr 为空、code 为 None —— 此时退回旧行为
    （全部写 stdout，退出码 0/1），不会比旧版更差。
    """
    tag = command if len(command) <= 80 else command[:77] + "..."
    log("exec: %s" % tag)
    ok, text, rec = ops.exec_full(command)
    rec = rec or {}

    # 分离流：优先用结构化字段；缺失时退回合并文本（旧 agent / 回退路径）
    stdout = rec.get("stdout")
    stderr = rec.get("stderr")
    if stdout is None:
        # 结构化字段缺失（旧 agent / 回退路径 / 体积超限被省略）
        stdout = text or ""
        stderr = ""
    else:
        stdout = stdout or ""
        stderr = stderr or ""

    # 非原生路径（io.popen 回退）时 stderr 已混在 stdout 里，别重复写
    if not rec.get("native"):
        stderr = ""

    if stdout:
        try:
            chan.sendall(stdout.encode("utf-8", "surrogateescape"))
        except Exception as e:
            log("写 stdout 失败: %s" % e)
    if stderr:
        try:
            # paramiko 的 Channel 有独立的 stderr 流（extended data
            # type 1），OpenSSH 客户端会把它渲染成独立的 stderr。
            chan.sendall_stderr(stderr.encode("utf-8", "surrogateescape"))
        except Exception as e:
            log("写 stderr 失败: %s" % e)

    # 退出码：真实值（v0.3.126）。code 缺失（回退路径/旧 agent）时退回 0/1。
    code = rec.get("code")
    if not isinstance(code, int):
        code = 0 if ok else 1
    # 注意：code_trusted=false 表示命令经 bin/lua.lua，该包装器吞掉退出码
    # （恒 0）——这是 bin/lua.lua 的实现问题，不是本通道的限制。
    chan.send_exit_status(code)
    chan.close()


def handle_connection(client, addr, ops, password, port, user, host_key):
    """一个 TCP 连接内可能有多个 channel（exec 一次、再 sftp 一次）。

    两个踩过的坑：
      1. `transport.accept()` 在 **exec/sftp 请求到达之前**就返回 channel，
         此时 server.exec_cmd 还是 None。必须 accept 之后等 server.event，
         否则会误判成"什么请求都没有"直接关掉 —— 客户端看到
         Connection reset by peer。
      2. sftp 的 channel 被 paramiko 的 SFTPServer 线程接管后，
         `transport.accept()` 会超时返回 None；旧代码据此 break 并
         `transport.close()`，把正在跑的 sftp 会话掐断 —— curl 报
         "Could not open directory: Socket error: disconnected"。
         所以进入子系统后要改成"等 transport 自己结束"，而不是等 accept。
    """
    transport = paramiko.Transport(client)
    transport.add_server_key(host_key)
    transport.local_version = "SSH-2.0-OCAGENT-RELAY"
    server = RelaySSH(ops, password, port, user)
    # sftp 子系统由 paramiko 自己的 SFTPServer 驱动，后端换成我们的
    transport.set_subsystem_handler("sftp", paramiko.SFTPServer,
                                    sftp_si=OcRemoteSFTP)
    try:
        transport.start_server(server=server)
    except Exception as e:
        log("握手失败来自 %s: %s" % (addr[0], e))
        transport.close()
        return

    delegated = False   # 是否已经把 channel 交给子系统线程
    try:
        while transport.is_active():
            if delegated:
                # 子系统在自己的线程里跑；等它/客户端收尾。
                time.sleep(0.2)
                if not transport.is_active():
                    break
                continue
            chan = transport.accept(5)
            if chan is None:
                continue
            if not server.event.wait(10):
                log("channel 开了但 10s 内没提 exec/sftp/shell 请求")
                chan.close()
                continue
            server.event.clear()

            if server.want_sftp:
                # paramiko 已在 check_channel_subsystem_request 里
                # 构造并 start 了 SFTPServer，这里不能重复处理。
                server.want_sftp = False
                delegated = True
                log("sftp 会话来自 %s（交给 paramiko SFTPServer）" % addr[0])
                continue
            if server.exec_cmd is not None:
                cmd, server.exec_cmd = server.exec_cmd, None
                _serve_exec(chan, ops, cmd)
            elif server.want_shell:
                server.want_shell = False
                _serve_banner(chan, port, user)
            else:
                chan.close()
    except Exception as e:
        log("会话异常: %s" % e)
    finally:
        try:
            transport.close()
        except Exception:
            pass


def _serve_banner(chan, port, user):
    try:
        chan.sendall(BANNER.format(port=port, user=user).encode("utf-8"))
    except Exception as e:
        log("写横幅失败: %s" % e)
    finally:
        try:
            chan.send_exit_status(0)
            chan.close()
        except Exception:
            pass


def load_host_key(path):
    if os.path.exists(path):
        try:
            return paramiko.RSAKey.from_private_key_file(path)
        except Exception as e:
            log("读主机密钥失败（%s），重新生成" % e)
    log("生成主机密钥: %s" % path)
    key = paramiko.RSAKey.generate(2048)
    key.write_private_key_file(path)
    try:
        os.chmod(path, 0o600)
    except Exception:
        pass
    return key


def serve(base, token, port, password, user, host, host_key_path,
          bind_wait=True):
    """起 SSH 服务端。返回 socket（这样调用方可以自己 close）。"""
    ops = Ops(base, token)

    # 探活必须放后台：ping 要等游戏端上报，游戏端没连时它会阻塞到超时，
    # 把 SSH 启动一起拖住（实测：SSH 端口 45s 内不监听）。
    def _probe():
        ok, text = ops.ping()
        if ok:
            log("relay 探活 OK")
        else:
            log("警告: relay 探活失败（%s）——SSH 已起，命令会报错"
                % str(text)[:120])

    threading.Thread(target=_probe, daemon=True).start()

    host_key = load_host_key(host_key_path)
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((host, port))
    sock.listen(16)
    log("SSH 监听 %s:%d（用户 %s，密码%s）"
        % (host, port, user, "=token" if password is None else "自定义"))

    def _loop():
        while True:
            try:
                client, addr = sock.accept()
            except OSError:
                break
            pw = password if password is not None else token
            threading.Thread(target=handle_connection,
                             args=(client, addr, ops, pw, port, user, host_key),
                             daemon=True).start()

    t = threading.Thread(target=_loop, daemon=True)
    t.start()
    if bind_wait:
        return sock, t
    return sock, t


def main():
    ap = argparse.ArgumentParser(description="SSH 前端（ocremote relay）")
    ap.add_argument("--base", default="http://127.0.0.1:8765",
                    help="relay 的 HTTP 地址（默认 127.0.0.1:8765）")
    ap.add_argument("--token", required=True, help="relay 的 token")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT,
                    help="SSH 端口（默认 %d）" % DEFAULT_PORT)
    ap.add_argument("--bind", default="127.0.0.1",
                    help="SSH 绑定地址（默认 127.0.0.1；要外网用 0.0.0.0）")
    ap.add_argument("--user", default="oc", help="SSH 用户名（默认 oc）")
    ap.add_argument("--password", default=None,
                    help="SSH 密码（默认 = relay token）")
    ap.add_argument("--host-key", default=DEFAULT_HOST_KEY,
                    help="主机密钥路径（默认 .ssh_host_key）")
    args = ap.parse_args()

    sock, _ = serve(args.base, args.token, args.port, args.password,
                    args.user, args.bind, args.host_key)
    print("SSH 已就绪: ssh -p %d %s@%s" % (args.port, args.user, args.bind),
          file=sys.stderr, flush=True)
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        print("", file=sys.stderr)
    finally:
        sock.close()


if __name__ == "__main__":
    main()
