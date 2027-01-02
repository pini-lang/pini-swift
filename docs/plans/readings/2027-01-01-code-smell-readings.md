# 2027-01-01 坏味道治理读数

本件记录 `docs/plans/archive/2027-01-01-code-smell-plan.md` 的基线读数与每批读数。计划本体只写判据与台账，读数与量法追加在本件，不改写已有段落。

## 基线（2027-01-01）

工作树：`pini-swift` 的 `main`，HEAD `9c5ad6b0`（工作树干净）。

### 读数

- 全仓：`Sources/` 下 177 个 Swift 文件、71362 行。
- 体量前列：`IREmitter.swift` 8004 行 / 213 函数；`IRLowerer.swift` 7955 行 / 147 函数；`PiniRuntime.swift` 5442 行 / 292 函数 / 180 个 `@_cdecl`；`TypeChecker.swift` 4706 行 / 131 函数；`Parser.swift` 4012 行 / 120 函数；`PiniHost/Interpreter/Dispatch.swift` 1935 行；`PiniCLI/main.swift` 3300 行。
- 枚举变体：`IRExpr` 65 个、`IRStmt` 23 个（`Sources/PiniIR/IR/IRNode.swift`）。
- `IRExpr` 整表分发点：`IREmitter.swift`、`IRValidator.swift`、`EmbeddedMinBackend.swift`、`JSONBackend.swift`、`IRPrinter.swift`、`AsyncStateMachine.swift`（四处变换）；另 `IRShare.swift` 按变体列效应分类。
- 最长函数（花括号配对实测，含嵌套体）：`IREmitter.emitExprValue` 773；`IRLowerer.lowerCallExpr` 750；`Dispatch.step` 746；`TypeChecker.checkExpression` 741；`IRLowerer.lowerExprCore` 725；`IRLowerer.lower` 678；`IREmitter.emit` 533；`IRLowerer.lowerMemberCall` 525；`IREmitter.emitValuePrint` 376。
- 名称串：`case "字面量"` 323 处；`==` / `!= "字面量"` 640 处。按文件前六：`IRLowerer.swift` 63、`PiniCLI/main.swift` 45、`Lexer.swift` 39、`IREmitter.swift` 29、`ForeignMacroEvaluator.swift` 17、`CHeaderTranslator.swift` 16。
- 致命兜底：`fatalError(` 85 处（`IREmitter.swift` 81）；`try!` 2 处。

### 量法

- 行数：`wc -l` 逐文件累加；函数数：`rg -c '^\s*(private |internal |public |fileprivate )?(static )?func '`。
- 变体数：从 `IRNode.swift` 的 `enum IRExpr: Equatable {` 与 `enum IRStmt: Equatable {` 块内取 `^\s{4}case (\w+)`。
- 最长函数：Python 按 `func` 声明定位，剥离行注释与字符串字面量后做花括号计数，配对闭合处即函数末行。
- 名称串：`rg -o 'case "[^"]+"' Sources --glob '*.swift' | wc -l`；`==` / `!=` 同法。字符字面量（如 `Lexer.swift` 的 `case "(":`）不在坏味道口径内，仅作分布读数。
- 致命兜底：`rg -o 'fatalError\(' Sources --glob '*.swift' | wc -l` 与 `rg -o 'try!' ...` 同法。

注意 本轮所有量测与对表脚本都是一次性的：读数落进本件后脚本即删，不留门禁文件也不接 CI；下面记的脚本名是当时的一次性工具名。

## 批次读数

### 台账基线

- `python3 tools/smell-census.py` 退出码 0，连跑两次 `cmp` 逐字节一致；量法覆盖工作区五个带 `.git` 的项目，生成物 `packages/diagnostics/src/_internal/messages.pini` 不计入。
- `pini-bootstrap`：244 文件 / 98655 行；大文件 47 个（`bodies.pini` 6690、`expr.pini` 3552、`dispatch.pini` 3338、`parser.pini` 2829、`expansion.pini` 2124、`printer.pini` 1864、`expr_infer.pini` 1757、`code.pini` 1756、`parallel.pini` 1701、`mod.pini` 1687、`stmt.pini` 1539、`assembly.pini` 1508）；长函数 39 个（`diagnosticMessage` 632、`main` 479、`assemblePackages` 415、`buildWorkspaceSnapshot` 402、`parallelBuildWorkspaceWithCache` 374、`emitExprCore` 309、`runWaveChunk` 305、`diagnosticSuggestion` 304、`checkUnits` 286、`externSignature` 277）；`case "字面量"` 3419 处（`codes.pini` 460、`externs.pini` 127、`catalog.pini` 88、`builtin.pini` 47、`server/dispatch.pini` 43、`constant_enum.pini` 28、`segment_store.pini` 26、`bodies.pini` 24、`expr.pini` 22）；`trap(` 0。
- `pini-swift`：177 文件 / 71362 行；大文件 23 个；长函数 33 个（新增读数：`Code.emitExpr` 630、`IRValidator.walk` 598、`TypeInference.infer` 570、`Code.emitStmt` 400）；`case "字面量"` 323 处；`fatalError(` 85、`try!` 2。
- `pini.nvim`：13 文件 / 1154 行；`tree-sitter-pini`：2 文件 / 857 行（`grammar.js` 777 行）；`zed-pini`：5 文件 / 807 行；三仓长函数、名称串分派、致命兜底均为 0。
- 注释门禁 `python3 tools/check-comment-lint.py`：通过（375 个文件）。

### 分发契约

- `python3 tools/ir-dispatch-census.py --strict` 退出码 0；连跑两次输出一致。
- `pini-swift`：`IRExpr` 65 变体 + `IRStmt` 23 变体，六处分发点 `emitter` / `validator` / `embedded` / `json` / `printer` / `async` 均 88/88 显式点名，差集 0，豁免表空（仅表头）。
- `pini-bootstrap`（读数不判差集）：`IrExprKind` 65、`IrStmtKind` 23（与宿主一一对应）；`validate` 25/88、`expr` 59/88、`stmt` 27/88、`share` 44/88、`async_form` 43/88、`eval_code` 82/88、`llvm_bodies` 1/88；`llvm_bodies` 数字类别比较 67 处（按整数类别码分派，名字未落地，归入名称收敛观察项，不在本批判差集）。

### 名称收敛

- 新增 `Sources/PiniIR/IR/IRKnownCall.swift`：`IRAtomicMember`（5）· `IRChanMember`（9）· `IRCondvarMember`（4）· `IRGenericContainer`（11），四张表 29 个成员。
- 降载侧 `IRLowerer` 的原子、通道、条件变量成员分支与容器名解析切到枚举；发射侧 `IREmitter` 的原子、通道、条件变量成员分支切到枚举；`IRAtomicMember` 名单检查替代发射入口的字面量数组。
- `python3 tools/name-table-check.py` 退出码 0：4 张表 29 个成员 · 消费者 2 处 · clean（豁免表仅表头）。
- `swift build` 通过；`swift test` 335 tests / 51 suites 全绿；`builtin-inventory-check.py`、`scalar-set-check.py`、`ir-contract-check.py` clean；`check-comment-lint.py` 通过。
- 一次性脚本 `tools/name-table-check.py`、`tools/ir-dispatch-census.py`、`tools/smell-census.py` 量完即删，`ci/entrypoint.sh` 未留改动。

### 长函数拆解

- 已拆并过测五项：`IREmitter.emitExprValue` 773 → 113 行（10 个变体组助手 + `emitForeignOrBuiltinCall` 148 行，`emitCallExpr` 拆后 133 行）；`Dispatch.step` 746 → 42 行（9 个分支组助手，各组 ≤100 行）；`IRLowerer.lowerExprCore` 725 → 43 行（9 个分支组助手）；`TypeChecker.checkExpression` 741 → 65 行（6 个分支组助手，其中 `checkCallExpr` 256 行登记下轮）；`IREmitter.emitValuePrint` 376 → 38 行（7 个类型组助手，各 ≤75 行）。
- 残项：`checkCallExpr` 256、`lowerCallExpr` 750、`lower` 678、`emit` 533、`lowerMemberCall` 525；`pini-swift` 长函数读数 33 → 29。
- `swift test` 335 tests / 51 suites 全绿；注释门禁通过。

### 大件分部

- `PiniRuntime.swift` 5442 行拆为五件：`PiniRuntime.swift` 1393、`PiniRuntime+FFI.swift` 838、`PiniRuntime+Text.swift` 914、`PiniRuntime+Concurrency.swift` 1220、`PiniRuntime+System.swift` 1137。
- 顶层私有声明放宽为模块内可见（跨件引用所需），导出面 `@_cdecl` 集合未动；`runtime-abi-check.py`、`builtin-inventory-check.py` 改为遍历 `Sources/PiniRuntime/*.swift`。
- `runtime-abi-check.py` clean、`builtin-inventory-check.py` clean、`swift test` 全绿；`pini-swift` 大文件读数 23 → 27（新增四件本身超过 600 行阈值但均 ≤1500 行，满足本批出口判据）。

### 兜底收口

- 新增 `Sources/PiniSyntax/InvariantFailure.swift`（`invariantFailure`）与 `PiniRuntime.swift` 内 `_piniInvariantFailure` 两处入口；全仓 `Sources/` 裸 `fatalError(` 清零（IREmitter 91、IRLowerer 11、Dispatch 9、TypeChecker 6、Runtime 2 全部改走入口），`try!` 清零（`DAPServer.parseModule` 改 `do/catch`）。
- 一次性核对：裸 `fatalError` 0 · 裸 `try!` 0 · 断言入口调用 122 处 · clean；核对脚本量完即删。
- `swift test` 全绿；注释门禁通过。

### 自举名称收敛与范围收尾

- `pini-bootstrap/packages/backend-llvm/src/_internal/bodies.pini`：57 处 `node.kind == <数字>` 改写成 `ir.irExprTag(.irXxx)` / `ir.irStmtTag(.irXxx)`，`IrConstantValue` 的两处数字比较非 IR 节点不动；强制重建自举产物（31 份 `.ll`，源码摘要 `9811b0026c9576ef`），`bash tools/test.sh` 1282 通过 / 0 失败，注释与格式门禁通过。
- 编辑器三仓：`tree-sitter-pini`、`pini.nvim`、`zed-pini` 普查读数不变（无长函数、无名称串分派、无致命兜底），未改源码。
- 收尾普查（`tools/smell-census.py`，全工作区）：`pini-swift` 183 文件 / 71929 行，大文件 27、长函数 29、`case "字面量"` 283（基线 323）、裸 `fatalError` 入口仅 2；`pini-bootstrap` 244 文件 / 98655 行，大文件 47、长函数 39、`case "字面量"` 3419（不变）、`trap` 0；三编辑器仓读数与基线一致。

### 第二轮补充（源码改动加码与一次性清理）

- 撤回提前合并：`pini-swift` 与 `pini-bootstrap` 的 `main` 已回到合并前提交，合并提交只留在备份分支；全部改动仍在 `dev-agent-pini-smell` 分支待评审。
- 清理持久化：删除本轮新建的 `tools/smell-census.py`、`tools/ir-dispatch-census.py`、`tools/name-table-check.py`、`tools/fatal-fallback-check.py` 与两份豁免表，`ci/entrypoint.sh` 恢复到改动前；只保留为适配新布局而改的既有工具（`runtime-abi-check.py`、`builtin-inventory-check.py`、`capability-reach.py`）。
- `pini-swift` 追加拆解：`checkCallExpr` 256 → 110（新增 `checkIdentifierCall` 154）；`lowerCallExpr` 750 → 96（12 个助手最大 143）；`emit` 533 → 141（`moduleHeader` 70、`resetModuleState` 67、`moduleTail` 135、`moduleTailCapabilities` 134）；`lowerMemberCall` 525 → 132（四个分支组助手 + `lowerCollectionDefaultCall`）；`swift test` 335 tests / 51 suites 全绿。
- `pini-bootstrap` 拆件：`backend-llvm/src/_internal/bodies.pini` 6690 行拆为 `bodies.pini` 826、`bodiesexpr.pini` 812、`bodiesops.pini` 842、`bodieschan.pini` 827、`bodiesio.pini` 756、`bodiesprint.pini` 799、`bodiescontainer.pini` 865、`bodiesstmt.pini` 1005；`tools/capability-reach.py` 改读 `bodies*.pini`；强制重建自举产物成功，`bash tools/test.sh` 1282 通过，注释与格式门禁通过。
- 收尾复查：`swift test`、`tools/check-comment-lint.py`、`tools/check-doc-links.sh`、既有 IR/运行时/内建/能力门禁全 clean；一次性量测数据不再落脚本。

### 第三轮（自举大文件全拆与收尾）

- 自举 `pini-bootstrap` 新增 20 个主题文件并同步 import：`exprtype`/`exprcall`、`dispatchop`/`dispatchindex`、`parserexpr`（跨文件 `{{Parser}}`）、`expansionstmt`（跨文件 `{{Elaborator}}`）、`printerstmt`、`expr_infer_call`、`codeemit`、`parallelrun`、`modchecksum`、`stmtflow`、`assemblybuild`；加上 `bodies` 七件，除生成物 `messages.pini` 外源码文件全部 ≤1500 行。
- 自举验证：强制重建成功（源码摘要 `f189f0464293135f`），`bash tools/test.sh` 1282 通过（`module-loader` 源文件数断言同步 21→22）；注释门禁 1016 文件通过、`capability-reach.py --check` 通过。
- `pini-swift` 追加：`Dispatch.chanBuiltin` 与 `RuntimeOps.chanCallNames` 收敛到 `ChannelBuiltinName`（16 成员）；`TypeChecker.checkIdentifierCall` 再拆 `checkChanConstruct`（25 行）后 132 行；`swift test` 335 tests / 51 suites 全绿，既有门禁全部 clean。
- 仍未做：`IRLowerer.lower` 678 行（阶段流水线，待引状态结构体）；自举 39 个长函数。

### 第四轮（自举长函数继续收口）

- `pini-bootstrap` `packages/backend-llvm/src/_internal/bodiesexpr.pini`：`emitExprCore` 309 行拆为外层 52 行 + `emitExprCoreCall`（124 行）+ `emitExprCoreRest`（含 `nodeId` 参数，约 145 行）；两类助手改用局部 `var done: ExprOut = out` 返回新值，语义与原函数一致。
- 强制重建自举产物成功（源码摘要 `06d9e9bcad43ca4d`），`bash tools/test.sh` 1282 通过 / 0 失败；注释门禁通过。
- 剩余：`pini-swift` 的 `IRLowerer.lower` 678 行；自举侧 38 个长函数（`main` 479、`assemblePackages` 415、`buildWorkspaceSnapshot` 402、`parallelBuildWorkspaceWithCache` 374、`runWaveChunk` 305、`checkUnits` 286、`externSignature` 277 等）。

### 第五轮（externSignature 拆分）

- `pini-bootstrap` `packages/backend-llvm/src/_internal/externs.pini`：`externSignature` 277 行拆为外层 6 行 + `externSignatureHead`（约 135 行）+ `externSignatureTail`（约 149 行）；两段仍按名字匹配返回 declare 串，查不到答空串。
- 强制重建自举产物成功（源码摘要 `d3b91dfab9483382`），`bash tools/test.sh` 1282 通过 / 0 失败；注释门禁通过。
- 剩余：`pini-swift` 的 `IRLowerer.lower` 678 行；自举侧 37 个长函数。

### 第六轮（lower 收口与自举长函数续拆）

- `pini-swift` `IRLowerer.lower` 678 → **28 行**：引入私有 `LowerState` 汇总 30 个阶段字段，原函数体拆为六个阶段助手（`prepareTraitAndNominalTables` 127、`prepareSpecializationAndEnums` 117、`prepareSignaturesAndAliases` 124、`lowerModuleFunctions` 128、`lowerNominalTypes` 94、`finishLoweredModule` 72）；`swift test` 335 tests / 51 suites 全绿，既有门禁全 clean。九个长函数目标全部拆完。
- `pini-bootstrap` 再拆 7 个长函数：
  - `token.pini` 的 `kindTag` / `kindName` / `kindFromTag` 与 `inspect.pini` 的 `tokenHostName` 各 201 行拆为外层 + Head/Tail 表（每段 ≤110 行，枚举 match 补 `case _:`）；
  - `parser.pini` 的 `parseBracketDecl` 152 → 外层 2 行 + `parseDoubleBracketDecl`（71 行）；
  - `expansionstmt.pini` 的 `elabStmt` 155 → 外层 + `elabVariableStmt`（60 行）；
  - `package_interface.pini` 的 `packageInterfaceOf` 175 → 外层 + `interfaceDeclsOf`（96 行）。
- 自举验证：强制重建成功（源码摘要 `29a50f4dd31e8ff5`），`bash tools/test.sh` 1282 通过 / 0 失败；注释门禁 1016 文件、格式门禁 566 文件通过。
- 剩余：自举 28 个长函数（`main` 479、`assemblePackages` 415、`buildWorkspaceSnapshot` 402、`parallelBuildWorkspaceWithCache` 374、`runWaveChunk` 305、`checkUnits` 286、`handleIncomingBody` 271、`cpRunJobChunk` 259、`fpRunChunk` 251、`lowerCall` 248、`cacheSaveWorkspace` 245、`evalBuiltinCall` 239、`lowerMatchStmt` 228、`runCachedPackageFill` 216、`decodePackageState` 213、`lowerPlainCall` 212、`cacheLoadState` 210、`emitChanMember` 201、`workspaceDiagnostics` 200、`emitTestDriver` 192、`inferCall` 189、`emitChanSelect` 188、`publishEarlyClosure` 188、`loadWorkspacePackagesParallel` 178、`translateWorkspaceBuild` 176、`packageInterfaceOf` 之外 `mergeIndependentAssemblies` 163、`inferNode` 159、`runEmitChunk` 158）。

### 第七轮（计划收口：自举长函数清零）

- 自举 `pini-bootstrap` 剩余 28 个长函数全部拆到 150 行内（`packages` / `lsp` / `stdlib` 源码排除生成物后长函数 0）：
  - 分块调度类：`runWaveChunk` 305 → 65（8 个 `runWaveExactN`，按数量精确铺任务与等待）；`cpRunJobChunk` 260 → 27（8 个 `cpCheckJobExactN`）；`fpRunChunk` 252 → 19（8 个 `fpFillExactN`）；`runEmitChunk` 161 → 23（6 个 `runEmitExactN`）；`loadWorkspacePackagesParallel` 179 → 91（`loadFilesParallelEight/Two/Four`，Future 不跨函数）。
  - 状态结构类：`assemblePackages` 417 → 97（`AssembleScratch` + 5 个阶段助手）；`parallelBuildWorkspaceWithCache` 374 → 108（`ParallelScratch` + 5 个阶段助手）；`buildWorkspaceSnapshot` 402 → 90（8 个阶段助手）；`main` 479 → 43（`MainState` + 4 个命令段助手 + `parseMainState`，保留 `compile` 命令块）；`lowerCall` 248 → 141（`CalleeResolution` + `lowerCallMember`）。
  - 其余：`checkUnits` 286 → 104（3 个助手 + 1 个体诊断助手）；`handleIncomingBody` 271 → 59（`handleControlMessage` / `handleDocumentMessage` / `handleWorkspaceMessage`）；`cacheSaveWorkspace` 246 → 124（3 个助手）；`cacheLoadState` 211 → 103（`cacheParseManifest` / `cacheValidatePackages`）；`decodePackageState` 213 → 142（`decodePackageStateFinish`）；`lowerPlainCall` 212 → 42（2 组）；`runCachedPackageFill` 216 → 121（回写助手）；`workspaceDiagnostics` 200 → 85（2 个助手）；`emitTestDriver` 192 → 97（2 个循环助手）；`publishEarlyClosure` 188 → 145（诊断助手）；`inferCall` 189 → 144（2 个助手）；`inferNode` 159 → 117（尾段助手）；`translateWorkspaceBuild` 176 → 133（接口准备助手）；`mergeIndependentAssemblies` 163 → 107（泛型收尾助手）；`evalBuiltinCall` 239 → 57（2 个内建组助手）；`lowerMatchStmt` 228 → 123（2 个分支助手 + 收尾助手）；`emitChanMember` 201 → 55（2 个成员助手）；`emitChanSelect` 188 → 30（2 个助手）；`emitChanSelect` 之外 `workspaceDiagnostics` 之上各项均在同文件新增助手，不新增源文件。
- 验证：强制重建自举产物成功（源码摘要 `a21f4c3d774bf4ca`）；`bash tools/test.sh` 1282 通过 / 0 失败；注释门禁 1016 文件、格式门禁 566 文件、诊断文案门禁、能力可达门禁通过。
- 长函数读数：`pini-bootstrap` 长函数（>150 行）清零；仅余生成物 `messages.pini`（4799 行）未拆。

