# 代码坏味道治理计划（2027-01-01）

判据一句话：六类坏味道各自钉一条可机检的出口判据——一次性量测可复现、行为等价由 `swift test` 与既有探针背书——逐批收口，判据只服务本轮，不新增持久门禁脚本或 CI 接线。

本件是本计划的唯一载体，只写现况与未来；读数与过程记入提交记录与 `docs/plans/readings/2027-01-01-code-smell-readings.md`。范围覆盖工作区内各项目：`pini-swift`、`pini-bootstrap`、`tree-sitter-pini`、`pini.nvim`、`zed-pini` 的源码面。六批全做；本轮只做一次性检查，量完即删，不改 `ci/` 与既有门禁清单。状态：第三轮收尾，改动留在各仓 `dev-agent-pini-smell` 分支待评审，不提前合并。

## 一、现况基线

基线读数见 `docs/plans/readings/2027-01-01-code-smell-readings.md`，由一次性脚本测出；该脚本已删除，不在仓内保留。

| 面 | 基线读数 | 说明 |
|---|---|---|
| 全仓体量 | `pini-swift` 177 个 Swift 文件、71362 行；`pini-bootstrap` 244 个 `.pini` 文件、98655 行（不含生成物）；三编辑器仓共 20 个文件、2818 行 | `Sources/`、`packages/*/src` 口径 |
| 整表分发 | `IRExpr` 65 变体、`IRStmt` 23 变体；六处分发点全部 88/88 显式点名 | 穷尽性由编译器担保，漂移由探针运行期发现 |
| 大文件 | `pini-swift` 23 个；`pini-bootstrap` 47 个（`bodies.pini` 6690、`expr.pini` 3552、`dispatch.pini` 3338、`parser.pini` 2829 等） | 阈值 600 行 |
| 长函数 | `pini-swift` 33 个（`emitExprValue` 773、`lowerCallExpr` 750、`step` 746、`checkExpression` 741、`lowerExprCore` 725、`lower` 678、`emitExpr` 630、`walk` 598、`infer` 570、`emit` 533、`lowerMemberCall` 525…）；`pini-bootstrap` 39 个 | 阈值 150 行 |
| 名称串分发 | `pini-swift` 323 处 `case "字面量"`；`pini-bootstrap` 3419 处（多为诊断码与错误模板） | 仅收敛调用分派名 |
| 致命兜底 | `pini-swift` `fatalError(` 85 处（`IREmitter.swift` 81）、`try!` 1 处；自举 `trap(` 0 | 不可达断言 |

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| 一次性质检 | 坏味道量测与对表脚本只在本轮使用，用完删除；不留 `tools/` 下新脚本、豁免表或 CI 门禁段，既有门禁（`runtime-abi-check.py`、`builtin-inventory-check.py`、`scalar-set-check.py`、`capability-reach.py` 等）只为适配新布局而改 |
| 行为等价 | 每批语义零变化：不新增分支、不改公开签名、不改 IR 文本形态与运行时 ABI；验收凭据是 `swift test` 全绿、自举 `tools/test.sh` 通过与既有门禁读数不回退 |
| 阈值管理 | 目标与新提取辅助函数统一 ≤150 行；新拆文件 ≤1500 行。阈值由实施者人工把关，不算作 lint；单分支整体提取超阈值的登记下轮 |
| 穷尽分发 | 保留整表 `switch` 的穷尽性；收敛的是名称串与重复映射，不把 `switch` 协议化 |
| 兜底形式 | 断言保留崩溃语义，全仓只留两处入口定义（`PiniSyntax.invariantFailure` 与 `PiniRuntime._piniInvariantFailure`）；不改成 `throws` |
| 命名习惯 | `pini-swift` 用 `<主题>.swift` 与 `<主题>+<方面>.swift`；`pini-bootstrap` 用 `<主题>.pini`，内部文件放 `_internal/`，新文件自带 `[<文件名>::import]` 块 |
| 合并纪律 | 改动只留分支待评审，不先合 `main`；评审通过后再按 `GIT_WORKFLOW.md` 合并 |

## 三、批次与状态

每批的出口条件：该批判据成立、`swift test` 全绿、既有门禁不回退、读数件追加本轮读数。

### 1. 台账基线

- 一次性扫描脚本覆盖五项目五类读数，连跑两次逐字节一致；生成物 `messages.pini` 排除。读数记入读数件后脚本已删。
- 状态：已完成。

### 2. 分发契约

- 一次性矩阵核对 `IRExpr` 65 + `IRStmt` 23 变体在六个 Swift 分发点与自举站点覆盖；Swift 侧 6×88/88 差集 0；自举侧按读数记（`eval_code` 82/88、`validate` 25/88 等）。脚本与豁免表已删。
- 状态：已完成。

### 3. 名称收敛

- `pini-swift` 新增 `Sources/PiniIR/IR/IRKnownCall.swift` 四张权威表（原子成员、通道成员、条件变量成员、内建容器共 29 个成员），`IRLowerer` / `IREmitter` 侧分支切到枚举，`BuiltinInventory` 既有清单复用。 `Dispatch.chanBuiltin` 与 `RuntimeOps.chanCallNames` 收敛到 `ChannelBuiltinName` 枚举（16 个成员，名单由表派生）。
- `pini-bootstrap` `bodies*.pini` 中 57 处 `node.kind == 数字` 改 `ir.irExprTag(.irXxx)` / `ir.irStmtTag(.irXxx)`；既有 `tools/capability-reach.py` 同步识别符号类别名。
- 状态：已完成。

### 4. 长函数拆解

- 已拆目标：`IREmitter.emitExprValue` 773→113（10 组助手，`emitCallExpr` 133、`emitForeignOrBuiltinCall` 148）；`Dispatch.step` 746→42（9 组，各组 ≤100）；`IRLowerer.lowerExprCore` 725→43（9 组）；`TypeChecker.checkExpression` 741→65（`checkCallExpr` 110、`checkIdentifierCall` 154）；`IREmitter.emitValuePrint` 376→38（7 组，各 ≤75）；`IRLowerer.lowerCallExpr` 750→96（12 个内建/构造助手，最大 143）；`IREmitter.emit` 533→141（`moduleHeader` 70、`resetModuleState` 67、`moduleTail` 135、`moduleTailCapabilities` 134）；`IRLowerer.lowerMemberCall` 525→132（四组助手与 `lowerCollectionDefaultCall`）。
- 状态：已完成九项目标中的八项（另一项 `lower` 见后续候选）；`checkIdentifierCall` 再拆 `checkChanConstruct` 后 132 行，达标。

### 5. 大件分部

- `PiniRuntime.swift` 5442 行按 ABI 族拆五件：`PiniRuntime.swift` 1393、`+FFI` 838、`+Text` 914、`+Concurrency` 1220、`+System` 1137；`runtime-abi-check.py` / `builtin-inventory-check.py` 改读目录，导出集合不变。
- `pini-bootstrap` 的 `backend-llvm/src/_internal/bodies.pini` 6690 行按主题拆为八件：`bodies.pini` 826、`bodiesexpr.pini` 812、`bodiesops.pini` 842、`bodieschan.pini` 827、`bodiesio.pini` 756、`bodiesprint.pini` 799、`bodiescontainer.pini` 865、`bodiesstmt.pini` 1005；各新文件自带 import 块；强制重建自举产物并跑 `tools/test.sh` 1282 通过。
- `pini-bootstrap` 其余大文件按同一办法拆到位：`expr.pini`→`expr`+`exprtype`+`exprcall`（各 ≤1191）、`dispatch.pini`→`dispatch`+`dispatchop`+`dispatchindex`、`parser.pini`→`parser`+`parserexpr`（`{{Parser}}` 跨文件拆）、`expansion.pini`→`expansion`+`expansionstmt`（`{{Elaborator}}` 跨文件拆）、`printer`+`printerstmt`、`expr_infer`+`expr_infer_call`、`code`+`codeemit`、`parallel`+`parallelrun`、`mod`+`modchecksum`、`stmt`+`stmtflow`、`assembly`+`assemblybuild`；连同 `bodies` 八件，除生成物 `messages.pini` 外 `packages` 与 `lsp` 源码不再有 >1500 行的文件。`module-loader` 用例里 driver 源文件数断言同步 21→22（新增 `modchecksum.pini`）。
- 状态：已完成；生成物 `messages.pini` 为构建产物，不拆。

### 6. 致命兜底收口

- 新增 `Sources/PiniSyntax/InvariantFailure.swift` 的 `invariantFailure(_:)` 与运行时 `_piniInvariantFailure(_:)`；全仓 `Sources/` 裸 `fatalError(` 从 119 处清零（只余两处入口定义），`try!` 清零（`DAPServer.parseModule` 改 `do/catch`）。一次性核对已删。
- 状态：已完成。

## 四、不做项

- 不把整表 `switch` 拆成多态/协议/访问者。
- 不改注释密度、注释语言风格与 `docs/spec/` 规范条文。
- 不设坏味道密度或行数总 KPI；不追可选值强制解包类小项。
- 不为本轮检查新增持久门禁脚本、豁免表或 CI 阶段。

## 五、验证

- Swift 改动面：`swift test`（335 tests / 51 suites）；自举改动面：`bash tools/build.sh`（强制重建）、`bash tools/test.sh`（1282 通过）；文档：`tools/check-doc-links.sh`；注释：`hooks/comment-lint.sh` / `tools/check-comment-lint.py`；格式：`tools/fmt-gate.py`。
- 既有门禁适配后逐一复核：`runtime-abi-check.py`、`builtin-inventory-check.py`、`scalar-set-check.py`、`ir-contract-check.py`、`capability-census.py --check`、`capability-reach.py --check` 全部 clean。
- 一次性量测结果只在读数件留数字，不落脚本。

## 六、后续候选与豁免

| 项 | 现况 | 处置 |
|---|---|---|
| 自举长函数 | 剩余 28 个（`main` 479、`assemblePackages` 415、`buildWorkspaceSnapshot` 402、`parallelBuildWorkspaceWithCache` 374、`runWaveChunk` 305、`checkUnits` 286、`handleIncomingBody` 271、`cpRunJobChunk` 259、`fpRunChunk` 251、`lowerCall` 248、`cacheSaveWorkspace` 245、`evalBuiltinCall` 239、`lowerMatchStmt` 228、`runCachedPackageFill` 216、`decodePackageState` 213、`lowerPlainCall` 212、`cacheLoadState` 210、`emitChanMember` 201、`workspaceDiagnostics` 200、`emitTestDriver` 192、`inferCall` 189、`emitChanSelect` 188、`publishEarlyClosure` 188、`loadWorkspacePackagesParallel` 178、`translateWorkspaceBuild` 176、`mergeIndependentAssemblies` 163、`inferNode` 159、`runEmitChunk` 158）；已拆 `emitExprCore`、`externSignature`、四个 token 表、`parseBracketDecl`、`elabStmt`、`packageInterfaceOf` | 其余需按块/按状态逐块拆，下一轮 |
| 自举生成物大文件 | `messages.pini` 4799 行由工具生成 | 不拆，纳入生成器议题 |
| 自举诊断码表 | `codes.pini` 460、`externs.pini` 127、`catalog.pini` 88、`builtin.pini` 47 处字符串匹配为诊断码与模板映射 | 非调用分派，另立议题 |
| 运行时其余名称串 | `RuntimeOps` 标量名已有 `scalar-set-check.py` 双向对表；`Dispatch.chanBuiltin` 已收敛到 `ChannelBuiltinName` | 已有门禁覆盖的不重复造表 |
| `IRLowerer` 通道 `notify` 分支 | `case "close", "notify"` 收窄为 `IRChanMember.close` | 语言面 `Chan` 无 `notify`；有依赖按回归处理 |
