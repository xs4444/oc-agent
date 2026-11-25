# modem — 游戏内局域网远控协议（remote_debug v5.x → v6）

> **正式名**：`modem`（协议标识 `pd=modem/6.0`）。
> 命名说明（2026-11-25 修正）：本协议是**游戏内局域网**通道（modem 8100），
> 故叫 `modem`。跨出游戏的通道（internet + 隧道 + long-poll）叫 `ocremote`，
> 见 `docs/OCREMOTE.md`。
> 早期文档曾用别名 "OC-SSH"，已废弃 —— 该名暗示 ssh 的加密/PTY 能力，
> 而本协议两者都没有（明文 modem 传输、无交互终端）。
> 定位：与 `agent`（L2 智能层）并列的 **L3 远控层**。

2026-09-14 起。目标：把"一次一指令"的 ad-hoc modem 协议升级为带完整语义的
远控协议（仿 ssh 的**语义**而非传输层），消灭"信息歧义导致 agent 困惑循环"
这一类 bug。

## 状态（2026-09-14 更新）

**v5 已废弃，项目现为 v6-only。** 项目 owner 裁定："不需要为兼容保留，该程序还在
开发中"。理由（均为实证）：

1. **v5 是 v6 的严格子集**：v5 ops 为 `ping/info/exec/read/write/delete`（6 个），
   v6 全含且另有 `auth`/`write_chunk`/`cancel`（9 个）——v5 无任何 v6 没有的能力。
2. **v5 严格更弱**：exec 输出 7680B 截断（v6 流式无上限）；无真 stdout/stderr 分离
   （v5 `2>&1` 合流，v6 `> out 2> err`）；无 `cancel`（v5 超时的 exec 继续占机器人
   单核）；`write` ≤6000B（v6 分块 ≤1MB）；无消息 ID（迟到回复可能错配，v5 需
   `drain_stale` 兜底）。
3. **v5 无真冗余**：冗余需独立故障域，但 v5 与 v6 同机、同 modem、同 Lua VM、同事件
   队列——真机实证：两者同死。
4. **双守护共存曾致真实故障**：一台机器跑两个守护 = 两个竞争的原生 `event.pull`
   消费者，机器信号队列每个信号只投递给一个消费者（`NetworkCard`/`Machine.popSignal`
   语义，winner-take-all 而非 ~50/50）。实测：port-8001 守护 0/40 回复、port-8100
   守护 40/40。保留 v5 还被迫引入 `thread.create` 启动器 hack，其缺失的 `detach()`
   让进程永久卡在 `join`，杀死 v5 通道并阻塞 console。
5. **无外部消费者**：唯一客户端是本仓库 `modem/client/client.lua`，与服务器
   同仓同发——"兼容"无对象。

v6 真机验收：`/home/e2e_v6.lua` → `PASS 11/11 | ALL GREEN`（T1 ping … T11 cancel）。
autostart 现为 **rc 服务**（`/etc/rc.d/remoted.lua`，`rc remoted enable`，配置
`/etc/rc.cfg`），以 detached 线程拉起 v6 守护；`/home/.shrc`（含
`lua /home/start_all.lua`）为二级保险。两者经标记文件（`/home/.remoted_lock_<port>`）
幂等。真机验证：远程重启（`computer.shutdown(true)`）后 v6 通道自动恢复，e2e 11/11。

## 1. 背景：两次事故的实证教训

**事故 A（2026-09-14，会话 162903596.4 尾部 doom-loop）**：主控侧 LLM 探针脚本
用 `pairs(comp)` 迭代 component 表——实测（c114，真机 OpenOS）`pairs(comp)`
返回 22 个 `(方法名=function)` 对而非 `(地址=类型)`（正确 API 是
`component.list()`）→ `table.sort` 比较 function 崩溃 → `io.open("w")` 已创建
空文件但首行写入未执行 → 每轮探针都留空 `/home/probe_out.txt` → 旧 exec 只
重定向 stdout，**崩溃信息（stderr）被协议吞掉** → 主控侧只看到 `EXEC: ok|`
空载荷 → 10 轮困惑循环触发 doom-loop 护栏。

**事故 B（2026-09-14，机器人没电）**：机器人能量耗尽 → 电脑关机（OC 源码
`Machine.scala:213` 无能量时 `crash("gui.Error.NoEnergy")`）→ modem 完全静默 →
主控侧探测（c110）用 `os.clock()`（CPU 时间）做等待 deadline——等回复时线程
挂起、CPU 时间不走 → deadline 永不触发 → 探测线程永久挂起（世界重载前不清）。
**静默本身没有被协议表达**："没电"对主控侧不可见。

**事故 B 的源码全链路（2026-09-14 补钉，`repos/opencomputers` 实证）**：
1. OC 网络层**确实会广播对端停机**：`Machine.tryClose()`（`Machine.scala:581/935`）
   → `node.sendToReachable("computer.stopped")`。
2. 但接收端 `NetworkCard.onMessage`（`NetworkCard.scala:142`）对
   `computer.stopped`/`computer.started` 只做内部 `openPorts.clear()`，
   **不转成 Lua 可见信号**——只有 `network.message` 包经
   `WakeMessageAware.receivePacket` → `computer.signal("modem_message", ...)`
   才会到 `event.pull()`。**即：agent 的 Lua 永远看不到 `computer.stopped`，
   掉电在协议层只能靠超时发现。**
3. 机器人侧**没有预报警通道**：本版本 Lua 无 `computer.onCrash` 钩子
   （全树 grep 空）；`robot.level()`（`robot/lib/robot.lua:13`）是
   **experience 组件的经验等级**，不是电量——机器人方法表无任何能量 API。
   掉电瞬间整机（含 remote_debug 守护）一起死，连"再见"消息都发不出。
4. 结论：**"静默"至少四种含义**（没电/超距/世界暂停/守护崩溃），keepalive
   是协议层必需品而非优化项（§4）——平台信号不可见，必须自建心跳。

结论：裸 request/reply 协议 + 每次由 LLM 现场生成客户端框架代码 = 歧义 bug
反复出现。需要稳定客户端库（结构化结果）+ 完整服务器语义（流分离/显式离线/
分块传输）。

## 2. 硬约束（均有实证，改动前先核对）

| 约束 | 实证来源 |
|---|---|
| 无线 modem 单包 ≤ 8192B，超过 `modem.send` 抛错 | `src/agent/subagent.lua`（v0.3.92 FILE_REPLY_MAX=8192-512） |
| modem 消息可靠、有序、消息制（无需 TCP 重传/排序） | OC modem 语义 + subagent 分块传输真机数日健康 |
| 机器 Lua 5.3，机器人 totalMem=1048576（1MB） | v5.2 `info` 实测（2026-09-14） |
| 主机消失（断电）只能靠超时发现 → **deadline 必须墙钟** `computer.uptime()`；`os.clock()` 是 CPU 时间，等待期间不走 | `src/agent/http.lua` v0.3.88/v0.3.99 注释 + 事故 B（c110 挂起） |
| OC JSON 解析 bug → 纯文本协议 + `\|` 转义 | `remote_debug.lua` v5.0→v5.1 变更史 |
| OpenOS shell 支持 `2> file` / `2>&1`（io-to-io 复制） | `loot/openos/lib/core/full_sh.lua:42,86-98` |
| `shell.execute` 只返回 `(ok, err)`，无真 exit code | OC shell API |
| OC API 漂移：`fs.delete`→`fs.remove`；`robot.direction()` 新版不存在；`pairs(comp)`≠组件迭代 | 本次真机实测（c114）+ `full_filesystem.lua:241` |
| 共享内存小（机器人 1MB / 主控曾 2MB OOM）→ 服务器缓冲必须小 | 第四次 OOM（gist 59379f） |
| `lua` 包装器对任何 `os.exit()` 向 stderr 打 `terminated` | `loot/openos/bin/lua.lua:23-26` |
| 掉电广播 `computer.stopped` 对 Lua 不可见 → 离线只能靠协议层心跳/超时 | `Machine.scala:581/935` `sendToReachable("computer.stopped")` 被 `NetworkCard.scala:142` 内部消费（仅 `openPorts.clear()`）；`robot.level()`=经验等级非电量；本版本无 `computer.onCrash` 钩子 |

## 3. 阶段计划

- **Phase 0（已完成 2026-09-14）**：`remote_debug.lua` v5.2 语义修复——
  exec 失败走 err 信封（旧 `ok|Error: nil`）；空载荷永不出现（`ok|(no output)`
  / `ok|(empty file)`）；`write`/`delete` 加 `remote: ` 前缀；exec 追加
  `2>&1` 捕获 stderr；`fs.remove or fs.delete` 跨版本。+ 主控 agent
  `http.get` 一等导出（v0.3.127）。
- **Phase 1（本文档交付）**：主控侧 `modem/client/client.lua` 客户端
  库——包装现有 v5.2 一次性协议，提供结构化结果（`{ok, code, out, err,
  offline, truncated}`）+ 全墙钟超时 + 显式 `offline`。机器人侧不动（继续
  跑 v5.2）。**LLM 以后只写 `h:exec(...)`，不再现场发明 modem 框架代码。**
- **Phase 2（已完成 2026-09-14）**：`host.lua` 服务器（v6 协议）——消息 ID 多路复用、
  流式 exec（out/err 分块）、分块文件传输 + 校验、keepalive、auth token。
  客户端获得真"ssh 化"体验（流式输出、大文件传输）。
  v6.0 已实现、已部署、真机验收通过（PASS 11/11，§4）。
- **Phase 3（可选）**：subagent 协议（9090/9091/9092，`src/agent/subagent.lua`）
  收编进 v6 channel，消掉两套并行 modem 协议。

## 4. v6 协议规范（v6.0 已实现 + 真机验收通过）

状态（真机，2026-09-14）：v6.0 已实现（`modem/host/host.lua`，
16164 字节，与部署的 `/home/host.lua` 逐字节一致）、已部署、已验收——
`/home/e2e_v6.lua` 报告 `PASS 11/11 | ALL GREEN`（T1 ping、T2 info pd=modem/6.0、
T3 exec 简单、T4 exec 大输出、T5 exec 管道、T6 exec 失败、T7 write+read 小、
T8 write+read 大（50KB）、T9 delete、T10 offline、T11 cancel）。以下规范与
实现一致；唯一偏差是 `info` 的 `oc=` 字段（见下）。

- **端口 8100**（8001=v5.x **已废弃**，见状态节；9090/9091/9092=subagent）。
- **信封**：纯文本 `v6|<id>|<op>|<payload...>`；`id` = 客户端单调递增整数；
  **每条回复回显 id**（客户端按 id 分流，多路复用的基础）；`|` 转义规则同
  v5.2 write（`\\`、`\|`）。
- **ops**：
  - `ping` → `v6|id|pong|<服务自描述>`
    载荷格式 `key=value;key=value`（2026-11-25 起，此前固定为 `ok`）：
    `name=<hostname>;type=robot|computer;port=8100;ver=6.0;mem=<freeKiB>`
    - 移植自 OC 官方 `network` 软盘的 ICMP payload 透传
      （`loot/network/data/lib/network.lua:28-41`：ping 把 compid/pingid/payload
      拼进数据串，应答原样带回）
    - 字段集移植自 CoffeeLink_OC-Sockets 的 SDP_RESPONSE
      （`src/socket.lua:489-503`：`{name, socketType, localPort}`）
    - **客户端不要校验载荷内容**：收到 `pong` 即视为存活
      （`client.lua` 的 `h:ping()` 与 keepalive 均已改为不校验）
  - `info` → `v6|id|info|ok|id=..|uptime=..|freeMem=..|totalMem=..|components=..|arch=..|robot=..|pd=modem/6.0`
    （`arch` / `robot` 为 2026-11-25 审计补全，来源
    `Machine.scala` 的 `@Callback` 清单：`getArchitecture` / `isRobot`）
    （实际实现 `modem/host/host.lua:353-365` `get_info_payload()`，
    止于 `pd=modem/6.0`，**无 `oc=` 字段**：`require("opencomputers")` 真机不可用
    （`oc_require=false`），`oc=<version>` 未实现）
  - `exec|<cmd>` → 服务器跑 `cmd > /home/rh_out_<id> 2> /home/rh_err_<id>`
    （真流分离）→ 若干 `v6|id|exec_chunk|ok|out|<≤7000B>` +
    `v6|id|exec_chunk|ok|err|<≤7000B>` + 终帧
    `v6|id|exec_done|ok|code=<0|1>`（0=shell.execute 成功；OC 无真 exit
    code，语义限 0/1）；异常 → `v6|id|exec_done|err|<reason>`
  - `read|<path>` → `v6|id|file_chunk|ok|<≤7000B>`* +
    `v6|id|file_done|ok|size=<n>`；不存在 → `v6|id|file_done|err|cannot open <path>`
  - `write|<path>|<size>` → 客户端续发 `v6|id|write_chunk|<seq>|<≤7000B>`*；
    服务器写临时文件 `/home/rh_wt_<id>`，收满 size 字节 → rename →
    `v6|id|write_done|ok|remote: <n> bytes written to <path>`；缺口/超时 →
    删临时文件 + `v6|id|write_done|err|write aborted (incomplete)`
  - `delete|<path>` → `v6|id|delete_ok|ok|remote: deleted <path>`
  - `edit|<path>|<old>|<new>|<all?>` → 精确替换（字面量，非模式）。
    回 `v6|id|edit_ok|ok|Replaced N occurrence(s) in <path>` /
    `v6|id|edit_err|err|<reason>`。**整文件 20KB 上限**（1MB 机器约束，
    超过请用 read + append）。多处匹配且未指定 `all` 时拒绝。
  - `append|<path>|<content>` → 追加（不读原文件，比 edit 便宜）。
    回 `v6|id|append_ok|ok|Appended N bytes to <path>`
  - `search|<pattern>|<root>|<max>|<content?>` → 按 glob（`*`/`?`）找文件，
    纯 Lua 无 shell。回 `v6|id|search_ok|ok|<path>\n<path>...`；无匹配回
    `No matches for '<pattern>' in <root>`。遍历上限 2000 项 / 深度 6
    （防 1MB 机器 OOM）。
    - **`content=1` 时改为搜索文件内容**（2026-11-25 审计补全，对齐 OC 的
      `bin/grep.lua`）：`pattern` 是 **Lua 正则**（不是 glob，也不是 POSIX），
      回 `<path>:<lineno>:<line>` 每行一条；无匹配回
      `No content matches for '<pattern>' in <root>`。
      单文件上限 64KB、最多扫 200 个文件（1MB 机器约束）。
      客户端便捷方法：`h:search_content(pattern, root, max, timeout)`。
    - **坑**：无匹配时服务端回的是提示文本，客户端**不能**把它当匹配项
      （否则 `#matches > 0` 误判）。`client.lua` 已按 `^No matches for ` /
      `^No content matches for ` 前缀过滤。
    - 这三个 op 是 2026-11-24 内聚审计新增：agent 有
      edit_file/append_file/search_files，而 modem 只有 read/write/
      delete —— 机器人上做不了"精确替换一行"，只能整文件重写。
      实现抽到 `src/shared/shared/files.lua`，两端各自内联。
  - `hw|<target>|<method>|<args>` → `v6|id|hw_ok|ok|<result>` /
    `v6|id|hw_err|err|<reason>`。`target` 可为类型名（`computer`/`modem`）、
    地址、或空串（= robot）。
    - **元方法**（2026-11-25 审计补全，复用 OC 正式 API）：
      - `hw|<target>|__doc|<method>` → 方法文档，走
        `component.doc(address, name)`（`api/component.md:5`）
      - `hw|<target>|__list` → 全部方法名 + 文档，走
        `component.methods(address)`（`api/component.md:12-13`），
        不可用时回退遍历 `component.proxy`。
        载荷格式：每行一个方法，行间 `\x01`，name/doc 间 `\x02`。
        **没有元信息行** —— 客户端数行数即得 count。
        （2026-11-25 review 修正：此前首行是自创的 `#addr=... total=N`，
        客户端靠认 `#addr=` 前缀区分元信息与数据。但 `#` 前缀在 OC 源码
        与 269 页文档里零匹配 —— OC 的 `lshw` 用表头 + 列对齐，不用前缀。
        自创约定只存在于实现者脑中，改格式时客户端会静默把元信息当成
        方法名。已删除。）
      - 客户端便捷方法：`h:hw_doc(target, method)` / `h:hw_list(target)`
      - **分隔符坑**（实测）：`__list` 的行分隔用 `\x01`、name/doc 分隔用
        `\x02`，**不能用 `\n` 或 `\t`** —— `hw` 的返回值本身用 `\t`
        分隔多返回值，用 `\t` 会被客户端当成第二个返回值（实测 20 个方法
        只收到 1 个）
  - `lua|<script>` → **在守护进程内执行 Lua 脚本**（同进程，非子进程）。
    回 `v6|id|lua_ok|ok|<tostring(返回值)>` / `v6|id|lua_err|err|<错误>`。
    - 为什么必须有（2026-11-24）：agent 侧早有 `lua` op
      （`src/agent/remote.lua:382`），modem 却没有 —— 同一项目能力倒退。
      而 `exec` **不能替代**：它走 `shell.execute` 起**子进程**，子进程有
      独立 Lua VM，拿不到守护的组件绑定。
    - 没有它，机器人操作只能一次一个 op（每次 modem 往返 ~50ms 游戏
      tick）：`h:hw("robot","forward")` × 100 = 100 次往返 = 5 秒。
      有它之后一次往返跑完循环。
    - 注入的全局：`os`（sleep 被包装）、`computer`、`component`、
      `robot`（= `component.robot` 便捷别名）、`oc_libs`（运行时库发现）。
    - **`oc_libs`**（2026-11-25，用户指出"agent 不知道有什么库"）：
      | 方法 | 作用 |
      |---|---|
      | `names()` | 返回所有可 require 的模块名列表（最省内存） |
      | `scan()` | 返回 `{name, path, kind}` 列表（kind = `lib`/`component`） |
      | `has(name)` | 查某模块是否存在（**不 require**，无副作用） |
      | `describe(name)` | 取导出摘要（**会 require**，有副作用，按需调用） |

      **为什么必须运行时扫描**：OpenOS 自带 26 个 `/lib/*.lua` + 组件库
      （`robot` 等），但 agent 不知道。写死清单不行 —— 用户随时可能装新库到
      `/home/lib/` 或 `/usr/lib/`。实测：新建 `/home/lib/dyntest_lib.lua`
      后 `names()` 立刻从 43 变 44，**无需重启守护**。

      **扫描依据**（`repos/opencomputers` 源码实证）：
      - `loot/openos/lib/package.lua:5` 的 `package.path` 有 8 个搜索路径
        （4 个目录 × `X.lua` / `X/init.lua` 两种形式）
      - 组件库在 `/lib/component/<name>/lib/<name>.lua`，**不在 package.path**
        —— 需单独扫

      **`scan()` 不 require** —— 有些库有副作用（如 `rc` 会读配置），
      只列文件不执行。需要导出摘要时才用 `describe()`。
    - **robot 方法的返回值坑**（源码实证，勿凭记忆）：
      - `robot.forward()` 等移动方法失败返回 **`(nil, reason)`**，不是 `false`。
        判断要用 `if not ok then`，**不能用 `ok == false`**。
        reason 取值：`"already moving"` / `"<block name>"` /
        `"not enough energy"` / `"impossible move"`
        （`server/component/Robot.scala:85-113`）
      - `robot.detect()` 返回 `(boolean, string)` —— 有东西吗 + 是什么
        （`server/component/traits/WorldControl.scala:9-13`）
      - **位置/朝向不在 robot 组件上**，在导航升级卡
        （`server/component/UpgradeNavigation.scala`：`getPosition`/`getFacing`/
        `getRange`/`findWaypoints`）。`getPosition()` 返回**相对坐标**
        （相对于制作升级卡时的地图中心），超出范围返回 `(nil, "out of range")`。
      - `robot.lua` 共 54 个函数，完整清单见
        `repos/opencomputers/src/main/resources/assets/opencomputers/lua/component/robot/lib/robot.lua`

      **为什么没有 `robot_api`**（2026-11-25 删除）：
      `lua` op 本身已解决往返问题（一次 op 跑完整脚本），封装层并不减少
      往返；而它 310 行代码在 1MB 机器人上是真实开销。agent 用原生
      `robot.forward()` 即可，`oc_libs` 能发现 `robot` 库。
    - **大小上限按可用内存动态算**：`min(freeMemory/8, 256KB)`，下限 4KB。
      典型 OC 内存 1M/2M/4M，写死 4KB 在 4MB 机器上浪费 99% 空间。
    - **结果上限 = `min(脚本上限, 3800)`** —— 受 modem 单包 8192B 约束
      （结果走单帧 `lua_ok` 回传，`send_reply` 有 8000B 硬截断）。
    - 脚本 > 3800B 自动走**分块**：`lua|`（空 payload）→ `lua_start` →
      `lua_chunk|<seq>|<≤3800B>` × N → 空块结束 → 执行。
      分块会话有 `WRITE_GAP_TIMEOUT`(120s) 超时清理（脚本拼在**内存**里，
      卡住的会话会一直占着已收到的部分）。
    - **看门狗语义**：deadline 注入（包装 `os.sleep`/`computer.sleep`），
      到期即 `error` 杀。**脚本里没有任何 sleep 的死循环会冻结整个守护**
      —— OC 协作式调度下无法抢占（平台约束，与 `exec` 子进程可从 C++
      层 kill 不同）。写脚本时务必让循环里有 sleep 或 IO。
  - `cancel|<id>` → 服务器杀掉指定 id 的 exec **及其全部子进程** + 清理
    临时文件，回 `v6|<id>|cancel_ok|ok|cancelled (killed N procs)`
    （对照 ssh `signal` 通道请求 + `exit-signal` 帧，`session.c:2350`——
    Phase 1 无 cancel，超时的 exec 会占住机器人单核继续跑）
    - **2026-11-24 修正**：早期实现只 `thread.kill()`，而它**只把 Lua
      协程标记为 dead，`shell.execute` 启动的子进程完全不受影响**。
      ocvm 实测 `sleep 5`：kill 前进程数 5 → kill 后仍 5 → 6 秒后仍 5。
      后果是 cancel 后 wget/install 继续吃 CPU 和内存（机器人只有 1MB），
      且子进程 stdout 写到已被删除的临时文件（fd 还开着，写入丢失）。
      修法：exec 启动前拍进程快照，cancel 时 close 掉「快照之后新增的」
      进程（`process.internal.close`）。**顺序要紧：先杀子进程，再杀协程。**
    - 回复 op 用 `cancel_ok`/`cancel_err` 而非 `cancel`：后者会被守护
      自己的广播回环收到并当成新请求，`target_id` 变成上一条错误消息 →
      无限递归（实测日志里 `no running op err\|no running op err\\\|...`
      指数增长）。与 `hw` → `hw_ok`/`hw_err` 同一模式。
- **并发上限**：同时 4 个文件传输（1MB RAM 约束）。

### 传输层抽象（2026-11-25 架构审计）

**问题**：`CHUNK = 3800` / `send_reply` 的 8000 截断 / `MAX_WRITE_SIZE` 等
常量**硬编码**在协议代码里，注释写明"为 modem 算的" —— 传输层约束泄漏到
协议层，换传输（internet 卡 + 隧道）就必须改协议代码。

**分层**：
```
协议层：信封 v6|id|op|payload、转义、消息 ID   ← 与传输无关
传输层：chunk_size / max_frame / 并发数        ← 随传输而变
```

**`src/shared/shared/transport.lua`**：

| 常量 | 来源 | 换传输会变 | 1MB 基线 | 4MB 实测 |
|---|---|---|---|---|
| `chunk_size` | 传输单包 | 是 | 3800 | 3800 |
| `max_frame` | 传输单帧 | 是 | 8000 | 8000 |
| `gap_timeout` | 传输特性 | 是 | 120s | 120s |
| `max_file` | 内存+磁盘 | 部分 | 1MB | 4MB |
| `max_transfers` | 内存 | 否 | 4 | 8 |
| `max_execs` | 内存+CPU | 否 | 4 | 7 |
| `exec_output_max` | 磁盘 | 否 | 256KB | 1MB |
| `lua_max_bytes` | 内存 | 否 | 256KB | 1MB |

**缩放公式**（`transport.resolve`）：
- 内存倍数 `mult = free_mem / 1MB`（钳制 1..8）
- `max_file` / `exec_output_max` / `lua_max_bytes` 线性 × mult
- `max_transfers` / `max_execs` 按 `sqrt(mult)`（并发吃的是每路状态，非线性）
- 磁盘约束：任何单文件/输出 ≤ `free_disk / 2`（否则一次操作就能写满盘）

**modem profile 的 3800 由来**（实证，勿随意改）：
OC `NetworkCard` 单包 8192B，payload 里 `|`/`\` 转义最坏 2x 膨胀：
`2 * chunk_size + 信封(34B) <= 8192` → `chunk_size <= 4079`，取 3800。
真机实测安全边界：转义后 8001 码元 OK / 8021 截断。
注意：历史教训（2026-09-15）：7000 字节的 `|` 经 write_chunk 发送，服务端只
收到 3991B —— 静默截断，且 size 校验查不出。

**顺带修复**：
- `LOCAL_COPY_CHUNK` 从 7000 → 65536。本地文件拷贝**不过网**，此前误抄
  成与 modem 相近的值。
- `info` 客户端补解析 `freeMem`/`totalMem`/`uptime`/`components` 字段。
  此前只返回原始 info 串，调用方要自己正则匹配 —— 而动态上限需要 freeMem。

### 磁盘安全（2026-11-25 修复）

OC 的盘只有 1-4MB，任何无上限的持久化都会撑满盘导致系统死亡。

- **exec 输出上限 `EXEC_OUTPUT_MAX = 256KB`**（out/err 各自）。
  - **执行前预检**：磁盘剩余 < `EXEC_OUTPUT_MAX` 直接拒绝，
    避免"跑到一半撑死守护自己的心跳"。
    - **2026-11-25 修正**：此前写的是 `spaceAvailable(TMP_DIR)` ——
      但 **OC 没有这个函数**（全仓 grep 零匹配；`filesystem` 库只导出
      canonical/concat/get/realPath/mount/path/name/proxy/exists/
      isDirectory/list/open）。`pcall` 吞掉了"函数不存在"的错误，
      `free` 恒为 0，`if free > 0` 永远为假 —— **预检从未生效**。
    - **OC 的正确接口**：文件系统代理上的 `spaceUsed()` / `spaceTotal()`
      （`Capacity.scala:20-22`，`bin/df.lua:47` 就是这么用的）。
      `spaceTotal` 可能是 `math.huge`（只读盘/无限容量），此时跳过检查。
    - **OC 自己的防护**：底层写入会抛 **Scala 异常**
      `IOException("not enough space")`（`Capacity.scala:131-136`），
      但 **Lua 桥接层把它转成返回值，不是 Lua 错误**
      （`NativeLuaArchitecture.scala:82-88`：
      `lua.pushBoolean(true); lua.pushNil(); lua.pushString(msg)`）。
      所以 Lua 侧看到 `f:write` 返回 `(nil, "not enough space")`，
      **不抛错，不需要 pcall** —— 但**必须检查返回值**。
      （2026-11-25 修正：我曾基于 Scala 源码误判"会抛 Lua 错误，
      必须用 pcall"，查到桥接层才知是返回值语义。）
  - **执行后截断**：`shell.execute` 是阻塞的，执行中无法干预，故执行完
    检查文件大小，超限截断到 256KB 并追加 `...(truncated: N bytes total)`。
  - **明确告知**：截断时额外发一帧 `exec_chunk|ok|warn|output truncated...`，
    否则客户端以为拿到的是完整输出。
  - 起因：`shell.execute(cmd .. " > out 2> err")` 无任何大小限制，
    `cat /dev/urandom` 会一直写直到盘满 → `f:write` 返回
    `(nil,"not enough space")` 但不抛错（坑 #12）→ 心跳写不进去 →
    判活失效 → 整个通道瘫痪。
- **`edit` 原子写（2026-11-25 修复数据丢失风险）**：
  此前 `edit` 用 `io.open(path, "w")` —— 该模式**立即截断原文件**。
  若随后 `f:write` 因磁盘满失败（返回 `nil, "not enough space"`），
  原文件已被清空 → **数据永久丢失**。
  现在改为：写同目录临时文件 `path .. ".rh_edit_tmp"` → 成功后再替换。
  - **坑 A**：`filesystem.rename` 返回 `(result, reason)`，`result`
    可能是 `false`（`full_filesystem.lua:277-300`）。只检查 `pcall`
    的 ok 会漏掉 —— 实测 `pcall` 为 true 但 `res=false`。
  - **坑 B**：**目标已存在时 `rename` 返回 `false`，不覆盖**
    （`Capacity.scala:35-47` 的 `rename` 只在 `!exists(to)` 时执行）。
    实测 `rename('/home/b.txt','/home/a.txt')` → `res=false`，
    a.txt 内容仍是旧的。故必须先删目标再改名。
  - 失败路径清理临时文件（`pcall(fs.remove, tmp)`），不留残留
    （实测 `search("*.rh_edit_tmp")` 命中 0）。
- **`write` op 磁盘预检（2026-11-25 新增）**：`size > 剩余空间` 时
  提前拒绝（`write_done|err|insufficient disk: need N, have M`），
  不浪费传输。此前只检查 `size > MAX_WRITE_SIZE`，不看磁盘剩余。
- **临时文件目录 `TMP_DIR`**：与心跳同源（`resolve_beat_dir()` 的可写性
  探测结果），不再硬编码 `/home`。此前若 `/home` 只读，exec/write 全部
  失败而心跳正常 —— 不一致。
- **清理保证（finally 语义）**：exec 的后处理段（截断 + 流式回传）包在
  `pcall` 里，`cleanup_file` 在 pcall **外面**执行 —— 任一处抛错都不会
  留下 `rh_out_*`/`rh_err_*` 残留。
- **`cleanup_file` 带重试**：`shell.execute` 返回后子进程可能仍持有输出
  文件句柄，`fs.remove` 会静默失败。重试 3 次（间隔 0.1s），仍失败则
  放弃 —— 下次启动的 `startup_cleanup` 兜底。
- **`startup_cleanup` 扫两个目录**：`TMP_DIR` + `/home`（旧版本残留）。
- **并发 exec 实测（2026-11-24，ocvm）**：`MAX_EXECS=4` 是**真并发**，不是排队。
  - 4 路 `shell.execute("sleep 2")` 总耗时 **2.51s**（串行会是 8s+）
  - 第 5 个被拒：`v6|<id>|exec_done|err|busy (max 4 concurrent execs)`
  - 槽位释放后可再跑（`T3:true out=AFTER_CLEAN`）
  - 原理：`thread.create` 是协作式（`thread.lua:157-191`，唯一让出点是
    `event.pull`），而 `shell.execute` 内部走 `process.internal.continue`
    （`sh.lua:163-192`），子进程运行时 `coroutine.yield` 让出 → 其他线程能跑。
  - **前提**：命令必须会让出（`sleep`/`wget`/IO 都行）。纯计算死循环会卡死
    整个 VM，因为协作式调度没有抢占。
  - **不需要 `:detach()`**（实测）：detach 与不 detach，父进程退出后线程都
    继续跑完，行为无差异。handle 也不泄漏（`thread.lua:264 mt.close()` 会
    `process.removeHandle`；实测 5 线程后 handles 恒为 1）。
- **auth（v6.1）**：连接后首条 `v6|0|auth|<token>`；token 存服务器文件头部
  常量（空=关闭，启动时打印告警）。当前协议零认证——modem 覆盖范围内任何
  机器都能发 exec，v6.1 前按可信域使用。
- **服务发现（`modem/client/discover.lua`，2026-11-25 移植）**：
  `discover.scan({timeout=3, type="robot"})` 广播 `v6|<seq>|ping|`，
  收集 `pong` 并解析服务自描述，返回
  `{addr, name, type, port, ver, mem, status}`。
  - **seq 递增**（移植自 OC network 的 `pingid`）：只接受本轮 seq 的回复，
    避免上一轮迟到的 pong 被误认为本轮结果
  - **type 过滤**（移植自 SDP 的 `socketType`）：`type="robot"` 只返回机器人
  - **不引入外部依赖**：OC 的 `network` 软盘是完整 TCP/IP 栈（217 行 +
    驱动 + ARP + 路由），且 `modem.lua:74` 无分片、端口固定 1（与 8100 冲突）、
    需软盘安装；OC-Sockets 的 SDP 与整个 socket 库耦合。故只移植设计。

- **keepalive（必需品，非优化项）**：客户端空闲期每 10s 发 ping；连续 3 次无回复
  → `h.alive=false`，后续 op 直接返回 `{ok=false, offline=true,
  err="REMOTE_OFFLINE"}`（不再干等超时）。服务器侧无需动作（事件循环等消息
  即可）。**必须自建的原因**（事故 B 源码链路，§1）：OC 的
  `computer.stopped` 网络广播被 `NetworkCard.onMessage` 内部消费
  （`openPorts.clear()`），Lua 侧不可见；机器人又无电量 API / onCrash 钩子
  可预报警——"没电"对 agent 只能表现为静默，心跳是唯一的显式离线判据。
- **超时预算（客户端，全墙钟 `computer.uptime()`）**：ping 5s；exec 默认 120s
  （单次调用可覆盖）；文件块间隙 10s（gap=断连，立即 abort，不等总超时）；
  write 总量 300s。

## 5. 客户端 API（`modem/client/client.lua`，v6-only）

服务器为 v6 `host.lua`（端口 **8100**，§4）。部署：主控机
`/home/client.lua`，`local remote = dofile("/home/client.lua")`。

```lua
local h = remote.connect(remote_addr, {port=8100, op_timeout=30})
h:ping()  → {ok=true} | {ok=false, offline=true}
h:info()  → {ok=true, info="id=..|uptime=..|freeMem=..|totalMem=..|components=..|pd=modem/6.0"}
h:exec(cmd, timeout_s?) → {ok=true, code=0, out=..., stderr=...}   -- 流式，无截断
                        | {ok=false, code=1, err=..., out=..., stderr=...}
                        | {ok=false, offline=true, err="REMOTE_OFFLINE (no reply within Ns)"}
          -- cmd 含 shell 管道 '|' 恒放行（v6 真流分离，无 pd= 守卫）
h:read(path) → {ok=true, content=..., size=n} | {ok=false, err="cannot open .."} | offline
h:write(path, content) → {ok=true, bytes=n}   -- v6 分块写，≤1MB
h:delete(path) → {ok=true} | {ok=false, err=...}
h:cancel(id)  → {ok=true, cancelled=id} | {ok=false, err=...}   -- 杀指定 id 的 exec（v6 恒可用）
h:close()
```

规则：所有等待 = `event.pull(0.25)` 循环 + `computer.uptime()` deadline
（**禁用 `os.clock()`**）；无回复 → `offline=true`（显式，不是 nil）。
v6 每条回复回显消息 id（§4），客户端按 id 分流——**无 `truncated`、无
`drain_stale`**（一次性协议的截断/错配问题在 v6 消息 ID 下根治）。

## 6. Phase 1 已知限制（**v5 时代记录**，2026-09-14 对照 OpenSSH 源码逐条核对）

> **已废弃**：下表是 Phase 1（v5.2，端口 8001）时代的限制记录。v5 已于
> 2026-09-14 废弃（见状态节），v6（端口 8100）已根治其中多数项（消息 ID、
> 流式 exec、分块传输、cancel、真流分离）。保留此表仅作历史对照，勿据此
> 认为存在 v5 路径。

核对基准：`repos/openssh-portable`（openssh/openssh-portable 浅克隆，
2026-09-14）。

| Phase 1 行为 | ssh 对应（源码位置） | 结论 |
|---|---|---|
| exec 终态 `code=0|1` | `session.c:2344` `exit-status` 通道请求（u32 exit code）；信号终止走独立 `exit-signal` 帧（`session.c:2350`，含信号名/coredump/备注） | ✓ 正确简化：OC 无真 exit code/信号，0/1 + err 终帧覆盖 exit-status 与 exit-signal 两帧的语义。**注意**：`lua` 脚本崩溃被包装器内吞 → `code=0` 且崩溃行在 `out` 里（§8-12）——code 只是 shell 层信号，脚本成败看输出文本 |
| exec 失败附已捕获输出（v5.2.2 服务器，待软盘摆渡） | ssh 流数据先于 exit-status 帧到达（`session.c:2344` 之前的 channel data 帧） | ✓ `err\|exec failed: <err> \| output: <2>&1 捕获内容>`，客户端透传为 `r.err`——此前失败只回 `exec failed: nil`，崩溃行被丢弃 |
| 无回复 → 显式 `offline=true` | `serverloop.c:112` `client_alive_check()`：alive 超时次数 > `client_alive_count_max` → 断连；探测=全局请求 `keepalive@openssh.com`（server→client 方向） | ✓ 语义一致；方向相反（client→server）——OC 里两台机器都可能断电，需要的方向恰是客户端探服务器 |
| `truncated=true`（服务器 7680B 截断） | ssh 全量流式，无截断 | OC 8192B 单包约束下的文档化扩展 |
| write ≤6000B + 服务端解码校验 | scp/sarchive：按文件 size 校验（`scp.c` 进度/汇总按 `st_size` 计） | ✓ 同构（先声明 size、收满才落盘；坏载荷 → `err|decode failed`） |
| 串行 request/response（无多路复用） | `channels.c` 单连接多通道（window/maxpack 按通道独立） | 已知限制 → v6 消息 ID（已实现，§4） |
| 运行中 exec 无 cancel | `signal` 通道请求 + `exit-signal`（`session.c:2350`） | 已知限制 → v6 `cancel|<id>`（§4）；Phase 1 超时的 exec 继续占机器人单核 |
| 零认证 | `auth2.c` 恒认证 | 已知限制 → v6.1 auth token（当前按可信域使用，§4 已注） |
| 迟到旧回复可能错配新 op | 通道 ID + 序号 | Phase 1 缓解：`drain_stale`（超时后下个 op 前排空 2s）；超 grace 仍会错配 → v6 根治 |
| exec 输出合流（`2>&1`） | ssh stdout/stderr 双流独立传回 | Phase 1 目的是捕获崩溃信息（v5.2.1 `2>&1`）；真流分离 = v6 `2> file` 双文件 |
| 大输出截断而非流式回传 | ssh 边产生边传（窗口流控） | v6 `exec_chunk*` 流式（§4） |

## 7. 端口与部署

| 端口 | 用途 |
|---|---|
| 8001 | ~~remote_debug v5.x~~ **已废弃**（2026-09-14）：v5 是 v6 严格子集，双守护共存致 winner-take-all 饿死（见状态节、§8-23）；服务器文件已从仓库删除，软盘副本同步删除 |
| 8100 | v6 host（已实现 + 真机验收，§4） |
| 9090/9091/9092 | subagent（任务/回复/文件代理，Phase 3 收编） |

部署路径：机器人侧文件走软盘摆渡（机器人无 modem 写自身能力之外的通道）；
主控侧文件可直接经 `tools/remote_server.py --lua` 写入（hex 分块 + 回读校验 +
现场 `loadfile`）。推真机的文件必须提交本仓库（AGENTS.md）。

实际部署状态（真机，2026-09-14）：v6 服务器在机器人 `/home/host.lua`
（16164 字节，与本仓库 `modem/host/host.lua` 逐字节一致），**不在软盘**；
软盘 `/mnt/3e9/remote_debug.lua`（v5.2.2）随 v5 废弃同步删除，`/mnt/3e9/host.lua`
不存在。

## 8. OC 实测坑清单（append-only，写探针/客户端代码前过一遍）

1. `os.clock()` 做 deadline → 等待期间 CPU 时间不走 → 永不触发。用
   `computer.uptime()`（墙钟）。
2. `fs.delete` 在新版 OpenOS 是 `fs.remove`。写 `fs.remove or fs.delete`。
3. `pairs(comp)` 返回 `(方法名=function)`，不是组件迭代。用 `component.list()`。
4. modem 单包 8192B；大载荷必须分块。
5. JSON 解析有 bug；纯文本 + 转义。
6. `robot.direction()` 新版 OC 不存在。
7. `lua script.lua` 里任何 `os.exit()`（含 0/true）→ stderr 打 `terminated`，
   不是"被杀"。
8. `(no output)` = 命令无输出，不是失败（agent shell 工具约定）。
9. 空回复 ≠ 成功：v5.2 起空载荷有显式标记；v5.0/v5.1 的 `ok|` 空载荷一律
   按"未知"处理。
10. 掉电 = 永久静默，且**平台不给 Lua 看**：`computer.stopped` 广播被
    `NetworkCard` 内部消费（`openPorts.clear()`）；`robot.level()` 是经验
    等级不是电量；无 `computer.onCrash` 钩子。远端死活只能靠协议层
    keepalive/墙钟超时判（§1 事故 B 源码链路）。
11. OpenOS `lua` 包装器**不支持 `-e`**（`bin/lua.lua:9` 恒把 `args[1]` 当
    文件名）——内联代码须先写脚本文件再 `lua <path>`。
12. **`lua` 脚本崩溃 ≠ shell.execute 失败**：包装器内部 pcall + 崩溃行打
    stderr + `os.exit(false)`（`bin/lua.lua:23-27`），shell 层仍回
    `ok2=true` → exec `code=0`。**code=0 ≠ 脚本成功；输出文本里的崩溃行
    （如 "attempt to compare table with function"）才是真相**（2026-09-14
    真机实测：复现 pairs(comp)+table.sort 事故 → code=0 + out 带崩溃行 +
    空残留文件，三要素与事故 A 完全一致）。v5.2.2 的 2>&1 + 附输出正是
    为此存在——v5.0/v5.1 丢弃 stderr 时该崩溃行根本到不了主控侧。
13. **事件抢占：抢的是"原生 puller"，不是"第二个事件循环"**（真机 + 源码，2026-09-14）：
    机器级信号队列是单队列（`Machine.scala:372` `popSignal()` 做 `signals.dequeue()`），
    一个信号只被一个消费者取出。多个**原生** `event.pull`（普通进程：v5 守护、
    前台 `lua`）互相抢占 → **winner-take-all，非 ~50/50**（实测 port-8001 守护
    0/40、port-8100 守护 40/40，两端口同时 `isOpen=true`）。
    **`thread.create` 出的线程是"注册消费者"而非原生 puller**：其 `event.pull`
    是注册进 handlers 表的一次性唤醒处理器（`lib/thread.lua:209-218` `mt.register`），
    由执行原生 pull 的一方代为服务；分发"先消费后广播"（`lib/event.lua:54` 唯一
    消费，`event.lua:57-79` 同一 event_data 触发所有匹配 handler）→ **两个 thread
    守护互不饿死，各自都收到事件**（官方文档：注册 handler "unaffected by signal
    robbers"）。
    实测 0/40 的精确机制：卡死的 `start_rh.lua` 停在 `waitForDeath` 的无过滤
    `event.pull(deadline-uptime)`（`lib/thread.lua:41`），充当机器唯一原生泵 →
    消费并丢弃 8001 流量（无 v5 handler 匹配），**同时仍分发 ROOT handler 表**
    ——这正是 v6 thread 守护仍 40/40 的原因（v5 死 v6 活，非"两者对称竞争"）。
    端口不隔离信号队列：`openPorts` 是组件字段（`NetworkCard.scala:39`，机器级
    非进程级），端口只是接收过滤器（`NetworkCard.scala:150-158`）；`close()` 无参
    关全部端口，重启后端口清空须由守护重开——但两个 thread 守护在不同端口仍
    共存（注册消费者）。
14. **`thread.create` 出的守护不随创建者进程退出而存活**（真机 + 源码，2026-09-14）：
    父进程在 `join` 里永久阻塞（`lib/thread.lua:121` `self.close = self.join`；
    timeout `math.huge` 见 `thread.lua:13,94-96`；teardown 循环 `lib/process.lua:140-145`）
    ——创建者线程存活时父进程无法退出。故 v6 重启后消失（实测：重启后 port 8100
    CLOSED `isOpen(8100)=false` 而 8001 开且健康——v6 根本没在跑）。
    **修法 `t:detach()`**（`lib/thread.lua:102-104` → `attach(init_thread)`）：把句柄
    重挂到不朽的根 `/init.lua` 进程（`init.lua:17-26`），父进程可退出且线程存活到
    重启。
    **关键细节：`detach()` 不仅为创建者存活，更为 handler 路由**——`thread.create`
    给每个线程自己的私有 handler 集（`lib/thread.lua:206-207`
    `mt.process.data.handlers = {}`）；`detach()` 把 `mt.attached` 重挂到 init 进程，
    其 `data.handlers` **就是**共享 ROOT 表（`thread.lua:297`）。故由"本身是线程的
    创建者"spawn 的守护若**不 detach**，其唤醒注册进瞬态私有集 → **守护生来即死
    却仍打印健康启动横幅**。验证必须功能化（ping/exec），绝不看横幅。
15. **守护线程未处理错误 = 静默死通道**（源码，2026-09-14）：线程体里的未处理
    错误不会拖垮 init 进程或整机——`os.exit` 在 OpenOS 是纯 Lua 错误
    （`lib/core/full_filesystem.lua:349-350` `error({reason="terminated", code=code}, 0)`），
    被 pipe/dispatch 路径捕获（`thread.lua:157-192`、`pipe.lua:28-42`），分发器对每个
    回调都 `pcall`（`event.lua:72-74`）→ 记入 `/tmp/event.log`。真实危害是**服务
    停止应答且无明显症状**（静默死通道）。实践：每个线程体都 pcall 包裹；
    `/tmp/event.log` 是事后取证源。
16. **v6 无可用 autostart；正确机制是 rc 服务**（真机 + 源码，2026-09-14）：
    当前 `/home/.shrc` 是空文件，v6 重启后不自动起。本平台正确机制 = **rc 服务**：
    `/etc/rc.d/<name>.lua` 里定义全局 `function start()`，`rc <name> enable` 启用，
    由 `boot/89_rc.lua` 在 `init` 信号驱动 → `/bin/rc.lua`（配置 `/etc/rc.cfg`）。
    关键性质：**每次启动恰好跑一次**（区别于 `.shrc`/autorun）；**headless 安全**
    （无 shell/gpu/screen/keyboard 也起）；`start()` **必须尽快返回**——它在单一
    init 进程内执行，阻塞循环会卡住启动、shell 重生循环和所有其他进程。
    对照 `.shrc`：仅从交互分支 source（`bin/sh.lua:10-18` → `etc/profile.lua:41-43`），
    每次启动可能跑多次——不是可行的启动钩子。
    **未验证一环**：无人输入的机器人上，shell 的输入等待是否真的 park 一个原生
    pull（那个 parked pull 正是 thread 守护依赖的泵）——标记未验证，勿断言。
17. **`computer.sleep` 在机器人和游戏机上都是 NIL**（真机，2026-09-14）：
    `computer.sleep=nil`，`computer.uptime` 是函数。任何等待必须用墙钟循环
    `computer.uptime()` + `event.pull(0.1)`。
18. **`fs.spaceTotal` 在本 OpenOS 构建不存在**（真机，2026-09-14）：调用
    `filesystem.spaceTotal(...)` 抛 `attempt to call a nil value (field 'spaceTotal')`。
    `fs.spaceUsed`、`fs.move` 同样**不存在**（真机实测 `nil`）；存在的是
    `fs.copy`/`fs.rename`/`fs.exists`/`fs.get`。无 `fs.move` → 需流式拷贝
    （`host.lua` 已如此实现）。
19. **`os.sleep` 存在且可用——修正第 17 条的读法**（真机 + 源码，2026-09-14）：
    第 17 条说"任何等待必须用墙钟循环"易被误读为必须手写循环。实测
    `os.sleep(1)` 精确等待 1.00s（`os.sleep_ok=true`）；源码
    `boot/02_os.lua:25-31` 的实现**正是**墙钟 + `event.pull`
    （`local deadline = computer.uptime() + timeout; repeat event.pull(...)
    until computer.uptime() >= deadline`）——即它已经是"让出式墙钟等待"。
    **结论：`computer.sleep` 是 nil，但 `os.sleep` 可用且等价于推荐的墙钟写法**；
    直接 `os.sleep(n)` 即可，不必手写循环。注意它内部走 `event.pull`，
    因此与其它原生 puller 同样存在抢占（第 13 条）。
20. **`computer.shutdown(reboot)` 是远程重启杠杆**（源码 + 真机，2026-09-14）：
    机器人上 `computer.shutdown` 存在（`boot.lua:15-22` 包装 → `machine.lua:1408`
    `coroutine.yield(not not reboot)`）；传真值即**重启**。真机 `component.methods`
    的 computer 全表为 `beep,getDeviceInfo,getProgramLocations,isRunning,start,stop`
    （**无** `stop`/`isRunning` 的 Lua 直通，但 `shutdown` 由 OpenOS 层提供）。
    **用途**：当机器人 console 已被前台守护占死（见第 21 条）而 modem 通道仍活时，
    可经远控触发重启脱困——**前提是机器人已有可用的 autostart**（rc 服务，
    第 16 条），否则重启后无通道，须人工 console 介入。
21. **前台启动常驻守护 = console 被占死到重启**（源码，2026-09-14）：
    OpenOS shell **无作业控制**（无 `&` 后台符，`full_sh.lua`/`sh.lua` 无 job
    control）；守护主循环 `while true do event.pull(0.5) ... end`
    （`remote_debug.lua:193`，仅 `"interrupted"` 退出）**永不返回**；而
    `shell.execute` 把子进程跑到结束（`lib/core/full_shell.lua:13-14`
    → `process.internal.continue`）。
    **故**：在 console 前台跑 `lua /mnt/3e9/remote_debug.lua` 或
    `lua /home/host.lua` 会**永久占住 console**，操作员再也拿不到提示符
    ——这正是当前活体状态 console 阻塞的成因，也是历史恢复流程（交接文档 §8
    的"两条命令"）不可执行的原因。**正确做法**：一律经 detached 线程启动器
    （`remote_debug/start_all.lua`：`thread.create(fn):detach()` 后立即返回）
    或 rc 服务拉起；启动器本身在前台跑是安全的（它立即返回）。
22. **守护以 detached 线程运行 + autostart 已真机验收（架构定案）**
    （真机，2026-09-14；**本节的双守护部分已被第 23 条取代，保留作机制实证**）：
    **线程守护互不饿死**：把守护各作为 `thread.create(fn):detach()` 线程拉起后，
    交替 ping 可达 **双 40/40**，单条 ping 只收到 **1** 条回复（无重复守护）。
    这实证了第 13 条的模型（线程=注册消费者，先消费后广播），也推翻了
    "第二个守护必饿死第一个"的旧判断。
    **autostart 落地**：`/etc/rc.d/remoted.lua` + `rc remoted enable`
    （`/etc/rc.cfg` → `enabled = {"remoted"}`），另以 `/home/.shrc`
    （内容 `lua /home/start_all.lua`）作二级保险；两者都靠 `start_all.lua`
    的标记文件幂等，重复触发安全。
    **泵的来源已确证**：不必有人打字——`boot/03_io.lua:14` 强制
    `core_stdin.tty = true`，`lib/tty.lua:10` `blink=true`，故 shell 读输入时
    `lib/core/cursor.lua:246` 以 `computer.pullSignal(.5)` **持续 park 原生泵**
    （2Hz），线程守护的唤醒注册因此一直有人服务。第 16 条的"未验证一环"
    至此**已验证**。
    **重启验收**（`computer.shutdown(true)` 远程触发，见第 20 条）：重启后守护
    **自动恢复**，无重复守护，e2e **11/11 ALL GREEN**。
    **注意（仍适用）**：`start_all.lua` 的幂等守卫依据**端口变量**判断，而守护
    自身的监听端口由被加载脚本内的常量决定（`host.lua:53`
    `PORT = 8100`）。故**不要**用"只改调用方端口变量"的方式起第二个实例——
    实测那样会在原端口上多起一个同端口守护（单条 ping 收到 2 条回复）。
    要起备用实例须同时替换被加载脚本的端口常量（`start_rh2.lua` 即如此做，
    并断言替换恰好一次）。
23. **v5 废弃、单守护定案（项目 owner 裁定，2026-09-14）**：owner 裁定"不需要为
    兼容保留，该程序还在开发中"。v5（8001）是 v6（8100）的严格子集且严格更弱
    （exec 7680B 截断、无真流分离、无 cancel、write ≤6000B、无消息 ID），且 v5
    与 v6 同机/同 modem/同 Lua VM/同事件队列——无独立故障域，真机实证两者同死，
    无真冗余。双守护共存曾致真实故障：两个竞争的原生 `event.pull` 消费者，机器
    信号队列每信号只投递给一个消费者（`NetworkCard`/`Machine.popSignal` 语义，
    winner-take-all 而非 ~50/50；实测 port-8001 守护 0/40、port-8100 守护 40/40，
    见第 13 条）。故**废弃 v5、只留 v6 单守护**：`start_all.lua` 现只起 v6
    （`/home/host.lua`，端口 8100，`thread.create(fn):detach()`），端口
    8001 废弃，`remote_debug.lua` 已从仓库删除（软盘副本同步删除）。
    **单守护下的平台事实（均已实证，写代码前过一遍）**：
    - `os.sleep(n)` 存在且是墙钟 + `event.pull` 实现（`boot/02_os.lua:25-31`），
      `computer.sleep` 是 nil——等待一律用 `os.sleep(n)`（第 19 条）。
    - `computer.shutdown(true)` 是远程重启杠杆（`boot.lua:15-22` →
      `machine.lua:1408`），可脱困被前台守护占死的 console——**前提是已有
      autostart**（rc 服务，第 16 条），否则重启后无通道、须人工介入（第 20 条）。
    - **绝不在 console 前台起长驻守护**：OpenOS 无作业控制（无 `&`），守护主循环
      永不返回，`shell.execute` 把子进程跑到完成 → console 被占死到重启。一律经
      detached 线程启动器（`start_all.lua`）或 rc 服务拉起（第 21 条）。
    - **两个守护 = 两个竞争原生 puller = winner-take-all 饿死**——这正是废弃 v5
      所消除的。注意区分：竞争的是**原生** puller（普通进程）；`thread.create`
      出的线程是**注册消费者**（consume-then-broadcast），不饿死兄弟线程（第 13 条）。
    - **勿只改调用方端口变量起第二实例**：被加载的服务器脚本硬编码自己的 `PORT`
      （`host.lua:53` `PORT = 8100`），只改调用方变量会在**同端口**多起一个
      实例（重复帧）。起第二实例必须替换服务器脚本的端口常量（`start_rh2.lua` 即
      如此做，并断言替换恰好一次；第 22 条）。

35. **v6 read/write 必须二进制模式 — 文本模式会静默损坏所有非 ASCII 文件**
    （真机实证，2026-09-15）：

    **现象**：把一个 31500B、含中文注释的文件用 v6 `read` 读回，只得到 **15962B**；
    在机器人本机用 `io.open("rb")` 自校验却是完整 `len=31500`（文件本身没坏）。
    更隐蔽的一种：部署 `host.lua` 后 size 完全正确（16989 字节）、
    头尾字节也一致，但中间 `─`（U+2500, `e2 94 80`）被替换成 U+FFFD
    （`ef bf bd`）—— **等长替换**，所以任何 size/sum 之外的校验都可能漏掉。

    **根因（源码级）**：OpenOS 的 `f:read(n)` 里 n 的单位由 `mode.b` 决定
    （`lib/core/full_buffer.lua:134-143` `readBytesOrChars`：`mode.b` → 
    `rawlen`/`string.sub` 按**字节**；否则 `unicode.len`/`unicode.sub` 按**字符**）。
    服务端原来 6 处 `io.open` 全用文本模式（`"r"`/`"w"`/`"a"`），于是：
    - `read`：`f:read(7000)` 读 7000 个**字符**。中文 3 字节/字 → 单块可达 ~21KB，
      **超出 modem 8192B 单包上限 → 静默截断**（不报错、不置 err）。
    - `write`/`move_file`：客户端按**字节**切块（`string.sub`），切点会劈开
      多字节字符；文本模式解码时半个字符 → U+FFFD。

    **崩溃边界**：v6 的 read/write 对**纯 ASCII** 一直是对的 —— 这也是为什么
    50KB 的 e2e（T8，内容是 `X`/`Z` 等 ASCII）能长期 11/11 全绿却掩盖了该缺陷。
    **凡是非 ASCII 内容（中文注释、emoji、GTNH 的本地化名）经 v6 传输即损坏。**

    **修复**：服务端全部 `io.open` 加 `b`（`"rb"`/`"wb"`/`"ab"`）；
    `modem/host/host.lua` 现为 6/6 二进制模式。
    **部署此类修复时的注意**：损坏的那条路径正是修复本身要走的路径，
    故须用**纯 ASCII 的 hex 摆渡**（hex 字符集是 ASCII，规避该缺陷），
    在机器人侧解码 + `loadfile` 编译校验 + 逐字节 bytesum 比对后再替换。

24. **折叠归档迁 swap 盘（真机实证，2026-09-16）**：agent 的冷归档
    `<history_path>.archive.jsonl` 此前派生自 `history_path`（主盘 `/home`），
    而 `cap_archive()` 只在超 1MB 时折半 → 归档**永久在 ~1MB 振荡**占住主盘。
    真机实测：主盘 4MB/82% 已用，两份归档（主会话 732,836 B + `/resume` 会话
    535,334 B）合计 **1,268,170 B = 主盘 31%**。注意**有两份归档**——`/resume`
    把 `history_path` 指到 `sessions/` 下后归档跟着改名，只处理一份会漏。
    解法：新增 `config.archive_dir`（自动发现优先，取剩余空间最大者）。
    **自动发现的合格条件必须用身份探针排除"根盘双挂载"**：真机 `/mnt/32d`
    是 `/` 的双挂载而非独立盘（本文件 §8-18/#24 同源坑），若被选中则归档
    **实际仍写在主盘**，却以"看起来已迁走"掩盖失败——比不迁更坏。探针做法：
    向候选挂载写唯一文件名，检查同名文件是否出现在 `/` 下，是则同一设备、排除。
    同时排除 agent 自身部署盘（含 `agent/agent.lua` 者）。真机验证：
    `/mnt/32d` 正确判为双挂载并排除、`/mnt/857`（4MB/1% 用）被选中；
    迁移后主盘 **82% → 51%**（释放 1,268,170 B）。回归 591 pass / 0 fail
    （新增 6 项 `archive_dir` 用例）。**部署在 `/mnt/bb7/agent/` 的拆分源
    （`config.lua` 等）是陈旧副本**——bundle 用 `package.preload`，验证新逻辑
    必须清掉 `package.path` 里遮蔽的拆分源，否则读到旧代码（本轮踩过）。

25. **一次性 marker 会导致"守护死后永久起不来"；守护必须写心跳**（真机实证，2026-09-17）：
    故障现象：用户在机器人控制台反复执行 `lua /mnt/3e9/start_all.lua`，每次都得到
    ```
    start_all: v6=skipped (marker fresh: daemon started this boot) (server=..., marker_dir=/home)
    ```
    而 8100 上其实**没有任何活守护**（广播 `v6|..|ping|` 到 8100，18s 收 0 条回复）。
    三个事实叠加成死锁：
    - `NetworkCard.scala:39 openPorts` 是**组件级**集合，**只在电脑断开 / `computer.stopped` /
      `computer.started` 时清空**（`:136-143`）——**进程/线程死亡不清端口**；且 `open` 幂等
      （`:64`）。故守护死了，`isOpen(8100)` 仍返回 `true`（僵尸端口）。
    - `start_all` 的 `decide_start()` 把 marker 检查放在端口检查**之前**且无条件 `return false`。
    - marker 内容 = 本 boot 的 `computer.uptime()`，判据为 `stored <= uptime()` ——
      同一次启动内**恒真，永不失效**。
    ⇒ 守护中途死亡后，`start_all` 永久拒绝启动，只能靠 `--force` 强起。
    真机佐证：机器人 `uptime=163730s`（45.5 小时，**从未重启**），故 marker 一直是"本 boot"。

    **修法（心跳）**：守护主循环每 `BEAT_INTERVAL=5s`（**墙钟** `computer.uptime()` 节流，
    禁用 `os.clock`）把 uptime 覆写进 `<BEAT_DIR>/.remoted_beat_<PORT>`，启动时另立即写一次；
    `start_all` 改按"心跳有多旧"判活（`BEAT_TTL=20s`，容 4 次丢失）。心跳过期而 `isOpen` 仍
    true 时**必须先 `close(port)` 清僵尸端口再启动**——否则新守护的 `isOpen` 单实例自防会
    打印 "another instance is running" 并 return，把"心跳过期 + 端口粘住"变成**新的**永久停机。
    心跳文件名刻意与旧 `.remoted_lock_<port>` 不同名，新代码零引用旧文件。

    **跨 boot 残留必须显式判负**：判据要写 `beat and beat <= now and (now - beat) <= BEAT_TTL`。
    若只写 `now - beat <= BEAT_TTL`，电脑重启后 uptime 归零而残留心跳记的是**上次启动的较大
    uptime** → `now - beat` 为**负数** → 恒真 → 永久误判"守护活着"，**复现同一类停机**。
    负数一律视为过期（守护不可能来自未来）。

    **禁止在生产 modem 上调无参 `close()`**（本次事故，教训）：`NetworkCard.scala:74-77`
    明写 `if (args.count == 0) { openPorts.clear() }` —— 无参 = 清空**全部**端口。本次为验证
    "僵尸端口能否清理"，在活的生产 modem 上跑了无参 `close()`，把正在服务的 8100 一起关掉：
    守护线程仍活着但收不到任何帧 → 表现为掉线，且 `open` 只在启动时调用一次（不会自愈）。
    恢复：`reboot`（`computer.started` 会清空 openPorts，守护重新 open）或重跑 `host.lua`。
    要测端口语义，只在**一次性端口**上测，或直接读源码。干净验证：`close(9997)` → 只关 9997，
    8100 不受影响；无参 `close()` → 8100 也被关。

26. **`debug.getinfo` 在 OpenOS 上取不到自身路径**（真机实证，2026-09-16）：
    直觉写法 `debug.getinfo(1,"S").source` **恒返回包装函数的信息**，取目录得 `"."`。两个原因叠加：
    - OpenOS sandbox 把 `debug.getinfo` 包了一层（`machine.lua` 的 `debug = { getinfo = function(...) ... end }`），
      包装函数**自身占一帧** → level 1 指向它，source 形如 `=machine`（无 `/`）。真机实证：
      `L1==machine  L2==/mnt/857/sd3.lua  L3==[C]  L4==machine`。
    - `bin/lua.lua` 用 `load(buffer, "="..filename)` 加载脚本 → source 是 `=/mnt/3e9/x.lua`，
      **不带 `@` 前缀而是带 `=`**。只剥 `@` 会得到 `=/mnt/3e9` 这种带 `=` 的目录，`fs.exists` 永远失败。
    修法：逐级探测 level 1..4，取第一个"像本脚本路径"的 source（含 `/` 且以 `.lua` 结尾），
    并**同时剥 `@` 与 `=`**。`host.lua` / `start_all.lua` 的 `self_dir()` 均用此实现。

27. **OpenOS 的 `f:write` 与 `io.open` 失败不抛错，必须查返回值**（坑 #12 补充）：
    容量不足时 `f:write` 返回 `(nil,"not enough space")` **不抛错** → 静默截断。心跳/标记这类
    周期性小写入尤其危险：`io.open` 返回 nil 时直接 `f:write` 会 "attempt to index a nil value"
    **崩掉守护主循环**。故两处都要判：`local f = io.open(...)` 为 nil → 告警一次并 return；
    `f:write(...) == nil` → 告警一次并 return。**失败绝不中断主循环**（心跳写不出只应丢失判活能力，
    不该让守护死掉）。告警用 once 标志位避免刷屏。

28. **`_G` 在 OpenOS 上跨进程存活 → 用 `_G` 表做"已启动"判据会永久阻塞**（真机实证，2026-09-17）：
    为验证心跳修复，我在守护进程内用 lua op 设全局，再从**另一个 exec 进程**读取：
    - `exec` 子进程读到 `_G.__remoted_threads.v6` = `table: 000002074b831870`（**非 nil**）
    - 而同一个变量在守护进程内用 lua op 读反而是 `nil`
    ⇒ **`_G` 是跨进程共享的**（OpenOS 进程为协程，共享 Lua state），且 `__remoted_threads`
    是普通表（**非弱引用**）⇒ 守护线程死亡后句柄仍留在表里。
    `start_all.lua` 的 `start_daemon()` 原先第一句就是 `if _G.__remoted_threads.v6 then
    return "skipped (registry: already started this process)"` —— 它在 `decide_start()`
    **之前**短路，于是**心跳修复也拦不住它**：守护一死，任何进程（尤其 agent 经 `exec`
    重启守护的路径）再跑 `start_all` 都会被这个陈旧句柄永久挡住，且理由是"已启动"（误导）。
    **修法**：**心跳是唯一权威判活信号**（跨进程 + 会过期）；registry 降级为提示，只在
    心跳新鲜（确证有活守护）时才用它省一次判断；心跳过期时**显式清掉陈旧句柄**再继续。
    真机验证：设陈旧句柄（已死的协程）+ 心跳改旧 600s → 新版输出
    `start_all: v6=started (heartbeat stale (601s): daemon dead, restarting)`（旧版此处恒 `skipped (registry)`）。

