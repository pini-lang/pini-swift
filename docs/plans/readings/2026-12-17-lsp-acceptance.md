# LSP 验收读数（2026-12-17）

## 环境

- Apple M1 Max，32 GB 内存，macOS 27.2.1；Pini 0.56.0，release 构建，源码摘要 `55eb88b0791f3750ffa2976c56481ef61b93669b79048b754d4005fcf1d5b629`；Neovim 0.13.0；宿主种子 `pini-swift` `32b22179`。
- 被测工作区为自举仓 `pini-bootstrap` 自身：330 单元、19721 符号；代表文件 `lsp/src/api/server.pini`、`packages/semantics/src/api/assembly.pini`、`packages/backend-llvm/src/_internal/bodies.pini`、`packages/support/src/api/text.pini`。

## 方法与成对口径

- 统一入口：`bash tools/lsp-acceptance-gate.sh`（读数硬判据 + Neovim 夹具全链路 + Neovim 自举仓代表文件全链路），本次总耗时 4m32s，退出码 0。
- 读数脚本 `python3 tools/lsp-acceptance.py --check --out .build/release/lsp-acceptance.json` 经真实标准流驱动 `pini-lsp`：冷会话（隔离空缓存目录 `pini.cacheDir` 配置，声明 `window.workDoneProgress`）测语法诊断、降级响应、后台索引期间响应与进度、索引后热请求、非等价函数体编辑与重建、磁盘缓存写盘；随后起新进程不重建测磁盘缓存命中。
- 成对记录：墙钟与服务端报告耗时成对、峰值与常驻 RSS 成对、冷索引与二次启动命中成对、编辑前后成对；写盘记录字节数、文件数与目录代数。增量构建与测试成对记录首次与重复。
- 判据逐项对照来自读数 JSON `checks` 全项通过；冷索引 30 s 与常驻 500 MB 两项未达，如实留档。

## LSP 读数（自举仓）

| 读数 | 墙钟 / 实测 | 服务端报告 / 配对值 |
| --- | --- | --- |
| 握手 `initialize` | 4.6 ms | 位置编码协商 `utf-8` |
| `didOpen` 到语法诊断推送 | 32.1 ms | 语法诊断 0 条 |
| 索引前降级悬停 | 0.2 ms | 返回空结果 |
| 冷索引（隔离缓存目录） | 123749.1 ms | 报告 122133 ms；330 单元 / 19721 符号 |
| 冷索引期间主循环响应 | 悬停 12.97 ms、语义记号 20.66 ms | 悬停降级空结果；语义记号 3790 条 |
| 冷索引进度帧（7 帧） | 9.1 / 17.1 / 19542.6 / 19724.6 / 77728.0 / 102535.5 / 123752.5 ms | 准备 / 准备 / 装载 10% / 语义装配 40% / 装配完成 75% / 体检查 90% / 索引完成 |
| 冷索引阶段耗时 | 装载 472 ms、词法语法 19226 ms、注册 4412 ms、类型解析 9360 ms、成员环境 802 ms、填表 27662 ms、泛型实例 15526 ms、体检查 24336 ms、诊断 494 ms、出现表索引 19604 ms | 释放 0 ms |
| 非等价体编辑后语法诊断 | 20.7 ms | 语法诊断 0 条 |
| 编辑脏期间响应 | 悬停 16.0 ms（读上一快照有结果）、补全 2.1 ms（回退空结果 0 项） | 不排队等待重建 |
| 编辑后语义重建 | 927.6 ms | 报告 907 ms；阶段 装载 191 / 词法语法 59 / 注册 165 / 类型解析 18 / 成员环境 6 / 填表 46 / 泛型实例 21 / 体检查 42 / 诊断 11 / 出现表索引 115 / 释放 9 ms |
| 编辑后语义诊断推送 | 927.7 ms | 打开文档诊断 0 条（改动无错） |
| 重建后悬停 / 语义补全 | 16.6 ms / 37.5 ms | 悬停有结果；补全 45 项 |
| 编辑到语义补全（含脏探针与额外悬停） | 1028.8 ms | 编辑到语义诊断 974.7 ms；纯重建 927.6 + 补全 37.5 ≈ 965 ms |

热请求（重建后重复取样中位）：

| 请求 | 中位 | 范围 | 结果摘要 |
| --- | --- | --- | --- |
| 悬停 `hover`（10 次） | 16.05 ms | 15.8–16.4 ms | `writeFrames(_items: Array<String>)` |
| 定义 `definition`（10 次） | 15.30 ms | 15.2–15.5 ms | 落 `server.pini` |
| 补全 `completion`（10 次） | 37.50 ms | 37.1–38.6 ms | 45 项，含 `server.` 成员 |
| 工作区符号 `workspace/symbol`（5 次） | 50.20 ms | 49.7–51.2 ms | 命中 `writeFrames` |
| 文档符号 `documentSymbol`（10 次） | 3.45 ms | 3.3–3.6 ms | 8 个顶层声明 |

二次启动磁盘缓存命中（新进程、未重建、`workspace.ready == false`）：

| 读数 | 实测 | 配对说明 |
| --- | --- | --- |
| `initialize` | 6.5 ms | 不触发索引 |
| `didOpen` 语法诊断 | 31.7 ms | 语法层不依赖快照 |
| 首个 `workspace/symbol` | 159.3 ms | 含清单载入与 330 单元逐单元文本校验，命中 `writeFrames` |
| 重复 `workspace/symbol` | 47.0 ms | 内存已载入 |
| `definition` | 4.9 ms | 落 `server.pini` |
| `references` | 3.9 ms | 8 处，全部 `server.pini` |
| 重建前悬停 | 0.2 ms | 空结果（未重建，符合缓存覆盖范围） |

内存与写盘读数：

| 读数 | 值 | 配对值 |
| --- | --- | --- |
| 冷索引内存 | 起始 15.2 MB → 峰值 1136.0 MB → 索引后常驻 1136.0 MB | 峰值/常驻成对 |
| 编辑重建内存 | 编辑前 1136.6 MB → 峰值 1146.4 MB → 常驻 1146.4 MB | 峰值与编辑前成对；重建后不回落 |
| 冷索引写盘 | 墙钟 123749.1 − 报告 122133 ≈ 1616 ms（含保存新代） | 917 文件、28,323,486 字节（27.01 MB）、清单 1、代数目录 1 |
| 编辑重建写盘 | 墙钟 927.6 − 报告 907 ≈ 20.6 ms | 增量跳过重写旧代（缓存目录仍 1 清单 1 代） |

## 增量构建与测试反馈读数

| 场景 | 实测 | 配对 / 说明 |
| --- | --- | --- |
| `tools/build.sh` 源码未变 | 0.19 s | 打印源码摘要并跳过整树重发 |
| 宿主 `pini build --no-stdlib` 首轮（缓存身份不匹配） | 78.30 s | 全量并行重建 |
| 宿主单文件改动（`lsp/src/api/server.pini` 追加注释） | 13.38 s | 仅重算 `lsp` 包并重链 `pini-lsp`，其余包打印 `未变`（目标 ≤15 s 达成） |
| 宿主无改动（状态匹配） | 1.00 s | 未变包跳过检查、降载、发射与链接 |
| 测试 `tools/test.sh . --target lsp --filter 缓存` 首轮 | 80.74 s | 4 个测试 4 通过；整闭包装配降载发射（目标 ≤10 s 未达） |
| 同命令重复（命中测试产物缓存） | 5.84 s | 相同输入直接运行旧二进制 |
| 全仓工作区测试（上一批读数） | 2m46s 首轮 | 源码改动后未优化到 ≤60 s；未改动时命中产物缓存秒级 |

## Neovim 全链路冒烟（扩到自举仓代表文件）

- 夹具全链路 `bash tools/lsp-nvim-smoke.sh`：19 项通过（`start`、`initialized`、`encoding`、`diagnostics-clean`、`degraded-hover`、`degraded-fast`、`rebuild-index`、`hover`、`definition`、`completion`、`signature`、`symbols`、`formatting`、`rename-cursor`、`rename`、`rename-lib-untouched`、`diagnostics-push` 等）。
- 自举仓代表文件冒烟 `bash tools/lsp-nvim-self-smoke.sh`（复制自举仓到临时目录，两阶段两个 Neovim 进程）：
  - 冷阶段 33 项通过：四个代表文件打开后语法诊断干净、文档符号列出 `writeFrames`/`assemblePackages`/`defineSlot`/`intField`；未就绪降级悬停快；异步索引期间悬停与语义记号（3790 条）可响应；进度事件 7 个且出现 `begin`；回执含 12 阶段；错误样本收到 `E4-001` 语义诊断；索引后悬停/定义/补全/签名/工作区符号/装配文件悬停与定义；`prepareRename`+重命名应用 8 处编辑并改声明与调用；语法层格式化样本改写成功。本轮冷索引 135285 ms。
  - 缓存阶段 11 项通过：新进程未重建，缓存清单存在；`workspace/symbol` 206 ms 命中、定义 11.2 ms、引用 4.1 ms；语法诊断干净；不触发整轮重建。
- 插件仓 `bash scripts/smoke.sh` 全项通过，含新增配置一致性检查（`lsp/pini_lsp.lua` 与 `upstream/nvim-lspconfig/pini_lsp.lua` 逐字一致）与健康检查 `cache=true` / `cacheDir=` 提示。

## 判据逐项对照

| 目标读数 | 验收读数 | 结论 |
| --- | --- | --- |
| 打开文件到语法诊断推送 ≤100 ms | 31.8–32.1 ms | 达成 |
| 握手 ≤50 ms；打开即可编辑 | 握手 4.6–6.5 ms；降级悬停 0.2 ms；冷索引期间悬停 12.97 ms、语义记号 20.66 ms | 达成 |
| 自举仓冷启动后台全量索引 ≤30 s | 113.4–123.7 s（本次 123.7 s / 报告 122.1 s） | 未达；耗时集中在词法语法 19.2 s、填表 27.7 s、体检查 24.3 s、出现表索引 19.6 s |
| 二次启动（磁盘缓存命中）可用语义 ≤2 s | 首查询 `workspace/symbol` 159.3 ms、定义 4.9 ms、引用 3.9 ms | 达成索引类能力（与整快照逐字一致）；悬停/补全/类型仍需整快照 |
| 单文件编辑后语义诊断 ≤1 s | 非等价体编辑重建 927.6 ms / 报告 907 ms / 语义诊断推送 927.7 ms；AST 等价编辑 0.276 s | 达成（硬判据） |
| 热请求悬停/定义/补全 ≤50 ms，工作区符号 ≤200 ms | 16.05 / 15.30 / 37.50 / 50.20 ms | 达成 |
| 补全分层时延：编辑后语义补全 ≤1 s；索引或脏期间本地与语法级补全 ≤100 ms；不排队等待全量 | 脏期间补全 2.1 ms 回退、悬停 16.0 ms 读上一快照；重建后语义补全 37.5 ms；编辑起算含脏探针与额外悬停到语义补全 1028.8 ms（纯重建+补全约 965 ms） | 分层回退与重建+补全本身达成；含额外探针的整体口径略超 1 s，记接近达成并留档 |
| 增量构建与测试反馈：单文件改动产物更新 ≤15 s、单筛选测试 ≤10 s、全仓增量测试 ≤60 s（首轮除外） | 宿主单文件增量 13.38 s、无改动 1.00 s、全量并行 78.30 s；`build.sh` 跳过 0.19 s；单筛选测试首轮 80.74 s、重复 5.84 s；全仓增量测试未达 | 产物更新与跳过达成；单筛选首轮与全仓增量测试未达（首轮仍走整闭包降载发射） |
| 常驻内存 ≤500 MB，编辑后不持续上涨 | 冷索引峰值/常驻 1136.0 MB；编辑后 1146.4 MB | 未达；编辑后不持续上涨，但基线仍高 |
| tree-sitter 单文件增量解析毫秒级；413 合法语料无 ERROR；无 LSP 时高亮/折叠可用 | 语法仓与插件语料冒烟持续通过；插件 `scripts/smoke.sh` 通过 | 达成（树只作展示层） |

## 回归门禁接入

- `tools/test-gate.sh`：安装前缀标准流冒烟之后，环境有 `nvim` 时执行 `tools/lsp-nvim-smoke.sh`（容器档无 nvim 时跳过，原有判据不变）。
- `tools/lsp-acceptance-gate.sh`：独立验收门禁，顺序执行读数脚本 `--check`（九项硬判据）、夹具 Neovim 全链路、自举仓代表文件全链路；本次全过（4m32s）。
- `tools/lsp-acceptance.py --check`：握手、打开语法诊断、降级响应、热悬停/定义/补全/工作区符号、编辑后语义诊断、二次启动首查询逐项开火，任一超限非零退出；输出 JSON 落 `.build/release/lsp-acceptance.json`。
- `tools/lsp-nvim-self-smoke.sh`：自举仓代表文件冷/缓存两阶段 44 项判据，覆盖语法诊断、降级、后台进度与响应、语义能力、重命名、格式化、语义诊断推送与磁盘缓存命中。
- 插件仓：`scripts/smoke.sh` 新增 `lsp/pini_lsp.lua` 与 `upstream/nvim-lspconfig/pini_lsp.lua` 逐字比对；`tests/health_smoke.lua` 增检 `cache=true` 与 `cacheDir=`；CI 原有 diff 步保持。
- 既有包级门禁继续覆盖回归面：`lsp` 目标含协议、缓存与后台用例；`backend_llvm`、`semantics`、`module_loader`、`support`、`conformance.py`、`cli-parity.py`、`fmt-gate.py`、注释门禁、`seed-bin-check.py` 进容器 full 档。

## 文档与适配说明

- `pini-bootstrap/lsp/README.md`：补配置键表（`autoIndex`、`profile`、`cache`、`cacheDir`、`inlayHints`、`snippetSupport`、`diagnosticMode`）、进程内后台索引、`$/progress`、`$/cancelRequest`、过期舍弃、补全与只读语义回退、磁盘索引缓存布局/原子切换/校验自愈/查询范围、验证脚本表（新增自举冒烟、验收读数脚本与验收门禁）。
- `pini.nvim/README.md`：更新显式索引交互为进程内后台任务说明（主循环继续读输入、进度与取消、过期舍弃、只读回退），补「适配说明」节（默认配置、进度与取消、磁盘缓存覆盖范围与关闭方式、降级行为、上游配置副本同步要求）；`lua/pini/progress.lua` 注释同步为进度已落地口径。
- `pini.nvim/upstream/nvim-lspconfig/pini_lsp.lua`：与 `lsp/pini_lsp.lua` 逐字同步，补回 `cache` 与 `cacheDir` 缺省字段。
- 计划文档与本读数件同批更新；未达读数（冷索引 30 s、常驻 500 MB、单筛选测试首轮 10 s、全仓增量测试 60 s、非等价编辑后补全含探针口径、跨包并行与全局结构分片）继续作为残余项跟踪，不记为已达成。
