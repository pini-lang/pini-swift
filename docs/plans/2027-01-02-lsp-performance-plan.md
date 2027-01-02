# LSP 性能优化计划（2027-01-02）

判据一句话：在协议面与响应内容逐字不变的前提下，把自举 `pini-lsp` 的冷索引、编辑后重建、常驻内存、磁盘索引缓存与新增交互查询压到已定目标值，每批以验收门禁、自举用例与 Neovim 冒烟为出口，读数记入读数件。

本件是本计划的唯一载体，只写现况与未来；读数与量法记入 `docs/plans/readings/2027-01-02-lsp-performance-readings.md`。实现落在 `pini-bootstrap` 仓的 `lsp/` 及其直接依赖包，本仓只载计划与读数。状态：待开工。

## 一、现况基线

基线读数由 `读数补齐` 以当前源码重测（`pini-bootstrap` 的 `.build/release/lsp-acceptance.json`，Pini 0.56.0，源码摘要 `f1d93959`，`lsp/src` 36 个文件、12,481 行）。机器 Apple M1 Max，10 核，32 GB。

| 面 | 读数 | 现有上限 |
|---|---|---|
| 冷索引（391 单元、23,911 符号） | 墙钟 41,893.7 ms、服务端自报 39,971 ms；峰值 RSS 483.2 MB | 无 |
| 冷索引阶段拆账 | 填表 16,159、词法语法 10,104、体检查 6,451、出现表索引 3,854、类型解析 1,133、注册 960、成员环境 635、诊断 594、泛型实例 47 ms | — |
| 编辑后重建 | 墙钟 4,277.2 ms（自报 4,234 ms）；编辑到语义诊断 4,302.3 ms；其中装载阶段占 3,673 ms | 语义诊断 ≤1,000 ms（当前不通过） |
| 热请求中位 | hover 1.1、definition 1.05、completion 9.55、workspace symbol 35.8、document symbol 2.75 ms | 50 / 50 / 50 / 200 ms |
| 交互请求中位 | code lens 184.2、references 24.0、rename 22.7、semantic tokens full 2.4、inlay hint 25.5、formatting 12.5 ms | 上限见批次 `查询索引` 的判据 |
| 索引后常驻 RSS | 459.0 MB | 无 |
| 磁盘索引缓存 | 89.32 MB、1,139 个文件；二次启动首个查询 267.2 ms | 首个查询 ≤2,000 ms |
| 握手与降级 | 握手 9.9、打开到语法诊断 15.0、降级悬停 3.2 ms | 50 / 100 / 100 ms |

代码走读已定的热点：

- `features/completion.pini` 的 `codeLensResponse` 对每个顶层声明各调一次 `targetOccurrences`，后者（`semantic/occurrences.pini`）逐条扫全工作区出现表，实测 184.2 ms。
- `features/navigation.pini` 的 `workspaceSymbolResponse` 每次线性扫全部符号表（23,911 项），实测 35.8 ms。
- 编辑后重建的装载阶段占 3,673 ms，远高于其余阶段之和；同一工作区冷索引里词法语法与填表合计占 26,263 ms。

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| 目标面 | 只改自举 `pini-lsp`（`pini-bootstrap/lsp` 及其直接依赖包的读数与性能侧改动）；`pini-swift` 的 `PiniHost/LSP` 不动 |
| 目标值（已定） | 冷索引墙钟 ≤10,000 ms；编辑后重建 ≤250 ms；索引后常驻 RSS ≤256 MB；磁盘索引缓存 ≤32 MB；新增交互请求中位 ≤50 ms |
| 既有上限 | 验收九项上限全部保留、只紧不松；新增上限只在对应批达标后并入判据表 |
| 协议面 | 不改 LSP 方法与能力声明，不改请求与响应内容：改造前后同请求响应逐字一致，由 `protocol_test` 与验收读数对照背书 |
| 等价背书 | 每批自举 `tools/test.sh` 全过（含 lsp 包用例）、`bash tools/lsp-smoke.sh` 与 `bash tools/lsp-acceptance-gate.sh` 通过 |
| 读数口径 | 冷索引取 `cold.cold_rebuild.wall_ms` 与 `reported_ms`；内存取 `after_rss_mb`（常驻）与 `peak_rss_mb`（峰值）；缓存取 `cache_after.bytes`；查询取中位；机器同口径（M1 Max，10 核，32 GB，清缓存目录单独跑） |
| 读数记录 | 每批读数追加到读数件；计划件只留现况与台账，不写过程与历史 |
| 提交纪律 | 实现在 `pini-bootstrap` 分支提交，每批单独一笔，合并按 `GIT_WORKFLOW.md`；改 `lsp/src` 或 `packages` 源码后另起 `chore(seed)` 重登 `seed/bin.toml`；本仓本件随批次落盘 |

## 三、批次与状态

每批出口：该批判据成立、上一批读数不退、自举用例与相关冒烟全绿、读数件追加本批读数。批次次序：`读数补齐` → `查询索引`、`冷索引归因`（两批互不依赖）→ `冷索引提速` → `内存缓存` → `收口归档`。

### 1. 读数补齐

- 扩 `pini-bootstrap/tools/lsp-acceptance.py`：新增交互请求读数——`textDocument/codeLens`、`textDocument/references`、`textDocument/rename`（只记读数不设上限）、`textDocument/semanticTokens/full`、`textDocument/inlayHint`、`textDocument/formatting`；目标文件取 `lsp/src/api/server.pini`，位置与文件与现有探针同口径。
- 以当前源码重测全套基线并写读数件；本批不动既有九项上限，新读数先只记录。
- 状态：已完成；刷新后「编辑后语义诊断 ≤1,000 ms」即红（4,302.3 ms），归 `冷索引提速` 收口。

### 2. 查询索引

- 给出现表建按目标的倒排索引，`targetOccurrences` 走索引不再全库扫描；`codeLensResponse` 改单趟聚合；工作区符号建有序索引，`workspaceSymbolResponse` 不再线性扫全表。
- 判据：新增交互请求中位 ≤50 ms（`rename` 除外）、`workspace symbol` 中位 ≤50 ms；同请求响应与改造前逐字一致；新增上限并入判据表且 `--check` 全过。
- 状态：已完成；code lens 184.2 → 16.6 ms，references 24.0 → 3.4 ms，rename 22.7 → 2.0 ms；新上限已并入判据表。

### 3. 冷索引归因

- 用现源码重跑画像（`tools/lsp-profile.py`、包级计时与波次串行度），把 `填表`、`体检查`、`词法语法`、`出现表索引` 四段耗时落到包、函数与循环，并量 10 核下的并行利用率；产出热点清单（阶段 → 落点 → 归因 → 预估收益 → 归属批次）入读数件。
- 判据：清单覆盖四段热点且每项带代码级落点与预估收益；本批不设性能上限。
- 状态：已完成；热点清单见读数件「冷索引归因」；装配受依赖波次串行（关键路径约 26 s）与运行时段原语调用成本约束。

### 4. 冷索引提速

- 按 `冷索引归因` 的清单逐项落地，每项单独提交并单独记读数，先取收益最大且风险最低项。
- 判据：冷索引墙钟 ≤10,000 ms、编辑后重建 ≤250 ms；新增上限并入判据表；协议响应逐字一致。
- 状态：部分完成——展开桶优化已落（编辑重建 4,277 → 1,762 ms）；冷索引 ≤10,000 ms 与编辑重建 ≤250 ms 在现有架构下未见路径，待裁定目标与手段。

### 5. 内存缓存

- 拆账索引后常驻 RSS（380.7 MB）与磁盘缓存（79.17 MB）的构成（包段分片、出现切片、诊断切片与缓存文件族），再按账收口：共享重复字符串、按需物化切片或压缩缓存布局。
- 判据：索引后常驻 RSS ≤256 MB、磁盘缓存 ≤32 MB；二次启动首个查询 ≤2,000 ms 不退化；新增上限并入判据表。
- 状态：待裁定；体积账已见读数件热点清单，改动涉及缓存格式与快照布局。

### 6. 收口归档

- 新判据全部在判据表与验收门禁内；跑 `bash tools/lsp-acceptance-gate.sh`、自举 `tools/test.sh`、`bash tools/selfhost.sh` 复核；计划件移 `docs/plans/archive/`，读数件收尾。
- 判据：门禁全绿，读数件附收尾读数。
- 状态：待开工。

## 四、不做项

- 不改 `pini-swift` 的 `PiniHost/LSP`。
- 不改编辑器侧配置（`.nvim.lua`、`pini.nvim`、`zed-pini`），收益只从服务端取。
- 不新增 LSP 方法、不改能力声明与响应格式。
- 不引入新依赖、不改构建与发布布局。
- 不为读数另起脚本：读数扩展全部在既有 `tools/lsp-acceptance.py` 内完成。
- 不把既有验收上限调松。

## 五、验证

- 每批：`pini-bootstrap` 的 `bash tools/test.sh .`（含 lsp 包 61 用例与全量 1,282 用例）、`bash tools/lsp-smoke.sh`、`bash tools/lsp-nvim-smoke.sh`、`python3 tools/fmt-gate.py`、`python3 tools/check-comment-lint.py`；验收用 `bash tools/lsp-acceptance-gate.sh`（含 `lsp-acceptance.py --check` 与 Neovim 自举仓冒烟）。
- 冷索引与自举仓冒烟为分钟级，不进默认并流门禁，按验收入口单独跑。
- 本仓：`tools/check-doc-links.sh`。
