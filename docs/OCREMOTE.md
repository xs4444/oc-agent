# ocremote — 游戏 ↔ 宿主通道（internet + 隧道 + long-poll）

> **命名**（2026-11-25 修正）：
> - **`ocremote`** = 跨出游戏的通道（本文件）：游戏机 ↔ 宿主（Windows/Linux）
> - **`modem`** = 游戏内局域网通道：游戏机 ↔ 机器人，见 `docs/REMOTE_PROTOCOL.md`
>
> 此前命名反了：`modem` 那层被叫成 `ocremote`，而真正的跨游戏通道没有名字。

## SSH 前端（2026-11-29）

参考 [turtleshell](https://github.com/gingershaped/turtleshell) 的分层：
**SSH 不在游戏里跑，在中继上跑**。游戏侧只讲自己的协议，加密/密钥交换全部
发生在中继（真 CPU）。我们复刻这个结构：

```
游戏内 remote.lua  --HTTP 长轮询-->  relay(Python)  --SSH-->  你的 SSH 客户端
                                      端口 8765              端口 2222（新）
```

启动（同一个进程两个 listener）：

```bash
python3 tools/remote_server.py serve --token SECRET --ssh-port 2222
ssh  -p 2222 oc@<host> "ls /home"
sftp -P 2222 oc@<host>
```

或者单独起：`python3 tools/ssh_relay.py --base http://127.0.0.1:8765 --token SECRET --port 2222`

默认口令 = relay 的 token（`--ssh-password` 可分设）；主机密钥首次自动生成到
`.ssh_host_key`（不进 git）。

### 能做什么

| 能力 | 状态 |
|---|---|
| 标准 SSH 客户端接入（OpenSSH / PuTTY / Termius / curl） | 已验证 |
| `ssh -p 2222 oc@host "命令"` | 已验证（真 openssh） |
| **SFTP 文件传输**（`ls` / `get` / `put` / mkdir / rename / rm） | 已验证（真 openssh + curl） |
| **分离的 stdout / stderr** | v0.3.126（走 SSH extended data 流） |
| **真实退出码** | v0.3.126（真程序准确，见下方坑） |
| 交互式 shell | 不做（见下） |

### 不能做什么（上游限制，不是本模块能修的）

| 限制 | 依据 |
|---|---|
| **经 `bin/lua.lua` 的命令退出码恒 0** | 该包装器 `pcall(script)` 后只 `os.exit(false)`，`{reason="terminated", code=7}` 的 `code` 字段被丢掉。**这是 `bin/lua.lua` 的实现问题，不是框架限制**——`cat`/`ls` 等真程序退出码准确（源码：`lib/core/full_filesystem.lua:349-351` 的 `os.exit` + `lib/process.lua:67-71` 的 xpcall 还原）。agent 侧用 `code_trusted=false` 标注 |
| **不流式** | ocremote 是请求-响应（`exec` 返回完整文本），只能跑完再一次性写出。agent 侧 `shared.exec` 已有增量接口（`sink:poll()`），但 relay 的 `/result` 是整包回传 |
| **无交互式 shell / PTY** | 没有终端模型。请求 PTY 时接受但忽略，shell 通道给一段横幅说明后关闭 |
| **不能用 scp** | `scp -t` 是跑在目标机上的协议程序，我们跑不了；文件传输请用 sftp |

### 退出码与分离流（v0.3.126 变更记录）

**旧结论是错的**。此前文档写"拿不到真实退出码，只能 0/1"，实测依据是
`os.exit(3)` 经 `sh.getLastExitCode()` 返回 0。真实原因是**旧执行路径
`io.popen` 丢掉了退出码**，不是 OpenOS 拿不到：

- `lib/pipe.lua:179-224` 的 `pipe.popen` 只接线 io 并返回一个 buffer，
  **丢弃**子进程协程的返回值；`handle:close()` 也不返回退出码。
- `lib/core/full_shell.lua:8-15` 的 `shell.execute` 本身是
  `process.load(sh, nil, nil, command)` + `process.internal.continue(proc, env, command)`，
  并且**返回**协程的返回值。
- `lib/core/full_filesystem.lua:349-351` 的 `os.exit(code)` 是
  `error({reason="terminated", code=code}, 0)`；`lib/process.lua:67-71`
  的 xpcall 处理器把它还原成 `msg.code or 0` —— 所以协程返回值就是真实退出码。

新路径 `src/shared/shared/exec.lua` 自己 `process.load` 拿子进程协程、
替换 `data.io[1]`/`[2]` 为 sink 表、自己跑 `process.internal.continue`
的等价循环，因此同时拿到**分离流**与**真实退出码**。

实测（真机 OpenOS 1.8.9）：

| 命令 | 退出码 | stdout | stderr |
|---|---|---|---|
| `cat /definitely_not_here` | 1 | （空） | `cat: /definitely_not_here: file not found` |
| `lua /tmp/_pf.lua`（脚本写 OUT/ERR 后 `return 7`） | 0（不可信） | `OUT` | `ERR` |
| `ls /nonexistent` | 2 | （空） | `ls: ...` |

**并发隔离**：`lib/process.lua:106-108` 给每个子进程 `io.dup(fd)` 复制
父进程的 io 表，所以替换子进程的 `data.io` 不影响父进程或其它并发命令，
不需要任何锁。

**流式**：sink 的 `write` **绝不能 yield**（它在子进程协程里被 `print`/
`io.write` 同步调用，yield 会被 `process.internal.continue` 当成"子进程
请求事件"转发，语义错乱），所以只做内存追加。增量接口是 pull 语义的
`sink:poll()`，调用方在子进程让出点之间拉取。协作式调度下子进程不让出时
父进程拿不到增量（`for i=1,1e6 do print(i) end` 全程无 yield），环形缓冲
上限（默认每流 128KB）就是为此存在的内存保险，超限丢最旧并记 `dropped`。

### 实现要点（踩过的四个坑）

1. **`transport.accept()` 早于 exec/sftp 请求返回** —— 此时 `exec_cmd` 还是
   None，据此判断"没请求"会直接关连接，客户端只看到
   `Connection reset by peer`。必须 accept 后等请求事件。
2. **`SFTPServer` 第二个位置参数是 `name` 不是 `server`** —— 直接
   `SFTPServer(chan, backend)` 会静默失效。正确做法是
   `transport.set_subsystem_handler("sftp", SFTPServer, sftp_si=<后端类>)`，
   让 paramiko 默认的 `check_channel_subsystem_request` 去构造并 start。
3. **拒绝 PTY 会让客户端在 shell 请求之前失败**（`Channel closed`），
   用户看不到解释。改成接受 PTY 但忽略。
4. **子系统接管 channel 后 `accept()` 会超时返回 None** —— 旧逻辑据此关闭
   transport，把正在跑的 sftp 掐断（curl 报
   `Could not open directory: Socket error: disconnected`）。进入子系统后
   要改为等 transport 自己结束。


## 1. 连接方向（关键，容易搞反）

**不是宿主连游戏，是游戏连宿主。**

```
宿主（Windows / Linux）
  └─ tools/remote_server.py   ← HTTP **服务端**，监听 127.0.0.1:8765
       ↑
       │ 游戏机**主动** long-poll（GET /poll?token=T）
       │
游戏机（OpenOS）
  └─ src/agent/remote.lua     ← HTTP **客户端**，每 ≤12s 拉一次
```

**为什么必须这样**：OC 的 `internet` 卡**只能做客户端** —— 唯一 API 是
`internet.request(url)`，**没有 `listen`**。所以游戏机不能等宿主来连，
只能主动连出去。

**这就是 long-poll 架构的根本原因**：游戏机问"有命令吗？"，宿主有就返回，
没有就 hold 住（默认 12s），避免空转。

## 2. 隧道的作用

**问题**：游戏机在 GTNH 服务器上，宿主在本地，中间隔着公网；宿主没有公网 IP。

**解法**：SakuraFrp 反向隧道。

```
宿主: 127.0.0.1:8765（本地监听）
    ↓ frpc 主动连出去建立隧道
公网: https://<node>.natfrp.com:<port>
    ↑ 游戏机 internet.request() 连这里
```

**注意**：隧道是 **frpc 主动连出去**建立的，所以宿主不需要公网 IP、不需要
端口转发。

**国内节点必须 https** —— http 会被 natfrp 拦成 501。

## 3. 协议（HTTP，非 v6）

与 `modem` 的 v6 协议**完全不同**，这里是普通 HTTP + JSON：

| 端点 | 方法 | 作用 |
|---|---|---|
| `/poll?token=T` | GET | 游戏机拉命令；服务端 hold ≤12s |
| `/report?token=T&id=I` | POST | 游戏机回传结果 `{"ok":bool,"result":"..."}` |
| `/cmd?token=T` | POST | 宿主入队命令 `{"op":...,"args":{...}}` |
| `/result?token=T&id=I` | GET | 宿主查询结果 |

**`/report` 的可选字段**（v0.3.126 新增，旧客户端忽略即可）：

| 字段 | 来源 | 含义 |
|---|---|---|
| `stdout` / `stderr` | `shared.exec` | 分离的两路输出（未分页，受每流 128KB 环形缓冲约束） |
| `code` | `shared.exec` | 真实退出码（整数） |
| `code_trusted` | `shared.exec` | `false` = 命令经 `bin/lua.lua`，退出码恒 0 不可信 |
| `native` | `shared.exec` | `false` = 走了 `io.popen` 回退（stderr 已合并、无退出码） |
| `timed_out` / `streamed` | `shared.exec` | 超时标记 / 是否用了增量 tap |

**注意**：这些字段只在 `result` 未触发分页（≤64KB）时附带——分页只作用于
合并后的 `result` 字符串，避免双份大字段撑爆 poll 响应。

**op 列表**（8 个，`ALLOWED_OPS`）：

| op | 作用 | 备注 |
|---|---|---|
| `ping` | 探活 | 返回 uptime/free_mem/total_mem/os |
| `exec` | 跑 shell 命令 | **子进程**（`process.load` 原生路径），分离流 + 真实退出码 |
| `read` | 读文件 | 支持 offset/limit |
| `write` | 写文件 | |
| `list` | 列目录 | 纯 Lua `filesystem.list`，不走 shell |
| `lua` | **同进程**执行 Lua | 能操作 TUI/会话/组件 |
| `tool` | 调 agent 的 12 个工具 | 通用入口，见下 |
| `fetch` | 大结果分页续取 | 结果 >64KB 时用 |

### `lua` vs `exec`（关键区别）

| | `exec` | `lua` |
|---|---|---|
| 执行位置 | **子进程**（`process.load` 起独立协程） | **与 agent 同一个 Lua VM** |
| 能看到 agent 内部吗 | | `package.loaded["agent.tui"]` 可达 |
| 能操作 TUI 吗 | | `tui.setInputBuffer()` + `event.push("key_down")` |
| 能调 agent 工具吗 | | `require("agent.tools")` |
| 分离 stdout/stderr | 是（v0.3.126） | 否（`print` 进 TUI） |
| 真实退出码 | 是（`bin/lua.lua` 例外） | 否（`return` 值即结果） |

**`lua` 是"控制 agent 本身"的唯一途径** —— 养蜂调试走的就是它。

### `tool` op（通用工具入口）

```lua
{op="tool", args={name="web_search", args={query="..."}}}
```

**为什么需要**：此前 `execute_op` 只把 `exec`/`read`/`write` 三个 op 映射到
tool 层，agent 注册的 12 个工具里**有 9 个远程不可达**。为每个工具加一个 op
既冗长又易漏，故改为通用入口。

**现在 12 个工具全部可达**，且新增工具不用加 op。

## 4. 代码位置

| 组件 | 路径 | 跑在哪 |
|---|---|---|
| 控制服务器 | `tools/remote_server.py` | 宿主 |
| agent 侧客户端 | `src/agent/remote.lua` | 游戏机 |
| 隧道 | frpc（docker 容器 `ocremote`） | 宿主 |

**注意**：`src/agent/remote.lua` 是 `agent.lua` 单文件的一部分（由
`scripts/build_single.lua` 内联），不是独立部署的文件。

## 5. 与 modem 通道的关系

**两条通道是串联的**：

```
我（LLM）
  → tools/remote_server.py（宿主）
    → 隧道
      → 游戏机的 agent.lua（internet 卡 long-poll）
        → 游戏机的 modem/client/client.lua（本地 dofile，不走网络）
          → modem 8100
            → 机器人的 modem/host/host.lua
```

**注意**：`agent.lua` 和 `modem/client/client.lua` **都在游戏机上**，
它们之间是**本地函数调用**，不走网络。

## 6. 真机约束（实测）

| 约束 | 说明 |
|---|---|
| **机器人没有 internet 卡** | `component.list` 无 `internet`；`exec` 子进程报 `no primary internet card found` |
| **世界必须 ticking** | OC 的 internet 请求在世界暂停时挂起 |
| **`exec` 单行强校验** | OpenOS shell 把命令内换行拍平成空格（`echo a\necho b` → `"a echo b"` 静默错）→ 400 拒收 |
| **4 字节 UTF-8 默认拒收** | ocvm 的 `unicode.cpp` 上游 bug 会原生崩溃；真机 OC Java 无此问题 → `serve --allow-emoji` 放开 |
| **队列深度上限 16** | 防离线积压无界 → 429 |

## 7. 运维

```bash
systemctl --user restart oc-remote-server   # / status / daemon-reload
journalctl --user -u oc-remote-server -n 50
docker logs ocremote --tail 20              # frpc 状态
```

**token**：43 字符，勿写进本仓库（公开 GitHub）。位置：
`~/.oc-remote-token.txt`、`~/.oc-remote-token.env`、工作区 `.oc-remote-token`（gitignored）。

## 8. 历史命名混乱（教训）

**2026-11-25 之前**：
- `modem` 那层（游戏内局域网）被叫成 `ocremote`
- 真正的跨游戏通道**没有名字**，散在 `agent/remote.lua` + `remote_server.py` 里

**后果**：讨论"ocremote 走不走 internet"时，双方说的不是同一个东西 ——
一个指游戏内局域网（走 modem），一个指跨游戏通道（走 internet）。

**修正**：
- `ocremote` = 跨游戏通道（本文件）
- `modem` = 游戏内局域网（`docs/REMOTE_PROTOCOL.md`）
- `shared` = 两层共用的原语（`src/shared/shared/`）

## 真 OpenComputers 虚拟机测试（2026-11-29）

项目原有的 `ocvm`（C++）**没有真实网络**，所以 `remote.lua` ⇄ relay ⇄ SSH
这条链一直只能用 Python 伪造游戏端。本机另有一套 Java 版 OC 虚拟机，它的
internet 是真的，可以补上这一段。

### 两套虚拟机的能力对比

| | `~/oc-test/ocvm`（C++） | `~/oc-test/OpenComputersVM.jar`（Java） |
|---|---|---|
| internet | **假实现** | **真的 `java.net.HttpURLConnection` + `Socket`** |
| 依据 | `drivers/internet_http.cpp` 287 行零 socket 调用；`components/internet.cpp:51` 返回 "tcp connections are unavailable" | `vm/computer/components/Internet.class` 字节码引用 HttpURLConnection/Socket/URLConnection |
| modem / tunnel | 有 / 无 | 有 / 有 |
| 驱动方式 | 命令行 + pty | JavaFX GUI |
| 现有测试 | 9 个套件 | `tools/ocvm_java_test.py` |

### 怎么跑

```bash
python3 tools/ocvm_java_test.py          # 9 项，约 2 分钟
python3 tools/ocvm_java_test.py --keep   # 跑完不关 VM，方便手工看屏幕
```

前置：
- `~/oc-test/OpenComputersVM_patched.jar`（patch 了 `Player.java` 让音频失败不致命）
- 系统装的 JavaFX 11（`openjfx` 包）；脚本会自动在 `/tmp/jfx` 建只含 `-11`
  的 module-path（`/usr/share/java` 里同时有 `javafx-media.jar` 和
  `javafx-media-11.jar`，直接用会 "Two versions of module javafx.media found"）
- 一个可用的 X display（本机 `:77` 有 Xvfb）；JavaFX 没有 headless 模式

### 三个自动化要点（都是踩出来的）

1. **开机不要点鼠标**。`vm.computer.Machine.boot()` 是 **public**，守卫只有
   `if (started) return`，直接调即可。实测 `powerButton.fire()` **只改了
   ToggleButton 的视觉状态，机器并不启动**（Temporary 目录仍空、日志里没有
   `Loading EEPROM`）。
2. **给窗口设标题**。所有窗口默认都叫 `AutoPower`，还混着
   "New virtual machine" 面板；`AutoPower.java` 给每台机器设成
   `OCVM-M<i>`，`xdotool search --name` 才能精确定位。
3. **输出走硬盘文件，不要截屏**。`Machines/MachineN/HDD/` 就是宿主机目录，
   机器把结果写进去、宿主机直接读，比 OCR 稳得多。完成判定用哨兵文件
   （`... ; echo ok > /home/_x.done`），避免和上一条命令串。

### 实测结果（9/9 PASS）

```
T1_boot_opensos      PASS
T2_real_internet     PASS  BODY=HELLO-FROM-HOST
T3_remote_ping       PASS  {"data":{"uptime":6,"os":"OpenOS 1.7.2"}}
T4a_read             PASS  PROBE-CONTENT-123
T4b_write            PASS  WRITTEN
T4c_exec             PASS  EXEC-OK
T4d_list             PASS
T5_ssh_exec          PASS  SSH-TO-REAL-OC
T6_ssh_sftp          PASS  names=21 got='PROBE-CONTENT-123'
```

T5/T6 是真 OpenSSH（`paramiko` 走标准 sftp 协议）打到真 OC 机器的，
链路是：SSH 客户端 → `ssh_relay` → relay → `remote.lua` → OpenOS。

### 版本差异（结论别直接套生产）

| | 本 VM | 生产（GTNH 2.9.1） |
|---|---|---|
| Lua | **5.2**（LuaJ，"Lua+Eris 5.2"） | **5.3** |
| OpenOS | **1.7.2** | **1.8.9** |
| 内存 | 4 MB（`totalMemory: 4`） | 依配置 |

我们的 Lua 源码**没有 5.3 专用语法**（`grep` 全库无 `//`、无位运算、
无 `utf8.`/`math.type`/`table.move`），所以 `remote.lua` 能在这个 5.2 环境
原样跑起来。**但这不等于真机验证通过**——OpenOS 1.7.2 与 1.8.9 的
`internet`/`buffer`/`thread` 实现细节仍有差异，生产行为以真机为准。

一个实测到的 API 事实：在这个栈里
- `for chunk in handle do`（我们代码用的）**可用**
- `handle:read(n)`（冒号调用）**报错** "bad self argument to 'read'"
- `handle.read(n)`（点调用）可用

### OCEmu 为什么没用

`~/oc-test/OCEmu/` 的 internet 也是真的（LuaSocket 的 `socket`/`ssl.https`/
`ltn12`），但它需要 LuaJIT FFI + `elsa` 运行时 + SDL2，本机没有 `elsa`，
`boot.lua` 第一行就 `require("ffi")`。**当前不可运行。**

### 副作用提醒

点 GUI 上的 "New virtual machine" 会**真的新建一台机器并改写
`Config6.json`**（实测 2 台变 3 台，并生成 `Machines/Machine2/`）。
测试请用 `--only` 只开需要的机器，别点那个按钮。
