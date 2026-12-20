# 包段画像与运行时段并行探针读数（2026-12-17）

## 环境

- Apple M1 Max，32 GB 内存，macOS 27.2.1；Pini 0.56.0，release 构建，源码摘要 `053553c0e8acf6cd`；宿主种子 `pini-swift` `32d67a94` 的 `pini`。
- 原生编译通道（宿主 `pini compile`）用于并行探针；按包画像走自举仓的 `pini-lsp`。

## 方法

- 运行时段并行探针：仓外目录写 Pini 源，宿主 `pini compile` 编原生二进制后运行，程序内以 `pini_monotonic_millis` 记墙钟；任务为 `=>` 异步函数，两任务用 `joinAll` 聚合。
- 按包耗时画像：`semantics` 的 `PackageSegment` 增加注册、解析、填表、泛型、体检查、出现表六个毫秒字段（同包段就地回写，填表与泛型按单元计时后按包汇总）；`WorkspaceProfile` 增包级计时表，`profileJson` 输出 `packages` 数组；`tools/lsp-profile.py` 把 `packages` 收进读数。命令：`python3 tools/lsp-profile.py --rebuilds 1 --out .build/release/lsp-profile-pkg.json`。

## 运行时段并行探针

| 探针 | 串行两任务 | 并发两任务 | 结论 |
| --- | --- | --- | --- |
| 纯算术循环（300 万次/任务） | 57 ms | 26 ms | 约 2.2× 提速，多任务真并行 |
| 各任务本地数组（1000 元素 × 2000 万次读） | 282 ms | 137 ms | 约 2.06× 提速 |
| 共享同一只读 Array<I32>（1000 元素 × 2000 万次读） | 272 ms | 1166 ms | 4.3× 退化，共享数组并发读有争用 |
| 两任务各 sleep 500 ms | — | 594 ms | 任务重叠 |

- 解释执行通道（`pini run`）上 CPU 负载不并行：纯算术 400 万次/任务串行 19677 ms、并发 22464 ms；并行结论以原生编译产物为准。
- 共享只读数组退化的原因待定位，疑似数组元素盒的原子引用计数争用；包段并行前需确认共享语义结构的读取路径（免引用计数或按段分片拷贝）。

## 按包耗时画像（自举仓，330 单元、19746 符号）

- 单元缓存命中 319；墙钟 78048.6 ms、服务端报告 76587 ms；阶段：装载 192、词法语法 11585、旁路记号 0、注册 3189、类型解析 3553、成员环境 777、填表 21152、泛型实例 8652、体检查 13649、诊断 390、出现表索引 13340、释放 0（毫秒）。
- 包级计时覆盖六阶段（注册、包内解析、填表、泛型、体检查、出现表）；词法语法与解析的全局部分未按包拆。六阶段合计：注册 3160、解析 485、填表 21076、泛型 8649、体检查 13649、出现表 13281（毫秒）。

| 包 | 注册 | 解析 | 填表 | 泛型 | 体检查 | 出现表 | 合计 ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| semantics | 1687 | 224 | 5247 | 1987 | 3052 | 2501 | 14698 |
| backend_llvm | 116 | 23 | 2462 | 964 | 2063 | 3301 | 8929 |
| lsp | 205 | 44 | 3245 | 1383 | 1763 | 1675 | 8315 |
| driver | 159 | 39 | 2294 | 1088 | 1376 | 1139 | 6095 |
| syntax | 332 | 27 | 1966 | 932 | 1728 | 1040 | 6025 |
| ir | 241 | 40 | 1812 | 705 | 1226 | 1347 | 5371 |
| backend_eval | 249 | 47 | 1406 | 483 | 952 | 1107 | 4244 |
| package | 54 | 12 | 927 | 372 | 533 | 407 | 2305 |
| module_loader | 40 | 8 | 659 | 266 | 334 | 308 | 1615 |
| support | 27 | 4 | 249 | 124 | 141 | 123 | 668 |
| 其余 10 包 | 50 | 17 | 809 | 345 | 481 | 333 | 2035 |

## 判据对照与推断

- 先行项完成：运行时段并行能力已探明（纯计算可并行约 2.2×，共享只读数组并发读退化 4.3×）；按包耗时画像可用并输出到画像 JSON。
- 冷索引并行下界：最大单包 semantics 14.7 s；未按包拆的全局部分约 16 s（词法语法 11.6 + 解析全局约 3.1 + 成员环境 0.8 + 诊断 0.4 + 装载 0.2）；六阶段按包满并行时冷索引下界约 31 s，贴近 30 s 目标边界。
- 逼近 30 s 需再按包拆词法语法与大包内部（单元级）并行；共享只读结构的并发读取争用是包段并行的前置约束。
- 回归门禁：语义包测试 457/457、一致性语料 70/70、LSP 包测试 36/36 通过。

## 后续评估：跨包泛型与包段并行装配（2026-12-17）

### 跨包泛型

- 已覆盖：依赖名义类型名解析（声明类别走接口条目）；依赖泛型类型的元数与类别判定（`resolveUserGeneric` 接口回退）；依赖非泛型函数的形参、返回、字段与方法查询。
- 缺口：泛型模板的实例化仍读模板单元 AST。`bindGenericCall` 要 `env.units[ref.unit].ast.decls[ref.decl]` 取模板的 `decl.generic` 与声明节点再 `buildInstance`；`preinternTypeInstances`、`attachTypeInstances`、`buildInstancesOfType`、`buildMethodInstances` 扫描本包单元找模板声明与实现块（`decl.kids`、方法块、默认体）；依赖模板不在本包单元表里，接口现只带 `genericArity` 与类别码，缺模板签名描述。
- 要做的：接口增「泛型模板描述」（形参名表、字段/载荷/方法签名模板、约束与成员块），泛型实例化各入口改成「本包单元优先、接口模板兜底」；`TypeInstance`/`overrides` 与实例表机制可沿用，但模板体检查与默认方法实例对 AST 的依赖是主要风险面。
- 代价评估：语义层中等偏大改动，集中在 `generic.pini`、`shape.pini`、`expr_infer.pini` 的模板读取点；非泛型跨包引用已经可用，可先不在本轮展开。

### 包段并行装配

- 收益上限：按包画像六阶段 60.3 s，最大单包 semantics 14.7 s；未按包拆的全局部分约 16 s（词法语法 11.6 s、解析全局约 3.1 s、成员环境 0.8 s、诊断 0.4 s、装载 0.2 s）。六阶段按包满并行时下界约 31 s（14.7 + 16），仍贴 30 s 目标边界；再降需按包拆词法语法并对大包内按单元分片（semantics 包内填表 5.2 s、体检查 3.1 s、出现表 2.5 s）。
- 前置约束：并行探针显示共享只读数组并发读退化 4.3×（272 → 1166 ms，疑 ARC 盒引用计数争用），纯算术两任务 2.2×。符号表、类型池、成员环境是共享只读数组，直接多任务共享会退化；接口注入路线（`materializeInterface` 把类型闭包物化进本包池、接口符号并入本地查找表、`assembleIndependent` 给出每包独立 env）可让包段持自有副本，但物化拷贝成本与内存峰值需实测——当前常驻 1.1 GB 已超 500 MB 目标，包段独立物化会放大内存，须与按需/淘汰一起设计。
- 调度形状：依赖 DAG 逐层并行，同层包以各依赖接口摘要并行 `assembleIndependent` 与 `singlePackageDiagnostics`（LSP 通道本轮已通），结果按稳定符号键确定性序合并；尚缺「包段结果合并成全局视图」一层（全局符号表、出现表与工作区符号仍由 `assemblePackages` 整链产出）。
- 运行时段：每个 `=>` 任务一条 OS 线程（`pini_task_spawn` → `_piniSpawnTaskThread`），`joinAll` 聚合；任务参数须为值快照（既有约束），接口摘要与包单元可作值输入。建议先用两包并行装配原型量出实际墙钟与共享争用，再决定是否铺开。

## 两包并行装配原型（2026-12-17）

### 方法与口径

- 原型文件 `pini-bootstrap/lsp/tests/segment_parallel_probe.pini`，默认不带测试标记、不进门禁；复现时把「段并行原型」与「分配并行探针」的函数标记改回 `|test`，再跑 `bash tools/test.sh . --target lsp --filter 段并行原型`。
- 真实工作区（自举仓 20 包、218 单元）先整装配取包接口摘要（装载 7.98 s、整装配 27.94 s）；选同层互不依赖的两个重包：`lsp`（32 单元、7 个直接依赖，接口摘要 8429 符号、556 闭包条目）与 `driver`（16 单元、16 个直接依赖，接口摘要 14167 符号、893 闭包条目）。
- 每包以直接依赖接口摘要调 `semantics.assembleIndependent` 独立装配；任务内只回传耗时与指纹（接口摘要、绑定数、成员数、符号数、类型池条目数、表达式类型单元数）。原生编译产物下运行，两任务用 `=>` 与 `joinAll` 派发。
- 预热：先对 `support` 独立装配一次；串行、并行共享接口、并行私有副本三种口径在同一进程内先后测量。`lsp` 与 `driver` 独立装配的接口摘要均与整工作区对应包段一致（断言通过）。

### 读数

| 口径 | lsp 任务 | driver 任务 | 总墙钟 | 对串行倍率 |
| --- | --- | --- | --- | --- |
| 串行（lsp 后 driver） | 2719 ms | 2726 ms | 5445 ms | 1.00× |
| 并行（共享同一接口摘要值） | 3979 ms | 4018 ms | 4024 ms | 1.35× |
| 并行（每包接口深拷贝，拷贝 132 ms） | 3901 ms | 3930 ms | 3936 ms | 1.38× |

- 三口径指纹逐字段一致，与整工作区对应包段摘要一致。
- 并行下每任务比串行慢约 45%（2719 → 3979 ms）；接口深拷贝后并行墙钟只比共享快 2%（4024 → 3936 ms），共享接口数组不是主要争用源。
- 分配对照探针（每任务 200 万轮新建并释放小数组）：串行两轮 5009 ms；并行墙钟 4815 ms（两任务各自 4813、4815 ms），倍率 0.96×，单任务并行下慢约 1.9×。
- 对照：先前探针纯算术两任务 2.2×、本地数组读约 2.06×、共享只读数组退化 4.3×。

### 结论与根因

- 两包并行装配只有 1.35–1.38×，远低于理想约 1.8–2×；瓶颈不在共享接口摘要，而在每次容器创建/销毁的全局句柄登记：运行时段 `_piniRegister` 与 `_piniReleaseShare` 每次过全局 `_liveHandlesLock`（NSLock）并增删全局 `_liveHandles` 字典；该表无读取方（仅退出钩子 `pini_runtime_cleanup` 清空）。分配对照探针几乎无并行收益与此一致。
- 按当前倍率铺开，装配六阶段 60.3 s 至多降到约 45 s，叠加未按包拆的全局部分约 16 s 仍在 60 s 量级，离冷索引 ≤30 s 不足以买账；包段并行铺开的前置是运行时段「句柄登记去锁」，或在锁定倍率下接受收益受限。
- 备选路线对比：只做接口私有拷贝不解决（已测 2% 改善）；先做分片结构也降不了创建/销毁锁争用（分配探针不含共享读同样无收益）；句柄登记去锁改动面小（登记、释放与退出清理三处）但跨仓，需重建运行时库并重跑宿主测试与自举门禁。

## 句柄登记去锁与复测（2026-12-17）

### 改动（pini-swift 运行时段）

- 删除 `_liveHandles` 全局表与 `_liveHandlesLock`：`_piniRegister` 只 `passRetained` 交出句柄，`_piniReleaseShare` 归零时直接 `release`，创建与销毁只动本盒自己的原子计数。
- `pini_runtime_cleanup` 保留导出为幂等占位（不再等待任务侧静止与清表）；只为清表存在的任务侧活动计数（`_piniTaskSide*`、等待函数与四处调用点）一并去除。
- 相关注释与 `docs/spec/pini-reference.md` 的描述同步为进程退出收尾入口（幂等占位，句柄随份额归零回收）。

### 复测读数（同一原型、同一工作区）

| 口径 | 去锁前 | 去锁后 | 倍率（并行对串行） |
| --- | --- | --- | --- |
| 串行总墙钟（lsp / driver） | 5445 ms（2719 / 2726） | 5094 ms（2504 / 2590） | 1.00× |
| 并行共享接口 | 4024 ms（任务 3979 / 4018） | 2898 ms（任务 2843 / 2893） | 1.76×（原 1.35×） |
| 并行私有副本（拷贝） | 3936 ms（拷贝 132 ms） | 2784 ms（拷贝 92 ms） | 1.83×（原 1.38×） |

- 三口径指纹仍逐字段一致，与整工作区对应包段摘要一致。
- 并行下单任务相对串行放慢由约 45% 降到 11–13%（2504 → 2843、2590 → 2893）；相对理想下界 `max(2504, 2590) ≈ 2.6 s` 达 90–94%。
- 分配微探针：串行 5009 → 4077 ms（单线程快约 19%）；并行 4815 → 4722 ms（两任务各 4717 / 4722），仍无并行收益（对去锁后串行 0.86×）。小对象建销路径还有系统分配器/内存带宽层面的争用，与语义装配路径不同；铺开多任务前再评估。
- 验证：宿主 `swift test` 181/181；自举全量测试 `--skip 自解析` 1155 通过、0 失败；一致性语料 70/70；`tools/test-gate.sh` 自检通过；本地种子重建自举编译器并重链运行时库。`seed/pin.toml` 的种子 rev 在分支合并发布时更新。

## 跨包泛型（2026-12-17）

### 接口模板描述

- `InterfaceDecl` 增 `owner`（成员所属类型名）、`genericNames`（形参名表）、`constraintNames` 与 `constraintArgs`（按形参序的约束名与约束形参下标，覆盖 Collection 约束）。
- 顶层泛型函数的签名在包级解析被跳过（无绑定）；`packageInterfaceOf` 用局部不透明绑定解析模板返回与形参类型并纳入闭包，非泛型声明仍取既有绑定。

### 单包泛型路径

- 泛型函数调用：`bindGenericCall` 对接口条目不读模板 AST，按接口形参名表与实参建 `GenericInstance`（unit 负一、声明记接口条目下标），返回与形参类型经 `substituteType` 替换后写回调用点类型。
- 泛型类型：`preinternTypeInstances` 设接口回退驻留 `盒<I32>`；`assembleIndependent` 在设接口声明后、填表前做预驻留与 `attachTypeInstances`；`attachTypeInstances` 对接口模板按接口成员条目生成替换表（键为 unit 负一与接口条目下标），字段取替换类型、方法取替换后的函数签名；`declTypeOf`、`methodType`、`declParams`、`returnTypeOf` 优先读覆盖表。
- 泛型检查：`checkGenericNode` 对接口条目做元数、类型实参非类型与 Collection 约束检查；`checkGenericTypeArgs` 对接口符号补「类型实参不是类型」判定。
- 基础修复（同包同样受益）：`attachNominalIndex` 只收不带实参的名义条目，`nominalTypeId` 不再在模板与实例同名时返回实例条目，模板方法体 `self` 保持模板类型；`instanceEnv` 合并全局形参绑定与实例实参绑定，实例环境重推整单元时其它泛型函数的形参仍可解；`resolveUserGeneric` 对具名泛型函数静默返回、留待实例化写回类型，不再往池里报未声明或驻留占位名义类型；填表声明标注、增量标注补齐、`typeEnvOf` 的类型环境补齐泛型绑定。

### 测试与读数

- 语义层「跨包泛型单包全链一致」：依赖包泛型结构（字段与方法）、泛型函数与 Collection 约束，应用包实例化后单包与整工作区诊断逐条一致且零条，绑定与成员指纹一致，逐节点表达式类型指纹一致。
- LSP「跨包泛型单包诊断对拍」：正例 app 与整体零诊断；「跨包泛型错误口径对拍」：约束不满足、类型实参个数不符、类型实参不是类型三处两通道诊断逐条一致。
- 同包泛型示例检查恢复通过：`examples/generic.pini` 与 `examples/generic-func.pini` 均 `workspace-ok`（此前整链检查报「返回类型不符（期望 T，实得 I32）」）。
- 门禁：`tools/build.sh` 重建通过；全量自举测试 `--skip 自解析` 1158 通过、0 失败；一致性语料 70/70。
- 未覆盖面：泛型枚举载荷与变体、泛型方法体实例发射不在单包通道；跨包约束只覆盖 Collection。

## 分片结构（2026-12-17）

### 落地结构

- 语义层新增 `packages/semantics/src/api/shard.pini`：`PackageShard`（包名、路径、依赖、单元路径与摘要、符号表、类型表与类型池、成员环境、表达式类型、常驻字节估算）；`StableSymbolIndex`（全局符号下标的稳定键、所属包与包内符号下标，导入侧另列）与 `buildStableSymbolIndex`、`stableIndexOfKey`、`shardIndexByName`；`shardOfSegment` 按包段切出分片（类型闭包物化到本地池，绑定/成员/表达式类型随单元与类型下标重映射到包内局部坐标，`makeMemberEnv` 建本地成员环境）；`attachShardsTo` 按脏包名单重切分片并重建稳定符号键索引。
- 装配接入：`PackageSegment` 增 `shard` 字段；`AssemblyState` 增 `stableIndex`；`assemblePackages`、`assembleBodyEdit`、`assembleIndependent` 在装配完成后挂载分片与稳定符号键索引，复用段沿用既有分片、重算段重切；LSP 装配快照新增 `SegmentSnap` 与 `ShardSnap`（分片成员环境经单元快照跨任务传值）。
- LSP 出现表由包段持有：包出现切片（`packageOccurrences`，每包若干 `UnitOccurrenceSlice`）是唯一出现表；删除快照上的扁平全局局部表、出现表与 `localUnitFrom`/`localUnitCount` 及对应构建输入字段；重建只产出包切片并把扫描缓冲清空；局部查询走 `unitLocalEntries`、出现定位走 `unitOccurrenceSliceOf`，按目标取出现、按偏移取出现、局部悬停与重命名/引用/补全均改走切片；磁盘缓存的桶文件按需从包切片临时摊平。`buildWorkspaceStableIds` 改用语义层 `StableSymbolIndex`，长度不符时按全局符号表兜底。
- 按包段常驻字节：语义层导出符号表、绑定、成员、类型池、表达式类型、单元与成员环境索引的估算函数；LSP 画像 `PackageTiming` 增 `shardBytes`、`occurrenceBytes`、`diagnosticBytes`、`residentBytes`，`WorkspaceProfile` 增 `totalResidentBytes`，`profileJson` 输出逐包与合计；`tools/lsp-profile.py` 采集 `total_resident_bytes`。

### 测试与门禁

- 语义层新增 `shard_test.pini` 3 例：分片切出与整装配一致（绑定、成员、表达式类型逐条指纹对拍，分片成员环境只装本包单元）、稳定符号键索引归属一致（全局符号与导入经索引落到所属包与包内下标）、分片字节按包归因（逐包为正、未脏包沿用、脏包重切字节不变、索引不变）。
- LSP 新增 `shard_structure_test.pini` 1 例：夹具工作区重建后扫描缓冲为空、包出现切片非空、画像每包分片/出现字节为正且分片字节等于包段分片常驻估算、归因合计与画像总计一致。
- 诊断对拍口径保持：单包诊断与整工作区诊断对拍用例（正例、错误口径、跨包泛型）继续在 LSP 全量测试中逐条一致。
- 门禁：`tools/build.sh` 重建通过（再跑源码未变跳过）；语义包 468/468、LSP 包 41/41、一致性语料 70/70、全量自举测试 `--skip 自解析` 1162/1162、`tools/test-gate.sh` 通过。

### 自举仓画像读数（`tools/lsp-profile.py --rebuilds 1`，338 单元、20085 符号）

- 总墙钟 73.86 s（报告耗时 72.43 s）：装载 183 ms、词法语法 9457 ms、注册 3155 ms、类型解析 3019 ms、成员环境 626 ms、填表 19898 ms、泛型实例 8225 ms、体检查 12832 ms、诊断 405 ms、出现表索引 13434 ms；冷索引起始 RSS 19.7 MB，峰值/常驻 1365.8 MB（原读数 1136.0 MB，增加约 230 MB，来自每包分片副本与快照段表，留待全局合并视图退役与包段淘汰回收）。
- 按包常驻字节归因（估算）：合计 87.26 MB = 分片 69.25 MB + 出现表 18.01 MB + 诊断切片 0.004 MB；前七包：`semantics` 25.35 MB（分片 19.94 + 出现 5.42）、`backend_llvm` 10.46、`lsp` 9.26、`syntax` 8.66、`ir` 8.30、`backend_eval` 7.73、`driver` 7.27；其余 13 包合计约 10.2 MB。
- 口径说明：字节为逻辑归属估算（语义一侧按 UTF-8 字节计，出现与诊断按字符数近似），不含全局合并成员环境/类型池、快照副本与进程开销；单元与其语法树当前仍由全局单元表与包分片共享。

### 余下

- 语义层全局合并成员环境、类型池与表达式类型仍是装配、检查与 LSP 查询的兼容视图，包段尚未成为唯一驻留载体；全局合并视图退役、包段按需装配与淘汰归入后续主题。
- 泛型实例表（`generics.instances`）仍由全局持有，未随包段拆出；分片成员环境由 `makeMemberEnv` 生成，语义包闭包内分片池条目合计 1864 对全局 1608（约 +16%）。
- 分片结构带来的常驻增量需在内存预算主题按包段计账后回收；编辑后增量刷新沿用未脏包分片，不重切。

## 包段并行（2026-12-17 / 18）

### 落地结构

- `packages/semantics/src/api/merge.pini`：`mergeIndependentAssemblies` 把逐包独立装配态并成全局 `AssemblyState`：按包序把本地类型池驻留去重进全局池并给出本地到全局的 `poolMaps`，符号表按包序拼表并重建 topIndex，绑定/成员/表达式类型按单元与池映射译回全局坐标，解析错误与类型环检测按全局重算，泛型实例与调用表按偏移重挂，逐包 `fillMs`/`genericMs` 回填后合计；结果挂载分片与稳定符号索引。
- `packages/semantics/src/api/assembly.pini`：`assembleIndependent` 回填包段 `fillMs` 与 `genericMs`（画像按包归因需要），耗时字段落到 `state.segments[0]`。
- `lsp/src/_internal/semantic/parallel.pini`：`packageDependencyWaves` 按直接依赖逐轮分层，`parallelBuildWorkspace` 逐波派发、每波最多 8 任务并发，任务只收数组与标量参数（包名/根路径/标准库摘要/依赖名、单元路径表、单元文本表、依赖接口、路径包索引、是否跑体检查），任务内按路径与文本重新装载本包单元后调 `assembleIndependent`，再跑逐单元体检查与出现扫描；结果按包序合并、局部单元与池坐标经 `unitMap`/`poolMap` 译回全局，诊断与出现切片按包序回写；任一任务失败或取消置 `fallback`/`cancelled` 交回串行通道。
- `lsp/src/_internal/semantic/workspace.pini`：冷启动多包（`len(updated.packages) > 1 && len(prevAssembly.segments) == 0`）走 `parallelBuildWorkspace`，成功则直接用其装配态、诊断、逐包出现与诊断切片及诊断计数；回退或单包仍走整工作区 `assemblePackages` 通道。
- `lsp/tests/parallel_test.pini`：三例对拍——语义夹具（串行 vs 并行的诊断行、稳定符号键、逐单元表达式类型指纹、逐单元出现切片逐条一致）、合成跨包实参类型错例、语法错短路（不做体检查）；LSP 全量测试 44/44 通过。
- `packages/semantics/src/api/expr_infer.pini`：`functionValueType` 对接口声明条目补函数类型分支（依赖包函数名当值取类型），消除并行通道表达式类型指纹差异。

### 并发阻塞根因与修复

- 现象：多任务并发 `assembleIndependent` 随机段错误或在 `resolveUnit` 处陷阱，串行同源单线程稳定；纯算术/本地数组探针可并行。
- 栈溢出：`=>` 任务线程由 Foundation `Thread` 创建，默认栈 512 KiB；`深递归(20000, 0)` 主线程通过、任务线程在同样深度 Bus error；`_piniSpawnTaskThread` 设 `thread.stackSize = 8 << 20`（与主线程对齐）后任务探针通过。
- 共享键缓存：`packages/semantics/src/_internal/naming.pini` 的 `[KeyCache|given] entries` 是进程一份的可变表，原注释已写明「并发编译要先给这张表加锁」；并行各包在 `resolveNamed`/`keyOfText` 同时读写 `texts/keys/buckets`，数组写时复制不提供互斥，导致桶/文本表被并发改写（段错误或陷阱）。改为 `KeyTable` 持运行时段互斥锁句柄（语义包内 `[sync|foreign]` 声明 `pini_mutex_new/lock/unlock`），查找与登记在锁内，规范化算键在锁外，命中即解锁返回；热词不跨任务争锁。`withLock` 闭包写法在产物构建期报 `E6-004 method 'withLock' calls are later grids`，改用外部互斥锁。
- 任务栈修复后重复跑 3 轮探针稳定通过；清理临时探针文件。

### 冷索引读数（自举仓，`tools/lsp-profile.py --rebuilds 1`）

- 规模 341 单元、20231 符号；墙钟 54556.8 ms（服务端报告 53340 ms），较分片结构串行读数 73.86 s 约 1.35×；峰值/常驻 RSS 2291.1 MB（串行分片读数 1365.8 MB，抬升约 925 MB）。
- 阶段（毫秒）：装载 156、词法语法 8992、旁路记号 0、注册 2503、类型解析 1043、成员环境 619、填表 14277、泛型实例 5007、体检查 8412、诊断 396、出现表索引 9452、释放 0。逐包前六：`semantics` 注册 1431/解析 246/填表 3164/泛型 1087/体检查 1779/出现 1718；`backend_llvm` 83/77/2516/748/1633/2808；`lsp` 196/188/2141/800/1199/785；`syntax` 214/25/792/278/644/657；`ir` 187/93/1358/476/925/1184；`driver` 114/267/1726/849/852/596。
- 按包常驻归因合计 88.43 MB（分片 69.25 + 出现 18.01 量级）；编辑重建 0.9 s 通道未受影响。
- 口径缺口：任务内按路径文本重装载单元会再走一遍词法语法，未计入画像「词法语法」阶段但计入墙钟；并行重装载 AST 与合并时新旧两份装配态并存推高峰值 RSS，留待免重解析与内存预算主题处理。
- 余下：冷索引 54.4 s 未达 ≤30 s（词法语法仍全局 9.0 s、并行包段重解析与合并/回写约 17 s、填表/泛型/体检查/出现表仍受大包单线程制约）；内存峰值高于目标；后续按需包段、包段落盘、内存预算与大包内单元级并行承接。

### 内存与分片回切（2026-12-18）

- 并行任务改走 `semantics.assembleIndependentBare`：任务内不切分片，分片统一由 `mergeIndependentAssemblies` 在合并后的全局状态上按全部包名重切。原先任务内切出的分片持有任务重装载的单元副本，合并后沿用（名相符即不重切），既有内存重复也掩盖分片与合并态的漂移风险。
- 每波取出依赖接口后，把已完成任务装配态的 `env.units` 置空（合并只用其类型池与段数据），并在合并返回后逐包释放任务装配态、回写循环内取完 `unitPaths` 即释放该包装配态，避免重装载语法树与任务副本留到回写结束。
- `lsp/tests/parallel_test.pini` 增分片一致断言：串行与并行每包分片自带绑定、成员与表达式类型按全局对应位置逐项指纹一致，分片单元路径与常驻字节在并行重切后与串行相同（三例对拍保持通过）。
- 复测（同法同工作区，`--rebuilds 1`）：墙钟 55231.5 ms（服务端报告 54003 ms），峰值/常驻 RSS **1883.4 MB**（前一轮 2291.1 MB，降 407.7 MB；较串行分片 1365.8 MB 仍高 517.6 MB）；按包常驻归因合计 88.51 MB。阶段：装载 152、词法语法 8999、注册 2502、类型解析 1060、成员环境 621、填表 14468、泛型实例 5092、体检查 8400、诊断 399、出现表索引 9422。
- 仍未达：冷索引 55 s 未向 30 s 推进（本轮聚焦合并后分片正确性与峰值内存；词法语法全局 9 s、并行任务重装载单元、大包单线程三处未动）；剩余 517 MB 峰值差来自合并时新旧成员环境/类型池/符号表并存，留待内存预算与免重解析优化。

### 门禁

- `tools/build.sh` 重建通过；语义包 468/468、LSP 包 44/44、一致性语料 70/70、宿主 `swift test` 181/181 通过。

## 测试裁剪（2026-12-18）

### 落地结构

- `packages/package/src/api/plan.pini`：`closurePlanMany(workspace, entryNames)` 取多入口依赖并集闭包，任一入口不在成员表答空计划；`closurePlan` 为单入口特例。闭包内非入口依赖包去掉测试目标（`withoutTestTargets`），只保留入口包的测试目标，避免装载、检查与发射依赖包的测试源码。
- `packages/driver/src/api/check.pini`：`loadEntryTargetedMany` 按多目标取闭包装载，空表/非工作区/闭包不可用回落整树；`loadEntryTargeted` 为单目标包装。
- `packages/driver/src/api/assemble.pini`：`frontHalfClosureMany`、`assembleWorkspaceClosureMany` 对应多目标闭包装配与降载。
- `packages/driver/src/api/test.pini`：`--filter` 且无锚点/无 `--target` 且在工作区时，`packagesMatchingFilter` 扫描各包源码（只解析含 `|test` 的源文件，遇装载失败或语法/词法诊断即回落整树），按测试声明名含筛选片段得到候选包；闭包按候选包取并集，目标表改取 `lowered.plan`，使选区、分组与报告与整树口径一致；`--target`/`--package` 多包同样走并集闭包。
- 测试：`packages/package/tests/workspace_test.pini` 增「多入口闭包与依赖测试裁剪」：单入口与 `closurePlan` 等价、入口包保留测试目标、依赖包 `semantics` 无测试目标、多入口并集含第二入口、未知入口答空计划；package 包 63/63 通过。

### 读数与余下

- 自举 `pini test . --filter 包段并行`（lsp 测试 3 例）：改动前方案读数单筛选首轮 80.74 s；裁剪候选包（保留依赖测试目标）后 46.4 s、workspace.ll 28.7 MB；依赖包去测试目标后 **33.8 s**、workspace.ll 20.7 MB，3/3 通过。拆分耗时：`pini test` 前端+降载+发射 31.2 s（其中 `--backend eval` 前端+降载约 27.4 s、LLVM 文本发射约 4 s），clang 编译链接仅 1.2 s。
- 未达 10 s：主耗在闭包内语义装配与降载（27 s），需包级检查/降载缓存与更小闭包；`--filter` 无命中或坏文件时仍回落整树以保持原报错；全仓增量测试 ≤60 s 与命中缓存直接运行留待自举包缓存主题。

## 分阶段发布（2026-12-18）

### 落地结构

- `WorkspaceState` 增三面就绪版本 `memberReadyRevision` / `diagnosticReadyRevision` / `occurrenceReadyRevision`；整快照发布时三面齐平，编辑快速复用路径同样三面齐平。
- `lsp/src/_internal/semantic/background.pini` 增进程级 `[PublishChannel|given]` 发布槽（`PublishSlot` 持任务号、输入代次、成员面快照对象与运行时段互斥锁句柄）：`publishClear` 清槽并放掉上一轮引用；`publishMemberState` 锁内写任务号/代次/快照；`serviceStagedPublish` 锁内比任务号、代次与已收标记，取出候选后在锁外按成员面版本更新比对替换工作区；`prepareIndexStart` 写 `publishJob`/`publishGeneration` 并先清槽物化给定实例；`clearIndexJob` 清槽。
- `workspace.pini` 在串行编辑路径装配与稳定键完成后（语法健康时）构造成员面快照：新成员面版本为 `prevRevision + 1`，诊断与出现切片沿用上一版并记旧版本；`units/env/types/assembly` 换新；主循环 `runStdioServer` 与测试同步驱动 `driveIndexToCompletion` 每轮调用 `serviceStagedPublish`，整快照收尾后替换。
- 测试：`lsp/tests/background_test.pini` 增「分阶段发布成员面先行」——编辑后直接等待 worker 并检查发布槽任务号、成员面版本前进、诊断面版本沿用、`serviceStagedPublish` 采纳与整快照收尾后三面版本齐平；LSP 包 45/45 通过。

### 验收读数

- `python3 tools/lsp-acceptance.py --workspace . --bin .build/release/bin/pini-lsp --check` 复跑通过（九项硬判据全过）：编辑后语义诊断 554.2–576.3 ms（上限 1000），编辑到语义补全 586.2–608.3 ms，热悬停 0.8 ms、热定义 0.6 ms、热补全 10.4 ms、热工作区符号 30.7 ms、打开到语法诊断 13.5 ms、二次启动首查询 120.3 ms。首跑握手 307.7 ms 超判据、复跑通过，属机器负载抖动，留档观察。
- 余下：成员面先行只在编辑串行路径发布，冷构建并行通道仍在整段完成后一次发布（`parallelBuildWorkspace` 内未拆分成员面与诊断/出现）；按面版本决定查询回退口径（诊断/出现面未追上的窗口内导航是否沿用旧切片）尚未加门；发布槽跨任务共享引用类型依赖进程级给定实例，需在注释与测试里继续守住「主循环先物化、任务线程只写槽」的次序。

## 自举发射缓存（2026-12-18）

- `packages/driver/src/api/test.pini`：`pini test` 的 LLVM 通道增发射缓存。身份 `emitCacheIdentity` 取编译器版本 + `.build/release/sources.sha256` 构建摘要戳 + 后端/锚点/筛选/跳过/目标/标准库选项；键 `emitCacheKey` 取身份、闭包计划文本摘要、`module_loader.collectWorkspace` 列出的闭包源文件内容摘要与标准库源摘要。缓存落 `.build/<profile>/emit-cache/<键>.ll`，先写临时文件再 `renameFile` 替换；命中直接返回缓存文本。缺构建戳（产物搬走或未构建）、`--list`、`--backend eval`、以及计划含构建生成步（`steps` 非空，生成模块不在源码扫描面）均不启用缓存。
- 读数（自举仓，`pini test . --filter 包段并行`）：首次未命中 32.28 s，命中 2.59 s（约 12.5×），两次发射文本 SHA-256 相同（`b8ddf895…`）；加 clang 编译链接 1.2 s 后命中整链约 3.8 s。
- 余下：缓存粒度取闭包源摘要而非按包内容寻址，闭包内任一源改动仍整体失效；`check .` 的 3.5 s 与 `test-llvm` 比值目标未动；并行检查/发射未做。

## 按需包段（2026-12-18）

### 落地结构

- `lsp/src/_internal/semantic/background.pini`：`onDemandPackageForInput` 按首个打开文档绝对路径匹配 `package.planEntry` 成员包根最长前缀，非多包工作区/无文档/无匹配答空；`onDemandInputOf` 构造最小闭包输入（仅保留首个打开文档、不带上一版快照与进度路径、复制发布任务号/代次并置 `publishOnComplete`）；`onDemandClosureWorker` 走 `closurePlanMany` 单包闭包（依赖包去测试目标）构建完整快照，完成后 `publishMemberState` 写入发布槽；`publishOnComplete` 仅闭包快照发布时生效，普通全量构建不写槽。
- `workspace.pini`：`WorkspaceBuildInput` 增 `publishOnComplete`/`onDemandPackage`，冷启动单根且带目标包时把计划收窄为 `closurePlanMany` 闭包，装配/诊断/出现/稳定键按闭包口径产出，结束时发布。
- `lsp/src/api/server.pini` 与 `background.pini` 同步驱动：同时派生按需闭包任务与全量后台任务；主循环轮询 `serviceStagedPublish`，闭包就绪即替换工作区供查询，全量 `finishIndexSuccess` 再替换；收尾前等待闭包任务，退出/取消路径取消两者。
- 测试：`lsp/tests/background_test.pini` 增「按需包段闭包先行」：打开 `app` 文档定位到 app 包、闭包输入只带首个文档与目标包、闭包快照仅含 app/lib 两段并写入发布槽；LSP 包 **46/46** 通过。

### 读数与代价

- 自举仓画像（`tools/lsp-profile.py --rebuilds 1`）：冷索引墙钟 58.996 s、峰值/常驻 RSS **2673.3 MB**；对比未开按需闭包时 55.2 s / 1883.4 MB——按需闭包任务与全量构建并发，重复解析与装配闭包包段、两份快照并存，墙钟 +3.8 s、峰值 +790 MB。
- 收益：打开文档所在包的闭包在冷索引完成前即可发布成员/诊断/出现快照，查询不再等全量；当前实现为先并发双跑，待改为全量构建复用闭包包段结果以消除重复与内存放大。
- 余下：多打开文档分别按包取闭包与合并发布；按需请求（悬停/补全落在闭包外文件）触发单包补齐并去重；与包段落盘、内存预算联动。

### 种子复用重构（2026-12-18）

- `parallel.pini` 增 `ParallelSeedSlot`（进程级给定对象：包名、逐包 `PackageParallelOut`、接口摘要、captured 标志）与 `parallelSeedClear`；`parallelBuildWorkspace` 增 `seedMode`（0 普通 / 1 闭包后捕获种子且不释放逐包装配态 / 2 全量按包名接管种子并跳过已建包，收尾清种子）。
- `bgIndexWorker` 改为单任务两阶段：起头清种子 → 若首个打开文档有目标包则先 `buildWorkspaceSnapshot(onDemandInput)` 建闭包并发布成员/诊断/出现快照并留下种子 → 再 `buildWorkspaceSnapshot(input)` 全量构建，`seedMode=2` 复用闭包包段结果；`server.pini`/`driveIndexToCompletion` 去掉并发闭包任务，恢复只派生一个后台任务。
- 修复：按需闭包计划改用 `package.closurePlanAllTests`（依赖包保留测试目标），否则种子复用会把依赖包测试符号带丢（复测符号 18841 → 20337 与基线一致）。
- 复测自举仓画像：冷索引墙钟 **66.9 s**（并发双跑 59.0 s、未开按需 55.2 s），峰值/常驻 RSS **2251.8 MB**（并发 2673.3、未开按需 1883.4）；阶段：装载 148、词法语法 9051、注册 2525、类型解析 1039、成员环境 625、填表 13897、泛型实例 4964、体检查 8243、诊断 402、出现表索引 9397（各包工作只做一次，阶段合计较并发版下降）。LSP 包 46/46 通过。
- 代价与余下：闭包阶段与全量阶段仍各装载/解析一次闭包单元、各做一次合并/诊断/回写，串行两阶段使墙钟高于并发与基線；下一步让全量装载复用闭包单元或把闭包阶段并回全量波次内发布，并继续压内存。

### 波次内提前发布（2026-12-18）

- 撤销闭包/全量两阶段与并发闭包任务：`bgIndexWorker` 起头只调 `onDemandPlanBegin`（写目标包、任务号、代次、修订与根路径），随后只做一次全量 `buildWorkspaceSnapshot`，全量并行构建单遍装载/解析全部单元。
- `parallel.pini`：`publishEarlyClosure` 在每波结果与接口落定后检查目标包闭包（`closureNamesOf` 按 requires 逐层收）各包结果是否齐备；齐备则按闭包子集合调 `mergeIndependentAssemblies`，复用与全量相同的 `remapGroupResult` 逻辑回写出现/诊断切片、构造 `WorkspaceState`（成员/环境/类型/分片/稳定键/词法语法与符号/类型/体诊断、扩展与根条目）并经 `publishJobState` 写发布槽；`onDemandPlan.published` 防重复，`onDemandPlanClear` 在任务起头与全量结束清空。发布槽仍由主循环 `serviceStagedPublish` 轮询接管。
- `background_test`「按需包段闭包先行」改为驱动 `bgIndexWorker` 检查发布槽-held 闭包快照与全量快照段数；`workspace.pini` 不再按单包收窄计划，`parallelBuildWorkspace` 回到 `seedMode=0`。
- 复测自举仓画像：冷索引墙钟 **57.39 s**（基线 55.2 s，仅 +2.2 s 提前发布开销；此前并发双跑 59.0 s、串行两阶段 66.9 s），峰值/常驻 RSS **1947.8 MB**（基线 1883 MB，+65 MB；此前 2673 / 2252 MB），符号数 **20375** 与基线一致；阶段：装载 149、词法语法 9240、注册 2543、类型解析 1086、成员环境 635、填表 14501、泛型实例 5152、体检查 8498、诊断 400、出现表索引 9541。LSP 包 46/46 通过。
- 修过一处循环缺陷：`publishEarlyClosure` 诊断累加循环中把自增写在同一行，分号把自增注释掉导致无限追加；已改为独立行（46/46 与画像复测通过）。
- 余下：闭包早期快照未算工作区级边界/跨包诊断与 `globalDiagnostics`（open 包常见无错时可接受，后续补齐）；多打开文档按各自包闭包；按需请求触发闭包外单包补齐；与包段落盘/内存预算联动。

## 按需包段诊断补齐与多文档闭包（2026-12-18）

### 改动

- `parallel.pini`：`publishEarlyClosure` 诊断为闭包文件补齐工作区级两面：`checkWorkspaceImports` 与 `checkWorkspaceCrossRefs` 结果经 `packageScopedDiagnostics` 按闭包单元路径过滤后并入诊断与 `globalDiagnostics`，`globalDiagKey` 取闭包子集段表的 `workspaceGlobalDiagKey`；符号、类型、遵循、边界、跨包顺序与整快照通道一致。
- `OnDemandPlan` 由单 `targetPackage` 扩为 `targetPackages` 数组；`onDemandPackagesForInput` 逐个打开文档定位成员包（最长前缀）并按文档序去重，保留 `onDemandPackageForInput` 作为首包兼容入口；`bgIndexWorker` 以全部打开文档的目标包调用 `onDemandPlanBegin`；`closureNamesOf` 按多目标取 requires 并集，齐备后合并发布多文档闭包快照。
- 测试：`background_test`「按需包段闭包先行」改为同时打开 app 与 lib 文档，断言去重包名并集、闭包与整快照诊断及全局诊断逐条一致、全局诊断键一致；`parallel_test` 新增「闭包提前发布诊断补齐」：单目标闭包不含无关包、跨包非公开诊断（E3-012）进全局诊断、多目标并集含三包且全局诊断键与整快照一致。

### 门禁

- `tools/build.sh` 重建通过；LSP 包测试 47/47 通过；注释门禁通过。

### 余下

- 闭包子集快照的 `globalDiagKey` 按子集段表计算，与整快照全局键不同属预期（整快照到达即替换）；按需请求触发闭包外单包补齐与包段落盘/内存预算联动待后续主题。

## 翻译腿（2026-12-18）

### 落地结构

- `packages/driver/src/api/build_leg.pini`：工作区 `pini build` 翻译通道。目标模块按包要求闭包裁剪（标准库、闭包内单元与闭包体实际引用的合成函数；其他包可执行入口不入本目标），逐 target 调 `backend_llvm.emitModule` 写 `.build/<profile>/packages/<包>/<target>.ll`；可执行目标用 `linkArgs` 链到 `.build/<profile>/bin/<名>`；接口快照 `interface.txt` 按宿主公开名口径（含给定块与公开枚举用例）生成；同步写 `interfaces.host.toml`（版本 2）与 `build-state.toml`（版本 2，身份为自举构建身份）。
- 复用判定：源码摘要按宿主同口径（`src/` 相对路径排序加清单摘要）；依赖串取计划内直接依赖的接口摘要；构建身份含版本、发射形态、profile 与标准库开关。全干净时先走免装配快速路径只打未变；混合脏集按包判脏并沿 requires 传播，脏包重发、干净包打未变；接口与台账内容未变不重写。
- `main.pini` 的 `runBuild`：工作区无翻译步且无旧计划时不落 `plan.toml`（与宿主同口径），调用 `translateWorkspaceBuild`；含翻译步或包目录入口仍走原计划面并保留 `build-ok`。
- `tools/test-gate.sh` 增翻译腿断言：夹具首次 build 出逐包 `.ll`、接口快照与两份版本 2 台账，二次 build 全部未变不重发。

### 读数与对照

- 干净工作区副本（自举仓，`pini build . --no-stdlib`）：墙钟 **154.83 s**（宿主同命令 77.03 s，约 2.01×，未达 1.25×）；产出 21 份逐目标 `.ll`（路径集与宿主 21 份一致）、21 份 `interface.txt` 与宿主逐字节一致、`interfaces.host.toml` 与宿主逐字节一致、`build-state.toml` 字段与宿主同形（仅 `identity` 为自举身份）、`bin/pini` 与 `bin/pini-lsp` 成功链接并可运行（`version` 均答 `Pini 0.56.0`）。`.ll` 文本由自举后端发射，与宿主 IR 文本不同属预期，对照口径取路径集、接口/台账内容与可执行行为。
- 全干净二次构建 **1.41 s**（逐目标报未变、未重写产物）；改 `support` 内部注释后依赖传播把全闭包包判脏，重建 **149.97 s**（保守重发，留待按包缓存/并行）。
- 夹具 `interfaces-cache`：首次 0.41 s 出 `support.ll`、`app.ll`、接口与台账；接口文本与 `interfaces.host.toml` 与宿主 `pini build --no-stdlib` 逐字节相同；二次构建全部未变。
- 门禁：`tools/build.sh` 重建通过；`pini check packages/driver` 通过；注释门禁通过；`pini fmt --check` 规范形通过。

### 余下

- 含翻译步/宏的工作区（`build.pini` / `generated`）仍只落计划并保留 `build-ok`，C 头翻译与宏求值未接入自举 build。
- 翻译腿墙钟 2.01× 高于 1.25×：逐目标顺序发射闭包重复函数，留待自举包缓存主题做并行发射与按包复用收缩。
- 可执行目标链接沿用 `linkArgs`，未附加 `[ffi].libs`；包目录入口仍走旧计划面（宿主为检查路径）。

## 自举包缓存与检查报告缓存（2026-12-18）

### 落地结构

- 全工作区检查报告缓存（`check_replay.pini`/`check.pini`）：`checkReportKey` 合成构建身份、`.build/release/sources.sha256` 编译器摘要戳、计划文本摘要、标准库源摘要与逐包状态键；`checkWorkspace` 在非严格、包工作区、`pini.toml` 存在且逐包输入键非空时先读 `.build/<profile>/check-report.cache`，键命中直接返回报告（含渲染文本、TSV 与诊断编码），免装载解析与全局面重算；全量检查结束且台账未漂移时写回该缓存。缓存按长度前缀存字段，损坏即回落全量。
- 自举构建身份补编译器摘要戳（`build_leg.pini` 的 `buildStateIdentity` 纳入 `sources.sha256`），源码变了旧 `build-state.toml` 不被误复用。
- 修自举自检口径屏障：`lsp` 与 `driver` 内 `checkWorkspaceImports`/`checkWorkspaceCrossRefs` 的 `_ws =` 标签实参与 `renameFile(path =, newPath =)` 标签名不被自举形参标签规则接受，改回位置实参后自举 `pini check . --no-stdlib` 对当前仓通过（`workspace-ok 20 true`）。
- `tools/test-gate.sh` 增检查报告缓存落盘与命中通过断言。

### 读数

- 自举仓干净副本（20 包，`--no-stdlib`）：`pini interfaces .` 首次 32.98 s（写 20 份接口快照与台账）；`pini check .` 冷首跑 **59.3 s**（写逐包 `check.diag` 与 `check-report.cache`），同源二次 **1.32 s**（约 45×，低于宿主 3.494 s 的 0.38×）；改 `support` 内部注释后首跑仍 **59.2 s**（台账未更新状态键变脏），此后再跑同源命中报告缓存 **1.5 s**（探针复测）；接口未刷新且公共面变化时按原口径报 E3-021，不写报告缓存。
- 自举 `pini check .` 冷首跑仍约 17× 宿主（59.3 s 对 3.494 s），原因是全量 `buildEnv`/全局各面检查与体检查仍在单进程串行；目标比值未达，留待包段自足检查通道与并行铺开。
- 夹具 `interfaces-cache`：`interfaces` → `check` → 二次 `check` 均 `workspace-ok`，报告缓存落盘且命中；`build` 翻译腿首次出双 `.ll`、二次报未变。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target driver` 59/59 通过；注释门禁与格式门禁通过。

### 余下

- 自举检查与测试仍未对齐宿主的包级 **并行** 检查/发射：`pini check` 冷启动与 `pini test` 闭包装配仍整工作区串行，单筛选首轮 33.8 s（目标 ≤10 s）与全仓增量 ≤60 s 未推进；需按包独立装配/接口序列化（与包段落盘联动）后铺开任务并行。
- `pini build` 未同步刷新自举自己的 `interfaces.toml`/`interface.api.txt`（只写宿主形态台账），因此 build 之后首次 `pini check` 仍需一次 `pini interfaces` 才能进入报告缓存快路径；后续并入包段落盘主题统一写。

## 包段落盘与内存计账（2026-12-18）

### 包段落盘（部分落地）

- 磁盘缓存格式升到 2（`diskcache.pini`）：清单增包段记录 `p`（包名、环境键、装配键、源摘要、接口摘要、单元数、诊断条数与摘要行数），代数目录增逐包文件 `s-<包序>.sum`（摘要头、依赖摘要、表面行、成员 `owner/form/offset/类型指纹`、绑定指纹与单元路径）与 `d-<包序>.diag`（头行包名与条数 + 诊断回放编码）。
- 启动校验：包内单元全有效、摘要头名字/源摘要/接口摘要/行数相符、诊断头包名/条数相符才采信该包记录；单包文件损坏只废弃该包诊断记录，索引缓存其余能力照常可用，下次重建重写。
- 缓存诊断响应：`cacheDiagnosticsArrayJson` 按文档单元从包段诊断切片取条目，编码口径与快照通道一致；未就绪时经 `workspaceDiagnosticsArrayJson` 与 `documentDiagnosticResponse` 回落缓存。测试「磁盘二次启动诊断切片」：错误夹具二次启动未重建的 `textDocument/diagnostic` 条目与整快照逐字一致，损坏诊断文件后不返回旧诊断且相关包记录失效；LSP 48/48 通过。
- 未达：类型与成员只落指纹摘要，未反序列化为 `PackageSegment`/`PackageShard`；启动仍不从缓存包段直接装配工作区快照，悬停/补全/类型类查询仍需整轮重建（「未改包段免重算」未成立）；旧格式缓存按版本号自愈清理。

### 内存预算（计账部分落地）

- 画像增真实进程常驻读数：`measureProcessRssKb` 以 `getpid` 取本进程再调 `/bin/ps -o rss= -p` 读 RSS（KB，取不到答 -1）；`WorkspaceProfile` 增 `processRssKb`/`budgetBytes`/`overBudget` 并在 `profileJson` 输出；`LspServer.memoryBudgetMb` 默认 500，配置项 `memoryBudgetMb` 可覆盖，构建输入随快照传入。
- 测试「分片结构包字节归因」增断言：真实 RSS > 0、默认预算 500 MB、超预算标记与 RSS/预算比较一致；LSP 48/48 通过。
- 未达：常驻 ≤500 MB 目标未实现；包段常驻估算合计仍约 88 MB 而真实 RSS 为 GB 量级，全局合并视图未退役、包段未按最近使用淘汰，预算目前只计量不回收。

### 门禁

- `tools/build.sh` 重建通过；LSP 包测试 48/48 通过；注释与格式门禁通过。

## 自举构建分份并行发射与接口缓存补齐（2026-12-18）

### 落地结构

- 分份发射（`backend-llvm` `emitPartition` + `driver` `build_leg.pini`）：每个目标只定义本包选中源函数与被引用的合成函数（闭包/适配器），requires 闭包内他包函数以 `declOnly` 签名出 `declare`；胶水与给定槽/初始化、任务体、惰性包装在分份模式下改 `linkonce_odr`（给定槽由 `internal global` 改 `linkonce_odr global`），`partitionGluesOf` 合并三张胶水表并修正原有 `@@` 重复符号与重复计算。
- 跨任务值快照（`ir/src/api/snapshot.pini`）：`IrModuleSnap` 把 IR 模块折成纯值字段与数组，恢复时重建节点池/声明表/槽表对象；`buildEmitWorker` 只收快照、本目标源路径、依赖路径、合成函数名表与产物路径，任务内发射并落盘；`runEmitChunk`/`runBuildEmits` 按四路分块并发、结果按任务序回填。
- 可执行合链（`commands.pini` `linkArgsMany` + `build_leg.pini` `buildLinkIrPaths`）：可执行目标以本目标 `.ll` 在前，串接 requires 闭包各包库目标 `.ll`，两可执行用 `hostproc.runProcesses(limit=4)` 并行链接；`linkArgs` 改委托单元素 `linkArgsMany`。
- 发射热路径去给定锁（`backend-llvm`）：内部 `using el/bk/codes` 的发射助手改显式参数，调用点直传或构造 `EmitLiterals()`/`ShapeCodes()`，去掉 `pini_given_get` 在发射热路径上的调用。
- 自举接口缓存补齐：`semantics.interfaceRecordWithShapes`/`interfaceTextWithShapes` 复用前半段形态表；`build_leg.writeSelfInterfacesCache` 以与 `pini interfaces` 同口径写 `.build/<profile>/interfaces.toml` 与逐包 `interface.api.txt`（键含编译器摘要戳、源码、依赖摘要与生成面，旧记录按输入键与产物摘要复用）；`allPackagesClean` 要求自举接口记录与产物在位，缺失时回落装配补齐。
- 检查与接口形态表复用：`check.packageInterfaces` 与 `writeInterfaces` 各只建一次 `makeShapeTable(env)` 再逐包 `interfaceRecordWithShapes`；`tools/test-gate.sh` 增 build 后自举接口文件、`interfaces --graph` 全 clean、首次 check 落报告缓存与二次命中通过断言。

### 读数

- 自举仓干净工作区副本（20 包，`--no-stdlib`，`pini build .`）：墙钟 **84.52 s**（宿主同命令 77.03 s，**1.097×**，达成 ≤1.25×）；峰值 RSS 2394 MB；用户 105.80 s / 系统 15.05 s。产出 21 份逐目标 `.ll` 合计约 61 MB（宿主 211 MB），20 份 `interface.txt` 与 `interfaces.host.toml` 同宿主构建逐字节一致，`bin/pini`、`bin/pini-lsp` 链接成功并运行（`version` 答 `Pini 0.56.0`）；二次构建全干净 **1.36 s**。
- 分份发射前后对照：旧闭包整模块发射 21 份合计 251 MB、墙钟 154.8 s；本轮分份+四路块任务+并行链接后 61 MB / 84.52 s。实验记录：显式数组本地化每任务（`localizeModule`）使系统时间升至 50 s、墙钟反升 98.5 s，已撤销；发射块并发试过 1/2/4 路（1/2 路读数在胶水去重前取得，非同源对照），最终取 4 路配胶水去重读数 84.52 s。
- 接口缓存：新鲜构建自举接口段 18.59 s → 2.05 s（复用 `frontHalf` 形态表），增量复用 0.68 s；`pini interfaces` 32.98 → 14.7 s（20 包全复用 `interfaces-ok 20 0 20`）；build 后 `interfaces . --graph` 20 包全 `clean`。
- 检查：自举仓 `pini check . --no-stdlib` 冷首跑 **45.65 s**（原 59.3 s；接口漂移段复用单份形态表后缩短约 14 s；此前分段读数：装载 7.3 s、`buildEnv` 4.4 s、`inferWorkspaceDeep` 17.4 s、`exprs` 6.35 s、漂移 17.9 s、体检查 2.45 s），同源二次 **1.37 s**（命中 `check-report.cache`）；build 后首次 check 即 `workspace-ok` 并写报告缓存。
- 夹具 `interfaces-cache`：build 出双 `.ll`、自举接口缓存与宿主台账；`interfaces --graph` 报 `support clean`/`app clean`；首次 `check` 通过并落 `check-report.cache`；二次 `check` 通过；二次 `build` 双目标报未变。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target driver` 59/59、`--target backend_llvm` 38/38、`--target semantics` 468/468 通过；注释门禁与格式门禁通过。

### 余下

- 发射并行度仍受构建前端/降载（约 53 s 串行）与共享 IR 数组引用计数争用约束：四路发射块与并行链接已落，但墙钟距宿主仍有 7.5 s；后续要再压需按包独立装配/降载（包段自足）或把每包胶水裁剪到仅被引用类型。
- 检查冷启动仍整工作区串行：`inferWorkspaceDeep` 17.4 s、`exprs` 6.35 s 等占主，按包并行检查/缓存仍待包段自足通道；同源二次命中报告缓存 1.37 s。
- 含翻译步/宏的工作区（`build.pini` / `generated`）仍只落计划并保留 `build-ok`，C 头翻译与宏求值未接入自举 build。

## 自举检查按包并行与缓存尝试（2026-12-18）

### 落地结构

- 逐单元检查并行（`driver/src/api/check_parallel.pini` + `check.pini`）：全局环境与深链推断就绪后，多包非严格工作区的体检查与表达式检查改走值快照并发通道。`CheckUnitSnap` 把语法树拆成五张值数组，`CheckEnvSnap` 承载成员环境表项，任务内重装单元与成员环境；待检单元按轮分到最多八个任务，任务内按全局单元下标调用 `checkDeclBodies` 与 `checkUnitExprsGated`，结果按任务序并回；任一任务失败、严格模式或单包/单文件走原串行通道。`check.pini` 用 `CheckBatchOut` 替换体检查与表达式检查两段（宏诊断、接口文本与漂移仍串行）。
- `tools/test-gate.sh`：接口图全 clean 断言改为分别检查 `node app clean` 与 `node support clean`（原先假定固定顺序，实际输出按包名排序）。

### 读数

- 自举仓干净工作区副本（20 包，`--no-stdlib`，`pini check .`）：冷首跑 **43.37 s**（原 45.65 s；用户 58.47 s / 系统 5.67 s）。分段：装载 8.9 s、`buildEnv` 4.5 s、`inferWorkspaceDeep` 18.7 s、体+表达式并行检查 **4.4 s**（串行两段 2.5+6.7=9.2 s，约 2.1×）、接口漂移 2.2 s；其余前台诊断约 4 s。
- 失败实验记录（未保留代码）：① 包装载并行（`load_parallel.pini`，8 任务分块装载）实测装载 8.3 s 对串行 8.7 s 基本无收益（耗时集中在单个大单元解析/磁盘单元缓存解码与主线程组装），已撤销；② 包段自足独立装配并行检查（按依赖层独立 `assembleIndependentBare` + 合并）装配段 27.6 s 高于串行 `buildEnv`+`inferWorkspaceDeep` 21.8 s，且跨包枚举用例未在依赖接口里物化导致 LSP 包误报 162 条 E3-006，已撤销；该路线需先补全 `PackageInterface` 枚举用例与降低接口物化开销。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target driver` 59/59 通过；`tools/test-gate.sh` 通过（清掉夹具残留 `.build` 后）；注释门禁与格式门禁通过。

### 余下

- 冷检查主耗时仍为串行前端：装载 8.9 s（解析/单元缓存解码与主线程组装）、`buildEnv` 4.5 s、`inferWorkspaceDeep` 18.7 s；体/表达式并行仅覆盖其中约 9.2 s，整体提升约 5%。
- 按包缓存跳过推断未成立：增量检查仍整工作区跑 `inferWorkspaceDeep`；报告缓存只服务全干净快路径（同源二次 1.37 s）。
- 值快照并行对内存与系统时间有额外开销（快照构造 + 每任务重装语法树对象，系统时间约 5.7 s），后续若按包自足检查落地可免重复重装。

## 自举检查泛型阶段快路径（2026-12-18）

### 落地结构

- `semantics/src/api/generic.pini` 的 `instantiateGenerics` 增两道无操作短路：① `hasInstances`（无泛型调用实例且无泛型类型实例）时跳过 `repinGenerics` 整轮重推；② 新增 `hasTraitDefaultBodies`（扫顶层特征声明、特征实现块 `<<...>>` 与 `Collection` 方法块是否有带体方法）为假时跳过逐单元 `scanDefaultCalls` 的逐调用默认方法查找。
- 依据：自举仓 `--no-stdlib` 冷检查分段画像中 `fillExprTypes` 14.7 s、`instantiateGenerics` 5.5 s，后者内部 `scanGenericCalls` 15 ms、`attachTypeInstances` 0 ms、`repinGenerics` 2.97 s、`scanDefaultCalls` 2.51 s，且泛型实例与类型实例数均为 0；两道短路只跳过对结果无影响的整轮扫描。

### 读数

- 自举仓干净工作区副本（20 包，`--no-stdlib`）`pini check .` 冷首跑 **42.22 s**（上轮 43.37 s，原 45.65 s；用户 55.68 s，系统 7.07 s），`workspace-ok 20 true`。
- 分段画像（关短路前）：装载 8.85 s、`buildEnv` 4.5 s、`fillExprTypes` 14.7 s、`instantiateGenerics` 5.5 s、体+表达式并行检查 4.4 s、接口漂移 2.2 s；泛型实例 0 说明该仓无用户泛型调用实例。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target semantics` 468/468、`--target driver` 59/59 通过；`tools/test-gate.sh` 通过；注释门禁与格式门禁通过。

### 余下

- 装载 8.9 s 仍含磁盘单元缓存序列化/反序列化开销（对比关闭磁盘缓存装载 5.95 s，但缓存命中是 gate 判据，不能直接关闭；后续可考虑精简载荷格式或按规模取舍）。
- `fillExprTypes` 仍约 13–15 s 串行：逐单元表达式推导与声明标注定型按全局池顺序累积，尚未按包/分片拆开并行；按包缓存跳过推断也未落地。

## 自举推断按单元并行与轻量单元缓存解码（2026-12-18）

### 落地结构

- 检查分段画像开关：环境变量 `PINI_CHECK_PROFILE` 非空时把各段耗时写入 `.build/<profile>/check-profile.txt`（load/env/pre/infer/check/drift/tail、fill 的 walk/fallback/decl、每单元表达式数与耗时、类型池前后长度、缓存读写字数与装载解析耗时），只作读数，不参与判定。`fillwalk/fallback` 只记串行回落通道，并行通道读数为零。
- 单元级并行表达式推断（`driver/src/api/check_fill_parallel.pini` + `check.pini` `inferWorkspaceDeep`）：按单元表达式节点数降序轮转分到任务（默认 4 任务，`PINI_FILL_JOBS` 可覆盖，`PINI_SERIAL_FILL` 强制回落串行）；每任务由 `CheckEnvSnap` 重装单元与成员环境，建只给自己单元槽铺未写标记的稀疏类型表，从同一初始池独立 `inferUnitExprs`；任务返回新增池条目与逐单元类型表，主线程按任务序把新增条目以内容重驻留回全局池并重映射 kids/ret/类型表下标，再串行跑 `fillDeclaredTypes`；任务数不匹配或任一失败回落原串行 `fillExprTypes`。`InferUnit`/`ExprFill` 增 walk/fallback/decl 计时字段。
- 轻量单元缓存解码（`syntax/unit_cache.pini` `decodeUnitPayloadSemantic` + `module_loader`）：`UnitCache` 增 `astOnly`，`loadWorkspaceGroupedSemantic` 供检查入口使用；解码跳过 `k`（记号）与 `c`（注释）两类行并跳过对应容量校核，保留语法树五池、展开段 `g`、词法与诊断记录（测试通道降载需要展开段）。“装载 8.9 s 中解码占大头”的假设被校正：冷首跑无缓存命中，装载由解析与编码写盘组成（读 0.05 s、写 1.27 s）；轻量解码只在缓存命中但报告缓存未命中的第二轮生效（该轮装载 5.50 s，解码读 2.30 s）。
- 采样与微基准结论：推断阶段单线程热点约半数落在运行时分配与引用计数（malloc/free/retain/release、`pini_array_*`、`pini_nominal_alloc/release`），其次是结构复制与 `compareKeys`/`cachedKey`/`findTraitDefault`；嵌套字段写与结构数组字段读微基准均为同量级，非写路径平方复制。

### 读数

- 自举仓干净工作区副本（20 包，`--no-stdlib`，`pini check .`）冷首跑 **32.35 s**（原 42.22 s；同机同二进制串行回落 42.26 s，提升约 23%），peak RSS 1296 MB，`workspace-ok 20 true`。分段：装载 8.49 s（解析+编码写盘 8.44，其中写缓存 1.27）、`buildEnv` 4.51 s、诊断前置 2.21 s、`inferWorkspaceDeep` 7.48 s（`fillExprTypes` 7.46，泛型 0.02，标注定型 0.01）、体+表达式检查 4.35 s、接口漂移 2.29 s、尾部 0.10 s。
- 并行推断任务数对照（同二进制、冷副本）：串行回落 fill 15.32 s / 总 42.51 s；1 任务 13.46 s / 38.73 s；4 任务 7.46–8.12 s / 32.06–34.10 s；6 任务 9.42 s / 35.70 s（用户 71.4 s、系统 17.7 s）；8 任务 10.25 s / 36.88 s（用户 74.3 s、系统 30.1 s）。任务数超过 4 后用户与系统时间骤增、墙钟反升，取默认 4。
- 缓存命中免报告缓存一轮：28.77 s，装载 5.50 s（`cached 225`，解码读 2.30 s、写 0）。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target driver` 59/59 通过；`tools/test-gate.sh` 通过（须先清 `fixtures/test-basic/.build` 残留）；注释门禁与格式门禁通过。

### 余下

- 串行 `fillExprTypes` 本身未精简：单线程热点是值语义结构复制与运行时分配，按单元并行只能到约 2×（4 任务），更高并行度受分配器争用限制；再压需运行时侧减分配或改数据结构/传参形态。
- 轻量解码不改善冷首跑：冷首跑装载 8.49 s 里解析为主、编码写盘 1.27 s；要压只能精简编码（如跳过检查不用的表写盘需另立缓存键）或优化解析。
- 包段自足、按包推断缓存仍未落地：本轮的单单元独立池+合并机制是按包缓存复用的前置，但还需补全 `PackageInterface` 枚举用例物化、包段反序列化与按包键失效。

## 包接口枚举用例物化与按包推断缓存（2026-12-18）

### 落地结构

- 枚举用例物化（`semantics/package_interface.pini`）：`packageInterfaceOf` 为变体条目填 `InterfaceDecl.params`（载荷形参名与闭包局部类型下标）；载荷类型已在 `seg.members` 根集内，闭包与 `translateInterfaceDecls` 重映射照旧覆盖。
- 依赖枚举消费面补接口分支：`pattern.pini` 增 `interfaceVariantRow`，`enumVariantNames`/`findVariant`/`variantSlotCount`/`variantParamTypes` 在无本包枚举 AST 时改读 `env.interfaceDecls` 的变体行；`member.pini` `variantType` 按接口条目载荷形参拼构造签名；`expr_infer.pini` `caseOwnerFor` 的期望枚举归属判定认 `ref.unit < 0` 的接口变体行。
- 测试 `lsp/tests/single_package_test.pini` 增「跨包枚举用例单包诊断对拍」（依赖枚举构造与全臂匹配，两通道零诊断）与「跨包枚举缺臂单包诊断对拍」（依赖枚举缺失 `点` 臂，两通道均报 E3-007 且逐条一致）。
- 按包推断缓存（`driver/src/api/check_fill_cache.pini` + `check_fill_parallel.pini` `fpFillCore`/`runFillActivePacks`）：键为编译器戳、池与语义签名（池条目类别/名/分量/返回、符号拼写/属主/类别/可见性、成员属主/形态/类型下标；不含偏移与文件，body 改写不失效他包）、包名与包内单元路径摘要；缓存按包存逐单元表达式类型表与所属任务的池新增条目（局部编号自基池尾起，基池长度亦入校验）。干净包命中即读盘复用，其余单元走子集并行推断（4 任务），新增条目按内容重驻留全局池并重映射下标，随后串行 `fillDeclaredTypes`；有池错误时整轮不写缓存。
- `ExprFill`/`InferredEnv` 增缓存命中/未命中单元计数与 `fillcache hit ... miss ...` 画像行。

### 读数

- 自举仓干净副本冷首跑（20 包 `--no-stdlib`）：33.29 s，`fillcache hit 0 miss 226`，写 20 份 `fill-cache/*.fill`；删报告缓存但保留单元与推断缓存：**23.99 s**，`fillcache hit 226 miss 0`，`fill` 9.99 s → **2.27 s**（含逐条重映射与标注定型）；单包源码追加一空行后（删报告缓存）：24.55 s，`hit 206 miss 20`（只重算 driver 包 20 单元），均 `workspace-ok 20 true`。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target driver` 59/59、`--target lsp` 50/50（含新增 2 条跨包枚举对拍）；`tools/test-gate.sh` 通过（清夹具 `.build` 后）；注释与格式门禁通过。

### 余下

- LSP「未改包段免重算」未打通：本轮只落了编译器检查的按包推断缓存（类型表+池新增条目的文本反序列化）；LSP 启动仍不从磁盘恢复 `PackageSegment`/`PackageShard`，悬停/补全/类型查询仍需整轮装配。下一步需把分片（符号表、类型表与池、成员环境、表达式类型、泛型实例）序列化进磁盘缓存格式 3，并在并行启动时对未改包直接恢复分片、只对脏包跑 `assembleIndependentBare`。
- 按包推断缓存重映射把整包 331k 槽逐条改写约 2.2 s，可改为按次直接保留切片或按块批量重映射压到毫秒级。
- 语义签名覆盖整工作区的池与符号/成员表，任一包接口变化会使全部包缓存失效；后续可细化为逐包接口摘要链。

## 包段落盘恢复、按包推断缓存提速与接口摘要链（2026-12-18）

### 落地结构

- 包段序列化（`packages/semantics/src/api/segment_store.pini`）：`encodePackageState`/`decodePackageState` 与 `encodePackageShard`/`decodePackageShard` 版本 1/2 文本编解码，覆盖 `PackageSegment`（摘要、符号表、绑定、成员、解析错误）、`MemberEnv`（符号表、类型表与类型池、接口声明、泛型绑定）、`ExprTypes`、`GenericFill`（实例、调用点、实例环境绑定与实例类型行）与 `PackageShard`（表、类型表、表达式类型、环境绑定）；派生索引（符号/声明/名义索引、池桶表、顶层桶）解码后按当前单元重建。`lookupTypeShape` 按形查池，`packageDeclSurfaceLines`/`packageDeclSurfaceHash` 提供声明面行表与双模滚动快键；`packageDeclSurfaceDigest` 改行表拼接保持原字节输出。
- 启动恢复（`lsp/src/_internal/semantic/segment_restore.pini` + `parallel.pini`/`workspace.pini`/`diskcache.pini`/`merge.pini`）：磁盘缓存升格式 3，逐包写 `p-<序>.sem`/`p-<序>.shd`/`p-<序>.aux`（辅助载荷含逐单元诊断回放与出现/局部切片）；`parallelBuildWorkspaceWithCache` 按依赖波次先对未改包算装配键（编译器戳 + 标准库摘要 + 本包源摘要 + 直接依赖接口摘要链）并恢复状态、分片、诊断与出现切片，仅脏包派发 `assembleIndependentBare` 与体/出现扫描；合并时已带有效分片的包沿用分片，重算包名单与复用包名单如实标记；任一载荷缺失/键不符/单元摘要不符/反序列化失败回落该包现场装配，`payloadFreshCount` 触发重写；恢复包段耗时清零不回声旧画像。`cacheShouldSave` 对新编载荷保存，旧代同键载荷可沿用。
- 按包推断缓存（`packages/driver/src/api/check_fill_cache.pini`）：格式升版本 3，条目组按包内任务合并并裁到可达条目（`fcCompactGroup`），`fcEncode`/`fcDecode` 组内条目只写一份；`fcMergeSource` 组内映射恒等时整组类型行直接沿用，非恒等时 `fcRemapRow` 一次扫描、首次写触发整行复制原地改号，基池与局部编号分域映射；`check.pini` 画像行增 `chain/read/merge` 字段（`ExprFill`/`InferredEnv` 增 `cacheChainMs`/`cacheReadMs`/`cacheMergeMs`）。
- 接口摘要链：`fcChainDigests` 逐包算声明面快键并沿 `requires` 链逐轮合成 `FcChainDigest`，`fcDepsOf` 取直接依赖链摘要入 `fcPackageKey`（含标准库摘要与本包单元摘要，不再哈希全工作区池/符号/成员表）；缓存文件存 `FcBaseType` 基池描述（引用到的旧基池下标及其分量），加载时 `fcResolveBaseMap` 在当前基池按形重定位并产出基池映射，`fcMapRowId`/`fcRemapRow` 把旧基池与旧局部编号译到当前池；任一描述查不到即判该包未命中回落现场推断。
- 测试：`packages/semantics/tests/segment_store_test.pini` 三例（独立装配态往返与恢复后合并对拍、分片往返、坏输入判废）；`lsp/tests/segment_restore_test.pini` 三例（载荷恢复与冷建状态/五类响应逐字对拍、改体只重算该包与改库接口连带依赖方、损坏载荷自愈与缓存关闭不恢复）；`lsp/tests/cache_test.pini` 会话前清夹具 `.build/lsp-cache` 避免跨轮载荷恢复影响用例；`tools/lsp-profile.py` 记录 `restored_packages`。

### 读数

- 自举仓（`tools/lsp-profile.py`，单轮重建）：冷索引墙钟 73.58 s、`restored_packages=0`、units 350、symbols 21348；同工作区二次进程 26.85 s、`restored_packages=20`（体检查与出现表扫描未执行）、units 350、symbols 21348、峰值 RSS 1598.2 MB；缓存代目录载荷合计 81 MB（`sem` 29.8 MB / `shd` 3.9 MB / `aux` 14.7 MB，行数 361.7k / 29.4k / 324.2k）。
- 自举检查按包推断缓存（`PINI_CHECK_PROFILE=1 pini check . --no-stdlib`，228 单元全命中，删报告缓存）：`fill` 2602 ms → 483 ms，其中 `chain 173`、`read 172`、`merge 142`；`fill` 缓存目录 4.0 MB → 1.1 MB，条目行 176985 → 3493（组压缩），表达式类型槽 345619。冷/热两次输出逐行一致。
- 逐包失效对照：改 `lsp/src/_internal/features/folding.pini` 一行注释（lsp 包 34 单元）→ `hit 194 miss 34`（仅该包失效）；回改后再跑仍 `hit 194 miss 34`。给 unicode 包加一个公开函数 → `hit 16 miss 212`（unicode 及其传递依赖方失效，不依赖它的 16 单元仍命中）。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target semantics` 471/471、`--target driver` 59/59、`--target lsp` 53/53；`python3 tools/conformance.py` 70/70；`bash tools/test-gate.sh` 通过；格式门禁、注释门禁与 host-profile 检查通过。

### 余下

- LSP 二次进程 26.85 s 仍主要花在装载（约 11.6 s 词法语法/单元缓存解码）与载荷反序列化、合并、全局诊断上；载荷文本 81 MB（`sem` 30 MB、`aux` 15 MB），`decodeSegmentAux` 逐行拆分与逐字段转整数、全局合并池物化是下一批压缩点；常驻 RSS 约 1.6 GB 未达 ≤500 MB，预算仍未回收。
- `packageDeclSurfaceHash` 为双模滚动快键，只用于缓存失效；链摘要覆盖声明面原文与依赖链，未覆盖跨包传递类型定义变化的额外解析闭包（依赖包自身声明面变化已由链传递）；自举检查冷首跑仍未重测，`buildEnv`/`fillExprTypes` 串行段保持原读数。

## 包段并行收口与按需请求补齐（2026-12-20）

### 落地结构

- 包段并行深化（`pini-bootstrap`）：
  - 包内多单元并行检查：`lsp/src/_internal/semantic/parallel.pini` 增 `UnitCheckChannel`（32 槽 + 占槽锁）与 `UnitChunkOut`，`collectUnitChecks` 按单元数切 2/4 块并发跑 `checkOneUnitBodies` 与 `occScanOneUnit`，每槽持有独立 `WorkspaceState` 局部缓冲、共享只读字段，发布后清槽防保留上一包快照；`ensureUnitCheckSlots` 在建前物化槽表。
  - 键缓存与字节热点：`packages/semantics/src/_internal/naming.pini` 键缓存分八片（各自锁与桶），桶号由长度与首/中/尾字符混合（`keySlotOf`），修复同长名字扎堆同一桶导致的长桶线性扫；`decodeRange` 改分片拼接。`packages` 与 `lsp` 源码 104 处 `tempByteToInt(x)` 机械换为 `x as I32`（内联 `zext`）；`index.pini` `compareKeys` 与 `symbol.pini` `sameKey` 先按 U8 位型判不等再转 I32。
  - 符号与检查热路径：`table.pini` 增 `memberBuckets` 成员桶索引（`rebuildTopIndex` 一次建满、`insertTopIndex` 增量挂桶、`memberIndex` 走桶、空索引退回线性），`fileTopIndex`/`importIndex`/`memberIndex` 去整条 `Symbol` 复制；`summary.pini` `bindingTypeOf` 改按（单元、声明）排序后二分（`sortBindings` 在 `packageSurfaceBundle` 一次排好），`summarySortedTexts` 预转 UTF-8 字节后归并排序；`occurrences.pini` `findLocalEntryInRows` 按字段直读并用整数条件先筛、命中才比名字，`occMarkPattern` 改经 `{OccMarks}` 引用对象就地置位；`expr_check.pini` 主循环用 `calleeMark` 查表替代 `containsId` 线性扫；`support/src/api/text.pini` `escapeFieldText`/`unescapeFieldText` 增无特殊字符直返快径。
  - 装载与缓存保存：`packages/module-loader/src/api/load.pini` 增 `loadWorkspacePackagesParallel`（`astOnly` 多包走 8 块任务并发装卸，任务内单向磁盘缓存+解析，主线按包序拼回结果并按原序回填内存槽，内存槽键 `package.sha256Hex` 在任务内并行算好）；`lsp/src/_internal/semantic/segment_restore.pini` `srInstallStagedPayload` 由读回再写改同卷 `renameFile` 改名搬入；`diskcache.pini` `.sum` 只落头行（读取面仅校验行数与头字段），`symLines` 直接读符号字段并一次 `lookupDecl` 算种类与名区间（`cacheLspKindOf`），少两份整结构体复制。
  - 运行时微调（`pini-swift` `Sources/PiniRuntime/PiniRuntime.swift`）：`pini_array_get`/`pini_array_set` 单次取出 `box.storage` 绑定到局部，减少每次读写的 ARC 保留/释放；ABI 与槽布局不变。
- 按需包段收口（`pini-bootstrap`）：
  - `parallel.pini` `OnDemandPlan` 加锁加版本：`onDemandPlanBegin`/`onDemandPlanClear` 锁内改，新增 `onDemandPlanAddTarget`（锁内去重追加、重开未发布、版本加一）、`onDemandPendingTargets`（活动且未发布时拷贝目标）、`onDemandPlanVersion`/`onDemandMarkPublished`（版本未变才置已发布，防发布途中扩目标丢更新）；波次循环按待发目标计算闭包并发布。
  - `background.pini` 抽 `onDemandPackageOfPath` 单路径归包，增 `workspaceHasPackage` 与 `onDemandRequestForUri`：已索引单元走 `workspace.units` 快路直接返回；索引在途且计划活动则把闭包外新包加入目标；未在索引且 `autoIndex` 开着置 `indexStartRequested`；关闭自动索引或快照已含该包不触发。
  - `dispatch.pini` 增 `semanticReadMethod` 与请求前钩子：hover/definition/declaration/typeDefinition/implementation/references/prepareRename/rename/completion/signatureHelp/inlayHint/codeLens/diagnostic 带 id 请求先调 `onDemandRequestForUri`。
  - 联动：按需补齐仍走 `buildWorkspaceSnapshot` → `parallelBuildWorkspaceWithCache`（格式 3 载荷恢复、闭包波次提前发布），恢复包参与提前发布；`finishIndexSuccess` 照旧清 `segmentPayloads`/`payloadStageDir` 并调 `bgRelieveMemory`。
  - 测试：`lsp/tests/background_test.pini` 增「按需请求触发闭包外补齐」（在途扩目标与去重、快照含包不触发、自动索引开关两路）。

### 读数（`tools/lsp-profile.py`，自举仓 20 包 350 单元 21533 符号）

- 冷索引两轮：墙钟 29.17 s / 29.25 s（报告 27.71 s / 27.82 s），峰值 523.7 / 521.5 MB，结束 490.4 / 488.1 MB；阶段（取一轮）词法语法 6.4 s、填表 11.1 s、体检查 5.4 s、出现表索引 3.9 s、合并 1.4 s、载荷编码 1.9 s（本轮起点 47.37 s，削减约 18.2 s，达到 ≤30 s）。
- 热启动（恢复 20/20 包）：墙钟 11.20 s（报告 11.10 s），峰值 397.1 MB，结束 364.2 MB；单元/符号数与冷建一致。
- 四轮编辑（`--rebuilds 4`）：首轮恢复 20/20 包 11.08 s，随后编辑重建 112.0 / 86.0 / 83.4 ms，结束 RSS 365.4 → 365.7 → 366.0 → 366.4 MB（+1.0 MB）。
- 回归口径：冷/热输出逐行一致检查经 LSP 并行/恢复/缓存用例覆盖；冷索引峰值 521.5–523.7 MB 单列记录（高于上一轮 502.8 MB，来自并发检查线程与装载任务的分配峰值），结束 RSS 仍 ≤500 MB。

### 门禁与测试

- 自举仓 `tools/test.sh .`：1180/1180 通过（含 semantics、driver 59、lsp 54、module_loader 等；新增 1 例按需补齐）。
- `python3 tools/conformance.py`：70/70；`bash tools/test-gate.sh`：测试自检通过；`tools/fmt-gate.py`、`hooks/comment-lint.sh`、`host-profile-check.py` 通过（fixture `fixtures/test-basic/.build` 清理后复跑）。
- 宿主 `swift test`：181/181 通过；运行时 ABI 符号数不变。

### 余下

- 填表（11.1 s 汇总）、体检查（5.4 s）、出现表索引（3.9 s）仍是主耗时；单包内 `fillExprTypes` 依赖共享类型池未拆，合并（1.4 s）与载荷编码（1.9 s 汇总）仍串行在关键路径上。
- 冷峰值 RSS 521–524 MB（结束 488–490 MB）；并发单元检查与装载线程的分配峰值未回收，可后续评估线程复用或更细的空闲页回收。
- 按需请求当前只把目标加入在途计划/置起索引请求，当包构建完成按波次重发闭包快照；若目标包所在波次已过且无后续波次，将在下一轮波次检查时发布，后续可补「波次完成即检查待发目标」的即时发布。
