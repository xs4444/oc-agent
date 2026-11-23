# patches/ — 参考库本地修复补丁

## ocvm-local-fixes.patch

`repos/emulators/ocvm`（upstream payonel/ocvm @ 009c79d）的本地修复，
2026-09-05 从测试环境 `~/oc-test/ocvm` 的未提交改动导出（`git diff`，3 文件）：

| 文件 | 修复 |
|---|---|
| `Makefile` | OC 系统文件源改指 GTNH fork：`MightyPirates/OpenComputers` → `GTNewHorizons/OpenComputers` |
| `client.cfg` | 内存 1MB → 4MB（`{"computer", nil, 4194304}`）；`system.timeout` 5 → 120；`maxTcpConnections` 4 → 16（远控守护轮询+wget 子进程下 4 触顶太快） |
| `drivers/internet_http.cpp` | ① 去掉 shell 单引号转义（execvp 不需要，`escape()` 直接返回原文）② `PipedCommand::close()` 改 `SIGKILL` + 阻塞 `waitpid`（EINTR 续/ECHILD 退；`_child_id>0` 保护双 close）——旧版 WNOHANG 一次即放弃跟踪，留下 wget 孤儿（/exit 后 75% CPU 残留实证）③ wget `--post-data` → `--body-data` |

### 应用到干净的 upstream 克隆

```bash
cd repos/emulators/ocvm
git apply ../../../patches/ocvm-local-fixes.patch   # 已验证 --check 通过
make deps && make lua=lua5.3
```

## ocvm-crash-null-fix.patch

**2026-11-24 新增**，修复 ocvm 上游 `Computer::crash()` 的空指针崩溃（1 文件）：

| 文件 | 修复 |
|---|---|
| `components/computer.cpp` | `crash()` 里 `lua_tostring(lua, -1)` 在栈顶不是字符串时返回 `nullptr`，直接传给 `appendCrashText(const string&)` → `std::string(nullptr)` → 抛 `std::logic_error`，被上层误报成 `std::bad_alloc`，导致 **VM 在 boot 阶段直接 kernel panic** |

**症状**：`[string "machine.lua"]:1085: std::bad_alloc` + `kernel panic`，且进程 RSS 涨到 50-60 GB。

**触发条件**：`computer.crash()` 被调用时栈顶不是字符串。典型场景是
`system.timeout` 太小（上游默认 5s）导致 OpenOS boot 时
`bios:46` 的 `for address in component.list("filesystem")` 循环超时
（该循环内全是 C++ 调用、不 yield），触发 `too long without yielding` →
`crash()` → 空指针。

**修复后**：`crash: (no crash message)` 正常记录，不再 panic。

```bash
cd ~/oc-test/ocvm
git apply /path/to/patches/ocvm-crash-null-fix.patch
make lua=lua5.3 -j4
```

### 配套：`system.timeout` 必须 ≥ 120

即使修了空指针，`timeout = 5` 仍会让 boot 超时（只是不再 panic，而是
`no bootable medium found`）。**`client.cfg` 的 `system.timeout` 必须设 120**，
这也是 `ocvm-local-fixes.patch` 里已有的改动。

## 测试环境位置（重要）

- **ocvm 测试环境在 `~/oc-test/ocvm`（本机，地址经 env `OCVM_HOST` 提供），原地运行，不要搬迁。**
- 该目录的 working tree 包含与上面相同的未提交修复（Makefile / client.cfg /
  drivers/internet_http.cpp），补丁即从那里导出，两边内容一致。
- 已知问题（2026-09-03 记录）：ocvm 二进制**不可 relocate**——把
  `{ocvm, client.cfg, system/, bin/}` 拷到新目录运行，VM 会在第二次 boot
  的 "lua env baseline" 后卡死（machine 线程用户态空转，不打开
  `system/loot/openos/init.lua`；原目录 A/B 对照正常，25MB 输出/12s）。
  **2026-11-24 更新：根因已定位**——不是 relocate 问题，而是
  `Computer::crash()` 空指针 bug（见上节 `ocvm-crash-null-fix.patch`）
  叠加 `system.timeout` 过小。修好后 relocate 应该也能跑，但未复测。
- 已知上游残留（2026-09-05）：连接槽位随**进程中途死亡**的 internet 请求
  悬挂至 VM 重启（仅 `handle:close()` 或组件断连释放；无 per-process-death
  清理）。agent 侧已缓解：v0.3.125r4 起 `/exit` 先 shutdown 远控守护
  （close 活动 handle + 有界等待线程退出）再退出——A/B 实证 /exit 后零
  孤儿 wget、shell 正常、瞬时 CPU 0%。守护 active 时若 agent 直接崩溃
  （OOM 等）仍可能留槽位，重启 VM 恢复。
