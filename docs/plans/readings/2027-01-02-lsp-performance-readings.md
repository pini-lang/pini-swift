# 2027-01-02 LSP 性能优化读数

本件记录 `docs/plans/2027-01-02-lsp-performance-plan.md` 的基线读数与每批读数。计划本体只写判据与台账，读数与量法追加在本件，不改写已有段落。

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
