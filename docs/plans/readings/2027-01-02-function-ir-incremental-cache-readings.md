# 2027-01-02 函数级 IR 与增量缓存读数

本件记录 `docs/plans/2027-01-02-function-ir-incremental-cache-plan.md` 的读数与量法。计划本体只写判据与台账，读数与量法追加在本件，不改写已有段落。

## 基线与量法

- 基线沿用 `docs/plans/readings/2027-01-02-lsp-performance-readings.md`（同机口径：Apple M1 Max，10 核，32 GB，清缓存目录单独跑）：冷索引 42,276.5 ms、编辑后重建 673.1 ms、二次启动首个查询 267.2 ms、常驻 RSS 471.4 MB、磁盘索引缓存 89.4 MB。
- `基线` 批次以当前源码重测全套验收，并追加按函数拆账与等价基线语料清单。

## 批次读数

待 `基线` 批次追加。
