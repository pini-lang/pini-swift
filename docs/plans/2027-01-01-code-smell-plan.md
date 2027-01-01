# 代码坏味道治理计划（2027-01-01）

判据一句话：六类坏味道各自钉一条机械判据——读数脚本可复现、门禁可拦截回潮、行为等价由 `swift test` 与既有探针背书——逐批收口，不追行数 KPI，也不拆穷尽分发。

本件是本计划的唯一载体，只写现况与未来；读数与过程记入提交记录与 `docs/plans/readings/2027-01-01-code-smell-readings.md`。范围覆盖工作区内各项目：`pini-swift`（`Sources/`、`tools/`、`Tests/`）、`pini-bootstrap`（`packages/*/src`、`stdlib/src`、`lsp/src`、`tools/`）、`tree-sitter-pini`、`pini.nvim`、`zed-pini` 的源码面；跨仓改动按各仓自己的 `GIT_WORKFLOW.md` 分支与门禁走。六批全做，实施顺序即下表顺序。状态：`pini-swift` 六批已落地并过门禁；`pini-bootstrap` 完成名称收敛（类别码改符号名）与两份读数接入；剩余候选与豁免见第三节末尾。

注意 本计划不产出一份新的「坏味道规范」：判定基线取 Fowler《重构》的常见谱系，落成下表六类，只认能机械计数或能被门禁拦截的项，其余归「不做项」。

## 一、现况基线

量法与逐项读数见 `docs/plans/readings/2027-01-01-code-smell-readings.md`。下表是 2027-01-01 的基线，后续每批收口后在读数件追加新读数，本表不随批次改写。

| 面 | 现况读数 | 说明 |
|---|---|---|
| 全仓体量 | `pini-swift` 177 个 Swift 文件、71362 行；`pini-bootstrap` 244 个 `.pini` 文件、98655 行（不含生成的 `messages.pini`）；`pini.nvim` 13 个文件、1154 行；`tree-sitter-pini` 2 个文件、857 行；`zed-pini` 5 个文件、807 行 | 量法以 `tools/smell-census.py` 输出为准（见读数件） |
| 整表分发 | `IRExpr` 65 个变体、`IRStmt` 23 个变体；`IRExpr` 整表分发至少 6 处：`IREmitter.swift`、`IRValidator.swift`、`EmbeddedMinBackend.swift`、`JSONBackend.swift`、`IRPrinter.swift`、`AsyncStateMachine.swift`（同文件四处变换）；另 `IRShare.swift` 的效应分类、`IRNode.swift` 常量折叠清单按变体列举 | Swift 的穷尽性检查保证新增变体必须处理，不会漏写；坏味道在于同一语义在六处各写一遍，语义改动要同步六处，漂移只能靠 `tools/ir-parity-probe.py` 运行期发现 |
| 大文件 | `IREmitter.swift` 8004 行 / 213 函数；`IRLowerer.swift` 7955 行 / 147 函数；`PiniRuntime.swift` 5442 行 / 292 函数 / 180 个 `@_cdecl`；`TypeChecker.swift` 4706 行；`Parser.swift` 4012 行；`PiniCLI/main.swift` 3300 行 | 行数与函数数为粗量；`PiniRuntime.swift` 没有长函数（最长 103 行），属文件内职责混杂而非函数膨胀 |
| 长函数 | `IREmitter.emitExprValue` 773 行；`IRLowerer.lowerCallExpr` 750 行；`Dispatch.step` 746 行；`TypeChecker.checkExpression` 741 行；`IRLowerer.lowerExprCore` 725 行；`IRLowerer.lower` 678 行；`IREmitter.emit` 533 行；`IRLowerer.lowerMemberCall` 525 行；`IREmitter.emitValuePrint` 376 行 | 按花括号配对实测，含嵌套函数体 |
| 名称串分发 | 全仓 `case "字面量"` 323 处、`== "字面量"` / `!= "字面量"` 640 处（含 DAP / LSP 协议字段、CLI 选项、错误文案等合理匹配，需人工筛）；集中在 `IRLowerer.swift` 63、`PiniCLI/main.swift` 45、`Lexer.swift` 39（字符字面量，非坏味道）、`IREmitter.swift` 29、`ForeignMacroEvaluator.swift` 17、`CHeaderTranslator.swift` 16 | 判定为坏味道的部分：类型名（`Array` / `Slice` / `Optional` / `Set` / `Dict` / `WeakRef` / `UnownedRef` / `LazyRef` / `Chan` / `Result`）在 `IRLowerer.swift` 按字符串分派；原子操作名（`load` / `cas` / `store` / `add` / `send` / `recv` / `close` / `wait` / `notify` / `isClosed` 等）在 `IRLowerer.swift` 与 `IREmitter.swift` 各写一套；内建名到 C 符号的映射在 `IREmitter.swift` 按字符串查表；`RuntimeOps.swift` 与 `Dispatch.swift` 按 `"Bool"` / `"Chan"` / `"Condvar"` / `"select"` 字符串分派 |
| 致命兜底 | 全仓 `fatalError(` 85 处（`IREmitter.swift` 81 处）、`try!` 2 处 | 多数注释写明「IRLowerer 已保证」，属不可达断言；问题在形式分散、崩溃时只有字符串没有节点上下文 |
| 自举仓 | 大文件 47 个（`bodies.pini` 6690、`expr.pini` 3552、`dispatch.pini` 3338、`parser.pini` 2829、`expansion.pini` 2124、`printer.pini` 1864、`expr_infer.pini` 1757、`code.pini` 1756 等）；长函数 39 个（`diagnosticMessage` 632、`main` 479、`assemblePackages` 415、`buildWorkspaceSnapshot` 402、`parallelBuildWorkspaceWithCache` 374、`emitExprCore` 309 等）；`case "字面量"` 3419 处，其中 `messages.pini` 为生成物不计，集中在 `codes.pini` 460、`externs.pini` 127、`catalog.pini` 88、`builtin.pini` 47 等 | 自举侧用整数类别码分派（`IrExprKind` 等），无 Swift 式枚举穷尽性；名称串大多为诊断码与错误模板映射 |
| 三个编辑器仓 | `tree-sitter-pini` 的 `grammar.js` 777 行（生成语法用）、`pini.nvim` 13 文件、`zed-pini` 5 文件；无长函数、无名称串分派、无致命兜底 | 规模小，纳入普查与命名口径，不列拆件目标 |
| 既有门禁 | `ir-contract-check.py`、`capability-census.py`、`builtin-inventory-check.py`、`scalar-set-check.py`、`runtime-abi-check.py`、`ir-parity-probe.py`、`backend-duty-check.py`（警告级）、注释门禁 `hooks/comment-lint.sh`、格式门禁 `tools/fmt-gate.py` | 已有「契约—源码—导出」三方对表的手法（如 `scalar-set-check.py`），名称收敛可直接沿用；`backend-duty-check.py` 是「先警告级读数、后 strict」的现成先例 |

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| 行为等价 | 每批语义零变化：不新增分支、不改公开签名、不改 IR 文本形态与运行时 ABI；唯一验收凭据是 `swift test` 全绿加相关门禁读数不回退 |
| 先机械化 | 每类坏味道先落计数脚本或门禁，再改代码；阈值写进脚本与下表，不靠口头约定 |
| 阈值性质 | 下表数字是读数阈值不是 KPI：为凑行数拆函数、把可读的整表分发拆散，都算违反口径；确需放宽时先改本表并写明理由，再改脚本；行数限制由实施者在本轮人工执行，不新增专门 lint |
| 新文件命名 | 对齐各项目既有习惯：`pini-swift` 用 `<主题>.swift` 与 `<主题>+<方面>.swift`（如 `IREmitter+Backend.swift`）、按语言目录分家；`pini-bootstrap` 用 `<主题>.pini` 落 `_internal/`、对外入口留 `api/`；编辑器仓沿现有目录与命名；不发明新后缀或新目录层级 |
| 穷尽分发 | 保留整表 `switch` 的穷尽性，不为了「缩文件」把分发搬到协议或多态；要收敛的是名称串与重复的语义映射，不是 `switch` 本身 |
| 兜底形式 | LLVM 发射路径不能 `throw`：不可达断言保留崩溃语义，但收敛到单一断言入口并带上 IR 节点上下文；不把 `fatalError` 改成返回错误或 `throws` |
| 一批一件 | 每批独立分支、独立提交；拆函数一批只拆一个函数；门禁红即回滚该批，不带着红灯进下一批 |
| 批次顺序 | 先立仪表再收口；名称收敛排在长函数拆解之前，避免在将被搬动的函数里先改字符串判据导致二次返工 |
| 计划承载 | 判据、批次台账与出口条件都写在本件；原始读数与命令记读数件；不另起摘要件或副本 |

## 三、批次与判据

每批的出口条件必须同时满足：该批判据成立、`swift test` 全绿、相关既有门禁读数不回退、读数件追加本轮读数。状态初始一律为「未开工」。

### 1. 台账基线

- 内容：新增 `tools/smell-census.py`，一次输出五类读数——整表分发点、大文件行数与函数数、最长函数前 10、名称串分发点（按文件分组、排除字符字面量与豁免表）、`fatalError` / `try!` 计数；脚本只读，不依赖构建产物。首轮读数写入读数件。
- 改动面：`tools/smell-census.py`、`docs/plans/readings/2027-01-01-code-smell-readings.md`、必要时一行接入 CI 脚本清单。
- 出口判据：脚本退出码 0，且在同一工作树连跑两次输出逐字节一致；输出含上述五类计数与 `pini-swift` 全仓行数；读数件记下基线读数与量法；不修改任何 `Sources/` 文件。
- 代价与风险：纯新增脚本，风险仅在正则误报；用豁免表登记合理匹配（协议字段、CLI 选项、错误文案），豁免项须逐条写理由。

### 2. 分发契约

- 内容：新增 `tools/ir-dispatch-census.py`：以 `IRNode.swift` 的 `IRExpr` / `IRStmt` 变体清单为分母，核 `IREmitter.swift`、`IRValidator.swift`、`EmbeddedMinBackend.swift`、`JSONBackend.swift`、`IRPrinter.swift`、`AsyncStateMachine.swift` 六处是否显式出现每个变体，输出「变体 × 分发点」矩阵与差集（显式出现但归类无说明、或某处整表缺失）。
- 改动面：新增脚本与一份豁免登记（放在脚本内的白名单常量或旁挂 TSV，二选一，写进脚本头注释）；不合并六处分发。
- 出口判据：脚本对 65 个 `IRExpr` 变体与 23 个 `IRStmt` 变体逐一给出判定；差集为 0 或差集条目全部登记豁免且每条写明理由；脚本接入 CI 为警告级（仿 `backend-duty-check.py`），`--strict` 通过；不修改 `Sources/`。
- 代价与风险：这是把「语义漂移靠运行探针偶然发现」前移为静态读数，不承诺消灭漂移；若矩阵出现大量误判，先修脚本判据而不是放宽阈值。

### 3. 名称收敛

- 内容：三张权威表各自只声明一次，其它处只引用不重列——类型名清单（归 `PiniCore` 或 `PiniIR` 的单一枚举，替换 `IRLowerer.swift` 按字符串分派的类型名分支）、原子操作名清单（`IRLowerer.swift` 与 `IREmitter.swift` 共用一张表，两边分叉名如 `tempByteToInt` 同表同判）、内建名到 C 符号映射（`IREmitter.swift` 查表改为引用 `BuiltinInventory.swift` 既有清单，不另建第三张表）；`RuntimeOps.swift` 与 `Dispatch.swift` 的 `"Bool"` / `"Chan"` / `"Condvar"` / `"select"` 分派改为枚举或既有类型枚举。
- 改动面：`IRLowerer.swift`、`IREmitter.swift`、`BuiltinInventory.swift`（引用侧）、`RuntimeOps.swift`、`Dispatch.swift` 与对应权威表定义文件；按三张表分三个提交，每个提交只收敛一张表。
- 出口判据：每张表收敛后，旧字符串字面量在该文件内 `rg` 命中为 0（豁免表内条目除外）；新增仿 `scalar-set-check.py` 的双向对表检查——「表内名字都有处理分支」与「处理分支名字都在表内」差集均为 0，脚本接入 CI 并 `--strict` 通过；`swift test` 全绿；`builtin-inventory-check.py` 通过；权威表放 `PiniIR` 以 `public` 枚举暴露（跨模块共用唯一份），既有公开符号签名不变。
- 代价与风险：改动集中在 `IRLowerer.swift` 与 `IREmitter.swift` 两处核心发射路径，单次提交面须控制在一张表；若某名字在上下游有历史别名（如 `Dictionary` 与 `Dict`、`tempUtf8Bytes` 与 `chars`），权威表须显式列出别名并写处理注释，不得静默合并。

### 4. 长函数拆解

- 内容：按体量从大到小，一次只拆一个：`IREmitter.emitExprValue`（773 行）→ `IRLowerer.lowerCallExpr`（750）→ `Dispatch.step`（746）→ `TypeChecker.checkExpression`（741）→ `IRLowerer.lowerExprCore`（725）→ `IRLowerer.lower`（678）→ `IREmitter.emit`（533）→ `IRLowerer.lowerMemberCall`（525）→ `IREmitter.emitValuePrint`（376）。拆法：按 IR 变体族/语句类别提取 `private` 辅助函数，不引入新抽象层、不加协议、不改参数列表语义。
- 改动面：单文件内的函数体搬移与 `private func` 提取；每个函数一个提交。
- 出口判据：目标函数 ≤ 150 行；每个新提取函数 ≤ 150 行（阈值按本文件量级档位自管，统一拉齐到 150）；目标与提取函数均不新增对外签名；函数内 `switch` 分支集合与拆前一致；`swift test` 全绿；`tools/comment-lint.sh` 通过。
- 状态：`emitExprValue`（113 行）、`step`（拆分后 9 个分支组助手）、`lowerExprCore`（43 行）、`checkExpression`（65 行）、`emitValuePrint`（38 行）五项已拆并过测；`checkCallExpr` 256 行是 `checkExpression` 的单分支整体提取，记为下轮候选；`lowerCallExpr`、`lower`、`emit`、`lowerMemberCall` 四个顺序装配型长函数（局部状态贯穿，机械提取会引入大量参数搬运）本轮不拆，登记为后续候选。
- 代价与风险：编译器核心文件改动，与其它会话并发时冲突面大；按「一次一个函数、一个提交」限制冲突半径。注意 不为迁就阈值拆散 `switch` 的穷尽体——分支数多于 150 行时允许保留在单个分发函数内，改按「外层函数短、内层分发函数可超」处理，登记后不算未达标。

### 5. 大件分部

- 内容：`PiniRuntime.swift`（5442 行 / 180 个 `@_cdecl`）按 `docs/spec/runtime-abi.md` 的族分组拆成多个文件（对象与集合、字符串、并发与任务、通道、选择等待、FFI 辅助等），每个文件对应一个主族；拆后用 `extension` 组织类型或保持顶层自由函数，只搬不改。`IREmitter.swift` 与 `IRLowerer.swift` 的文件级分家排在长函数拆解之后，是否做由长函数批的读数决定，未定前不写进批次台账。
- 改动面：`Sources/PiniRuntime/` 下新增若干 `.swift`、`PiniRuntime.swift` 保留公共前置与私有工具；`Package.swift` 如需显式列文件则同步（默认按目录自动纳入，改前先核对）。
- 出口判据：`runtime-abi-check.py` 通过（导出符号集合与族计数逐项不变、总数 180 不变）；`builtin-inventory-check.py` 通过；每个新文件 ≤ 1500 行、`PiniRuntime.swift` 残留 ≤ 1500 行；无公开签名增减；`swift test` 全绿。
- 状态：`PiniRuntime.swift` 按 ABI 族拆为五件（`PiniRuntime.swift` 1393 行 · `+FFI` 838 · `+Text` 914 · `+Concurrency` 1220 · `+System` 1137），顶层 `@_cdecl` 导出集合未变；`runtime-abi-check.py` 与 `builtin-inventory-check.py` 同步改为读取目录全部 Swift 文件；自举仓大文件（`bodies.pini` 等）与 `IREmitter` / `IRLowerer` 继续拆件登记为后续候选。
- 代价与风险：跨平台条件编译（`#if canImport(Darwin)` / `Glibc`）与线程本地存储的注释块必须随符号同迁，不留注释孤儿；一旦某个符号依赖文件内 `private` 工具，先迁工具再迁符号，避免循环引用。

### 6. 兜底收口

- 内容：`IREmitter.swift` 的 81 处 `fatalError` 收敛到单一断言入口（如 `invariantFailure(_ message: String, node: ...)`），入口附带当前 IR 节点摘要后仍走 `fatalError`；保留每处的原消息语义（谁保证的、什么前提），不改变触发条件。`try!` 2 处逐处裁定：能换 `try?` 加明确诊断的换，不能的留并登记理由。
- 改动面：`Sources/PiniBackendLLVM/CodeGen/IREmitter.swift` 与新增断言辅助定义；`tools/smell-census.py` 增补「裸 `fatalError(` 计数」门禁读数。
- 出口判据：`IREmitter.swift` 中直接 `fatalError(` 调用数为 0（除断言辅助自身的定义处）；81 处调用点全部改走断言入口且消息文本逐条保留；`smell-census.py` 的裸调用计数为 0 并接入 CI；`swift test` 全绿；`try!` 残留数下降或 2 处均有登记理由。
- 状态：新增 `Sources/PiniSyntax/InvariantFailure.swift` 的 `invariantFailure(_:)` 与运行时侧 `_piniInvariantFailure(_:)`；全仓 `Sources/` 裸 `fatalError(` 仅剩两处入口定义，`try!` 清零（`DAPServer.parseModule` 改 `do/catch`）；新增 `tools/fatal-fallback-check.py` 并接入 CI；`swift test` 全绿。
- 代价与风险：崩溃文案会多出节点上下文（可观察变化仅在崩溃消息，属可接受），但断言辅助本身必须极小、`@inline(__always)`、不引入分配，避免把不可达路径的零成本变成发射期开销。

## 四、不做项

- 不把整表 `switch` 拆成多态/协议/访问者：穷尽性由编译器保证是本工程资产，协议化会把编译期错误变成运行期漏判。
- 不改注释密度、注释语言风格与 `docs/spec/` 规范条文：注释质量与规范一致性问题不在坏味道治理范围。
- 跨仓拆件与诊断码表另立后续批次：自举大文件、自举诊断码表、`checkCallExpr` 等见第六节候选，不在本轮硬拆。
- 不设「坏味道密度」「代码行数上限」类总 KPI：只按本表六类逐批收口，读数作趋势参考，不作验收阈值。
- 不把 `try!` 之外的可选值强制解包、不追 `force_cast` 类小项：未进入基线读数，不增列为坏味道。

## 五、验证与门禁

- 每批改动面：Swift 源码改动跑 `swift test`；计划与文档改动跑 `tools/check-doc-links.sh`；注释改动跑 `hooks/comment-lint.sh`；格式化相关跑 `tools/fmt-gate.py`。
- 专项门禁：台账基线跑 `python3 tools/smell-census.py`；分发契约跑 `python3 tools/ir-dispatch-census.py`（先警告级，收口后 `--strict`）；名称收敛跑新增的双向对表检查与 `tools/builtin-inventory-check.py`、`tools/scalar-set-check.py`；大件分部跑 `tools/runtime-abi-check.py` 与 `tools/builtin-inventory-check.py`；兜底收口跑 `tools/smell-census.py` 的裸调用读数。
- 语义等价凭据：每批合入前在分支上跑 `swift test`；涉及后端发射面时补 `tools/ir-parity-probe.py` 与 `tools/ir-contract-check.py`、`tools/capability-census.py --check`，确认双通道行为与契约表不变。
- 提交纪律：按 `GIT_WORKFLOW.md` 从最新 `main` 切特性分支，一批评审一次，`--no-ff` 合并后切回工作分支；提交信息 `refactor(<scope>): ...` 写清该批收口的坏味道类与判据名。

## 六、后续候选与豁免

| 项 | 现况 | 处置 |
|---|---|---|
| 长函数残项 | `checkCallExpr` 256 行（单分支整体提取）；`lowerCallExpr` 750、`lower` 678、`emit` 533、`lowerMemberCall` 525（顺序装配型，局部变量贯穿） | 登记为下一轮候选；不在本轮硬拆，避免把顺序状态机拆成参数搬运 |
| 自举大文件与长函数 | `bodies.pini` 6690、`expr.pini` 3552、`dispatch.pini` 3338、`parser.pini` 2829 等 47 个文件；长函数 39 个；生成物 `messages.pini` 已从普查排除 | 自举包按 `api/` + `_internal/` 装配，拆件需先验证包内文件装配规则；本轮不硬拆，登记为下一轮候选 |
| 自举名称串 | `codes.pini` 460、`externs.pini` 127、`catalog.pini` 88、`builtin.pini` 47 等为诊断码与错误模板映射，非调用分派 | 本轮只收敛 IR 节点类别码（`bodies.pini` 57 处数字比较改 `irExprTag` / `irStmtTag` 符号名）；诊断码表另立议题 |
| 运行时其余名称串 | `RuntimeOps` 的标量名分派已有 `scalar-set-check.py` 双向对表；`Dispatch.chanBuiltin` 字符串分支未动 | 已有门禁覆盖的不重复造表；`chanBuiltin` 留待下一轮 |
| `IRLowerer` 原子/通道降载语义 | 原 `Chan` 分支里的 `"notify"` 合并分支（`case "close", "notify"`）收窄为 `IRChanMember.close`，`notify` 不再被误认成 `Chan` 成员 | 语言面 `Chan` 本无 `notify`，语义层门禁不产生该调用；如后续有补丁语料依赖按回归缺陷处理 |
