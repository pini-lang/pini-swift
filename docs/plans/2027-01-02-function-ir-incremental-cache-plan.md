# 函数级 IR 与增量缓存计划（2027-01-02）

判据一句话：在不改语言可见行为、LSP 协议面与响应内容逐字不变的前提下，把函数抬成 IR 的契约单位与缓存单位——宿主（`pini-swift`）与自举（`pini-bootstrap`）双向落地函数段与模块装配，编译器增量构建与 `pini-lsp` 共用一套按函数键寻址的增量缓存——使冷索引压到 ≤25,000 ms、编辑后重建 ≤800 ms、交互请求中位 ≤50 ms、二次启动首个查询 ≤2,000 ms；常驻内存与磁盘索引缓存只记账。

本件是本计划的唯一载体，只写现况与未来；读数与量法记入 `docs/plans/readings/2027-01-02-function-ir-incremental-cache-readings.md`。实现落在 `pini-bootstrap` 的 `packages/ir`、`packages/backend-*`、`packages/driver`、`packages/semantics` 与 `lsp/`，以及 `pini-swift` 的 `Sources/PiniIR`、`Sources/PiniBackendLLVM`、`Sources/PiniBackendEmbedded`、`Sources/PiniBackends`、`Sources/PiniHost/Interpreter` 等 IR 生产与消费侧；契约在 `docs/spec/ir-contract.md`。状态：待开工。

## 一、现况

### 1.1 语言与编译链（与函数级相关的部分）

- Pini 是静态类型、行敏感、缩进敏感、组合式的系统编程语言；ARC 管理引用类型，结构化并发（`async`/`await`/`wait`/`detach`），有限元编程（类型是编译期值、`unroll`、成员名表），C FFI；单层 IR 服务全部后端；无继承、无全局可变状态。
- 自举编译链：按包规划（`package`）→ 按单元（文件）装载解析（`module-loader`、`syntax`）→ 语义层（`semantics`：注册、类型解析、成员环境、编译期展开、`fillExprTypes`（表达式类型填表）、泛型实例、体检查）→ IR 降载（`ir`：`lowerDeclarations` 建全图声明面，`lowerBodies` 为给定单元与实例补函数体）→ 后端（`backend-llvm`、`backend-c`、`backend-eval`、`backend-dump`、`backend-json`）。
- 两侧的 IR 形态不对称：自举 `IrModule` 由模块级共享池（类型池、节点池、文本池、声明表、槽表）加 `IrFunction` 的下标引用组成，函数体是节点池下标序列；宿主 `IRFunction` 自带函数体树与值类型 `IRType`，模块级只放声明面与函数表。两侧共用同一份节点语义契约（`docs/spec/ir-contract.md`），一致性由执行对拍与语料门禁背书。
- 现成的按函数接触点：表达式类型推导的名字表出函数即弃（`expr_infer`）、体检查逐函数、`fillExprTypes` 在单元内逐函数走、闭包编号已内容寻址（`closureContentId` 按单元路径与源偏移散列，切段与全量降载同名）；但语义缓存、降载与增量判定的单位停在单元或包一级。
- 现有缓存粒度：编译器是包级——`build_key` 包输入键、接口快照、`切段降载`（干净包只留声明面）；LSP 是单元级——增量展开按单元文本摘要与环境贡献跳过未改单元，磁盘缓存存单元文本与出现、包载荷与目标桶。

### 1.2 读数基线

引自 `docs/plans/readings/2027-01-02-lsp-performance-readings.md`（同机口径：Apple M1 Max，10 核，32 GB，清缓存目录单独跑）：

| 面 | 读数 | 目标 |
|---|---|---|
| 冷索引（391 单元、23,911 符号） | 42,276.5 ms | ≤25,000 ms（未达） |
| 编辑后重建 | 673.1 ms（编辑到语义诊断 673.2 ms） | ≤800 ms（达） |
| 热请求中位 | hover 1.7、definition 1.2、completion 10.05、workspace symbol 36.4、document symbol 2.9 ms | ≤50 ms（达） |
| 交互请求中位 | code lens 17.3、references 3.1、rename 2.8、semantic tokens full 2.7、inlay hint 27.2、formatting 12.7 ms | ≤50 ms（rename 只记读数） |
| 二次启动首个查询 | 267.2 ms | ≤2,000 ms（达） |
| 常驻 RSS / 磁盘索引缓存 | 471.4 MB（峰值 491.5 MB）/ 89.4 MB | 只记账 |

### 1.3 缺口归因

- 冷索引缺约 17.3 s。归因是包依赖波次串行承担关键路径（约 26 s）与运行时段原语调用开销（数组取、句柄 retain/release、malloc）；填表合计约 16 s、词法语法约 10.1 s、体检查约 6.5 s、出现表约 3.9 s。
- 缓存粒度停在单元/包：改一个文件任意一处，该单元重展开、该包重降载；包载荷 53.96 MB 占磁盘缓存约六成。
- 首次冷索引没有缓存可命中：函数级缓存能缩短的是二次启动与编辑后重建；冷索引要达标必须靠函数级调度与流水。

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| 目标面 | `pini-swift` 的 IR 生产与消费侧（`PiniIR`、`PiniBackendLLVM`、`PiniBackendEmbedded`、`PiniBackends`、`PiniHost/Interpreter`）与 `docs/spec/ir-contract.md`；`pini-bootstrap` 的 `ir`、`backend-*`、`driver`、`semantics` 与 `lsp/` |
| 目标值 | 冷索引 ≤25,000 ms；编辑后重建 ≤800 ms（语义诊断 ≤1,000 ms 保留）；交互请求中位 ≤50 ms；二次启动首个查询 ≤2,000 ms；常驻 RSS 与磁盘索引缓存只记账、不设上限 |
| 契约落点 | 函数段与模块装配写进 `docs/spec/ir-contract.md`（IR 语义契约）；不改 `docs/spec/pini-reference.md` 的语言面语义 |
| 可见行为 | 语言可见行为、LSP 方法、能力声明、请求与响应内容不变；宿主与自举对同一输入的 IR 产物（转储文本、发射产物、运行结果）逐字或逐行为等价 |
| 等价背书 | 每批：`pini-bootstrap` 的 `bash tools/test.sh .`、`python3 tools/conformance.py`、`bash tools/lsp-smoke.sh`、`bash tools/lsp-acceptance-gate.sh`；`pini-swift` 的 `swift test` 相关目标与 `python3 tools/ir-parity-probe.py`；换宿主按 `GIT_WORKFLOW.md` 的步骤 |
| 读数口径 | 与基线同机同法；读数只追加读数件，计划件只留现况与台账 |
| 既有上限 | 验收判据表既有十四项只紧不松 |
| 提交纪律 | 判据（本仓）与实现（`pini-bootstrap`）同轮提交；动宿主 `Sources/` 或 `Package.swift` 的批次先合宿主 main，再按换宿主步骤重登 `seed/pin.toml` 与 `seed/bin.toml` 并单独一笔 `chore(seed)` |

## 三、目标形态

### 3.1 函数段

- 函数段是 IR 的契约单位：一个函数连同它的函数头（符号名、形参、返回类型、标志、源位置、闭包编号与捕获表、异步帧槽表与续跑表）、函数体、体内产生的闭包段、所引用的文本与类型、槽与声明引用及函数级缺口，组成一段自含的 IR 切片。段内坐标由各实现自定（自举侧池下标、宿主侧值树）；段与段之间不共享下标，跨段引用只用符号名与类型键。
- 声明面留在模块级：类型与成员声明、槽位布局、常量枚举、外部函数与外部数据、C 导出面随工作区输入整张重建，不进函数段，不参与段缓存。
- 段键：`键 = 摘要(键格式版本 ‖ IR 契约版本 ‖ 编译器身份 ‖ 函数签名与声明头 ‖ 函数源文本 ‖ 环境面摘要)`；环境面摘要覆盖本段用到的外部符号声明、类型声明、泛型实例、宏常量、C 外部声明与 profile、标准库开关。编译器与 LSP 共用这一份键定义，生成落在 `pini-bootstrap` 的 `package` 与 `ir` 两包。判据由用例钉住：改函数 A 的体，只有 A 的键变；改函数 A 的签名，引用 A 的函数键随之变；改无关函数或无关包，其余键不变。

### 3.2 模块装配与等价不变量

- 模块 = 声明面 + 按确定次序排好的函数段集合。装配器把各段的段内坐标重基到模块坐标（自举侧做池内去重与下标分配，宿主侧按值合并）；装配次序沿用现行函数表次序——声明面登记的顶层函数在前，补体产出的闭包与实例函数按产出序追加。
- 等价不变量：同一输入下，装配后模块的转储文本、LLVM IR 与运行结果与现行产物逐字节或逐行为一致。这是过渡期的头号门禁，任一条不等价即停止推进并回退该批。

### 3.3 缓存与 LSP 适配

- 段缓存：函数段按键序列化入盘（构建目录内按 profile 与构建身份隔离）；编译器增量构建命中即装配，未命中才降载，`切段降载` 从按包细到按函数。键格式、编译器身份或契约版本变化即整份弃用，与 `build_key` 同规。
- 语义段：LSP 的语义产物（填表结果、逐函数局部名表、体检查诊断、出现、成员解析结果）按同一套函数键入盘并在进程内跨刷新复用；增量展开、填表、体检查、出现扫描的跳过判据从单元摘要与环境贡献细到函数键；磁盘缓存项目从单元与包切片转向函数切片，校验以段为单位（改动函数剔段，其余段仍可用）。
- 冷索引：不依赖缓存命中。引入函数级就绪表——下游函数只等它引用的上游函数签名键就绪即开工，与上游函数体检查解耦——把包波次串行展开成流水；是否全量落地按探针读数决定。

## 四、批次与状态

每批出口：该批判据成立、上一批读数不退、相关门禁全绿、读数件追加本批读数。批次次序：`基线` → `契约` → `函数段` → `段缓存` → `语义段` → `冷索引` → `收口`。

### 基线

- 以当前源码重测验收全套；按函数拆账：逐函数填表、体检查、出现扫描耗时与长尾，改一个函数时受影响函数集合，可复用比例估算；整理等价基线语料（自举仓代表文件与语料集的 IR 转储、LLVM IR 与运行结果），作后续逐字节对照。
- 判据：读数与语料清单入读数件；不改生产代码语义。
- 待补（逐函数计时器）：填表在 `walkInferFunction` 记起止（结论按函数归账，名字与偏移由声明取）；体检查按 `checkUnitExprsGated` 的表达式循环按函数体区间归账；出现扫描按单元扫描归账；三处读数经 LSP 画像进 `tools/lsp-profile.py`。新增画像字段时核对是否进包状态载荷（`segment_store`），进了就同步载荷格式与版本。
- 状态：部分完成——验收全套、等价基线语料与按函数拆账（节点占比估算口径）已入读数件；语义层逐函数计时器未落地，精确逐函数耗时待补。

### 契约

- `docs/spec/ir-contract.md` 增「函数段与模块装配」章：函数段字段、段内坐标与段间引用规则、函数键口径、装配次序与等价不变量；逐条给核验方（转储对照、对拍探针、用例）。
- 判据：契约章覆盖函数段全部字段且每条有核验方；`tools/check-doc-links.sh` 与 `python3 tools/ir-contract-check.py` 通过。
- 状态：已完成（2027-01-03）——`docs/spec/ir-contract.md` 第 9 章「函数段与模块装配」落地，与双端实现同支提交；`ir-contract-check` 通过（锚点覆盖 88/88）。

### 函数段

- 双端实现函数段产出与模块装配：自举侧把 `lower` 拆成段产出与装配两段，宿主侧 `IRLowerer` 同构；后端、发射器与校验器只读装配后的模块，接口不变。
- 自举侧落点：`packages/ir/src/api/segment.pini` 定义 `IrFunctionSegment`（函数头、函数体、拥有的闭包、段内节点、文本、类型表、函数级缺口，全部段内局部坐标）；`LowerState` 记声明阶段结束处的类型池、函数表与错误表水位，`lowerFunctionBodyAt` 与 `lowerGivenMakerBody` 两处补体入口记段；`assembleModule` 改为「声明面 + 段集合」装配。
- 段内坐标：节点下标、位置条目 `IrPosition.node`、函数各类型下标（形参、返回、捕获、帧槽）与类型条目的 `kids/ret` 一律改段内局部下标；文本改段内文本表下标；`IrTypeEntry.uses` 是否含类型下标待核，核实前按原值携带。
- 闭包归属：闭包字面量节点的 `intValue` 是闭包编号、`text` 是闭包名；段的闭包集合由函数体（含闭包体）的闭包字面量编号递归派生，嵌套闭包并入所属段。
- 声明面与段：外部函数、外部数据与 C 导出面归声明面，跨段引用只按符号名；函数级缺口按 `owner` 归属到段，装配按「声明面错误在前、段错误按段序」还原；壳函数按声明阶段次序在前，闭包按所属段产出序追加；类型按原首现序重驻留，段内类型表按原模块下标升序排列。
- 判据：`基线` 的等价语料逐字节一致；`pini-swift` 的 `swift test`、`pini-bootstrap` 的 `bash tools/test.sh .`、`python3 tools/conformance.py`、`python3 tools/ir-parity-probe.py` 全过；另加段集合装配回模块与原件逐字段相等的用例。
- 状态：实现完成，待合并与换种子——自举侧 `packages/ir/src/api/segment.pini`、`lower.pini` 记段窗口并改装配入口、`segment_test` 两例（`pini-bootstrap` 分支 `dev-agent-pini-function-ir` 提交 `6785a9b`、`7caf9ec`）；宿主侧 `Sources/PiniIR/IR/IRFunctionSegment.swift`、`IRLowerer` 与 `AsyncStateMachine` 改走「声明面 + 段集合」装配、`IRFunctionSegmentTests`（`pini-swift` 分支 `dev-agent-pini-function-ir` 提交 `b4bd4c75`）。自举侧全量 1,284 用例与对照 100/100 通过、lsp 闭包等价语料摘要与基线一致；宿主 `swift build -c release` 与新增用例通过。待办：两仓合并与推送、按换宿主步骤重钉种子与自举侧重测。

### 段缓存

- 函数键入盘与复用落地到编译器增量构建：回执给出段命中数与被降载段数；`切段降载` 细到函数；乘键与失效规则按 3.1 与 3.3。
- 判据：改一函数只重降该段（用例钉住命中与重降载计数）；`.ll` 产物与全量构建逐字节一致；全量构建耗时读数不退化。
- 状态：待办。

### 语义段

- LSP 语义层函数化：增量展开、填表、体检查、出现扫描按函数键跳过与复用；磁盘缓存换函数切片布局；读数加入逐函数命中与被重算数。
- 判据：LSP 响应与改造前逐字一致（`protocol_test` 与验收读数对照背书）；编辑后重建 ≤800 ms、二次启动首个查询 ≤2,000 ms 不退化；命中读数入读数件。
- 状态：待办。

### 冷索引

- 先以探针量 10 核下函数级就绪表与流水的收益及运行时段争用；有收益再落调度，无收益留读数与归因。
- 判据：冷索引墙钟 ≤25,000 ms；未达则按读数把缺口与可行路径留档，交下轮裁定。
- 状态：待办。

### 收口

- 新判据进验收判据表与门禁脚本；跑 `bash tools/lsp-acceptance-gate.sh`、`bash tools/selfhost.sh` 与宿主全量；计划件移 `docs/plans/archive/`，读数件收尾。
- 判据：门禁全绿，读数件附收尾读数。
- 状态：待办。

## 五、不做项

- 不改语言参考（`docs/spec/pini-reference.md`）与语法、诊断码、语言可见行为。
- 不新增或更改 LSP 方法、能力声明与响应格式。
- 不改编辑器侧配置（`.nvim.lua`、`pini.nvim`、`zed-pini`）。
- 不调松既有验收上限；不为读数另起脚本，读数扩展落在既有 `tools/lsp-acceptance.py` 与 `tools/lsp-profile.py`。
- 不引入新依赖，不改发布布局与安装前缀。
- 不为编译器与 LSP 各立一套函数键或缓存口径。

## 六、验证

- 每批：`pini-bootstrap` 的 `bash tools/test.sh .`、`python3 tools/conformance.py`、`bash tools/lsp-smoke.sh`、`bash tools/lsp-nvim-smoke.sh`、`python3 tools/fmt-gate.py`、`python3 tools/check-comment-lint.py`；涉及宿主时另跑 `swift test` 相关目标（`PiniIR`、后端与解释器测试）。
- 冷索引与自举仓冒烟为分钟级，按 `bash tools/lsp-acceptance-gate.sh` 单独跑。
- 本仓：`bash tools/check-doc-links.sh`。
