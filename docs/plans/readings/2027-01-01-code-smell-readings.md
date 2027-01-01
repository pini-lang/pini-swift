# 2027-01-01 坏味道治理读数

本件记录 `docs/plans/2027-01-01-code-smell-plan.md` 的基线读数与每批读数。计划本体只写判据与台账，读数与量法追加在本件，不改写已有段落。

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

注意 `tools/smell-census.py` 落地后以该脚本输出为唯一量法，本节读数作为首轮对照，脚本首跑结果追加到「批次读数」「台账基线」小节。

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
- CI 接入：`ci/entrypoint.sh` 静态门禁新增「分发契约门禁」「名称表门禁」「坏味道台账（读数）」三段。
