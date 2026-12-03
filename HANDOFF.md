# HANDOFF — 远控协议项目交接（v6-only 单守护 + BeeMasterXXL 部署）

> 交接时点：**2026-09-20**（前次 09-14；§9/§10 为 09-17~09-20 新增）。
> **v5 一次性协议已整体退役**，项目为 **v6-only 单守护**架构，真机验收通过。
> 守护已由"一次性 marker"升级为**心跳判活**（修掉"守护死后永久起不来"，见 §9.1）。
> 本文档写给**下一个会话/代理**：读完即可继续，无需回溯历史会话。
>
> **★ 接手第一件事**：若目标是"让 BeeMasterXXL 跑起来"，**直接跳到 §10**
> （那里列了 3 个阻塞项与完整方位图）。

## 1. 项目一句话

游戏端（主控机）远控游戏内机器人：从"一次性 HTTP 调试命令"演进为
**类 ssh 的远控协议栈**。**当前只有一代协议 v6.0**，跑在端口 8100，
带消息 ID 多路复用、流式 exec（out/err 分离）、分块文件传输（≤1MB）、
cancel、auth。设计文档：`docs/REMOTE_PROTOCOL.md`（§8 有 32 条实证坑位）。

## 2. 现状快照（交接时点已验证）

### 2.1 设备侧

| 项 | 状态 |
|---|---|
| 机器人（modem `84f13777-676d-4c8d-b608-6f5f1346b602`） | 在线。**v6 守护（8100）在线，开机由 rc 服务自动拉起**（真机实测：重启后心跳 marker 写入于 uptime 2.4s，无需手动干预）。端口 8001 已退役。**心跳持续正常**（实测 心跳/uptime 差 4.5s = 5s 周期） |
| ★ `computer.address` **不是稳定身份（已观测四次变化）** | 文档记 `491dbf5e…` → `172449b7…` → 换盘后 `bbd86f12…` → **本轮实测 `f50ce00f-209a-4c6d-a0d2-9560f6428995`**。重写 EEPROM / 重装即变。**认机器请用 modem 地址**（稳定，即 `remote.connect` 的目标）；`info`/`who()` 的 `host` 字段即为此设。**注意 `h:info()` 返回的 `id` 字段是 nil**，机器人地址要从 `info.info` 里的 `id=...` 解析 |
| ★ **换盘已完成（2026-09-16）** | 新 4MB 盘 `00485c3d-62b1-48f2-b982-b8e8140edafd`，boot 于 `/`（也挂 `/mnt/004`）。**12%→21% 用，可用 3.1MB**（旧盘 99%/19.5K 的"写入必截断"问题消失） |
| 机器人 `/home/remote_host.lua` | ✓ **29,278 B**（含 `host` 字段 + **心跳**，见 §9.1）。新版已生效（`info.host` 返回 `-` = hostname 未设，非 nil） |
| 机器人 `/home/start_all.lua` | ✓ **18,027 B**（自定位版 + `self_dir` 逐级探测修复 + **心跳判活**，见 §9.1） |
| 机器人 `/etc/rc.d/remoted.lua` | ✓ 2,110 B，rc 服务（`rc.cfg` → `enabled = {"remoted"}` + `example` 保留） |
| 机器人 `/home/beemaster/` | ✓ **18 文件已升级到 BigOrangeQWQ fork**（逐字节 18/18 吻合，见 §9.3）。另存 4 个测试残留（`.fstest`/`.t1`/`.test_exec.lua`/`.wtest` + `data.txt`）与 agent 的工作产物（`apiary_map.txt`/`beenv.lua`/`ovcheck.lua`/`mapgen.lua`/`overlap.txt`） |
| 机器人 `/home/.shrc` | ✓ 0 B，钩子**已移除**（它是重复守护放大器，勿写回） |
| 机器人**没有因特网卡** | ★ 实测 `component.list` 无 `internet`。且 `exec` **子进程**报 `no primary internet card found`（守护进程内 `--lua` 才有）。⇒ 该 fork 的 `installer.lua`/`upgrade.lua` **在机器人上不可用**，必须离线摆渡 |
| 机器人软盘 `3e9` | `remote_host.lua` **29,278 B** + `start_all.lua` **18,027 B** + `provision.lua` 10,710 B + `rc.d_remoted.lua` 2,110 B + `backup_home/`(77 文件) + `backup_root/`(8 文件)。可用 284.4K |
| 游戏机 `/home/remote_client.lua` | ✓ 24,612 B，**v6-only**（含 `host` 解析与 `who()`） |
| 游戏机根盘 | 4MB，**82% → 51%**（折叠归档已迁 `/mnt/857`，释放 1,268,170 B） |
| 游戏机 `/mnt/857` | 4MB，**自动发现的归档盘**（`archive_dir`）：1,699,446 B 用 |
| 机器人备份 | 游戏机 `/mnt/857/robot_home_backup/`，61 文件 / 394,827 B，**逐字节校验 61/61 一致** |
| v6 e2e | **11/11 ALL GREEN**（2026-09-14 基线） |

### 2.2 仓库侧（`/home/<user>/aiProjects/mieAgent`）

- v5 相关文件**已删除**：`remote_debug/remote_debug.lua`（v5 服务器）、
  `remote_debug/listen.lua`（早期探针）。
- 核心：`remote_debug/remote_host.lua`（v6 服务器，29,278 B）、
  `remote_debug/start_all.lua`（冷启动，18,027 B）、
  `remote_debug/provision.lua`（便携安装器，10,710 B）、
  `remote_debug/start_rh2.lua`（8101 备用实例桥，**未真机演练**）、
  `remote_debug/rc.d_remoted.lua`（rc 服务）、
  `remote_debug/RESCUE.md`（救援手册）、
  `remote_client/remote_client.lua`（v6-only）、
  `remote_client/e2e_v6.lua`、`remote_client/e2e_t11.lua`、
  `docs/REMOTE_PROTOCOL.md`（§8: 12→**28** 条）。
- 工具：`tools/remote_server.py`（游戏机通道）、`tools/oc_deploy.py`
  （推游戏机，**会丢 CR**）、`tools/talk_agent.py`（**与 agent 对话**）、
  `tools/pull_session_hex.py`。
- **新部署源**：`repos/BeeMasterXXL/`（18 文件 + `VENDOR.md`）。
  ⚠️ 放 `vendor/` 而**不是** `repos/` —— 后者被 `.gitignore`（参考源码专用），
  而按 AGENTS.md「推真机的文件必须同时提交」，部署源必须在版本控制内。
- 本轮提交：`d0122ef`(self_dir) `21f88fe`(换盘快照) `5428f3e`(talk_agent)
  `817d823`(心跳) `64ef3c7`(registry) `78200e6`(vendor BeeMasterXXL)。

## 3. 文件地图

| 路径 | 角色 |
|---|---|
| `remote_debug/remote_host.lua` | **唯一守护**（端口 8100）：多路复用、流式 exec out/err、分块 read/write、cancel、auth、启动清理 `rh_*`、**心跳**（29,278 B） |
| `remote_debug/start_all.lua` | 冷启动入口（18,027 B）：把 v6 起为 `thread.create(fn):detach()` 线程后**立即返回**；**幂等判活用心跳** `.remoted_beat_<port>`（`BEAT_TTL=20s`，过期则先 `close` 僵尸端口再启动） |
| `remote_debug/provision.lua` | 手动便携安装器（10,710 B）：从软盘同目录装 `/home` + `/etc/rc.d` + 合并 `rc.cfg`；**不自动启动**（用户裁定软盘只是便携被控程序） |
| `remote_debug/start_rh2.lua` | 备用实例桥：读 `remote_host.lua`，把 `PORT 8100→8101` **替换恰好一次**（断言 count==1）再在 detached 线程跑。用于热升级前的验证。**尚未真机演练** |
| `remote_debug/rc.d_remoted.lua` | rc 服务（装到 `/etc/rc.d/remoted.lua`）：`start()` 必须尽快返回 |
| `remote_debug/RESCUE.md` | 分阶段救援手册（含三条已修缺陷记录） |
| `remote_client/remote_client.lua` | 主控侧客户端库 **v6-only**（`h:exec/read/write/delete/ping/info/cancel/who`） |
| `tools/remote_server.py` | 本机→**游戏机**命令通道（`OC_REMOTE_BASE` 环境变量或 `--base`） |
| `tools/oc_deploy.py` | **推游戏机文件**（分块→校验→原子替换）。**★ 会丢 CR，勿用于 CRLF 文件**（见 §9.3） |
| `tools/talk_agent.py` | **与运行中的游戏机 agent 对话**（注入消息 + 读回）：`status`/`screen`/`tail`/`say`（见 §9.4） |
| `tools/pull_session_hex.py` | 大文件/会话拉取（hex 摆渡） |
| `repos/BeeMasterXXL/` | **BeeMasterXXL 部署源**（18 文件 + `VENDOR.md`）。放 `repos/`（被 gitignore）——它是独立项目，不进本仓库 |
| `.oc-remote-token` | 远控 token |
| `repos/opencomputers/` | OC 源码（设计取证用）。**gitignore**，只作参考 |

## 4. 设备访问（照抄即可）

```bash
cd /home/<user>/aiProjects/mieAgent
# 内网穿透地址属敏感信息，不入库：用环境变量传入（实际地址问用户/见本地笔记）
export OC_REMOTE_BASE="https://<你的内网穿透域名>:<端口>"

# 在机器人上跑 Lua（经游戏机中转；大文件用 tools/pull_session_hex.py）
python3 tools/remote_server.py client --base "$OC_REMOTE_BASE" \
  --token "$(cat .oc-remote-token)" --lua '<lua 代码>' --wait N
# 推文件到游戏机（脚本会分块+校验+原子替换，自动备份）
python3 tools/oc_deploy.py <本地文件> /home/<远端路径> \
  --base "$OC_REMOTE_BASE" --token "$(cat .oc-remote-token)"
# v6 e2e 复跑（在游戏机上执行 e2e_v6.lua）
python3 tools/remote_server.py client --base "$OC_REMOTE_BASE" \
  --token "$(cat .oc-remote-token)" \
  --lua 'local f=assert(loadfile("/home/e2e_v6.lua")) return f()' --wait 280
```

> **脱敏约定**：内网穿透域名/端口**不写进任何入库文件**。
> `tools/oc_deploy.py` 与 `tools/pull_session_hex.py` 的 `--base` 默认值均为
> `os.environ.get("OC_REMOTE_BASE", "")`（空则须显式传参），
> 与 `.oc-remote-token` 一样受 `.gitignore` 保护。

**注意两个机器的区别**：`--lua` 在**游戏机**上执行；`h:exec(...)` 在**机器人**上执行。
`h:write(path, ...)` 写的是**机器人**的文件系统——不要把游戏机要的文件推错机器。

## 5. 架构要点（为什么是这个样子）

- **唯一守护**：v6（8100）。不再有 v5。**原因**：v5 是 v6 的严格子集且更弱
  （exec 7680B 截断、无流分离、无 cancel、write ≤6000B、无消息 ID），
  且与 v6 同机/同 modem/同 VM/同事件队列——**无独立故障域，不构成冗余**
  （真机实证两者被同一个 wedge 一起弄死）。
- **守护必须以 detached 线程运行**：`thread.create(fn):detach()`。
  理由有二：① 线程是创建者进程的句柄，创建者退出时会 `join` 它
  （`lib/thread.lua:121`，超时 `math.huge`）→ 不 detach 则创建者**永久阻塞**
  （本项目的真实事故根因）；② `detach()` 把线程重挂到 init 进程，
  使唤醒 handler 路由进**共享 ROOT 表**——否则守护"生来即死却仍打印健康横幅"。
- **事件模型**：全机单信号队列，靠 `dequeue()` 分发 → **原生 puller 之间
  winner-take-all**（不是 ~50/50）；而 `thread.create` 线程是**注册消费者**
  （先消费后广播），**不饿死兄弟线程**。
- **autostart = rc 服务**（`/etc/rc.d/remoted.lua`），每次启动恰好一次、
  headless 安全。`.shrc` 只作二级保险（仅交互 shell source）。
- **泵**：无人打字也有泵——`boot/03_io.lua:14` 强制 `stdin.tty=true`，
  `tty.lua:10` `blink=true`，故 shell 读输入时 `cursor.lua:246` 以
  `pullSignal(.5)` 持续 park 原生 pull（2Hz）。

## 6. 关键坑（写代码前必读，详见 `docs/REMOTE_PROTOCOL.md` §8）

- **`computer.sleep` 是 nil**，但 **`os.sleep(n)` 可用**且是墙钟 + `event.pull`
  实现（`boot/02_os.lua:25-31`）——等待用 `os.sleep(n)`，别手写循环。
- **绝不在 console 前台启动长驻守护**：OpenOS 无作业控制（无 `&`），守护主循环
  永不返回，`shell.execute` 跑到子进程结束 → **console 被占死到重启**。
  一律经 `start_all.lua` 或 rc 拉起。
- **勿只改调用方端口变量起第二实例**——被加载脚本硬编码自己的 `PORT`，
  那样会在**同端口**多起一个实例（重复帧，实测单 ping 收 2 条回复）。
  要换端口必须替换**被加载脚本**的端口常量（`start_rh2.lua` 的做法）。
- **两实例并存时不可同时跑 exec/write**：二者共享 `/home` 与同一 sender，
  `rh_out|err|wt_<sender>_<id>` 路径相同，且各自 `startup_cleanup()` 启动时
  删除**所有** `/home/rh_*` → 互删在飞文件。**只可交替 ping**（ping 不落临时文件）。
- **`computer.shutdown(true)` 是远程重启杠杆**（`boot.lua:15-22` →
  `machine.lua:1408`）——可脱困被占死的 console，**前提是 autostart 已就位**，
  否则重启后无通道、须人工 console 介入。
- `filesystem.spaceTotal`/`spaceUsed`/`move` 不存在；`fs.copy/rename/exists/get` 存在。
- **lua 脚本崩溃 ≠ shell.execute 失败**：`lua` 包装器内 pcall → shell 层 `code=0`，
  崩溃行只在输出文本里。**code=0 ≠ 脚本成功**。
- OpenOS `lua` 包装器**不支持 `-e`**：内联代码须先写文件再 `lua <path>`。
- **★ 判活不能用一次性标记**：`_G` 在 OpenOS 上**跨进程存活**，用它做"已启动"
  判据会**永久阻塞**；marker 记 `computer.uptime()` 在同次启动内**恒真**。
  **心跳（会过期）才是唯一可靠的判活信号**（见 §9.1）。
- **★ 禁止在生产 modem 上调无参 `close()`**：`NetworkCard.scala:74-77`
  无参 = 清空**全部**端口（我曾因此关掉自己的 8100，见 §9.2）。
  要测端口语义只用一次性端口。
- **★ 两台机器别混淆**：`--lua/--exec` 在**游戏机**；`h:exec/h:write` 在**机器人**。
  机器人**没有因特网卡**（且 `exec` 子进程报 `no primary internet card`）。
  凡涉及"哪台机器"须用身份特征双重确认（见 §9.5）。
- **访问不存在的组件会抛错**（`component.geolyzer` → `no primary 'geolyzer'`），
  `component.xxx` 是惰性代理 → 探针里凡访问组件都要 `pcall`。
- **`lua` op 有 90s watchdog**：长等待要拆成多次短调用，否则
  `deadline exceeded after 90s (killed at sleep)`。
- **`computer.freeMemory()` 噪声极大**（±75KB 抖动，曾误读 0.6% 实为瞬时值）
  → **不要用它测模块开销或判断泄漏**。
- **`tools/oc_deploy.py` 经 lua op 传输会丢 CR** → CRLF 文件校验必失败。
  改用「游戏机 `internet` 二进制下载 → `h:write` 推机器人」（`h:write` 保留 CRLF）。

## 7. 恢复流程（机器人失联时）

1. `h:ping()`（8100）`offline=true` → 机器人掉电/暂停/超距/守护崩。
   注意：**报错现在会带 `[peer=<主机名>]` 标注是哪台**（未设 hostname 时
   回退地址前 8 位），凭此区分"机器人失联"与"游戏机失联"。
2. 用户侧：充电/确认世界运行/靠近 modem 范围。
3. **人工 console**（机器人屏幕键盘）：
   ```
   reboot
   ```
   重启后（若 autostart 完好，其实不需要手动）：
   ```
   lua /home/start_all.lua
   ```
   **只跑这一条**——它把 v6 起为 detached 线程后立即返回，不占 console。
   `start_all.lua` 已**自定位**（`debug.getinfo` 取自身目录，依次找
   同目录 → `/home` → 所有挂载的 `remote_host.lua`），故软盘上直接跑
   `lua /mnt/<short>/start_all.lua` 也可，**不再硬编码 `/home`**。
   短名每个 boot 会变，用 `ls /mnt` 现查。
4. 掉电是**安全的**：真机实证 2026-09-16 机器人掉电后自行恢复，
   `/etc/rc.d/remoted.lua` 重新拉起守护，且掉电清空了重复守护
   （实测掉电前 2 份应答 → 掉电后 1 份）。

## 7.5 换硬盘（格式化重装 OpenOS）—— 换盘前必读

**场景（用户 2026-09-16 确认）**：机器人 1MB 根盘将被换成
**同版本 OpenOS 的全新安装**（等同格式化重装）。软盘保留。

**关键事实：守护硬耦合 OpenOS**（源码 + 真机实证）——
- 宿主 BIOS 注入（不需磁盘）：`component`、`computer`、`unicode`、`package`。
- **必须来自 OpenOS 磁盘**：`/lib/` 的 `event`/`thread`/`filesystem`/`shell`
  等（传递闭包 12 个模块 ≈ 59,607 B）；`io.open` 来自 `/lib/io.lua`
  （宿主 sandbox 里 **`io = nil`**，故意留空）；`os.remove`/`os.exit` 来自
  `lib/core/full_filesystem.lua:339/349`；`os.sleep` 来自 `boot/02_os.lua`。
- ⇒ **软盘（512KB）无法独立承载守护**。新盘装了 OpenOS 才满足该依赖。
- 版本同源 ⇒ `fs.remove/delete`、`thread.create:detach()`、`os.exit` 语义
  一致，无需版本兼容层。

**换盘会丢失**（全在根盘）：`/home/*`（含守护与 start_all）、
`/etc/rc.d/remoted.lua`、`/etc/rc.cfg`（`enabled` 回到 `{}`）、`/init.lua`。

**换盘前已做的保全（2026-09-16 实测通过）**：
1. 机器人根盘全部数据已备份到**游戏机** `/mnt/857/robot_home_backup/`
   —— 61 文件 / 394,827 B，**逐字节校验 61/61 一致、0 缺失**（含
   `beemaster/` 25 文件 319,576 B）。
2. 软盘上另有 `backup_home/`(77 文件) + `backup_root/`(8 文件，含
   `etc/rc.d/remoted.lua` + `rc.cfg` + `root_init.lua`)，且**扛过一次真实
   掉电**（重启后重比 77 一致 / 0 不符）。
3. 软盘根已放**最新守护** 29,278 B（含 `host` 字段 + 心跳）+ `start_all.lua`
   18,027 B + `provision.lua` 10,710 B + `rc.d_remoted.lua` 2,110 B。
   **软盘是换盘后唯一的幸存介质，绝不能留旧版**。

**软盘的角色（用户 2026-09-16 明确）**：
> 「软盘只是一个便携版的被控程序，不需要直接自动启动。」

⇒ **软盘 = 便携版被控程序**，只需能**手动运行**，**不需要** BIOS 启动入口。
因此**不做**软盘 `/init.lua`、不做启动竞争处理、不做链式加载。
软盘上现在有四个文件：被控程序本体、自定位启动器、便携安装器（`provision.lua`）、
rc 服务模板。

**换盘后使用（新盘已装 OpenOS）**：
```
ls /mnt
# 只想手动起：直接跑启动器
lua /mnt/<short>/start_all.lua
# 想装到新盘 + 建自启（一次性）：跑便携安装器再重启
lua /mnt/<short>/provision.lua
reboot
```
**真机已实证**：①守护可从任意路径运行（放 `/tmp` 启动，`ping`/`exec` 正常）；
②`provision.lua` 在**已换好的 4MB 盘**上跑通（源目录自定位 `/mnt/3e9`，
四产物字节校验通过，`rc.cfg` 合并保留 `example`）；③重启后**无需手动干预**
即自启（心跳写入于 uptime 2.4s，`exec` 应答 1 条 = 单守护）。

**注意事项**：
- `/etc/rc.cfg` 若要用 `rc enable` 方式建自启，必须**合并**（新盘默认
  `enabled = {}`）而不是覆盖整个文件。rc.cfg 是 **Lua 赋值片段而非 JSON**
  （`bin/rc.lua`：`loadfile('/etc/rc.cfg','t',env)`；`saveConfig` 对每个 key
  写 `tostring(key).." = "..serialization.serialize(value).."\n"`）。
- **绝不要**在 `/home/.shrc` 里写 `lua /home/start_all.lua` 钩子——
  `.shrc` 被每个 popen shell source（`bin/sh.lua:15-17`），会导致每条
  `h:exec` 都起一个守护（重复守护放大器，已移除，备份 `.shrc.bak_hook`）。
- ~~机器人根盘只剩 ~19.5K 可用（99% 用）~~ **已随换盘解决**：新 4MB 盘
  **22% 用 / 可用 3.1MB**（旧盘 99%/19.5K 的"写入必截断"问题消失）。
  但**检查 `f:write` 返回值的规矩仍适用**——容量不足时返回
  `(nil,"not enough space")` **不抛错**（坑 #12），会在**任何**容量下静默截断
  （软盘 284K 余量时同样适用）。旧盘实测：21,752 B 写到还差空间的盘上
  只落了 19,000 B，文件语法坏掉。**大文件优先用机器人本地 IO 复制**
  （如从软盘 `io.open/io.read("*a")` 直写目标），绕开 modem 分块
  （v6 的 write 走 **temp + move 两步，需 ~2× 空间**）。
- **`fs.rename` 在 OpenOS 不存在**（已 grep `lib/filesystem.lua` 确认）
  ⇒ 不能指望原子替换写入。

## 8. 待办 / 可继续的方向

1. **~~`provision.lua` + 软盘 `init.lua`~~ 已取消**（用户 2026-09-16：
   软盘只需是可手动运行的便携被控程序，不需自动启动）。软盘两文件已就位
   并真机验证通过。若日后想要"一条命令装到新盘 + 建自启"，再按需实现
   `provision.lua`（要点：源为软盘同目录；`rc.cfg` 合并；每步回读校验；
   检查 `f:write` 返回值；`fs.rename` 不可用）。
2. **~~守护升级未生效~~ 已解决**（2026-09-16）：换盘 + `provision.lua` +
   重启后，新版守护已生效（`info.host` 返回 `-` 而非 nil），自启链实测通过。
3. **~~重复守护缺陷复验~~ 已复验**：重启后 `exec` 应答**1 条**（单守护），
   `ba3fff1` 的 `isOpen` 自防 + `start_all` 的 TOCTOU 修复在真机生效。
4. **`start_rh2.lua`（8101 热升级桥）尚未真机演练**（见 `RESCUE.md`）。
5. **可选**：`docs/REMOTE_PROTOCOL.md` §3 Phase 3（subagent 9090-9092
   收编进 v6）——用户明确指示跳过（"subagent 协议并未深度验证过"）。
6. **游戏机 `/home` 清理（待用户授权）**：`sessions/` 1.4MB、`_fix.hex`
   36KB、`gist_list.out` 136KB。折叠归档已迁 `/mnt/857`（主盘 82%→51%）。
7. **旧盘数据**：完整备份在游戏机 `/mnt/857/robot_home_backup/`
   （61 文件 / 394,827 B）。`beemaster/` 已恢复到新盘；其余（探针脚本、
   `agent_config.txt` 等）按用户意愿**暂不恢复**。
8. **★ BeeMasterXXL 运行前（最优先，详见 §10）**：补 ME 物资（4× 世界加速器
   damage=11104、1× 金刚杵+精准采集）→ 决定 `config.lua` 是否恢复为只有 `[1]`
   → 确认朝向/净空 → 跑 `bee.lua`。
9. **`tools/oc_deploy.py` 丢 CR 的缺陷未修**：经 lua op 传输会丢 `\r`
   （config.lua 401→380）。当前绕过办法是「游戏机 `internet` 二进制下载 →
   `h:write` 推机器人」。**若要根治，需改 `split_chunks`/写块路径为二进制安全。**
10. **`_G` 跨进程存活的更广影响未穷尽**：本轮已修 `start_all` 的 registry 用法，
    但其它用 `_G` 做状态的地方（如 `tui` 的 `STATE`、`remote_host` 的
    `running_exec`）是否受同类影响**未审计**。
11. **★ 方向调整（2026-11-24，用户决定）**：**远控优先**。用户判断
    "agent.lua 的 agent 功能受限于 4MB 内存/硬盘，很难发挥；远控才是真实可用的"。
    后续开发调试**走 ocvm 模拟器**（见 §12），不再依赖真机。
    待办：给 `remote_client.lua` 加**结构化硬件 API**（`robot_move`/`component_invoke`
    等一等工具）+ **会话保持**（同一 VM 连续执行）+ **主机发现**（广播扫描）。

## 12. ocvm 模拟器环境（2026-11-24 修复并验证）

### 12.1 位置与启动

- **必须在 `~/oc-test/ocvm` 原地运行**（二进制依赖 `/proc/self/exe` 解析
  `system/loot/openos` 路径）。
- 启动：`cd ~/oc-test/ocvm && ./ocvm <env_name>`（env_name 是目录名，如 `tmp_dev`）。
- **不要用 tmux**（沙箱下 fork 失败）；用后台任务或 pty 驱动。

### 12.2 两个必修 bug（否则 boot 必崩）

| # | 问题 | 修复 |
|---|---|---|
| 1 | `Computer::crash()` 里 `lua_tostring()` 返回 `nullptr` 直接传给 `std::string` → 抛 `std::logic_error`，被误报成 `std::bad_alloc` → **kernel panic + RSS 涨到 50-60GB** | `patches/ocvm-crash-null-fix.patch`（已应用并重编译） |
| 2 | `system.timeout = 5` 太小，OpenOS boot 时 `bios:46` 的 `component.list("filesystem")` 循环（纯 C++ 调用不 yield）超时 | `client.cfg` 改 `timeout = 120` |

**症状对照**：`[string "machine.lua"]:1085: std::bad_alloc` + `kernel panic: too long without yielding`。

### 12.3 驱动方式（`tools/ocvm_drive.py`）

ocvm 用 **raw tty** 读写 stdin/stdout，没有 socket 接口。自动化必须用 pty，且：

1. **必须设 pty 窗口大小**（`TIOCSWINSZ` 50×160），否则 GPU 报
   `unsupported resolution` 直接 panic；
2. **必须逐字符发送**（间隔 50ms），否则键盘驱动把 `install` 拆成 `i n s t a l l`；
3. **回车发 `\r`** 不是 `\n`。

```bash
python3 tools/ocvm_drive.py tmp_dev "ls /lib"
python3 tools/ocvm_drive.py tmp_dev "install" "Y"   # 装 OpenOS（自动回 Y）
```

### 12.4 多实例组网（已验证 PASS）

ocvm 的 modem 走 **TCP `127.0.0.1:56000`**：第一个实例连不上就自己起 server，
后续实例自动连上 → **天然支持多实例组网**，可完整模拟"游戏机 ↔ 机器人"。

```bash
python3 tools/ocvm_net_test.py    # 双实例 modem 互通测试
```

实测输出：`A_LISTENING` → `A_GOT:HELLO_FROM_B` → **PASS**。

**注意**：
- 新实例的盘是空的，需先 `install` 装 OpenOS；或直接 `cp -r tmp_dev tmp_netA` 复用。
- OpenOS 的 `lua` **不支持 `-e`**，必须写 `.lua` 文件再 `lua /xxx.lua`。
- `Component::make_address()` 用 `srand(time(nullptr))`，**同一秒启动的实例会生成相同地址**——
  但 modem 广播不依赖地址唯一性，实测无影响。

### 12.5 参考库（`repos/`，浅克隆，不入版本控制）

| 仓库 | 价值 |
|---|---|
| `OpenPrograms_Plan9k/plan9k-ssh/` | **220 行**的 ssh 实现（sshd/session/client）。值得抄：每连接一进程、PTY 管道、挑战响应认证、`string.pack("B",type)..payload` 帧格式 |
| `CoffeeLink_OC-Sockets/` | modem 的 socket 语义封装（server/client/accept/recv） |
| `cyb0124_OCRemote/` | **外部服务器决策 + 游戏内只执行**的架构（与 v6 同构），Rust 服务端 |

**结论**：v6 在协议层已超过这些项目（消息 ID 多路复用、流式 exec、分块传输、cancel），
但**所有项目都停在"远程 shell"层**，没有一个提供结构化硬件 API / 会话保持 / 多机编排——
这正是远控优先要补的三件事。

## 9. 本轮工作（2026-09-17 ~ 09-20，心跳修复 → BeeMasterXXL 部署）

### 9.1 守护"死后永久起不来"——两处永久阻塞（已修，commit `817d823` + `64ef3c7`）

**故障现象**（用户报告）：机器人控制台反复跑
```
lua /mnt/3e9/start_all.lua
→ start_all: v6=skipped (marker fresh: daemon started this boot)
```
而 8100 上**根本没有活守护**（广播 `v6|..|ping|` 到 8100，18s 收 0 条回复）。

**三事实叠加成死锁**：
1. `NetworkCard.scala:39 openPorts` 是**组件级**集合，只在电脑断开 / `computer.stopped` /
   `computer.started` 时清空（`:136-143`）——**进程/线程死亡不清端口**；`open` 幂等（`:64`）。
   故守护死了 `isOpen(8100)` 仍 true（**僵尸端口**）。
2. `start_all` 的 `decide_start()` 把 marker 检查放在端口检查**之前**且无条件 `return false`。
3. marker 内容 = 本 boot 的 `computer.uptime()`，判据 `stored <= uptime()` 同次启动内**恒真**。
   真机佐证：机器人 `uptime=163730s`（45.5h，**从未重启**）→ marker 永远 "fresh"。

**第二处（我发现的，比第一处更隐蔽）**：`_G` 在 OpenOS 上**跨进程存活**
（实测 exec 子进程读到守护进程设的 `_G.__remoted_threads.v6`，而守护进程内用 lua op 读反而是 nil）；
该表**非弱引用** → 守护死后句柄仍在 → `start_daemon` 第一句就短路，
**且它在 `decide_start` 之前，心跳修复拦不住**。专挡 **agent 经 `exec` 重启守护**的路径。

**修法**：**心跳是唯一权威判活信号**（跨进程 + 会过期），registry 降级为提示。
- `remote_host.lua`：每 `BEAT_INTERVAL=5s`（墙钟节流，**禁用 `os.clock`**）刷新
  `<BEAT_DIR>/.remoted_beat_8100`，启动时另立即写一次；`write_beat` 查 `io.open` nil 与
  `f:write` 返回值（坑#12），失败只告警一次**不中断主循环**。
- `start_all.lua`：`BEAT_TTL=20`（容 4 次丢失）；心跳过期而 `isOpen` 仍 true 时
  **先 `close(port)` 清僵尸端口再启动**——否则新守护的 `isOpen` 自防会拒绝启动，
  把"心跳过期+端口粘住"变成**新的**永久停机。
- **跨 boot 硬化**：判据必须是 `beat and beat <= now and (now-beat) <= BEAT_TTL`。
  只写 `now-beat <= TTL` 时，重启后 uptime 归零而残留心跳是上次的较大值 → 差值为负 → 恒真
  → 永久误判"活着"。**这条是我给 fixer 的伪代码里的真实缺陷，被它补上了。**
- TOCTOU 防护保留（`thread.create` **前** `write_beat` 占位），但占位只新鲜 20s
  ⇒ 线程创建失败不再永久卡死。心跳文件名与旧 `.remoted_lock_<port>` **刻意不同名**。

**真机验证（全部实测）**：
```
心跳生效      : 心跳=123.55 / uptime=128.1（差 4.5s = 5s 周期）
自愈          : 心跳改旧 300s + 端口粘住 → v6=started (heartbeat stale (300s): daemon dead, restarting)
registry 修复 : 陈旧句柄(dead coroutine) + 心跳改旧 600s → v6=started (heartbeat stale (601s): ...)
反例          : 心跳新鲜 → skipped (registry: already started this process)，exec 应答 1 条
重启自启      : uptime=126.7，心跳自动写入；重启后 start_all 正确跳过
```

### 9.2 ★ 我造成的事故：**禁止在生产 modem 上调无参 `close()`**

`NetworkCard.scala:74-77` 明写 `if (args.count == 0) { openPorts.clear() }` —— **无参 = 清空全部端口**。
我为验证"僵尸端口能否清理"，在**活的生产 modem** 上跑了无参 `close()`，把正在服务的 8100 一起关掉：
守护线程仍活着但收不到任何帧 → 表现为掉线，且 `open` 只在启动时调一次（**不会自愈**）。
用户 `reboot` 后恢复。**要测端口语义，只在一次性端口上测**。干净验证：`close(9997)` 只关 9997。

### 9.3 BeeMasterXXL 部署（用户裁定"以 `BigOrangeQWQ/BeeMasterXXL` 为准"）

**为什么不用上游**：上游 `hxync/BeeMasterXXL` 自 2026-08-12 (`230378b0b7`) 起**零提交**（38 天）。
用户所说"有更新，支持 2.9.x"指的是 **`BigOrangeQWQ/BeeMasterXXL`**
（**建于 2026-09-19，比会话开始时只早 1.5 小时**，是 `GuanRw` 的 fork、再上游才是 `hxync`；
`GuanRw` 又是 `hxync` 的 fork）。其 commit `b7e56126da`「修复 GTNH 2.9.0 兼容性问题」
修掉 4 个会在真机踩到的缺陷：
- **`analyzeGenes.lua`：ME 网络物品缺 `individual` 字段导致崩溃** —— 这正是上游那句
  "一直无法复现"的 `error("蜜蜂NBT数据格式错误")` 的根因。**本机器人正是用 ME**
  （`upgrade_me.isLinked()=true`），大概率会撞。
- `beeData.lua`：`store()` 按 tag 过滤恒不匹配（**OC 的 `matches` 无法比较二进制 tag**）
  → 改按 label 入库、Lua 侧按 tag 精确匹配；`getDroneTag` 同名不同种返回错误品种
- `bot.lua`：`checkItemByTag` 改 `name+tag` 匹配，避免同名不同种错配
- `strategy.lua`：`mutate` 里 `p1`/`p2` **未定义** → 第一代未突变成功即误判"基因丢失"

**部署结果**：18 文件（15 根 + `lib/{inflate-bwo,nbt,zzlib}`）**逐字节校验 18/18 精确吻合**，
15 模块依赖链全部 `require` 通过。源在 `repos/BeeMasterXXL/`（18 文件 + `VENDOR.md`，被 gitignore）。
**放 `vendor/` 而非 `repos/`：`repos/` 被 `.gitignore`（参考源码专用），而按 AGENTS.md
「推真机的文件必须同时提交」，部署源必须在版本控制内。**

**★ 三条真机部署约束（踩过）**：
1. 机器人**没有因特网卡** → 该 fork 的 `installer.lua`/`upgrade.lua` 在机器人上不可用。
2. `tools/oc_deploy.py` 经 lua op 传输会**丢 CR**（config.lua 401→380 = 恰好 21 个 CR 数）
   → **所有 CRLF 文件校验失败**（该 fork 大量文件是 CRLF）。
   改走「游戏机 `internet` 二进制下载 → `h:write` 推机器人」
   （`h:write` 实测保留 CRLF，已用 `0d0a` 十六进制确认）。
3. 机器人 `package.path` **不含** `./lib/?.lua` → 裸名 `require("zzlib")`/`require("inflate-bwo")`
   只能命中 cwd 根、`/lib`、`/usr/lib`、`/home/lib`。
   项目在 `/home/beemaster/` 时**必须**在项目根目录也放 `zzlib.lua`/`inflate-bwo.lua`/`nbt.lua` 副本。

### 9.4 与 agent 对话（`tools/talk_agent.py`，commit `5428f3e`）

**原理（真机实证）**：`tools/remote_server.py` 的 **`lua` op 跑在与游戏机 agent 同一个 Lua VM 内**
（`package.loaded["agent.tui"]` 可达，`tui.isRunning()=true`）。
- 写入：`tui.setInputBuffer(text)` → `event.push("key_down", computer.address(), 13, 13)`
  （`tui.lua` 判 `ch==13` 为 Enter 提交）
- 读取：`component.gpu.get(x,y)` 逐格抓屏（含状态栏 `Ready`/`Thinking`）；或读活跃会话 jsonl
- **不能用 `exec`**（`io.popen` 起新 shell 子进程，与 agent 进程无关）
- 三个坑（已修）：①**活跃会话是 `config.last_session`，不是 `session.current_path()`**
  （后者返回 `/home/agent_history.txt` = 0 B）；②`json.dumps` 生成 `\uXXXX` 而 **Lua 不认 `\u`**
  → 注入中文报 `missing '{' near '"\u8'`，改为按 UTF-8 字节写 `\ddd`；③GTNH fork 的
  **`gpu.get` 是 callable table** 而非 function。

子命令：`status` / `screen` / `tail` / `say`（`--no-wait` 只注入）。

### 9.5 ★ 反复踩的坑：**两台机器混淆**（用户当场纠正过一次）

| 位置 | 含义 |
|---|---|
| `python3 tools/remote_server.py client --lua/--exec` | 在【**游戏机**】执行（跑 agent 的那台） |
| 客户端 `h:exec/h:write/h:read` | 在【**机器人**】执行（被控端） |

**本轮我至少犯了三次**：①把游戏机的因特网卡当成机器人的（**机器人实测无 `internet`**）；
②拿游戏机的 `/home` 判断 beemaster 文件是否存在，误报"根目录 lib 副本消失、部署损坏"
（实际是 `ls -l` 显示副本日期 Sep 16，一直都在）；③误报"游戏机的 beemaster"。**凡涉及
"哪台机器"，必须用身份特征双重确认**（机器人：`/home/start_all.lua` 存在、
`/home/agent_config.txt` **不**存在、`computer.address` 属机器人）。

### 9.6 其他本轮验证过的事实

- **`lua -e 'code'` 在 OpenOS 上不可用**（`bin/lua.lua` 只把 `args[1]` 当文件名），
  必须写临时脚本再 `lua /tmp/x.lua`。
- **`lua` op 有 90s watchdog**（deadline 注入 `os.sleep`/`computer.sleep`）；长轮询会触发
  `deadline exceeded after 90s (killed at sleep)` → 长等待应拆成多次短调用。
- **访问不存在的组件会抛错**（`component.geolyzer` → `boot/04_component.lua:68: no primary 'geolyzer'`），
  且 `component.xxx` 是**惰性代理** → 写探针时凡访问组件都要 `pcall`。
- `computer.freeMemory()` **噪声极大**（连续采样可见 20.8% → 38.3% 抖动；曾误读 0.6% 实为探针瞬时值）。
  **不要用它测模块开销**。

## 10. 下一步：BeeMasterXXL 运行前（★ 未完成，接手请从这里开始）

**已就绪**：18 文件逐字节吻合；六项自检全过（`inventory_controller`/`robot`/`crafting`/
`beekeeper`/`database`/`upgrade_me` 齐全，`isLinked()=true`，`inventorySize=32`，
`getInventoryName(0) = tile.oc.charger`）；能量满 20500；**四向 + y=2 层净空**（`front`/`back`/
`left`/`right`/`up` 全 `false`，`down=true`）。

**⚠️ 阻塞项 1：ME 里缺关键物资**（`upgrade_me.getItemsInNetwork()` 实测**只有 1 种**）
```
Forestry:apiculture x16      ← 蜂箱够 16 个
```
还需（代码明确要求）：
- **4× 世界加速器**：`gregtech:gt.blockmachines` damage = `11099 + worldAccelerator_tier`
  （当前 `tier=5` → **damage=11104**），放在 W1(1,2) / W2(2,4) / W3(4,3) / W4(3,1)
- **1× 金刚杵**：`gregtech:gt.Tool_Vajra` + **精准采集（untouching）** 附魔
- 缺则 `doUntil` 打印「缺少世界加速器」/「缺少金刚杵」并**永久循环**（`doUntil.lua` 无超时）

**⚠️ 阻塞项 2：`config.lua` 被我覆盖成了 6 个激活位**（用户说"可以覆盖"但内容差异重要）
| | 用户原版（424 B） | 我部署的仓库版（401 B） |
|---|---|---|
| 激活蜂箱位 | **只有 `[1] = 136`** | **`[1]`..`[6]`**（Plains/Cold Taiga M/Undergarden/Desert/Tundra/Wetland）|
| 用户注释 | 「只有1号平原是全正常群系，其余置0」 | （无） |

⇒ 程序会尝试蜂箱位 2-6，若那些位置实际不是对应群系 → 环境校验失败（可能报
「没有满足条件的蜂箱可供培育下一代」）。**待用户决定是否恢复为只有 `[1]`。**

**★ 阻塞项 3：机器人朝向不可探测（`forward()` 撞墙 = 永久死循环）**
- `bot.lua:83` `local position,direction = {x=0,y=1,z=0},{x=0,z=-1}` —— **硬编码假设值**，
  从不读真实朝向。OC 只有 `navigation` 升级能提供 `getFacing()`
  （`UpgradeNavigation.scala:64`），而**本机器人没有这个升级**（实测组件清单无 `navigation`）。
- `M.forward()` = `while not f() do os.sleep(0) end` —— **无超时**，撞墙即永久卡死。
- ⇒ 已确认**四向净空**（含 y=2 移动层），故首次移动安全；但**中途任何工位被挡都会永久卡死**。
  跑之前应确认 16 个候选位 + 4 个加速器位**全部**净空，以及**墙的高度**不超过 y=2 层。

**蜂箱/加速器方位图**（`apiary.lua:37-38` 坐标，相对充电器 = 代码原点 `(0,0)`）：
```
      x=0    x=1    x=2    x=3    x=4    x=5
z=0   ★充电器  ·      ·      13     ·      ·
z=1    ·     01     14     W4     16      ·
z=2   02     W1     04     15     09      ·
z=3    ·     03     05     10     W3     12
z=4    ·     06     W2     08     11      ·
z=5    ·      ·     07     ·      ·      ·
```
**加速器按 4 个一组**：W1(1,2)→蜂箱位1-4；W2(2,4)→5-8；W3(4,3)→9-12；W4(3,1)→13-16。
⚠️ 这些 `(x,z)` 是**代码内部坐标**，因朝向不可探测，**对应实体哪个方向需用户确认**
（用户此前手动放过 (1,1)，是唯一知道该点实体位置的人）。

**⚠️ 关于"先放置蜂箱"**：`apiary.lua` 是**同一时刻只用 1 个蜂箱、自己搬**的设计
（`apiaryLocation` 是单个模块级变量 `:36`；切换位置时**先 `swingDown()` 拆旧的** `:53-60`
再 `placeDown()` 新的 `:99-110`；`destruct()` 全部拆回 ME `:346-352`）。
⇒ **预放置会造成两个永久死循环**：①ME 蜂箱耗尽 → `checkItem` 返回 nil →「缺少蜂箱」；
②`placeDown()` 打在已占格返回 false →「放置蜂箱失败」。
**若仅为"看布局"而预放置，跑 `bee.lua` 前必须全部拆回 ME。**

**运行入口**：`lua /home/beemaster/bee.lua`，需**交互输入蜂名**（`io.read()`），
非无人值守。输入的名字必须存在于 `mutations.lua`，否则报「未发现突变路径」。

**注意 agent 同时在活动**：`/home/place_apiary4.lua`、`/home/beenv.lua` 等是游戏机 agent
自己的产物（它曾在 (1,1) 放置 1 个蜂箱，**用户已手动拆回**，ME 蜂箱仍 16 个）。
若两边同时操作机器人会互相干扰——建议先用 `tools/talk_agent.py status` 看它在做什么。

## 11. 用户偏好/约定（继承自历史会话）

- 垂类断言须标来源（源码/git/真机/记忆），无版本语境视为未验证。
- 真机实测与文档冲突 → 以实测为准并更新文档。
- clone 参考仓库遇 IP 封禁 → 直接问用户（勿自行找镜像/代理）。
- 推真机的文件必须同时提交本仓库（`update.lua` 下次 tag 更新会覆盖未提交改动）。
- 大动作（协议变更、部署、重启）先给用户方案再执行；用户逐阶段批准制。
- **项目仍在开发中，无需为兼容性保留旧接口**（owner 2026-09-14 明确）。
