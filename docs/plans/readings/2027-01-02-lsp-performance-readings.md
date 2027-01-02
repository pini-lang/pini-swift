# 2027-01-02 LSP 性能优化读数

本件记录 `docs/plans/archive/2027-01-02-lsp-performance-plan.md` 的基线读数与每批读数。计划本体只写判据与台账，读数与量法追加在本件，不改写已有段落。

## 基线（2027-01-02 记，数据源为 2026-12-23 工件）

- 工作树：`pini-bootstrap` 的 `dev-agent-pini-doc-comments`（HEAD `8390a3a`），`lsp/src` 36 个文件、12,481 行；Pini 0.56.0。
- 工件：`.build/release/lsp-acceptance.json`，源码摘要 `6e618c04`；当前源码摘要 `f1d93959`，两者不一致，本基线仅作参照，由 `读数补齐` 重测刷新。
- 机器：Apple M1 Max，10 核，32 GB；缓存目录由脚本新建空目录。

| 面 | 读数 |
|---|---|
| 冷索引 | 墙钟 29,061.6 ms；自报 27,669 ms；units 350；symbols 21,938；peak RSS 408.5 MB；after RSS 380.7 MB |
| 冷索引阶段 | 装载 0、词法语法 5,512、旁路记号 0、注册 576、类型解析 759、成员环境 417、填表 10,905、泛型实例 34、体检查 5,526、诊断 439、出现表索引 3,874、释放 0 ms |
| 热请求中位 | hover 0.75、definition 0.6、completion 7.5（47 项）、workspace symbol 29.4、document symbol 2.2 ms |
| 编辑后重建 | didChange 语法诊断 9.7 ms；重建墙钟 435.5 ms、自报 423 ms；编辑到语义诊断 453.9 ms；peak RSS 381.1 MB |
| 编辑后重建阶段 | 装载 47、词法语法 21、注册 53、类型解析 10、成员环境 3、填表 32、泛型实例 16、体检查 20、诊断 2、出现表索引 19、释放 1 ms |
| 磁盘缓存 | 83,013,682 字节、1,057 个文件、1 份清单、1 代；二次启动首查询 120.8 ms（重复查询 28.3）、definition 4.2 ms、references 3.6 ms |
| 握手与降级 | initialize 4.0 ms；didOpen 到语法诊断 9.6 ms；降级悬停 1.8 ms |

### 量法

- `python3 tools/lsp-acceptance.py --out <json>`：清缓存目录新建，依次跑冷会话、热请求、编辑重建与磁盘缓存二次启动四段；判据由 `--check` 读同一 JSON 的判据表。
- 冷索引墙钟取 `cold.cold_rebuild.wall_ms`，服务端自报取 `reported_ms`，阶段取 `stages`；内存取 `peak_rss_mb` 与 `after_rss_mb`；缓存取 `cache_after.bytes` 与 `files`；查询取 `hot.*.median_ms`。
- 机器口径：Apple M1 Max，10 核，32 GB；同轮读数不与其他重任务并行跑。

## 批次读数

待 `读数补齐` 追加。

## 读数补齐（2027-01-02）

- 脚本：`tools/lsp-acceptance.py` 新增交互请求探针 `code_lens`、`references`、`rename`、`semantic_tokens_full`、`inlay_hint`、`formatting`，只记读数，既有九项上限未动。
- 工作树：`pini-bootstrap` 分支 `dev-agent-pini-lsp-perf`（自 `main` `7d35255` 切出），Pini 0.56.0，源码摘要 `f1d93959`；机器同基线。
- 冷索引：墙钟 41,893.7 ms；自报 39,971 ms；units 391；symbols 23,911；peak RSS 483.2 MB；after RSS 459.0 MB。
- 冷索引阶段：词法语法 10,104、注册 960、类型解析 1,133、成员环境 635、填表 16,159、泛型实例 47、体检查 6,451、诊断 594、出现表索引 3,854、释放 1 ms。
- 热请求中位：hover 1.1、definition 1.05、completion 9.55（47 项）、workspace symbol 35.8、document symbol 2.75、code lens 184.2（8 项）、references 24.0（8 处）、rename 22.7（1 文件）、semantic tokens full 2.4（754 记号）、inlay hint 25.5（68 项）、formatting 12.5（0 编辑）ms。
- 编辑后重建：didChange 语法 11.0 ms；重建墙钟 4,277.2 ms、自报 4,234 ms；编辑到语义诊断 4,302.3 ms；peak RSS 458.9 MB；after RSS 452.0 MB；阶段：装载 3,673、词法语法 24、注册 71、类型解析 13、成员环境 4、填表 46、泛型实例 22、体检查 76、诊断 2、出现表 40、释放 2 ms。
- 磁盘缓存：93,659,951 字节、1,139 个文件（89.32 MB）；二次启动首查询 267.2 ms（重复 34.3）、definition 6.1、references 6.3、hover 2.4 ms。
- 握手与降级：initialize 9.9 ms；didOpen 到语法诊断 15.0 ms；降级悬停 3.2 ms。
- 判据：既有九项中「编辑后语义诊断 ≤1,000 ms」实得 4,302.3 ms 不通过，其余八项通过；新读数的上限待 `查询索引` 与 `冷索引提速` 达标后并入判据表。

## 查询索引（2027-01-02）

- 改动：`lsp` 出现表新增目标分桶索引——256 桶计数排序，位置表按出现行序存包/单元/行三列下标，首次目标查询时现建；`targetOccurrences` 与新 `targetOccurrenceCount` 走桶内比对不再全库扫描；`codeLensResponse` 的声明符号改单次 `occUnitDeclRefs` 扫描加计数查询。
- 读数（同机）：code lens 184.2 → 16.6；references 24.0 → 3.4；rename 22.7 → 2.0；workspace symbol 36.3；inlay hint 25.1；formatting 11.3；semantic tokens full 2.3；hover 1.3；definition 1.0；completion 9.2；document symbol 2.75 ms。
- 冷索引 41,241.6 ms；after RSS 465.5 MB；磁盘缓存 89.37 MB；编辑后重建 4,211.0 ms。
- 判据：新增五项交互上限（code lens / references / semantic tokens / inlay hint / formatting 各 ≤50 ms）并入判据表，workspace symbol 上限 200 → 50 ms；本轮 `握手 ≤50 ms` 实得 337.9 ms（重建产物后首跑，待复测）、`编辑后语义诊断 ≤1,000 ms` 实得 4,211.1 ms 未过（归 `冷索引提速`）。
- 提交：`pini-bootstrap` `4ab48c3`（读数补齐脚本）、`45e1be5`（索引实现与判据表）。

## 冷索引归因（2027-01-02）

- 画像：`tools/lsp-profile.py --rebuilds 1` 读数墙钟 43,908.7 ms（自报 41,782 ms），units 391、symbols 23,931、峰值 RSS 491.2 MB。
- 包级读数（总耗 / 注册 / 类型解析 / 填表 / 泛型 / 体检查 / 出现表，ms）：semantics 8,503 / 436 / 215 / 5,191 / 13 / 1,456 / 1,192；driver 6,150 / 54 / 477 / 3,315 / 5 / 1,618 / 681；lsp 5,704 / 81 / 242 / 3,142 / 6 / 1,559 / 674；ir 3,019 / 58 / 108 / 1,826 / 3 / 621 / 403；backend_llvm 2,996 / 35 / 103 / 1,941 / 4 / 555 / 358；backend_eval 1,896；syntax 1,714；module_loader 504；package 448；diagnostics 264；backend_dump 170；support 149；unicode 111；backend_c 110；backend_json 100；testkit 55；余下四包合计 106。
- 依赖波次：0 hostproc / runtime_api / support；1 diagnostics / unicode；2 syntax；3 package；4 module_loader；5 semantics；6 ir / lsp；7 backend_kit / testkit；8 backend_c / backend_dump / backend_eval / backend_json / backend_llvm；9 backend_eval_probe / driver。各波次最慢包合计约 26.3 s，与装配段墙钟 37 s 同量级，说明并行收益被波次串行截断。
- 采样（`sample`，四个窗口覆盖冷索引）：自耗时居前的是运行时段原语 `pini_array_get`、`pini_nominal_alloc/release`、`swift_retain/release`、`malloc/free`、`pini_array_len`、`pini_fast_alloc`；Pini 侧只零星露出 `collectUnitChecks`、`runWaveExact*`、`decodeRange`、`cachedKey`、`compareKeys` 等。
- 展开桶优化（提交 `26af1f7`）：`knownTypes` 与 `tplNames` 由线性扫改为 256 桶表；编辑重建 4,277.2 → 1,762.5 ms（装载 3,673 → 1,210 ms），冷索引 41,241.6 → 42,414.3 ms（噪声内未降）。
- `-O2` 链接试验（一次性，产物置 `/tmp`、未落仓）：同份 IR 重链 `pini-lsp`，冷索引 42,414.3 → 36,560.0 ms、编辑重建 1,762.5 → 1,580.1 ms、各交互请求降 10–20%；收益有限，说明耗时在运行时段调用而非发射码。
- 现象：重建产物后的首轮验收 `握手` 读数 334–384 ms，复跑回落 10 ms 级；未改代码时归为首次启动产物页入，不计作代码缺陷。

### 热点清单

| 阶段 | 落点 | 归因 | 预估收益 |
|---|---|---|---|
| 装配（填表 18,639、体检查 7,031、出现表 4,368 ms） | `parallelrun.pini` 的 `runWaveExactN` 波次调度、`parallel.pini` 的 `包段计算` 与 `collectUnitChecks`、`semantics` 的 `fillExprTypes` 与 `assembleIndependentBare` | 依赖波次串行（关键路径约 26 s）；每包体检查与出现扫描固定四分片；节点成本在运行时段原语调用 | 波次流水（依赖接口就绪即放行下游）理论上限约 17–20 s；分片加深不足 2 倍 |
| 词法语法（CPU 合计 10,225 ms，墙钟约 2.3 s） | `module-loader/src/api/load.pini` 的 `loadFilesParallelEight` | 固定八路并行，10 核留一核空闲；成本在每文件 AST 构建 | 不足 10% |
| 展开（编辑重建装载段 1,210 ms） | `semantics/src/api/expansion.pini` 的 `elaborateFunction`、`elabExpr`、`spanText`，`expansionstmt.pini` 的 `runWorkspace` | 每次刷新对全部 391 个单元的全部函数体重跑展开；每个标识符做逐字符拼接与线性名表查找 | 未改单元跳过展开可到百毫秒级，需携带上轮环境表与单元摘要 |
| 运行时段原语（全局） | 种子宿主的 `libPiniRuntime.dylib`：数组取/长/追加、句柄 retain/release、malloc | 自举代码每个数组访问与结构体拷贝经 C ABI 进运行时，调用与 ARC 成本占采样大头；`-O2` 仅收回 15% | 需运行时段与调用约定层改造，本轮不可达 |
| 磁盘缓存 89.4 MB 与常驻 RSS 465 MB | `diskcache.pini` 文本行格式、`workspace.pini` 包段分片与出现/诊断切片 | 缓存为文本行；常驻为分段快照与多份切片并存 | 压缩格式与切片收口可降体积，工程量中上 |

## 冷索引提速与增量展开（2027-01-02，分阶段收口口径）

- 分阶段口径（已裁定）：维持响应等价；冷索引阶段目标 ≤25,000 ms、编辑后重建 ≤800 ms；内存与缓存本轮只记账。
- 增量展开（`pini-bootstrap` 提交 `e79f4d2`）：`ElabEnv` 携带已知类型、成员表、模板登记与逐单元文本摘要、环境贡献和单元诊断；`elaborateWorkspaceReuse` 在环境贡献不变时跳过未改单元，改动单元照常展开并沿用上轮单元诊断；单位置环境贡献为顶层类型名与成员名、用例名、模板声明体摘要，模板单元改动或单元集增删退全量。
- 读数（复测稳定轮）：编辑重建 1,762.5 → 673.1 ms（装载 1,210 → 119 ms）；编辑后语义诊断 4,302.3 → 673.2 ms；既有判据「编辑后语义诊断 ≤1,000 ms」转绿，本轮全部判据通过。冷索引 42,276.5 ms 未降。
- 热请求（同轮）：hover 1.7、definition 1.2、completion 10.05、workspace symbol 36.4、document symbol 2.9、code lens 17.3、references 3.1、rename 2.8、semantic tokens full 2.7、inlay hint 27.2、formatting 12.7 ms。
- 八分片试验（回退未落仓）：`collectUnitChecks` 最大分片 4 → 8、槽表 32 → 64；冷索引 42,414 → 42,134 ms、体检查 6,843 → 7,088、出现表 4,271 → 4,339 ms，无收益，已回退。
- 并行受限补充：实测与采样指向运行时段在共享数组上的引用计数争用，加深分片与加并发不省时间。
- 未达项：冷索引 42,276.5 ms 距 ≤25,000 ms 差约 17.3 s；可达手段为波次流水（依赖接口就绪即放行下游）与运行时段调用改造，按裁定另立专项。
- 读数波动：高负载轮（连续重建产物后热机）code lens 24.1、inlay hint 54.5、workspace symbol 51.9 ms 越过 50 ms 上限，复测回落 17.3 / 27.2 / 36.4；判据阈值未动，另记负载敏感性。

## 内存与缓存记账（2027-01-02）

- 常驻 RSS 471.4 MB、峰值 491.5 MB（冷索引后）。
- 磁盘缓存 89.4 MB / 1,139 个文件，构成：`p-` 包载荷 60 个文件 53.96 MB（含 `p-*.sem`、`p-*.aux`）、`b-` 目标桶出现文件 256 个 14.79 MB、`u-` 单元出现切片 391 个 13.62 MB、`t-` 单元文本 391 个 6.24 MB、`m-` 清单 1 个 0.96 MB、`s-` 与 `d-` 各 20 个（合计不足 0.01 MB）。
- 账目：磁盘缓存最大头是包载荷（占 60%）；常驻内存在包级画像里 residentBytes 合计约 70 MB，其余为快照复制、单元/环境表与运行期缓冲；本轮按裁定只记账不设上限。

## 冷索引专项探查（2027-01-02，本轮开工前段）

- 口径复测（与验收脚本分离的最小驱动，`pini-lsp` 单进程冷索引，无打开文档）：
  - 缓存开：墙钟 37,730.2 ms（自报 35,807 ms），阶段：填表 16,078、词法语法 10,074、体检查 6,443、出现表索引 4,019、类型解析 1,163、注册 812、诊断 664、成员环境 606、泛型实例 44 ms。
  - 缓存关：墙钟 36,138.3 ms（自报 36,112 ms），阶段同量级；缓存写盘与载荷落盘合计约 1.6 s，不是冷索引墙钟的主缺口。
- 验收脚本口径（打开文档 + 剖面探测）复测冷索引 42,276.5 ms，与最小驱动 37.7 s 的差约 4.5 s，归打开文档覆盖与探针开销。
- 采样复核（四个窗口）：Pini 侧露出频率最高的是 `compareKeys`、`decodeRange`、`cachedKey`、`sameKey`、`symbolDecl`、`escapeFieldText`、`findLocalEntryInRows`、`intText`、`srStageText` 与 `shaSchedule`；底层仍是运行时段数组取/长、句柄 retain/release 与 malloc。
- 归因细化：装配链上的大头仍是每包 `fillExprTypes`（合计 16 s，包波次串行承担）；另外包段载荷文本序列化（`srBuildPayload` 与 `srStageText`）发生在各包工作线程尾部，不计入阶段计时表，属于关键路径上的未分账成本。
- 本轮未新增代码改动：在上述成本结构下，单点微优化（字符表、查表结构、分片数）估算收益均不足 2 s，距 ≤25,000 ms 缺口约 17 s 需波次流水或运行时段层面改造。

## 收口（2027-01-02）

- 验收门禁 `bash tools/lsp-acceptance-gate.sh` 全绿：读数硬判据通过；Neovim 夹具全链路冒烟通过；Neovim 自举仓代表文件全链路冒烟通过（冷阶段索引 45,831 ms；缓存轮 symbol 83 ms、definition 11.1 ms、references 5.8 ms）。
- 自举仓冒烟夹具沿旧路径 `packages/semantics/src/api/assembly.pini` 判 `assemblePackages` 符号，该函数在 `d3fa1cf` 拆分后已在 `assemblybuild.pini`；修正夹具路径与定义断言（提交 `b292027`）后通过。
- 种子重登：`seed/bin.toml` 源码摘要 `303f76a1`，`pini` sha256 `95660cdb`、5,148,360 字节，`pini-lsp` sha256 `eec406d7`、3,651,160 字节（提交 `09c729d`）。
- 计划件归档为 `docs/plans/archive/2027-01-02-lsp-performance-plan.md`；冷索引 42,276.5 ms 未达 ≤25,000 ms 记作已知缺口随件留档。
