# OC 能力清单与重复造轮子审计

**目的**：全面理解 OpenComputers 提供了什么，避免我们重复实现已有能力。

**版本基线**：GTNH 2.9.1 / OpenComputers `1.12.71-GTNH`（commit `ccdfabe`）

**审计日期**：2026-11-25

**依据**：
- 文档：`docs_pack/oc-docs.tar`（269 页，解包到 `/tmp/ocdocs`）
- 源码：`repos/opencomputers/src/main/resources/assets/opencomputers/`
- 实测：ocvm 虚拟机

---

## 一、OC 的三层能力

### 第 1 层：Lua API（`/lib/*.lua`，26 个）

全部可 `require`，全部有 `return`。

| 库 | 能力 | 我们用了吗 |
|---|---|---|
| `filesystem` | 路径操作、挂载、文件读写、`seek`、`copy`、`rename`、`canonical`、`segments`、`concat`、`path`、`name`、`isLink`、`link`、`get`、`mounts`、`proxy` | 部分（`list`/`exists`/`isDirectory`） |
| `buffer` | 缓冲流：`read("*a")`/`read("*l")`/`lines()`/`seek`/`setvbuf`/`setTimeout` | 是（`io.open` 返回的就是它） |
| `thread` | 线程：`create`/`waitForAll`/`waitForAny`/`current`；句柄 `join(timeout)`/`status`/`suspend`/`kill`/`detach`/`attach` | 部分（`create`/`kill`） |
| `event` | 事件：`listen`/`ignore`/`timer`/`cancel`/`pull`/`pullFiltered`/`pullMultiple`/`push` | 部分（`pull`） |
| `process` | 进程：`load`/`info`/`running` | 是（`list`/`info`/`internal.close`） |
| `shell` | shell：`getAlias`/`setAlias`/`aliases`/`getWorkingDirectory`/`setWorkingDirectory`/`getPath`/`setPath`/`resolve`/`execute`/`parse` | 部分（`execute`） |
| `serialization` | `serialize`/`unserialize`（生成 Lua 代码） | 否 |
| `text` | `detab`/`padRight`/`padLeft`/`trim`/`wrap`/`wrappedLines`/`tokenize` | 否 |
| `unicode` | `char`/`charWidth`/`isWide`/`len`/`lower`/`reverse`/`sub`/`upper`/`wlen`/`wtrunc` | 否 |
| `transforms` | 坐标变换（`api/transforms.md` 127 行） | 否 |
| `nbt` | `wrap`/`unwrap`/`patch` + 类型化 setter | 否 |
| `note` | `midi`/`freq`/`name`/`ticks`/`play` | 否 |
| `rc` | 服务管理：`start`/`stop`/`unload` | 否 |
| `uuid` | UUID 生成/解析 | 否 |
| `keyboard` | `isAltDown`/`isControl`/`isControlDown`/`isKeyDown`/`isShiftDown` | 否 |
| `sides` | 方向常量 | 否（我们硬编码字符串） |
| `colors` | 颜色常量 | 否 |
| `term` | 终端：`isAvailable`/`getViewport`/`gpu`/`pull`/`getCursor`/`setCursor`/`clear`/`read`/`write`/`bind`/`screen`/`keyboard` | 否 |
| `io` | `open`（返回缓冲流）/`read`/`write`/`stdin`/`stdout`/`stderr` | 是 |
| `bit32` | 位运算 | 否 |
| `devfs` | 设备文件系统（`/dev/components/<addr>/<method>`） | 否 |
| `package` | `path`/`loaded`/`searchpath`/`delay` | 否（我们手写了 path 遍历） |
| `sh` | shell 解析 | 否 |
| `pipe` | 管道 | 否 |
| `tty` | TTY | 否 |
| `vt100` | VT100 转义 | 否 |

### 第 2 层：组件 API（`component.*`，56 个组件）

**核心 12 个**（`api/component.md`）：

| API | 用途 | 我们用了吗 |
|---|---|---|
| `component.doc(address, method)` | 取方法文档 | 是（`hw __doc`） |
| `component.invoke(address, method, ...)` | 调方法 | 是（`hw`） |
| `component.list([filter[, exact]])` | 列组件 | 是 |
| `component.methods(address)` | 列方法名 | 是（`hw __list`） |
| `component.proxy(address)` | 取代理 | 是（回退） |
| `component.type(address)` | 取类型 | 是 |
| `component.slot(address)` | 取槽位 | 否 |
| `component.fields(address)` | 未文档化 | 否 |
| `component.get(address[, type])` | 解析缩写地址 | 否（我们手写了 `hw_resolve_target`） |
| `component.isAvailable(type)` | 查主组件 | 是 |
| `component.getPrimary(type)` | 取主组件代理 | 否 |
| `component.setPrimary(type, addr)` | 设主组件 | 否 |

**`component.data`**（20 个方法，加密/压缩/哈希）：
`crc32` / `decode64` / `encode64` / `md5` / `sha256` / `deflate` / `inflate` /
`getLimit` / `decodeNBT` / `encodeNBT` / `decodeNBTStr` / `encodeNBTStr` /
`encrypt` / `decrypt` / `random` / `generateKeyPair` / `ecdsa` / `ecdh` /
`deserializeKey` / `isPublic`

**我们完全没用** —— 但这是安全相关，用户已明确"安全相关先不做"。

### 第 3 层：程序（`/bin/*.lua`，59 个 + loot 软盘）

| 程序 | 能力 | 我们的等价 op |
|---|---|---|
| `cat` / `head` / `less` | 读文件 | `read` |
| `grep` | 内容搜索（Lua 正则，支持 `-i`/`-r`/`-n`） | `search`（只按文件名 glob） |
| `find` | 按名/类型/大小/时间找文件 | `search`（只按文件名 glob） |
| `edit` | 交互式编辑器 | `edit`（精确替换，非交互） |
| `rm` / `rmdir` | 删除 | `delete` |
| `cp` / `mv` / `ln` | 复制/移动/链接 | 无 |
| `ls` / `tree` / `du` / `df` | 列目录/树/磁盘用量 | 无 |
| `components` / `lshw` | 列组件/设备详情 | `hw` / `info` |
| `ps` / `kill` | 进程管理 | `cancel` |
| `free` / `uptime` / `date` / `time` | 系统信息 | `info` |
| `mount` / `umount` | 挂载 | 无 |
| `wget` | 下载 | 无（agent 侧有 `fetch`） |
| `man` | 手册 | 无 |
| `redstone` | 红石控制 | 无 |
| `flash` | 刷 EEPROM | 无 |
| `useradd` / `userdel` | 用户管理 | 无 |
| `alias` / `unalias` / `set` / `unset` | shell 变量 | 无 |
| `rc` | 服务管理 | 无 |
| `oppm` | 包管理 | 无 |

**loot 软盘**（需安装）：
| 软盘 | 能力 |
|---|---|
| `network` | 完整 TCP/IP 栈（ICMP/UDP/TCP + ARP + 路由），**无分片** |
| `data` | `component.data` 的代理 + `toHex`/`fromHex` |
| `dig` | 挖矿（`moveTo`/`digLayer`/`clearBlock`） |
| `builder` | 按图纸建造 |
| `maze` | 生成迷宫 |
| `irc` | IRC 客户端 |
| `generator` | 发电机控制 |
| `openloader` | 启动加载器 |
| `oppm` | 包管理器 |
| `plan9k` | 完整 OS（107 个 lua，含 ssh/网络栈） |

---

## 二、重复造轮子审计

### 结论：14 个 op 中，**0 个是真正的重复造轮子**

| 我们的 op | OC 等价物 | 判定 | 理由 |
|---|---|---|---|
| `ping` | 无 | 非重复 | 自定义协议探活 |
| `info` | `lshw` / `df` / `free` | 非重复 | 我们聚合多源为单帧，且加 `arch`/`robot` |
| `exec` | `shell.execute` | 非重复 | 我们加了 stdout/stderr 真流分离 + 子进程 kill |
| `lua` | `lua.lua` / `load()` | 非重复 | 我们加了注入（`os`/`computer`/`component`/`robot`/`oc_libs`）+ 看门狗 |
| `hw` | `component.invoke` | 非重复 | 我们加了 target 解析（类型名/地址/空串）+ 结果编码 |
| `read` | `io.open` + `f:read("*a")` | **部分重复** | 分块是 modem 8192 上限的**协议必需**，但可用 `f:read(CHUNK)` 而非手写循环 |
| `write` | `io.open(path,"w")` | **部分重复** | 同上 |
| `write_chunk` | 无 | 非重复 | 分块是协议层 |
| `edit` | 无（`edit.lua` 是交互式） | 非重复 | 精确替换是脚本 API，OC 没有 |
| `append` | `io.open(path,"a")` | 非重复 | 已用 OC 原生方式 |
| `search` | `find` / `grep` | **部分重复** | 我们只按文件名 glob；OC 的 `grep` 支持内容搜索 + 正则 |
| `delete` | `filesystem.remove` | 非重复 | 我们加了返回值检查 + 3 次重试（OC 的 `remove` 对不存在文件返回 `false` 不抛错） |
| `cancel` | `ps` + `kill` | 非重复 | 我们做了进程快照差集（`thread.kill` 不杀子进程） |
| `auth` | 无 | 非重复 | 自定义 |

### 真正的改进点（3 个）

#### 改进 1：`libs.has()` 应改用 `package.searchpath`

**当前**（`src/shared/shared/libs.lua:141-156`）：手写 `package.path` 遍历。

**OC 正式 API**（`lib/package.lua:25-45`）：
```lua
package.searchpath(name, path, sep, rep)
-- 返回找到的路径，或 nil + 错误信息
```

**收益**：少 15 行手写逻辑，且自动处理 `os.getenv("PWD")` 相对路径。

**注意**：`package.searchpath` 只查 `package.path`，**不查组件库**
（`/lib/component/<name>/lib/<name>.lua`）—— 那部分仍需手写。

#### 改进 2：`search` op 可增加内容搜索模式

**当前**：只按文件名 glob（`*`/`?`）。

**OC 的 `grep`** 支持：
- Lua 正则（不是 POSIX）
- `-i` 忽略大小写
- `-r` 递归
- `-n` 行号

**收益**：agent 能搜文件内容，不只是文件名。

**成本**：中等（要读文件内容，1MB 机器要注意内存）。

#### 改进 3：`hw_resolve_target` 可用 `component.get`

**当前**（`modem/host/host.lua:650-678`）：手写类型名 → 地址 → 缩写地址的解析。

**OC 正式 API**（`api/component.md:24-25`）：
```lua
component.get(address[, componentType])
-- 解析缩写地址为完整地址，可选按类型过滤
-- 返回完整地址，或 nil + 错误
```

**收益**：少 20 行手写逻辑。

**注意**：`component.get` 只解析**地址**，不解析**类型名**（`"computer"` → 地址）。
类型名解析仍需手写（`component.list(type)`）。

---

## 三、我们做对的地方（不要改）

| 设计 | 为什么对 |
|---|---|
| `wire.escape` 只转义 `\|` 和 `\\` | `serialization.serialize` 生成 Lua 代码，开销大得多；我们只需处理 2 个字符 |
| `read`/`write` 分块 | modem 单包 8192 字节是**硬约束**，必须分块 |
| `clock.lua` 用 `computer.uptime()` | `os.clock()` 是 CPU 时间，等回复时不走（c110 事故） |
| `delete` 加返回值检查 + 重试 | `filesystem.remove` 对不存在文件返回 `false` 不抛错 |
| `cancel` 用进程快照差集 | `thread.kill()` 只杀协程，子进程存活 |
| `lua` op 注入而非子进程 | `exec` 起子进程，拿不到组件绑定 |
| `libs.scan` 用 `filesystem.list` | 已是 OC 原生 API |
| `files.append` 用 `io.open(path,"a")` | 已是 OC 原生方式 |
| `read` 用 `io.open` + `f:read(CHUNK)` | `io.open` 返回缓冲流，比 `filesystem.open` 快 |

---

## 四、OC 有而我们没有的能力（按价值排序）

| 能力 | OC 来源 | 价值 | 成本 |
|---|---|---|---|
| **内容搜索**（`grep` 模式） | `bin/grep.lua` | 高 | 中 |
| **`component.get`** 解析缩写地址 | `api/component.md:24` | 中 | 低 |
| **`package.searchpath`** | `lib/package.lua:25` | 中 | 低 |
| **`filesystem.seek`**（随机读） | `api/filesystem.md` | 中 | 低 |
| **`filesystem.copy`/`rename`** | `api/filesystem.md` | 中 | 低 |
| **`buffer.lines()`**（逐行读） | `api/buffer.md` | 中 | 低 |
| **`thread.waitForAll`/`join(timeout)`** | `api/thread.md` | 中 | 低 |
| **`text.*`**（pad/trim/wrap） | `api/text.md` | 低 | 低 |
| **`unicode.*`**（宽字符） | `api/unicode.md` | 低 | 低 |
| **`devfs`**（`/dev/components/`） | `lib/devfs.lua` | 低 | 低 |
| **`component.data`**（加密/压缩） | `component/data.md` | 低（安全已搁置） | 中 |
| **`network` 软盘**（TCP/IP） | `loot/network` | 低（无分片） | 高 |

---

## 五、关键教训

### 教训 1：先查文档包，再查源码

`docs_pack/oc-docs.tar` 有 269 页，覆盖所有 API。**不要**去 `ocdoc.cil.li` 逐页抓。

### 教训 2：OC 的 API 分三层，别混用

- **Lua API**（`/lib/`）：通用工具，`require` 即用
- **组件 API**（`component.*`）：硬件操作
- **程序**（`/bin/`）：用户级命令，**不能当库**（无 `return`）

### 教训 3：`component.methods` 比遍历 `proxy` 可靠

`component.methods(address)` 返回 `{方法名 = 是否直接调用}`，是正式 API。
遍历 `proxy` 在部分实现（如 ocvm）里只暴露少数成员。

### 教训 4：分隔符要避开协议自身的分隔符

`hw` 的返回值用 `\t` 分隔多返回值。若 `__list` 也用 `\t` 分 name/doc，
20 个方法只收到 1 个（实测）。改用 `\x01`/`\x02`。

### 教训 5：`component.computer.address` 是字段不是函数

proxy 上的 `address` 是**字符串字段**。写 `component.computer.address()`
会报 `attempt to call a string value`。

---

## 六、参考

- 文档包：`docs_pack/oc-docs.tar`（269 页）
- 源码：`repos/opencomputers/`（`1.12.71-GTNH`）
- 协议：`docs/REMOTE_PROTOCOL.md`
- 架构：`docs/ARCHITECTURE.md`
