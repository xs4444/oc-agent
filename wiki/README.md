# wiki — OpenComputers Wiki 离线镜像

从 https://ocdoc.cil.li/（DokuWiki）下载的 OC 文档，供 agent 开发与调试时离线查阅。
GTNH 专属内容从 [GTNH Miraheze Wiki](https://gtnh.miraheze.org/wiki/Main_Page) dump 转换并经源码验证。

## 版本锚定（2026-11-25）

| 项 | 版本 |
|---|---|
| **GTNH 整合包** | **2.9.1**（2026-11-21 发布） |
| **OpenComputers** | **`1.12.71-GTNH`**（commit `ccdfabe`，2026-11-19） |
| 源码依据 | `repos/opencomputers` @ `1.12.71-GTNH` |

**2.9.1 的 OC 变更**（[GTNH 中文维基](https://gtnh.huijiwiki.com/wiki/更新日志:2.9.0_-_2.9.1)）：
- AE 相关：脚本可读写更多 AE 设置（存储总线访问/过滤、输入输出总线红石控制、
  输出总线调度、ME 接口阻塞与样板优化），接口终端驱动支持 ME 样板中继器
- 修复：转运器名称标注的流体校准器等级与速度、合成升级处理耐久耗尽的 GT 工具、
  客户端世界内存泄漏

**对本项目的影响**：**无**。`robot`/`WorldControl`/`UpgradeNavigation` 三个
关键文件在 2.9.0→2.9.1 之间**零变化**（已用 `git diff` 验证），只有
`Transposer`/`UpgradeCrafting`/`InventoryTransfer` 变了。

## 目录结构（2026-11-25 修正）

| 目录 | 文件数 | 内容 | 状态 |
|------|--------|------|------|
| `docs_pack/oc-docs.tar` | **269 页** | **完整离线文档包**（921KB，ustar）| ✅ **在 git 中** |
| `reference/` | 35 | agent 开发精选参考（核心 API 精炼版）| ✅ 实际存在 |
| `media/gtnh/` | 21 | GTNH 指南配套图片 | ✅ 实际存在 |
| `raw/` | 0 | DokuWiki 原始 wiki 文本 | ❌ gitignore（可重新抓）|
| `markdown/` | 0 | 转换后的 Markdown | ❌ gitignore（从 tar 解包）|

### ★ 完整文档一直在仓库里（2026-11-25 修正）

**此前误判"文档不全"** —— 实际完整文档在 `docs_pack/oc-docs.tar`（269 页，
921KB），**已在 git 中，远端也有**。`wiki/markdown/` 只是它的解包产物，
被 gitignore 排除（避免重复存储）。

**查阅方式**：
```bash
# 解包到临时目录
mkdir -p /tmp/ocdocs && tar -xf docs_pack/oc-docs.tar -C /tmp/ocdocs

# 或游戏内安装（docs.lua）
lua docs.lua          # 交互引导，选盘安装
lua docs.lua status   # 查看状态
```

**包内分布**（269 页）：

| 目录 | 页数 |
|---|---|
| `item/` | 76 |
| `component/` | 56 |
| `gtnh/` | 34 |
| `block/` | 32 |
| `api/` | 27 |
| `tutorial/` | 15 |
| `addon/` | 3 |
| 根级 | 26 |

**不要**去 `ocdoc.cil.li` 逐页抓 —— 包里有完整版，且已做图片剥离/CRLF 归一化。

## GTNH fork 补全说明

原 vanilla ocdoc.cil.li 镜像缺失以下 GTNH fork 内容，已从 `../repos/opencomputers/src/main/` 源码补全：

**新增组件页（10）**：`configurator`（EnderIO 导管配置，15 方法）、`tps_card`（GTNH fork，14 方法）、`arcane_crafting`（Thaumcraft，3 方法）、`relay`（4 方法）、`upgrade_me`（AE2，37 方法）、`serial_port`（TIS-3D，3 方法）、`beekeeper`（Forestry，8 方法）、`barcode_reader`（被动）、`keyboard`（信号式）、`redstone_in_motion` 已标注 fork 未集成

**补全方法表（12 页）**：drone（0→33）、robot（0→28）、transposer（16→25）、inventory_controller（12→24）、data（15→22）、upgrade_me（5→37）、hologram（11→16）、3d_printer（14→18）、drive（9→12）、tank_controller（9→10）、modem（11→12）、geolyzer（6→7）、experience（1→2）、database（6→7）、world_sensor（3→4）

**修正错误（4 页）**：debug（移除 fork 删除的 18 个 vanilla 方法）、trading（仅 `getTrades`）、computer（`crash`/`getArchitecture`/`isRobot` 移入 Lua API）、redstone_in_motion（fork 未集成标注）

**新增物品页（10）**：abstract_bus_card、mfu、trading_upgrade、debugger、disk_drive_mountable、scummtech、present、default_vendor、tps_card、upgrade_ae

**新增方块页（2）**：relay、raid

> 方法名均从源码 `@Callback` 注解精确提取，核对报告见 `markdown/component/VERIFICATION_REPORT.md`

## reference/ 精选内容（agent 开发最常用）

```
reference/api/      internet / filesystem / component / computer / event /
                    serialization / term / shell / unicode / text / colors /
                    keyboard / buffer / thread / non-standard-lua-libs
reference/component/ internet / filesystem / signals / gpu / screen / drive /
                    eeprom / data / computer
reference/block/    computer_case
reference/item/     internet_card / apu / loot_disks
reference/tutorial/ autorun_options
reference/          lua_conventions / openos
```

## GTNH 指南 (`markdown/gtnh/`)

从 GTNH wiki 转换 + 源码分析（`grep -rl "li.cil.oc.api"` 覆盖全部 329 个 GTNH 仓库，确认 19 个模组），涵盖 GTNH 专属自动化教程和模组集成文档：

| 页面 | 行数 | 内容 |
|------|------|------|
| `gtnh/contents.md` | 65 | GTNH 指南索引 + 13 页交叉引用 + 19 模组表 |
| `gtnh/open_computers.md` | 119 | OC 与 GTNH 机器交互、ME Controller/Interface API |
| `gtnh/crossmod_integration.md` | 90 | OC 联动索引页 + 概念（How Integration Works / Hardware Stack）|
| `gtnh/mods/` | 25 | **按模组拆分的联动文档**（GregTech/AE2/Thaumcraft 系/Computronics/OpenSecurity 等,合计 1052 行,544 方法）|
| `gtnh/ar_glasses.md` | 117 | OCGlasses AR 眼镜 HUD 组件 API |
| `gtnh/nidas.md` | 84 | NIDAS 多功能 HUD 与自动化软件 |
| `gtnh/power_display.md` | 102 | FoxHUD LSC 电量显示 |
| `gtnh/item_stocking.md` | 70 | AE2 level-maintainer 自动补货（⚠️ 2.5.0+ 失效）|
| `gtnh/crop_breeding.md` | 181 | IC2 作物自动育种（⚠️ 2.9+ 弃用）|
| `gtnh/space_pumping.md` | 638 | 太空电梯泵模块自动切换 + 2 套完整 Lua 脚本 |

### crossmod_integration.md 覆盖范围

| 类别 | 模组 |
|------|------|
| OC 内置驱动 | GregTech (LSC/Energy/Machine/BEC)、AE2 (全部)、IC2 (Reactor/Crop)、Blood Magic、Thaumcraft、Thaumic Energistics、Forestry、Vanilla (Inventory/Fluid/Beacon...)、Railcraft、BuildCraft、CoFH、ComputerCraft、Galacticraft 等 |
| 模组自带驱动 | Computronics (40+)、ThaumicTinkerer、AE2FluidCraft、Display-Panels、OpenSecurity、OCGlasses、OpenPrinter、OpenModularTurrets |
| grep 发现 | EnderIO (OC Conduit)、GT5 (Data Server)、Random-Things (3组件)、AsieLib (扳手)、MatterManipulator (物品识别) |

## 重新下载

```bash
# 完整镜像（raw）
# DokuWiki 站点地图: https://ocdoc.cil.li/start?do=index
# 单页原始文本: https://ocdoc.cil.li/_export/raw/<page:id>

# 转 Markdown（如有需要）
python scripts/doku2md.py
```

## 注意

- 文档对应**原版 OC**；GTNH fork 实装以 `../repos/opencomputers/` 源码为准
- `markdown/gtnh/` 下的页面来自 GTNH wiki + 源码分析，反映 GTNH 整合包特有的行为与配置
- `crossmod_integration.md` 的 API 方法表从源码 `@Callback` 注解直接提取，确保准确
- 页面会更新，如需最新版重新抓取 raw/ 或 GTNH wiki dump
