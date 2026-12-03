# 架构：三层模块边界

> 2026-11-25 定稿。此前三层边界模糊（传输参数混在协议代码里、agent 的
> 工具只有 3/12 远程可达），本文档固化边界并给出防回归手段。

## 一、三层

```
┌──────────────────────────┐   ┌──────────────────────────┐
│ ocagent（跨游戏通道）     │   │ modem（游戏内局域网）     │
│   跑在：游戏机            │   │   跑在：机器人 + 游戏机   │
│   职责：LLM 交互、TUI、   │   │   职责：远程执行、文件、  │
│         会话、工具调用    │   │         硬件、主机发现    │
│   传输：internet + 隧道   │   │   传输：modem 8100        │
│         （long-poll）     │   │                           │
└────────────┬─────────────┘   └────────────┬─────────────┘
             │ 只允许依赖 shared            │ 只允许依赖 shared
             └──────────────┬───────────────┘
┌───────────────────────────▼──────────────────────────────┐
│ shared（共享原语，两层都用）                              │
│   wire      转义 + 信封切分 + 帧解析                      │
│   clock     墙钟（uptime → realTime → os.clock）          │
│   files     edit / append / search                        │
│   transport 传输参数（chunk_size / max_frame / 并发数）    │
│   不依赖任何上层                                          │
└──────────────────────────────────────────────────────────┘
```

**关键**：`ocagent` 和 `modem` 是**并列**的两条通道，不是上下级。

**术语澄清（2026-11-29）**：`modem` 那层说成"直连局域网"有歧义 —— 容易被
理解成"连玩家真实的家庭/办公局域网"。准确说法是
**"modem 直连游戏 OC 局域网"**：它走的是游戏内 OC 的 modem 无线网络
（同一维度、有效距离内），**全程不碰任何真实 IP 网络**。
需要跨出游戏时才用 `ocagent` 那一层（internet 卡 + 隧道）。

| 通道 | 连接 | 传输 | 文档 |
|---|---|---|---|
| **ocagent** | 游戏机 ↔ 宿主 | internet + 隧道 + long-poll | `docs/OCREMOTE.md` |
| **modem** | 游戏机 ↔ 机器人 | modem 8100 | `docs/REMOTE_PROTOCOL.md` |

**它们串联使用**（宿主 → 游戏机 → 机器人），但代码上互不依赖。

## 二、依赖规则

| 层 | 可依赖 | 禁止依赖 |
|---|---|---|
| `ocagent` | `shared` | `modem` 的非 shared 模块 |
| `modem` | `shared` | `ocagent`（机器人上没有 agent） |
| `shared` | 无（只用 OC 标准库） | 任何上层 |

**检查**：`python3 scripts/check_deps.py`（CI 应跑）。

**为什么 modem 不能依赖 agent**：
- 机器人上**没有** `agent/` 目录（只有 `host.lua` 单文件）
- 会造成循环依赖（agent 的 `remote.lua` 是 ocremote 通道的客户端，见 docs/OCREMOTE.md）

## 三、公开 API

### ocagent（`src/agent/`）

**远程 op**（`remote.lua` 的 `execute_op`，8 个）：

| op | 参数 | 说明 |
|---|---|---|
| `ping` | — | 探活 + 内存/OS 信息 |
| `exec` | `command`, `timeout?` | 跑 shell 命令（**子进程**，分离流 + 真实退出码） |
| `read` | `path`, `offset?`, `limit?` | 读文件 |
| `write` | `path`, `content` | 写文件 |
| `list` | `path` | 列目录（纯 Lua，免 shell） |
| `lua` | `code`, `timeout?` | **同进程**执行 Lua |
| `tool` | `name`, `args?` | **通用工具调用**（12 个工具全可达） |
| `fetch` | `rid`, `offset` | 大结果续取 |

**工具**（`src/agent/tools/`，12 个）：

| 文件 | 工具 |
|---|---|
| `file.lua` | `read_file` / `edit_file` / `append_file` / `write_file` / `search_files` |
| `shell.lua` | `shell_execute` |
| `search.lua` | `web_search` / `web_fetch` |
| `question.lua` | `ask_user` |
| `subagent.lua` | `subagent_call` / `subagent_discover` |
| `compact.lua` | `compact_history` |

**关键区分**：
- `exec` → `process.load` 起**子进程**，独立 Lua VM；分离 stdout/stderr +
  真实退出码（`shared.exec`，v0.3.126）
- `lua` → **同进程** `load()`，能操作 TUI/会话/组件

### modem（`modem/host/` + `modem/client/`）

**协议 op**（14 个，端口 8100）：

| 类别 | op |
|---|---|
| 探活 | `ping` → `pong` |
| 信息 | `info` → `info_ok` |
| 命令 | `exec` → `exec_chunk` / `exec_done` |
| 脚本 | `lua` / `lua_chunk` → `lua_ok` / `lua_err` / `lua_start` |
| 读 | `read` → `file_chunk` / `file_done` |
| 写 | `write` / `write_chunk` → `write_start` / `write_done` |
| 编辑 | `edit` → `edit_ok` / `edit_err` |
| 追加 | `append` → `append_ok` / `append_err` |
| 搜索 | `search` → `search_ok` / `search_err` |
| 删除 | `delete` → `delete_ok` / `delete_err` |
| 取消 | `cancel` → `cancel_ok` / `cancel_err` |
| 硬件 | `hw` → `hw_ok` / `hw_err` |
| 认证 | `auth` |

**客户端 API**（`modem/client/client.lua`，17 个方法 + 1 个模块函数）：

模块函数：`connect(addr, opts)`

句柄方法：`ping` / `info` / `exec` / `lua` / `read` / `write` / `edit` /
`append` / `search` / `delete` / `cancel` / `hw` / `robot` / `component` /
`alive` / `who` / `close`

**发现**（`discover.lua`）：`scan({timeout})` / `scan_info({timeout})`

### shared（`src/shared/shared/`）

| 模块 | 导出 |
|---|---|
| `wire` | `escape` / `unescape` / `split_envelope` / `split_first` / `parse_frame` |
| `clock` | `now` / `expired` / `remaining` |
| `files` | `edit` / `append` / `search` / `EDIT_MAX_BYTES` |
| `transport` | `profiles` / `base` / `resolve` / `detect` |
| `exec` | `run` / `available` / `new_sink`（v0.3.126，见下） |

### `shared.exec`（v0.3.126）

**为什么**：旧 `exec` 走 `io.popen(cmd .. " 2>&1")`，有三个结构性缺陷——
退出码丢失（`lib/pipe.lua:179-224` 的 `pipe.popen` 丢弃子进程协程返回值）、
stderr 合并进 stdout、无增量接口。

**做法**：不重写 shell，只自己 `process.load` 拿子进程协程、把
`process.info(proc).data.io[1]`/`[2]` 换成 sink 表、自己跑
`process.internal.continue` 的等价循环，结束后读退出码。

**源码依据**：
- `lib/core/full_shell.lua:8-15` —— `shell.execute` 返回协程返回值
- `lib/core/full_filesystem.lua:349-351` —— `os.exit(code)` =
  `error({reason="terminated", code=code}, 0)`
- `lib/process.lua:67-71` —— xpcall 处理器还原成 `msg.code or 0`
- `lib/process.lua:106-108` —— 每子进程 `io.dup(fd)`，替换 io 天然并发隔离
- `lib/sh.lua:193-214` —— `sh.execute` 把退出码记进 `sh.internal.ec.last`

**接口**：`run(command, opts) → {native, ok, timed_out, streamed, stdout,
stderr, code, code_trusted, dropped_stdout, dropped_stderr, note, error}`。
`opts.on_chunk(stream, text)` 是增量 tap（pull 语义的 `sink:poll()`）。

**坑**：
1. sink 的 `write` **绝不能 yield**（在子进程协程里被 `print`/`io.write`
   同步调用，yield 会被 `process.internal.continue` 当成"子进程请求事件"
   转发）→ 只做内存追加。
2. 协作式调度下子进程不让出时父进程拿不到增量 → 环形缓冲上限（每流
   128KB）是内存保险，超限丢最旧并记 `dropped`。
3. **`bin/lua.lua` 吞退出码**：它 `pcall(script)` 后只 `os.exit(false)`，
   `{reason="terminated", code=7}` 的 `code` 字段被丢掉 → 任何经
   `lua xxx.lua` 的命令退出码恒 0。这是 `bin/lua.lua` 的实现问题，
   **不是**框架限制（`cat`/`ls` 准确）。用 `code_trusted=false` 标注。
4. 超时后子进程无法强杀（协作式调度）→ 只在让出点检查 deadline，
   关 sink 防污染，`process.internal.close` 摘进程表条目。

**回退**：`process`/`shell`/`sh` 任一缺失（mock 环境、只部署 `src/agent/`
的测试形态）→ `native=false`，退回 `io.popen`（stderr 合并、无退出码），
与旧行为一致。

## 四、部署形态

**源码分模块，部署单文件**（机器人 `package.path` 缺 `./lib/?.lua`，
运行时 require 不可靠 —— HANDOFF.md 有记录）。

| 源码 | 构建脚本 | 产物 | 部署到 |
|---|---|---|---|
| `src/agent/` | `scripts/build_single.lua` | `agent.lua` | 游戏机 |
| `modem/host/` | `scripts/build_modem.py` | `dist/host.lua` | 机器人 |
| `modem/client/` | `scripts/build_modem.py` | `dist/client.lua` | 游戏机 |

**构建时内联**：源码写 `require("shared.wire")`，构建脚本把该 require
替换成内联的 IIFE。产物里没有外部 require。

**`dist/` 不入库**（`.gitignore`）—— 源码是真相，产物由构建生成。

## 五、防回归

| 手段 | 命令 | 检查什么 |
|---|---|---|
| 依赖方向 | `python3 scripts/check_deps.py` | 层间依赖单向 |
| 构建完整性 | `python3 scripts/build_modem.py --check` | 内联后语法有效 |
| 端到端 | `python3 tools/ocvm_*_test.py` | 8 个测试套件 |

**测试套件**（全部在 ocvm 里跑，用 `dist/` 产物 = 部署形态）：

| 测试 | 覆盖 |
|---|---|
| `ocvm_ops_test.py` | 15 项：13 个 API op + 回环检查 + 输出行数 |
| `ocvm_lua_test.py` | 11 项：lua op（单包/分块/错误/截断/隔离） |
| `ocvm_fileops_test.py` | 11 项：edit / append / search |
| `ocvm_disk_test.py` | 6 项：exec 输出上限 + 临时文件清理 |
| `ocvm_cancel_test.py` | 5 项：cancel 杀子进程 |
| `ocvm_concurrent_test.py` | 5 项：4 路并发 + 上限拒绝 |
| `ocvm_hw_test.py` | 5 项：结构化硬件调用 |
| `ocvm_discover_test.py` | 主机发现 |
| `ocvm_java_test.py` | **真机 OpenOS**（Java VM，9 项）：启动 / 真实 internet / remote ping / read / write / exec / list / SSH exec / SFTP |
| `ocvm_exec_native_test.py` | **真机 exec 语义**（Java VM，13 项）：原生路径可用 / 分离流 / 退出码 1 与 2 / `bin/lua.lua` 吞码标注 / 增量 tap / 回退路径 |

## 六、历史教训（为什么有这些边界）

| 教训 | 后果 | 现在的防护 |
|---|---|---|
| 传输参数混在协议层 | 换传输要改协议代码 | `transport.lua` 参数化 |
| agent 工具只有 3/12 远程可达 | 9 个能力白写 | `tool` op 通用入口 |
| `exec` 输出无上限 | `cat /dev/urandom` 撑满盘 → 心跳失效 → 通道瘫痪 | `EXEC_OUTPUT_MAX` + 预检 + 截断 |
| `exec` 走 `io.popen` 合并流 | 退出码丢失（只能 0/1）、stderr 混进 stdout、无增量 | `shared.exec` 原生路径（`process.load` + 自建 continue 循环） |
| 误信"OpenOS 拿不到退出码" | 文档写错限制，SSH 前端只能给 0/1 | 源码定位到 `pipe.popen` 丢弃返回值；真机实测 `cat`→1、`ls`→2 |
| 临时文件硬编码 `/home` | 只读盘上全失败 | `TMP_DIR` 可写性探测 |
| 异常路径不清理 | `rh_out_*` 残留撑满盘 | `pcall` + finally 语义 |
| `reclaim_slot` 等错 op 名 | 超时后槽位不回收 → 通道假死 | 等 `cancel_ok` |
| 双守护抢事件 | 一个守护 0/40 回复 | v6-only，单守护 |
