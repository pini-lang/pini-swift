# 2027-01-02 函数级 IR 与增量缓存读数

本件记录 `docs/plans/2027-01-02-function-ir-incremental-cache-plan.md` 的读数与量法。计划本体只写判据与台账，读数与量法追加在本件，不改写已有段落。

## 基线与量法

- 上轮读数见 `docs/plans/readings/2027-01-02-lsp-performance-readings.md`（同机口径：Apple M1 Max，10 核，32 GB，清缓存目录单独跑）：冷索引 42,276.5 ms、编辑后重建 673.1 ms、二次启动首个查询 267.2 ms、常驻 RSS 471.4 MB、磁盘索引缓存 89.4 MB。
- `基线` 批次以当前源码重测全套验收，并追加按函数拆账与等价基线语料清单。

## 批次读数

### 基线（2027-01-02）

工作树：`pini-bootstrap` main `620c1fc`（Pini 0.56.0），产物 `.build/release/bin/pini`、`pini-lsp`；机器与口径同上。

验收全套（`python3 tools/lsp-acceptance.py --out .build/lsp-acceptance-function-ir-baseline.json`）：

- 冷索引：墙钟 40,211.8 ms、自报 38,262 ms；units 391；symbols 23,961；峰值 RSS 498.3 MB；常驻 474.2 MB；阶段：词法语法 11,608、注册 827、类型解析 1,203、成员环境 526、填表 16,604、泛型实例 60、体检查 6,328、诊断 617、出现表 4,265、释放 1 ms。
- 编辑后重建：墙钟 617.5 ms、自报 583 ms；编辑到语义诊断 617.6 ms；阶段：装载 67、词法语法 24、注册 68、类型解析 13、成员环境 4、填表 49、泛型实例 20、体检查 35、出现表 29、释放 1 ms。
- 热请求中位：hover 1.5、definition 1.1、completion 9.55、workspace symbol 36.7、document symbol 2.8、code lens 18.1、references 3.1、rename 1.8、semantic tokens full 2.5、inlay hint 26.4、formatting 11.7 ms。
- 磁盘索引缓存：93,924,510 字节、1,139 个文件（89.57 MB）；二次启动首查询 269.0 ms（重复 37.6）、definition 6.6、references 5.7、hover 2.4 ms。
- 判据：十四项中十三项通过；「握手 ≤50 ms」读 400.1 ms，与既有读数同因（重建产物后的首轮页入），待复测确认；其余十三项通过。

等价基线语料（`pini emit . --no-stdlib --closure=<闭包>`，同机单跑）：

| 闭包 | 产物 | 字节 | sha256 | 备注 |
|---|---|---|---|---|
| driver | LLVM IR | 34,444,382 | `644ca7a98a40a66d003a245edf38984504bef36b151957024ea00b67a423d11a` | `emit-ok 17 915438` |
| driver | 转储 | 52,632,082 | `5c76db90c322d1041d47b0253940a03f3ef1f14d4b73abf32443eefda1be4d28` | `emit-ok 17 386504` |
| lsp | LLVM IR | 23,898,131 | `7e47583c61d4b5514fe68e7a6d82067e6f353fb908516fc8b582b70a7153a2e8` | `emit-ok 9 257940` |
| lsp | 转储 | 41,072,844 | `743f95c685ef5cb86d9072c2ff8c8d711456069b3b1a13b3c7afa07f2c7a728c` | `emit-ok 9 257940`；functions=2,931、nodes=233,966、types=2,285、decls=455、slots=457、errors=0 |

行为语料：`python3 tools/conformance.py` 100 例全过，差异基线 0 条（1 分 58 秒）。

按函数拆账（估算口径：以 lsp 闭包转储的逐函数节点行数占比乘对应阶段总耗时；语义层逐函数计时器未落地，长尾为估算）：

- 2,931 个函数、164 个文件；函数体节点行数 p50 39、p90 178、p99 582、max 7,175（`messageZh`、`messageEn`）；前 10 大函数合计约占阶段耗时 9.8%。
- 逐函数估算耗时：填表 p50 2.72、p90 12.42、p99 40.62、max 500.7 ms；体检查 p50 1.04、p90 4.73、p99 15.48、max 190.8 ms；出现表 p50 0.70、p90 3.19、p99 10.43、max 128.6 ms。
- 调用图（转储 call 节点按名解析，内置名未解析 37 个）：直接调用者 p50 1、p90 6、max 146；传递调用者 p50 29、p90 144、p99 384、max 890；无调用者 318 个函数。
- 可复用比例估算：单函数体改动只失效该函数段（复用 99.97%）；单函数签名改动连带传递调用者，平均复用 98.08%、中位 98.98%。

缺口：逐函数计时器未落地，逐函数耗时与长尾为估算；`基线` 判据按估算口径记部分完成。精确读数需在语义层填表、体检查、出现扫描三处加逐函数计时并接入 `tools/lsp-profile.py`。

### 函数段·自举侧（2027-01-02）

- 改动（`pini-bootstrap` 分支 `dev-agent-pini-function-ir`）：`packages/ir/src/api/segment.pini` 新增函数段模型（`IrFunctionSegment`、段窗口、声明面、`segmentsOfState`、`surfaceOfState`、`assembleSegmentModule`）；`lower.pini` 的 `LowerState` 增声明面水位与段窗口，`lowerFunctionBodyAt` 与 `lowerGivenMakerBody` 记窗口，`assembleModule` 改走「声明面 + 段集合」装配。提交 `6785a9b`（实现与用例）、`7caf9ec`（`chore(seed)` 重登：sources `b72f1566…`、pini `7fef1715…` 5,166,664 字节、pini-lsp 未变）。
- 用例：`bash tools/test.sh .` 1,284 通过、0 失败（含新增 `packages/ir/tests/segment_test.pini` 的 `段装配等价`、`段自含` 两例）；`python3 tools/conformance.py` 100/100。
- 等价语料：lsp 闭包 LLVM IR 与转储的 sha256 与 `基线` 四条里的两条逐字一致（lsp 源码未动）；driver 闭包因本次改的是编译器自身源码，摘要更新为新基线：LLVM IR 34,627,448 字节、sha256 `f5118969a546dc3f5dcb4495954ba15eec88f3bf0b0c991868db981cdd0dfe90`；转储 52,847,631 字节、sha256 `a7986e5d7bc5695a9f7a96aa05a7648b11721271c3c3aaacfd7e5166e4894e02`。
- 未合入 `main`：本主题段（`契约` 章与宿主侧函数段）待 `pini-swift` 侧落地后一并合并。

### 函数段·宿主侧与契约章（2027-01-03）

- 改动（`pini-swift` 分支 `dev-agent-pini-function-ir`）：`Sources/PiniIR/IR/IRFunctionSegment.swift` 新增 `IRFunctionSegment`、`IRModuleSurface`、`IRModule.assemble`、`IRModule.surface`、`IRModule.segments`；`IRLowerer.finishLoweredModule` 与 `AsyncStateMachine.form` 改走「声明面 + 段集合」装配；`Tests/PiniTests/IRFunctionSegmentTests.swift` 加 `段装配与原模块相等`。`docs/spec/ir-contract.md` 新增第 9 章「函数段与模块装配」。提交 `b4bd4c75`（实现与用例）、`6449dbab`（契约章）。
- 验证：`swift build -c release --disable-sandbox` 通过（61.92 秒）；`swift test -c release --filter IRFunctionSegmentTests` 1 例通过；`python3 tools/ir-contract-check.py` 通过（`anchor printer`、`anchor interp-ir` 各 88/88，契约检查 clean）；`bash tools/check-doc-links.sh` 通过（60 个引用）。
- 未完成：两仓分支均未合并未推送；宿主 `Sources/` 有改动，按 `GIT_WORKFLOW.md` 需先合宿主 `main` 再改 `seed/pin.toml` 的 `rev` 与 `seed/bin.toml` 的 `rev`、`sources`、产物摘要，并重跑生成器、全量门禁与自举三代（下一轮）。
