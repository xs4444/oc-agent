# HANDOFF — 远控协议项目交接（v6-only 单守护，已上线验收）

> 交接时点：2026-09-14 深夜。**v5 一次性协议已整体退役**，项目现为
> **v6-only 单守护**架构，真机验收通过（e2e 11/11，重启后自动恢复）。
> 本文档写给**下一个会话/代理**：读完即可继续，无需回溯历史会话。

## 1. 项目一句话

游戏端（主控机）远控游戏内机器人：从"一次性 HTTP 调试命令"演进为
**类 ssh 的远控协议栈**。**当前只有一代协议 v6.0**，跑在端口 8100，
带消息 ID 多路复用、流式 exec（out/err 分离）、分块文件传输（≤1MB）、
cancel、auth。设计文档：`docs/REMOTE_PROTOCOL.md`（§8 有 32 条实证坑位）。

## 2. 现状快照（交接时点已验证）

### 2.1 设备侧

| 项 | 状态 |
|---|---|
| 机器人（modem `84f13777-676d-4c8d-b608-6f5f1346b602`，computer address **`bbd86f12-025f-444f-bbc1-f2b22ee8ebf5`**） | 在线。**v6 守护（8100）在线，开机由 rc 服务自动拉起**（2026-09-16 重启实测：marker 写入于 uptime 2.4s，无需手动干预）。端口 8001 已退役 |
| ★ `computer.address` **不是稳定身份** | 已观测三次变化：文档记 `491dbf5e…` → 实测 `172449b7…` → 换盘后 `bbd86f12…`。重写 EEPROM/重装即变。**认机器请用 modem 地址**（稳定，即 `remote.connect` 的目标）；`host` 字段即为此设 |
| ★ **换盘已完成（2026-09-16）** | 新 4MB 盘 `00485c3d-62b1-48f2-b982-b8e8140edafd`，boot 于 `/`（也挂 `/mnt/004`）。**12%→21% 用，可用 3.1MB**（旧盘 99%/19.5K 的"写入必截断"问题消失） |
| 机器人 `/home/remote_host.lua` | ✓ 21,752 B（含 `host` 字段）。**新版已生效**（`info.host` 返回 `-` = hostname 未设，非 nil） |
| 机器人 `/home/start_all.lua` | ✓ 12,429 B（自定位版，含 `self_dir` 逐级探测修复） |
| 机器人 `/etc/rc.d/remoted.lua` | ✓ 2,110 B，rc 服务（`rc.cfg` → `enabled = {"remoted"}` + `example` 保留） |
| 机器人 `/home/beemaster/` | ✓ 25 文件 / 319,576 B（2026-09-16 从游戏机备份恢复，逐字节校验 25/25 一致，全部编译通过） |
| 机器人 `/home/.shrc` | ✓ 0 B，钩子**已移除**（它是重复守护放大器，勿写回） |
| 机器人软盘 `3e9` | `remote_host.lua` 21,752 B + `start_all.lua` 12,429 B + `provision.lua` 10,710 B + `rc.d_remoted.lua` 2,110 B + `backup_home/`(77 文件) + `backup_root/`(8 文件)。可用 297.2K。**软盘 = 便携版被控程序**（可手动运行，不需自启） |
| 游戏机 `/home/remote_client.lua` | ✓ 24,612 B，**v6-only**（含 `host` 解析与 `who()`） |
| 游戏机根盘 | 4MB，**82% → 51%**（折叠归档已迁 `/mnt/857`，释放 1,268,170 B） |
| 游戏机 `/mnt/857` | 4MB，**自动发现的归档盘**（`archive_dir`）：1,699,446 B 用 |
| 机器人备份 | 游戏机 `/mnt/857/robot_home_backup/`，61 文件 / 394,827 B，**逐字节校验 61/61 一致** |
| v6 e2e | **11/11 ALL GREEN**（2026-09-14 基线） |

### 2.2 仓库侧（`/home/<user>/aiProjects/mieAgent`）

- v5 相关文件**已删除**：`remote_debug/remote_debug.lua`（v5 服务器）、
  `remote_debug/listen.lua`（早期探针）。
- 新增/改动：`remote_debug/remote_host.lua`（v6 服务器）、
  `remote_debug/start_all.lua`（v6-only 冷启动）、
  `remote_debug/start_rh2.lua`（8101 备用实例桥）、
  `remote_debug/rc.d_remoted.lua`（rc 服务草案）、
  `remote_debug/RESCUE.md`（救援手册）、
  `remote_client/remote_client.lua`（v6-only，759→565 行）、
  `remote_client/e2e_v6.lua`、`remote_client/e2e_t11.lua`、
  `docs/REMOTE_PROTOCOL.md`（§8: 12→32 条）。

## 3. 文件地图

| 路径 | 角色 |
|---|---|
| `remote_debug/remote_host.lua` | **唯一守护**（端口 8100）：多路复用、流式 exec out/err、分块 read/write、cancel、auth、启动清理 `rh_*` |
| `remote_debug/start_all.lua` | 冷启动入口：把 v6 起为 `thread.create(fn):detach()` 线程后**立即返回**；幂等用标记文件 `/home/.remoted_lock_<port>` + 端口状态 |
| `remote_debug/start_rh2.lua` | 备用实例桥：读 `remote_host.lua`，把 `PORT 8100→8101` **替换恰好一次**（断言 count==1）再在 detached 线程跑。用于热升级前的验证 |
| `remote_debug/rc.d_remoted.lua` | rc 服务草案（装到 `/etc/rc.d/remoted.lua`）：`start()` 必须尽快返回 |
| `remote_debug/RESCUE.md` | 分阶段救援手册（含三条已修缺陷记录） |
| `remote_client/remote_client.lua` | 主控侧客户端库 **v6-only**（`h:exec/read/write/delete/ping/info/cancel`） |
| `tools/remote_server.py` | 本机→游戏机命令通道（base 用 `OC_REMOTE_BASE` 环境变量或 `--base` 传入，见下） |
| `tools/oc_deploy.py` | **推游戏机文件**（分块→校验→原子替换）。**勿用 write op** |
| `.oc-remote-token` | 远控 token |
| `repos/opencomputers/` | OC 源码（设计取证用） |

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
3. 软盘根已放**最新守护** 21,752 B（含 `host` 字段）——软盘是换盘后
   唯一的幸存介质，绝不能留旧版。

**软盘的角色（用户 2026-09-16 明确）**：
> 「软盘只是一个便携版的被控程序，不需要直接自动启动。」

⇒ **软盘 = 便携版被控程序**，只需能**手动运行**，**不需要** BIOS 启动入口。
因此**不做**软盘 `/init.lua`、不做启动竞争处理、不做链式加载。
软盘上的两个文件即全部所需：
- `remote_host.lua`（被控程序本体，21,752 B）
- `start_all.lua`（自定位启动器，11,376 B —— 优先在**自身所在目录**找守护）

**换盘后使用（新盘已装 OpenOS）**：
```
# 1) 找软盘挂载点（短名每个 boot 变，绝不硬编码）
ls /mnt
# 2) 从软盘直接拉起（start_all 自定位 → 找到软盘同目录的 remote_host.lua）
lua /mnt/<short>/start_all.lua
```
**真机已实证（2026-09-16）**：把守护副本放到 `/tmp`（模拟非 `/home` 路径）
启动，端口打开且 `ping`/`exec` 均正常应答 —— 证明**程序可从任意路径运行**，
不依赖 `/home`。（守护的临时文件仍写 `/home/rh_*`，新盘装 OpenOS 后
`/home` 必然存在，故无影响。）

**注意事项**：
- `/etc/rc.cfg` 若要用 `rc enable` 方式建自启，必须**合并**（新盘默认
  `enabled = {}`）而不是覆盖整个文件。rc.cfg 是 **Lua 赋值片段而非 JSON**
  （`bin/rc.lua`：`loadfile('/etc/rc.cfg','t',env)`；`saveConfig` 对每个 key
  写 `tostring(key).." = "..serialization.serialize(value).."\n"`）。
- **绝不要**在 `/home/.shrc` 里写 `lua /home/start_all.lua` 钩子——
  `.shrc` 被每个 popen shell source（`bin/sh.lua:15-17`），会导致每条
  `h:exec` 都起一个守护（重复守护放大器，已移除，备份 `.shrc.bak_hook`）。
- 机器人根盘**只剩 ~19.5K 可用（99% 用）**：写文件务必检查
  `f:write` 返回值——容量不足时返回 `(nil,"not enough space")` **不抛错**
  （坑 #12），会**静默截断**。本轮实测：21,752 B 写到还差空间的盘上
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

## 9. 用户偏好/约定（继承自历史会话）

- 垂类断言须标来源（源码/git/真机/记忆），无版本语境视为未验证。
- 真机实测与文档冲突 → 以实测为准并更新文档。
- clone 参考仓库遇 IP 封禁 → 直接问用户（勿自行找镜像/代理）。
- 推真机的文件必须同时提交本仓库（`update.lua` 下次 tag 更新会覆盖未提交改动）。
- 大动作（协议变更、部署、重启）先给用户方案再执行；用户逐阶段批准制。
- **项目仍在开发中，无需为兼容性保留旧接口**（owner 2026-09-14 明确）。
