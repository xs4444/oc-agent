# oc-agent 垂类知识规则

- **Ground truth 优先序**：本地源码/git 历史/真机 > 项目 wiki/README > 训练记忆（仅假设）。
- 垂类断言（OpenOS/OC/GTNH）无源码或 wiki 佐证时，须明示"基于记忆，未实证"。
- 结论标注来源：源码 / git / wiki / 记忆 / 真机。
- 版本锚定：无版本语境的垂类陈述视为未验证（例：gpu 库 2013 存在，2014-01-20 959e5676c 移除，现用 component.gpu 代理）。
- **当前版本基线（2026-11-25）**：GTNH **2.9.1** / OpenComputers **`1.12.71-GTNH`**
  （commit `ccdfabe`）。`repos/opencomputers` 已 checkout 到该 tag。
  查 API 时以此版本为准；升级 GTNH 后需重新核对 `repos/` 与文档。
- 真机或用户实测与文档冲突时，以实测为准。

## OC 文档查阅（先查离线包，别去官网逐页抓）

**完整离线文档在 `docs_pack/oc-docs.tar`（269 页，921KB，已在 git 中）。**

```bash
# 解包查阅
mkdir -p /tmp/ocdocs && tar -xf docs_pack/oc-docs.tar -C /tmp/ocdocs
# 然后读 /tmp/ocdocs/component/robot.md 等
```

**包内分布**：`item/` 76、`component/` 56、`gtnh/` 34、`block/` 32、
`api/` 27、`tutorial/` 15、`addon/` 3、根级 26。

**不要**去 `ocdoc.cil.li` 逐页抓 —— 包里有完整版，且已做图片剥离
（`![alt](url)` → alt 文本，空/纯尺寸 alt 整段删除）+ CRLF→LF 归一化。

**`wiki/reference/`（35 页）是精选精炼版**，适合快速查核心 API；
需要完整细节时解包 tar。

**GTNH 专属内容**（`gtnh/` 34 页）来源：
- GTNH Miraheze Wiki（`gtnh.miraheze.org`）dump 转换
- **从 `repos/opencomputers/src/main/` 源码 `@Callback` 注解补全**
  （vanilla 镜像缺失的 GTNH fork 内容：configurator/tps_card/beekeeper/
  upgrade_me 等 10 个组件页，robot/drone/transposer 等 12 页方法表补全，
  debug/trading/computer 等 4 页错误修正）
- 交叉验证：`grep -rl "li.cil.oc.api"` 覆盖全部 329 个 GTNH 仓库，
  确认 19 个模组有 OC 集成

**重新生成**：`python3 scripts/make_docs_pack.py`（输入 `wiki/markdown/`，
输出 `docs_pack/`）。`wiki/markdown/` 被 gitignore 排除（tar 的解包产物，
避免重复存储）。

**OC 能力清单**：`docs/OC_INVENTORY.md`（2026-11-25 全面审计）——
三层能力（26 个 Lua 库 / 56 个组件 / 59 个程序 + 10 张软盘）、
重复造轮子审计结论、OC 有而我们没有的能力清单。**动手前先看它。**

**查 API 的正确顺序**：
1. `docs_pack/oc-docs.tar` 解包后的 `component/*.md` / `api/*.md`（官方文档）
2. `wiki/reference/`（精选精炼版）
3. `repos/opencomputers/src/main/`（源码，确认返回值语义/边界条件）

**源码与文档各有侧重**：文档有用法示例和隐含限制（如 robot 的
`flightHeight` 飞行高度规则），源码有精确返回值（如 `move` 失败返回
`(nil, reason)` 而非 `false`）。**两者都要查。**

## 查看用户 gist（调试报告）

- **必须用脚本** `python tools/fetch_gist.py`（一次成功；手动 curl|python 管道有三坑：JSON 特殊字符截断、Windows /tmp 路径、GBK 控制台编码——压缩后尤其容易重犯）。
- token：用户真机 config 的 gist_token（40 字符），用户提供后 `export GIST_TOKEN=xxx` 使用。
- 常用：`python tools/fetch_gist.py --latest`（最新报告全文）/ `<gist_id>`（指定）/ `-o out.txt`（落盘）。
- 注意：secret gist 未认证访问一律 404；debug 报告里 Version 2026-08-09T0951 = files.json 构建时间（对应用户部署版本）。

## 仓库 clone 与 IP 封禁

- clone 参考仓库遇到 IP 封禁（429/blocked）时，**不要自行寻找镜像或代理绕过——直接询问用户**。用户可手动下载源码放入 `repos/`（例：`repos/dnkl__foot` 即用户手动提供的 foot 源码，Codeberg 封禁后由用户下载）。
- repos/ 是经典终端参考源码库（tmux/vim/mintty/opencomputers/foot 等），勘察时先看 repos/ 是否已有。

## Real-machine deploys (真机部署同步)

- **Any file you push to the real machine must also be committed to this repo — `update.lua` overwrites uncommitted changes on the next tag update.**
