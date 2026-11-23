# BeeMasterXXL 群系配置与突变覆盖分析

> 结论来源：lua5.3 直接加载 `vendor/BeeMasterXXL/{biomes,mutations,environment,config}.lua` 计算；
> 行为断言均标注 `file:line`。分析脚本留在 /tmp/biome_analysis/（opt4.lua / mincover.lua / final.lua）。
> 数据规模：`mutations.lua` = **428 个蜂种键、457 条备选条目**。

## 1. 判定语义（最重要）

- `apiaryList` 在**载入时只由 config + biomes 构建一次**（`apiary.lua:19-34`）：
  槽位 i = `{biome=biomes[config.apiary[i]].name, biomeTypes=..., temperature=getTemperatureLevel(rawT,tags), humidity=getHumidityLevel(rawRain)}`（`apiary.lua:24-29`）。
  `config.apiary[i]==0` → 该槽位为 nil（`apiary.lua:23`）。
- **它完全信 `config.apiary`，从不读世界实际群系。** 全仓库 grep 无任何组件 API 读取群系。
  配置写错 = mod 以为环境满足、游戏实际不给突变 → 蜜蜂永远不工作
  （`apiary.lua:238` "蜜蜂无法生长，请补全缺失的生长条件"；`device.lua:59` "没有满足条件的蜂箱可供培育下一代"）。
- `checkMutationEnvironment`（`apiary.lua:275-344`）**只查 4 个键**，各自独立地在整个 apiaryList 上找"有没有任何一格满足"：
  `temperature`(277-297，标量是**精确相等**)、`humidity`(298-309)、`biome`(310-321，精确名字)、`biomeType`(322-338，字面标签)。
- **`time` / `date` / `lunar_phase` / `dimension` / `foundation` 完全不检查**：
  `apiary.lua:178` 注释直说"date, time, lunar_phase 交由外部调用时判断"；`strategy.lua:810-825,1192-1195`
  只打印条件并让你按 [Y/n] 确认。→ 这几类**与位置无关，配群系再多也覆盖不到**。
- 分级函数（`environment.lua:3-30`，已逐字复现）：
  ```
  温度: 有 nether 标签 → 3 | ≤0 → -2 | <0.35 → -1 | <0.85 → 0 | ≤1 → 1 | >1 → 2
  湿度: rainfall ≤0.2 → -1 | ≤0.8 → 0 | >0.8 → 1
  ```
  等级刻度与 `analyzeGenes.lua:30/32` 的基因刻度一致（Icy=-2 … Hellish=3）。

## 2. 位置相关要求清单（428 种/457 条口径）

| 键 | 要求 | 蜂种数 |
|---|---|---|
| `biome` 精确名 | Magical Forest（页 25 / 332） | 3 |
| | **END Biome — `biomes.lua` 里不存在此名**（340 条中 grep "End" = 0） | 2（**永不可满足**） |
| | Boneyard（244 / 299） | 1 |
| | Tainted Land（242 / 329） | 1 |
| | Undergarden（309，唯一） | 1 |
| `biomeType` 标签 | nether 9 / plains 6 / magical 3 / forest 2 | — |
| | ScummyBee 1 / end 1 / hot 1 / jungle 1 / mountain 1 / ocean 1 / river 1 | — |
| `temperature` | 标量精确：-2→19、3→6、1→3、2→3；区间：{2,3}、{-2,-1}、{1,3} | 共需等级 {-2,1,2,3}，**0 级从不要求** |
| `humidity` | -1→15、1→4（**0 级从不要求**） | — |

366/457 条不含任何位置相关键 → 天然满足。

## 3. 覆盖最优：9 页即饱和

**必需 9 页**（每页都是某条要求的唯一/必需来源；穷举证明**不存在 8 页解**）：

| 页 | 群系 | T/H | 提供 |
|---|---|---|---|
| 5 | Tropics | +2/+1 | ScummyBee 标签、ocean/hot/river 类 |
| 25 | Magical Forest | 0/0 | magical 标签 + 精确名 |
| 37 | Fungi Forest | +1/+1 | mushroom 标签 |
| 134 | Volcano | +2/-1 | mountain/wasteland/hot/dry |
| 172 | Storage Cell | **-2**/0 | 唯一 T=-2 来源 |
| 242 | Tainted Land | 0/0 | 精确名 |
| 244 | Boneyard | +3/-1 | nether 标签 + 精确名 |
| 297 | Eldritch | 0/0 | end 标签 |
| 309 | Undergarden | +3/-1 | 精确名 + jungle/spooky |

**+ 7 页填充**（覆盖已饱和，纯用来堆气候等级多样性）：
73 Snowy Forest(-1/+1)、92 Canyon(+1/0)、116 Savanna Plateau M(+1/-1)、154 Steppe(0/-1)、
188 Lush Desert(+2/0)、230 Marsh(0/+1)、248 Tundra(-1/0)

**结果：455/457 条（99.56%）、426/428 种（99.53%）**；现有 config（136,113,309,178,248,59）= 439/457（96.06%）。
**永远覆盖不到的 2 条**：`gregtech.bee.speciesDob`(mutations.lua:359)、`gregtech.bee.speciesSparkeling`(409)，
都要求 `biome="END Biome"`，而该名字在 `biomes.lua` 中不存在。

**气候组合上限**：9 个必需页只给出 6 个不同 (T,H) 组合（其中 3 页都是 (0,0)、2 页都是 (+3,-1)），
7 个填充页最多再加 7 个 → **满覆盖时最多 13 个组合**（缺 (-1,-1) 与 (-2,-1)）。
若强行要 14 个组合，必须放弃至少 1 个必需页（= 永久丢掉该页独有的名字/标签要求）。

## 4. 用户 16 格"气候网格"方案的核对结果

用户的 16 行（特征 + 英文名 + 页码）逐条核对：

- **15/16 行正确**：页码存在、群系名匹配、按上面公式算出的等级 == 意图特征。含
  309 地狱干旱、5 Tropics 炙热潮湿、188 Lush Desert 炙热一般、178 Desert 炙热干旱、
  273 River Oasis 温暖潮湿、93/186 Canyon Ravine 温暖一般、74 Oak Savanna 温暖干旱、
  59/236 Wetland 一般潮湿、136 Plains 一般一般、58/155 Thicket 一般干旱、
  73/218 Snowy Forest 寒冷潮湿、248 Tundra 寒冷一般、252 Cold Plains 寒冷干旱、
  113/221 Cold Taiga M 严寒一般、216/251 Snow Desert 严寒干旱。
- **第 14 行「严寒潮湿」不存在**：`biomes.lua` 340 条中**没有任何一条** `temperature ≤ 0 且 rainfall > 0.8`。
  Snowy Forest(73/218) 的 temperature=0.125 > 0 → 只能算**寒冷潮湿**。
  温度 ≤ 0 的条目中 rainfall 最大者为 Alps Forest（t=0.0, r=0.5）。
  → 理论 5×3=15 格网格**填不满**，最多 14 个气候格 + 1 个地狱。
- 该网格的**致命缺口**：完全没有"精确群系名/标签"覆盖 ——
  缺 Magical Forest(25/332)、Boneyard(244/299)、Tainted Land(242/329)、Eldritch(297/331)；
  缺标签 magical / ScummyBee / end / mountain / ocean / river。
  与其重合的只有 5(Tropics)、309(Undergarden)（248 出现在填充里）。

## 5. 未知/需人工确认

- `disabledMutatron`（3 种：Cosmicneutronium/Infinity/Infinitycatalyst）在 `mutations.lua` 中写入但**全代码库无读取** → 死数据。
- `baseChance` 从未被读取（`strategy.lua:1298,1309` 用的是手写字面量）。
- `time/lunar_phase/date/dimension` 的**取值从不被校验或换算**：脚本只打印中文相名/维度名让你确认。
  无法从源码确定"新月/上弦月…"或"白天/夜晚"到游戏 tick/相位的映射。
- `biomeType="ScummyBee"` 按字面标签判定（`apiary.lua:326`），但 `strategy.lua:1134` 打印说它等价于
  ocean∧(hot∨wet)。数据自洽（25 个 ScummyBee 页恰为该集合），但游戏是否动态计算、标签是否完整未证。
- **页 ↔ 群系的对应关系被信任**（`apiary.lua:24` 直接按数组下标取）。`config.apiary` 的号码是否真等于
  游戏里的"生态之书页码"、`biomes.lua` 的原始温湿度/标签是否与整合包一致，源码无法验证。
- `biomes.lua` 中部分条目疑似技术性/不可达群系（如 172 Storage Cell rawT=-4.60、116 Savanna Plateau M），
  **能否在你的世界里真的设出来需要你确认**。
- `apiaryList` 用 `pairs` 遍历（`apiary.lua:140,280,300,312,324`）→ 选格顺序不确定；
  `selectNearestApiary`(118-130) 偏好与当前世界加速器同组的格，故同一条突变每次用哪一格并不确定。

## 6. 落地约束（回到"改群系坐标不能迁移"）

- 16 个槽位的**相对几何是固定的**（`apiary.lua:37-38`），所以 16 个改群系点必须**恰好落在那张表的几何上**（相对充电器）。
- `config.apiary` 的**下标只是标签**，可以任意置换来匹配世界的实际排布。
- 待办：拿到用户 16 个改群系点的**世界坐标** → 反解充电器位置（`OX = WX + x_i`、`OZ = WZ − z_i`）
  → 定出"下标↔群系"的 config → 输出 20 格绝对坐标清单。

## 7. 推荐方案 C（15/15 气候组合 + 424/428 = 99.07%）

用户原方案（气候网格 15 页，命中**全部 15 个可行 (T,H) 组合各一次**）+ 关键洞察：
**136 Plains 与 248 Tundra 是纯冗余页**（去掉零损失），换成**同气候但带缺失标签**的页即可白赚覆盖：

| 替换 | 气候不变 | 收益 |
|---|---|---|
| 136 Plains → **297** Eldritch | (0,0) | `end` 标签 → +1 种（Draconic）；`plains` 标签仍由 58 Thicket 提供 |
| 248 Tundra → **24** Extreme Hills+ | (−1,0) | `mountain` 标签 → +1 种（TCPork） |
| 空出的第 16 格 → **25** Magical Forest | 额外 (0,0) | `magical` 标签 + 精确名 → +6 种 |

最终 16 页（槽位顺序 = `apiary.lua:37` 下标，世界坐标随充电器平移）：

| 槽位 | 页码 | 群系 | (T,H) |
|---|---|---|---|
| 1 | 25 | Magical Forest | (0,0) |
| 2 | 297 | Eldritch | (0,0) |
| 3 | 309 | Undergarden | (+3,−1) 地狱 |
| 4 | 5 | Tropics | (+2,+1) |
| 5 | 24 | Extreme Hills+ | (−1,0) |
| 6 | 73 | Snowy Forest | (−1,+1) |
| 7 | 252 | Cold Plains | (−1,−1) |
| 8 | 113 | Cold Taiga M | (−2,0) |
| 9 | 216 | Snow Desert | (−2,−1) |
| 10 | 58 | Thicket | (0,−1) |
| 11 | 59 | Wetland | (0,+1) |
| 12 | 74 | Oak Savanna | (+1,−1) |
| 13 | 93 | Canyon Ravine | (+1,0) |
| 14 | 273 | River Oasis | (+1,+1) |
| 15 | 188 | Lush Desert | (+2,0) |
| 16 | 178 | Desert | (+2,−1) |

充电器在 (−88,51,70) 时的世界坐标：1(−89,71) 2(−88,72) 3(−89,73) 4(−90,72) 5(−90,73) 6(−89,74)
7(−90,75) 8(−91,74) 9(−92,72) 10(−91,73) 11(−92,74) 12(−93,73) 13(−91,70) 14(−90,71) 15(−91,72) 16(−92,71)；
4 个 WA 位 (−89,72) (−90,74) (−92,73) (−91,71)。

**权衡曲线**（上限 426/428，因 2 种要求不存在的 `END Biome`）：

| 方案 | 气候组合 | 覆盖 |
|---|---|---|
| 原 15 页 + 25 | 15/15 | 422/428（98.60%） |
| **方案 C** | **15/15** | **424/428（99.07%）** |
| C 再牺牲 1 格加 242 | 14/15 | 425/428 |
| 满覆盖（加 242+244，去 188/93） | **13/15** | **426/428（上限）** |

**⚠ 两个硬约束**
- `gtpp.bee.speciesForce` 要求 `hot` 与 `H=−1` **同格**（`apiary.lua:154-177` 交集）：**178 Desert 是唯一单格满足者，任何方案都不能删**（否则 entriesB 从 455 掉到 454）。
- **309 Undergarden / 297 Eldritch 是维度群系**，能否在主世界设定未确认；若不能，`nether`(9 种) 与 `end`(1 种) 连带丢失，需重解。
