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
| 交互式 shell | 不做（见下） |

### 不能做什么（上游限制，不是本模块能修的）

| 限制 | 依据 |
|---|---|
| **拿不到真实退出码**，只能 0/1 | 实测 `os.exit(3)` 经 `sh.getLastExitCode()` 返回 0 —— `io.popen` 与 `shell.execute` 文件重定向两条路都一样；`shell.execute` 自身返回值也是 `nil, nil`。OpenOS 1.8.9 |
| **不流式** | ocremote 是请求-响应（`exec` 返回完整文本），只能跑完再一次性写出 |
| **stderr 合并进 stdout** | agent 侧 `io.popen(cmd .. " 2>&1")` 已合并 |
| **无交互式 shell / PTY** | 没有终端模型。请求 PTY 时接受但忽略，shell 通道给一段横幅说明后关闭 |
| **不能用 scp** | `scp -t` 是跑在目标机上的协议程序，我们跑不了；文件传输请用 sftp |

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

**op 列表**（8 个，`ALLOWED_OPS`）：

| op | 作用 | 备注 |
|---|---|---|
| `ping` | 探活 | 返回 uptime/free_mem/total_mem/os |
| `exec` | 跑 shell 命令 | **子进程**（`io.popen`），与 agent 无关 |
| `read` | 读文件 | 支持 offset/limit |
| `write` | 写文件 | |
| `list` | 列目录 | 纯 Lua `filesystem.list`，不走 shell |
| `lua` | **同进程**执行 Lua | 能操作 TUI/会话/组件 |
| `tool` | 调 agent 的 12 个工具 | 通用入口，见下 |
| `fetch` | 大结果分页续取 | 结果 >64KB 时用 |

### `lua` vs `exec`（关键区别）

| | `exec` | `lua` |
|---|---|---|
| 执行位置 | **子进程**（`io.popen`） | **与 agent 同一个 Lua VM** |
| 能看到 agent 内部吗 | | `package.loaded["agent.tui"]` 可达 |
| 能操作 TUI 吗 | | `tui.setInputBuffer()` + `event.push("key_down")` |
| 能调 agent 工具吗 | | `require("agent.tools")` |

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
