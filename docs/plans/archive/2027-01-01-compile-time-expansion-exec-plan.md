# 型值窄口执行计划（2027-01-01）

判据一句话：按设计定稿（型值窄口）把 `Type`、`T: Type`、`@members`、`@field` 与 `unroll` 表位放宽落到规范、宿主、自举与消费方；`unroll` 展开从语法层移到语义 / 特化期，产物过正常检查，运行期零表示。

本件是执行计划的唯一载体；设计依据见设计稿 `docs/plans/archive/2027-01-01-type-value-design.md`，取证与盘点见 `docs/plans/readings/2027-01-01-compile-time-expansion-readings.md`。状态：七批全部完成（2027-01-01）；宿主 `swift test`、IR 契约与三通道对照、自举全量测试与一致性语料、`selfhost.sh` 三代自洽通过；规范 `TODO(型值窄口)` 清零，本计划与设计稿归档。

## 一、现况基线（执行面）

| 面 | 现况（读码所得） |
|---|---|
| 宿主语法层 | `Lexer.swift` 已产出 `.at` 记号、`Token.swift` 有 `.at` 分支，解析器不消费；`Statement.unrollStatement`（`AST/Statements/Statement.swift`）；`UnrollExpander` 在 `PiniSyntax`，经 `FrontEnd.passes`（`ConstantFolder` 之后）跑；`unrollStatement` 分支分布于 `Printer.swift`、`SignatureSerializer.swift`、`ConstantFolder.swift`、`Desugar.swift`，以及语义 / 降载侧的 `WriteSelfAnalysis.swift`、`SemanticAnalyzer.swift`（两处）、`TypeChecker.swift`、`TypeInference.swift`、`PiniCLI/main.swift`、`IRLowerer.swift`（三处） |
| 宿主语义与降载 | `SemanticAnalyzer.analyze` → `TypeChecker.check`（内建经 `BuiltinRegistry` 与 `registerBuiltinTypes()` 登记）→ `IRLowerer.lower`；`TypeChecker` 只做泛型模板登记（`defineGenericFunction` / `defineGenericStruct` / `defineGenericEnum`）、调用点约束求解与函数体约束上下文（`activeGenericConstraints`），没有按实参替换后的实例体检查；泛型特化只在 `IRLowerer`（`G10SpecializationState` 的 func / struct / enum / given 特化与 `TypeSubstitutor`，`specializedSourceName` 造实例名，对 `.generic` 实参只取类型名）；`TypeChecker` 只回诊断、不回写 `Module`，`IRLowerer` 拿到的是检查前的树；`pini check` 不降载 |
| 宿主降载产物 | `IRType` 32 个 case（无类型值一类）、节点计数 65 + 23，见 `docs/spec/ir-contract.md`；三通道为解释器、LLVM、嵌入式后端 |
| 自举 | `module-loader` 的 `buildUnit`（`unit.pini`）调 `syntax.expandUnrolls`（`packages/syntax/src/api/expansion.pini`），`driver/fmt.pini` 的 `runExpand` 也调它；`semantics` 依赖 `module_loader` 与 `syntax`，`module-loader` 不依赖 `semantics` → 展开移位只能上移到 `semantics` / `ir`；`packages/semantics/src/api/generic.pini` 有 `GenericInstance` / `GenericCall` / `bindGenericCall` / `instanceSymbol`（按 `argTexts` 全文拼键），`type.pini` 有 `TypeClass`，`builtins.pini` 登记内建；`driver/check.pini` 按装载 → 语法 → 语义 → 类型 → 函数体顺序检查 |
| 命令与展开可见面 | 宿主 `PiniCLI/FmtCommand.swift` 的 `runExpandCommand` 走 `parseOrReport` 后 `Printer.print`；自举 `driver` 的 `expand` 命令走 `runExpand`（`fmt.pini`）；`fmt` 走 `syntaxOnly`、不跑 pass；自举 `fmt` 同走语法层 |
| 诊断与生成物 | 宿主 `Diagnostics.{zh,en}.toml`；自举 `tools/data/diagnostics-messages.tsv` → `gen-diagnostics-messages.py` → `messages.pini`；`tools/diagnostics-parity-check.py`、`tools/conformance.py`、`tools/parity.py` 守双仓同判；E4 段现最大号 `E4-056` |
| 消费方 | `tree-sitter-pini/grammar.js`（关键字表、`unroll_statement`，其 `iterable` 已是任意表达式）、`pini.nvim/queries/pini/*.scm`、`zed-pini/languages/pini` 查询与内置 grammar；LSP 在宿主 `PiniHost/LSP` 与自举 `lsp` 包 |

## 二、约束锚

| 项 | 取值 |
|---|---|
| 规范时点 | 规范随第一批「规范钉判」改（设计计划原「落规范」批次并入本计划）；新增条文与示例未实现处挂 `TODO(型值窄口)`，对应实现批次落地后逐条摘除；只写终态语义，不写排期与实现状态 |
| 零表示 | `IRType` 与 IR 节点计数不变；`@field` 在校验期判合法性、降载期按既有成员访问节点降载（`pini expand` 产物保留 `@field(...)` 供源码往返）；`@members`、`Type` 值与 `unroll` 构造不进 IR |
| 检查覆盖 | 新拒绝路径必须由 `pini check` 报出，不得只在降载时报；`T: Type` 与 `<T>` 实例的检查与展开落在语义层 |
| 实例生成 | 语义层「编译期展开」按调用点把 `T: Type` 与含 `@` 构造的 `<T>` 模板生成为普通顶层函数（`名__tv_类型`），模板不留在展开产物里；降载与执行通道按普通函数处理 |
| 实例键 | 含类型值实参，嵌套泛型实参全文拼入（宿主 `specializedSourceName` 对 `.generic` 只取类型名，会撞键）；两仓键与去重口径一致 |
| 双仓同判 | 宿主与自举对同一源码同接受 / 拒绝、同码同严重度同文案；`@` 内建的名字、位置与实参检查都在语义层报，解析层不另立一套；诊断表与生成物同轮重生成 |
| 可自举 | 机制须能用 Pini 实现；自举源码在升种子前不写 `@members` / `@field` |
| 规范口径 | 未实现项 `TODO(特性名)`；不写行号；过渡标识一律 `temp` 前缀，落地后整组移除 |
| 范围 | 只落型值窄口；二期候选（通用编译期求值、成员描述符、`造类型`、`@cow` / `@inline` 等）不进本计划 |

## 三、修改预案

### 1. 规范与术语（第一批）

- `docs/spec/pini-reference.md`：
  - §1.1：「无反射、无元编程」改写为「无运行期反射；有限元编程」，括注本版有限面（类型值、成员名表、按名取字段，运行期零表示）。
  - §2.6：关键字表不动（40 个）；`unroll` 段的表位与展开时机改写（表位收就地字面量数组与 `@members(类型值)`；展开在类型值可知处）；`Type` 列为内建类型名。
  - §2.7：「多重角色」表的 `@` 项由「保留待用」改为「编译器内建前缀」，只许 `@members`、`@field`。
  - §3.11 旁增小节：`Type` 值、编译期位清单、`T: Type` 形参与 `<T>` 的关系（`<T>` 绑定的 `T` 在体内同样按类型值用）、成员名表与按名取字段规则；§3.14 补类型值判等按类型等价。
  - §4.8：泛型函数段补 `T: Type`（普通形参写法、编译期形参、按类型值特化）；参数前缀规则（`using` 唯一）不动。
  - §4.11：「类型名不进值位」段改写为「类型名只在编译期位是值」，并写明给定块的默认实例规则不变（裸写给定块类型名仍只在 `using` 取用面成立）。
  - §13.2：「表达式」产生式的 `primary-atom` / `builtin-call` 收 `@` 内建（`@members` 限 `unroll` 表位，`@field` 限表达式位）；「语句」产生式的 `unroll` 表位收 `@members(类型值)`；「类型注解」不动。§13.1 的定界符已含 `@`，不动；§13.4 是记号消歧规则，不承接产生式，不动。
  - 未实现处挂 `TODO(型值窄口)`，逐批摘除。
- `docs/spec/pini-glossary.toml`：补类型值、成员名表、有限元编程词条。
- 诊断码（按 §11.4 在 TOML / TSV 双侧登记，append-only，不复用；E4 段现最大号 `E4-056`，新码自 `E4-057` 起按下列次序分配）：
  - `E4-057` 类型值出现在运行期位；`E4-058` `T: Type` 实参不是类型值；`E4-059` `@members` 不在 `unroll` 表位；`E4-060` `@members` 实参不是类型值；`E4-061` 类型没有成员表（含零成员类型）；`E4-062` `@field` 名字不是编译期已知字符串；`E4-063` 类型 `X` 没有字段 `名`；`E4-064` `@field` 接收者不是结构或对象；`E4-065` 未知 `@` 内建名；`E4-066` `@` 内建实参个数不符（`@members` 恰 1 个、`@field` 恰 2 个，位置实参、不带标签）。
  - `@field` 的只读违规与 `值.名` 同码（复用既有只读诊断），不另立码。
  - 既有 E3-014 文案放宽表位（数组字面量或 `@members(类型值)`），码保留；E3-015（行分量不符）、E3-016（模式名冲突与体顶层声明）、E3-017（空表）、E3-018（超 256 轮）的码与文案冻结。

### 2. 宿主语法层（pini-swift）

| 面 | 改动 |
|---|---|
| 词法 | `.at` 已有，核对 `@` 与后续标识符、括号、反引号转义、注释边界的记号流；`@` 后不限定名字，词法层不报错 |
| AST | `Expression` 增一支 `atBuiltin(name: String, arguments: [CallArgument], location: SourceLocation)` 承载 `@名字(实参)`；`unrollStatement` 保持表是表达式，表位可直接放该支；`ASTNode` / `Equatable` 同步；按第一节基线列出的穷举 switch 逐处补分支（编译器穷举兜底，不可穷举处人工核） |
| 解析 | `Parser.swift` 主表达式分支消费 `.at`：读标识符与括号实参（位置实参，个数交语义）；`@members` 允许解析进任意表达式位；未知 `@` 名与位置合法性都不在解析期报，交语义层统一报 |
| 打印与签名 | `Printer.swift` 保真打印 `@名字(实参)`；`SignatureSerializer.swift` 原样输出 |
| 折叠与走树 | `ConstantFolder.swift` 对 `atBuiltin` 原样穿过，不折叠；`Desugar.swift` 等走树处按新分支补全 |
| 展开器 | `FrontEnd.passes` 只留 `ConstantFolder`；`UnrollExpander` 与 `UnrollError` 的展开 / 诊断移交语义层（保留同一码与文案）；`FrontEnd` 的 `.expandFailed` 消费方（六个解析入口及其助手）随之改道，不再由语法层产出展开错误 |
| 命令 | `PiniCLI/FmtCommand.swift` 的 `runExpandCommand` 改为检查后打印（口径见第五节末条）；`fmt` 走 `syntaxOnly` 保持原样；help 文案同步 |

### 3. 宿主语义与展开（pini-swift）

| 面 | 改动 |
|---|---|
| 类型值 | `TypeChecker.registerBuiltinTypes()` / `TypeEnvironment` 增 `Type` 内建类别与名字判定；`Type` 不进普通类型表（`Type()`、运行期 `x: Type`、`Array<Type>`、字段与返回值一律拒）；编译期位（`T: Type` 实参与作用域内标注、`@members` 实参、编译期转发用的 `let`、`unroll` 表位）放行，运行期位拒；`Type` 值判等按类型等价（§3.14）；`Type` 值不设成员面，类型名接收者位的 `::own` 静态派发与 `配置()` 构造保持原义 |
| `T: Type` 形参 | 以 `Parameter.typeAnnotation == .simple(name: "Type", …)` 认定编译期形参；作用域内绑定为类型值；类型标注解析允许引用作用域内类型值（`a: T`、`Array<T>`）；调用点实参须为类型值；`<T>` 绑定的泛型形参在体内同按类型值绑定（`@members(T)`、`a: T`、把 `T` 转发给别的 `T: Type` 同样成立）；两种写法共用实例检查与实例键，差别只在调用面；首版只接自由函数 |
| 实例检查入口 | `TypeChecker` 现况只有模板登记与约束求解、没有实例体检查：已落的「编译期展开」在签名登记前跑 `CompileTimeElaborator`——收集实例（`<T>` 的显式类型实参与 `T: Type` 的类型值实参）→ 按实参替换函数体 → 展开 `unroll` → 生成普通顶层实例函数 `名__tv_类型` 并移出模板；`pini check` 靠检查这些实例函数覆盖新错误，`IRLowerer` 按普通函数降载。展开次序：`SemanticAnalyzer` 先于 `TypeChecker`——`SemanticAnalyzer` 的 `unrollStatement` 残留分支继续充当单轮作用域，模板形状预检先报 `@` 名字 / 位置 / 实参个数。先做小切片（`字段相等<T>` 与 `字段相等二` 同题双写法）验证通过 |
| `@members` | 只在 `unroll` 表位合法；实参解析为类型值（类型名或作用域内类型值）；结构 / 对象给字段名表、枚举三形态给用例名表，按声明序；其它类型与零成员类型报「类型没有成员表」；可见性同普通成员访问，不可访问成员不进表（过滤后为空的口径见第六节）；不能作值传递；成员表同样受 256 上限 |
| `@field` | 表达式位、只读；名须编译期已知字符串（字面量或 `unroll` 模式名）；接收者须为结构或对象；字段不存在报错；校验通过后类型解析与只读规则沿用成员访问路径，降载期按既有成员读取降载（`pini expand` 产物保留原写法） |
| `unroll` 展开 | 从 `PiniSyntax` 移入语义 / 特化期：字面量表（现状不变）与 `@members` 表同处展开；`@members` 表的每行是一个名字（1 个分量），模式名在表达式位替换为该名字符串字面量，模式为编译期 `String`、可作字面量用；256 上限与 E3-014 / E3-015 / E3-016 / E3-017 / E3-018 保留码与文案；字面量空表与 `@members` 空 / 无成员分别报错 |
| 入口同步 | 宿主多处重复「装载 → 检查 → 降载」序列：`PiniCLI/main.swift` 多处、`ProgramRunner`、`WorkspaceTestRunner`、`ReplEvaluator`、`DAPServer`、`LSPServer`；`pini check` 与 `pini run` 都要跑「实例检查」；展开与实例体表改期后这些入口的错误通道、诊断发布与 `IRLowerer` 入参同步 |
| 诊断资源 | `Diagnostics.{zh,en}.toml` 新键与文案双语言登记；`BuiltinRegistry` 不登记 `@` 内建（它们不是普通自由函数，不参与调用点解析顺序）；`@` 内建的名字、位置与实参检查统一走既有诊断通道 |

### 4. 宿主降载与执行（pini-swift）

- `IRLowerer`：`@field(值, "名")` 降载复用既有成员读数路径；`@members`、其它 `atBuiltin`、`Type` 值与 `unrollStatement` 到达降载即内部错误（断言不静默）；`T: Type` 与含 `@` 构造的 `<T>` 实例已由语义层生成为普通顶层函数，按普通调用降载，不占 `G10SpecializationState`；既有 `<T>` 泛型路径不动。降载经 `TypeInference.elaboratedModule`（单文件）与 `elaboratedModulesByFile`（包）取展开产物，导入合并沿展开后的模块做。
- `IRValidator` 与 `tools/ir-contract-check.py`：`IRType` 32 个 case 与节点计数不变，不新增节点。
- 三通道（解释器、LLVM、嵌入式后端）正例一致（`tools/three-channel.py`）。

### 5. 自举同步（pini-bootstrap）

| 面 | 改动 |
|---|---|
| `packages/syntax` | `parser.pini` 消费 `atSign`；`printer.pini` 打印 `@` 内建；`ast.pini` 节点表增分支；`expansion.pini` 的展开逻辑迁入 `semantics`（`unrollFaultDiagnostics` 随迁，`driver/fmt.pini` 调用同步改道）；语法层不再产出展开诊断 |
| `packages/module-loader` | `buildUnit` 去掉 `expandUnrolls` 与 `unrollFaultDiagnostics` 调用；展开诊断改由语义阶段发并入检查报告 |
| `packages/semantics` | `type.pini` 补 `Type` 类别或名字判定；`generic.pini` 的 `GenericInstance` / `GenericCall` / `bindGenericCall` / `instanceSymbol` 收类型值实参（`argTexts` 全文拼键已是现况，实例键含类型值，与宿主口径对齐）；`builtins.pini` 与表达式检查补 `@members` / `@field`；`unroll` 展开与实例检查迁入；新诊断码字符串 |
| `packages/ir` | 无新节点；字段读复用；`lowerWorkspace` 与 `validate` 核对「编译期构造不达 IR」（含 `unrollStatement` 与 `atBuiltin`） |
| `packages/driver` | `check.pini`、`fmt.pini`（expand）、`test.pini`、`inspect.pini` 的调用顺序（展开在语义阶段）；`pini expand` 改检查后打印 |
| `lsp` 包 | 诊断同步发布新码 |
| 生成物与语料 | `tools/data/diagnostics-messages.tsv` 重生成 `messages.pini`；`conformance.py` / `parity.py` 加正负矩阵；`tools/test-shards.tsv` 如分片变动同步 |

### 6. 消费方同步（编辑器）

- `tree-sitter-pini/grammar.js`：加 `@` 内建表达式规则（`at_builtin`：`@` + 名字 + 实参表）；`unroll_statement` 的 `iterable` 已是任意表达式，无需单改；`Type` 不作关键字（高亮交查询表）；重生成 `src/grammar.json`、`src/parser.c`、`src/node-types.json` 与测试语料。
- `pini.nvim/queries/pini/highlights.scm`：补 `@members` / `@field` 与内建类型 `Type`；`indents.scm`、`folds.scm` 不动（`unroll` 语法不变）。
- `zed-pini/languages/pini`：同步查询、内置 grammar 与 `config.toml`；重编 `pini.wasm`。
- 三处 grammar 保持同版。

### 7. 种子与收尾

- 升种子：宿主实现合入后先把 `seed/pin.toml` 的 `rev` 指向新宿主提交；自举源码在升种子前只写旧语法实现新能力，不写 `@members` / `@field`。
- 种子闭环与归档：升种子后 `tools/selfhost.sh` 验首代→次代→三代；`seed/bin.toml` 用 `tools/package-release.sh` 吐出的片段重登；全量门禁通过后逐条摘除 `TODO(型值窄口)`；本执行计划与设计计划归档到 `docs/plans/archive/`。
- 无旧语法退场（`@` 原本保留未用，`Type` 无同名用户类型，`unroll` 写法不变）；不新增 `temp` 过渡标识，若实现中确需临时钩子，一律 `temp` 前缀并写退场条件。

## 四、批次与状态

| 批次 | 内容 | 前置 | 出口判据 | 状态 |
|---|---|---|---|---|
| 规范钉判 | 第三节第 1 条规范与术语改动；新诊断码分配与双语登记；第六节四处口径定案（`@members` 可见性过滤后为空、类型值判等与实例键归一、编译期转发 `let` 判据、泛型实例化类型实参）；挂 `TODO(型值窄口)` | 无 | 文档门禁通过；码与文案双侧登记；未实现项标好 | 完成 |
| 宿主语法 | 第三节第 2 条：`.at` 解析、AST 分支、打印、签名、折叠、命令入口；`FrontEnd` 接口调整 | 规范钉判 | `swift test`；`@` 解析 / 打印往返与负例过 | 完成 |
| 宿主检查与展开 | 第三节第 3 条：`Type`、`T: Type`、`<T>` 类型值绑定、`@members`、`@field`、实例检查与实例体表、`unroll` 展开迁入语义层、入口同步 | 宿主语法 | 正负矩阵全过；`pini check` 覆盖全部新错误；既有 unroll 语料与诊断不变；`字段相等<T>` 与 `字段相等二` 双写法实例同判 | 完成 |
| 宿主降载与通道 | 第三节第 4 条：实例体取用、实例键与源名、IR 不变式、三通道 | 宿主检查与展开 | IR 契约计数不变；三通道一致；`swift test` 全绿 | 完成 |
| 自举同步 | 升种子（`seed/pin.toml` 的 `rev` 指向新宿主提交）；第三节第 5 条：syntax / module-loader / semantics / ir / driver / lsp 与生成物 | 宿主降载与通道 | `build.sh`、`test.sh`、`conformance.py`、`parity.py`、`fmt-gate.py`、`diagnostics-cjk-scan.py` 全过 | 完成 |
| 消费方同步 | 第三节第 6 条：tree-sitter、pini.nvim、zed-pini | 规范钉判（可与自举并行） | 编辑器语法与查询测试过，三处同版 | 完成 |
| 种子闭环与归档 | 第三节第 7 条种子闭环与归档：`selfhost.sh` 首代→次代→三代、`seed/bin.toml` 重登、摘 TODO、归档 | 自举同步、消费方同步 | 首代→次代→三代通过；全量门禁；TODO 清零；归档 | 完成 |

注意 本计划编写期间不改代码与规范；执行从「规范钉判」起逐批推进，批次出口判据不过不推进；中途接手或核对进度时，以第八节终态目录逐行比对为准；「宿主检查与展开」里若落点验证失败（语义层实例检查做不成），先回设计层改口径，不在实现里绕。

## 五、验证与门禁

- 宿主：`swift test`；`tools/check-doc-links.sh`、`tools/ir-contract-check.py`、`tools/three-channel.py`、`tools/diagnostics-parity-check.py`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`。
- 自举：`bash tools/build.sh`、`bash tools/test.sh`、`tools/conformance.py`、`tools/parity.py`、`tools/fmt-gate.py`、`tools/diagnostics-cjk-scan.py`、`tools/selfhost.sh`。
- 消费方：tree-sitter 的 grammar 测试与重生成检查；`pini.nvim` 的 smoke / 高亮 / 缩进测试；`zed-pini` 的检查脚本与夹具。
- 验收矩阵必含：
  - 正例：字段级相等（`T: Type` 版与 `<T>` 版）、枚举三形态用例名表、类型值转发、`@field` 字面量与模式名、对象字段表、跨模块 `@members` 可见性、256 成员边界、既有字面量 `unroll`、`::own` 接收者与给定块 `配置()` 原义不变、`<T>` 实参为泛型实例化类型（`盒<I32>` 与 `盒<String>`）时实例键不撞；
  - 负例：类型值进运行期位（含 `Array<Type>`、字段、返回值）、`T: Type` 实参非类型值、`@members` 非 `unroll` 表位、`@members` 无成员类型与零成员类型、`@field` 名非编译期 / 字段不存在 / 非结构接收者、`@field` 只读违规与 `值.名` 同码、`@` 内建实参个数不符、未知 `@` 名、空字面量表与超 256 轮；
  - 兼容：两仓既有 657 个 `.pini` 全量回归零差异（现有 `unroll` 语句 3 处、2 个文件）；`fmt` 输出不变；`pini expand` 新口径；
  - 双仓同判：同一矩阵宿主与自举同码、同严重度、同文案。
- `pini expand` 口径变化：改为检查后打印；help 文案、测试与文档同步；`fmt` 不受影响。

## 六、风险与未决

| 风险 | 措施 |
|---|---|
| 实例检查落点（已定：语义层展开在签名登记前生成普通实例函数，`pini check` 检查实例函数、降载按普通函数处理） | 小切片双写法通过；模板形状预检报 `@` 名字 / 位置 / 实参个数；自举同步按同一口径实现对拍 |
| 展开移位面广（`FrontEnd.passes`、多入口、`pini expand` / `fmt`、`UnrollExpander` 单测） | 允许分两步：字面量 `unroll` 暂留语法层快路径、`@members` 表走语义期，合流后只留一处；出口以单一口径与诊断一致为准 |
| `pini expand` 行为变化影响既有用法 | help / 测试 / 文档同轮改；若需兼容可在实现初加开关 |
| `<T>` 与 `T: Type` 同函数名实例键冲突；现 `specializedSourceName` 对 `.generic` 只取类型名，嵌套泛型实参撞键 | 实例键含类型值并按类型等价归一，实例键与源名按实参全文拼；自举 `instanceSymbol` 的 `argTexts` 全文拼键为对齐参照；两仓口径一致；测试两种写法与 `盒<I32>` / `盒<String>` |
| 类型值判等按结构等价（§3.14）与实例键归一 | 规范钉判定口径：两同形异名类型是否共享实例；实现与测试按定案同判 |
| `@members` 可见性过滤后为空 | 规范钉判定口径：建议按零成员报「类型没有成员表」，不给空表（避免 `unroll` 零轮与 E3-017 分叉） |
| 「编译期转发用的 `let`」与运行期位 `let t: Type = 点` 的判据 | 规范钉判定：按所在函数是否带编译期形参 / 绑定是否只流入编译期位区分，还是首版不收 `let` 绑定类型值；定案写进规范并补正负例 |
| `T: Type` 实参 / `@members` 实参为泛型实例化类型（`盒<I32>`） | 规范钉判定解析口（表达式位是否接收类型标注形态）与成员表口径（按实例化字段表）；首版不收则写进拒绝路径与负例 |
| 双仓诊断漂移 | 新增键双仓同轮登记、生成物重生成；`diagnostics-parity-check.py` 与 `parity.py` 守；`@` 内建诊断统一在语义层报 |
| 成员表与 256 上限 | 既有 `unroll` 3 处逐处核对；超限走 E3-018，文案给实测轮数 |
| 类型值泄漏进 IR / 后端 | `ir-contract-check.py`、`three-channel.py` 守；`IRLowerer` 断言兜底（`atBuiltin`、`Type` 值、`unrollStatement`） |
| 消费方 grammar 漂移 | 三处 grammar 同版同批更新 |
| 自举语料在升种子前用到新语法 | 执行纪律：升种子前自举源码只写旧语法实现新能力 |

## 七、不做的事

- 本执行计划只落型值窄口；二期候选（通用编译期求值、成员描述符与类型类别分派、递归派生、`造类型`、`anytype`、`@cow` / `@inline`）不进本计划。
- 不新增规范外语法；不把 `@members` 做成可赋值 / 可返回的值；不做 `@field` 写；类型值不进泛型实参，`Type` 值不设成员面。
- 本计划编写期间不改代码与规范，不建分支不提交。

## 八、终态目录

本节是进度对照表：计划可能触及的每个文件占一行，「现况」列只认五种取值；任意时刻逐行核一遍即可算出剩余面，不必回溯批次记录。

| 现况取值 | 判据 |
|---|---|
| 已落 | 文件在，且「落点锚」命中的符号在 |
| 待改 | 文件在，锚未命中或仍留旧符号 |
| 待增 | 该路径尚不存在 |
| 待删 | 文件仍在，终态应不存在 |
| 待迁 | 源路径仍在，目标路径未成形 |

核对方式：`rg -n '<落点锚>' <路径>`；「已删」看文件是否已不存在；「待迁」看目标路径是否已成形。新增文件名（自举的 `expansion.pini`、`type_value_test.pini` 等）是拟名，落地时按包内主题归位调整，同时改本表同一行。

### 1. 宿主（pini-swift）

| 路径 | 现况 | 落点锚 |
|---|---|---|
| `docs/spec/pini-reference.md` | 已落 | `3.11.1`、`at-builtin` |
| `docs/spec/pini-glossary.toml` | 已落 | `term.type_value` |
| `Sources/PiniSemantics/Resources/Diagnostics.zh.toml` | 已落 | `E4-057` |
| `Sources/PiniSemantics/Resources/Diagnostics.en.toml` | 已落 | `E4-057` |
| `Sources/PiniSyntax/AST/Expressions/Expression.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSyntax/Parser/Parser.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSyntax/Printer.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSyntax/Parser/SignatureSerializer.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSyntax/Desugar.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSyntax/FrontEnd.swift` | 已落 | `passes(module:` |
| `Sources/PiniSyntax/UnrollExpander.swift` | 已删 | 文件不存在 |
| `Sources/PiniSemantics/Semantic/CompileTimeElaborator.swift` | 已落（新增） | `enum UnrollError` |
| `Sources/PiniSemantics/Semantic/SemanticAnalyzer.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSemantics/Semantic/WriteSelfAnalysis.swift` | 已落 | `atBuiltin` |
| `Sources/PiniSemantics/Type/TypeChecker.swift` | 已落 | `checkAtBuiltin` |
| `Sources/PiniSemantics/Type/TypeInference.swift` | 已落 | `elaboratedModulesByFile` |
| `Sources/PiniSemantics/Type/TypeError.swift` | 已落 | `typeValueInRuntimePosition` |
| `Sources/PiniSemantics/Common/Diagnostic.swift` | 已落 | `-057` |
| `Sources/PiniSemantics/Common/FileLoader.swift` | 已落 | 无 `expandFailed` |
| `Sources/PiniIR/IR/IRLowerer.swift` | 已落 | `elaboratedModulesByFile` |
| `Sources/PiniHost/Run/ProgramRunner.swift` | 已落 | `elaboratedModule` |
| `Sources/PiniHost/LSP/LSPServer.swift` | 已落 | 无 `expandFailed` |
| `Sources/PiniHost/LSP/DiagnosticPublisher.swift` | 已落 | `typeValueInRuntimePosition` |
| `Sources/PiniHost/REPL/ReplEvaluator.swift` | 已落 | 无 `expandFailed` |
| `Sources/PiniHost/Build/BuildScript.swift` | 已落 | 无 `expandFailed` |
| `Sources/PiniHost/Diagnostics/ErrorFormatter.swift` | 已落 | `E6-` |
| `Sources/PiniCLI/main.swift` | 已落 | 无 `expandFailed` |
| `Sources/PiniCLI/FmtCommand.swift` | 已落 | `checkCollecting` |
| `Tests/PiniTests/TypeValueSyntaxTests.swift` | 已落（新增） | `TypeValueSyntaxTests` |
| `Tests/PiniTests/TypeValueSemanticsTests.swift` | 已落（新增） | `TypeValueSemanticsTests` |
| `docs/plans/archive/2027-01-01-compile-time-expansion-exec-plan.md` | 已落（归档） | 归档目录内有同名件 |
| `docs/plans/archive/2027-01-01-type-value-design.md` | 已落（归档） | 归档目录内有同名件 |

### 2. 自举（pini-bootstrap）

| 路径 | 现况 | 落点锚 |
|---|---|---|
| `tools/data/diagnostics-messages.tsv` | 已落 | `E4-057` |
| `tools/data/diagnostics-cjk-allowlist.tsv` | 已落 | `展开前检查未通过` |
| `packages/diagnostics/src/_internal/messages.pini` | 已落 | `E4-057` |
| `packages/diagnostics/src/_internal/codes.pini` | 已落 | `E4-057` |
| `packages/syntax/src/api/ast.pini` | 已落 | `exprAtBuiltin`、`isAtBuiltinExpr` |
| `packages/syntax/src/api/parser.pini` | 已落 | `parseAtBuiltin` |
| `packages/syntax/src/api/printer.pini` | 已落 | `exprAtBuiltin` |
| `packages/syntax/src/api/signature.pini` | 已落 | `atBuiltin` |
| `packages/syntax/src/api/lexer.pini` | 已落 | `spellOf` |
| `packages/syntax/src/api/expansion.pini` | 已删（迁往 `packages/semantics/src/api/expansion.pini`） | 源文件不存在 |
| `packages/syntax/tests/expansion_test.pini` | 已删（迁往 `packages/semantics/tests/expansion_test.pini`） | 源文件不存在 |
| `packages/syntax/tests/printer_test.pini` | 已落 | `打印内建调用` |
| `packages/module-loader/src/api/unit.pini` | 已落 | 无 `expandUnrolls` |
| `packages/semantics/src/api/expansion.pini` | 已落（新增） | `elaborateWorkspace`、`ensureInstance` |
| `packages/semantics/src/api/annotation.pini` | 已落 | `case "Type"` |
| `packages/semantics/src/api/expr_check.pini` | 已落 | `checkAtBuiltinDiagnostics` |
| `packages/semantics/src/api/expr_infer.pini` | 已落 | `inferAtBuiltin` |
| `packages/semantics/src/api/generic.pini` | 已落（实例键含类型值实参：本文件 `argTexts` 拼键沿用，`T: Type` 与 `<T>` 实例由 `expansion` 统一生成） | `joinArgTexts` |
| `packages/semantics/tests/expansion_test.pini` | 已落（迁入） | `展开错误码` |
| `packages/semantics/tests/type_value_test.pini` | 已落（新增） | `双写法实例同判` |
| `packages/ir/src/api/expr.pini` | 已落 | `lowerAtBuiltin` |
| `packages/ir/src/api/stmt.pini` | 已落 | `isUnrollStmt` |
| `packages/driver/src/api/check.pini` | 已落 | `elaborateWorkspace` |
| `packages/driver/src/api/check_parallel.pini` | 已落 | `checkAtBuiltinDiagnostics` |
| `packages/driver/src/api/fmt.pini` | 已落 | 无 `syntaxModule.expandUnrolls` |
| `packages/driver/src/api/main.pini` | 已落 | `elaborateWorkspace` |
| `packages/driver/src/api/interfaces.pini` | 已落 | `elaborateWorkspace` |
| `packages/driver/src/api/inspect.pini` | 已落 | `检查通过后打印展开后的源码` |
| `lsp/src/_internal/semantic/workspace.pini` | 已落 | `elaborateWorkspace` |
| `lsp/src/_internal/semantic/diagnostics_ws.pini` | 已落 | `checkAtBuiltinDiagnostics` |
| `packages/driver/tests/check_test.pini` | 已落（未改文件；展开经共享入口生效） | `checkWorkspace` |
| `tests/conformance/cases/type-value-fields` | 已落（新增） | 用例目录存在 |
| `tests/conformance/cases/type-value-members` | 已落（新增） | 用例目录存在 |
| `tests/conformance/cases/type-value-reject-runtime` | 已落（新增） | `E4-057` |
| `tests/conformance/cases/type-value-reject-arg` | 已落（新增） | `E4-058` |
| `tests/conformance/cases/type-value-reject-members-position` | 已落（新增） | `E4-059` |
| `tests/conformance/cases/type-value-reject-members-arg` | 已落（新增） | `E4-060` |
| `tests/conformance/cases/type-value-reject-no-table` | 已落（新增） | `E4-061` |
| `tests/conformance/cases/type-value-reject-zero-member` | 已落（新增） | `E4-061` |
| `tests/conformance/cases/type-value-reject-field-name` | 已落（新增） | `E4-062` |
| `tests/conformance/cases/type-value-reject-field-missing` | 已落（新增） | `E4-063` |
| `tests/conformance/cases/type-value-reject-receiver` | 已落（新增） | `E4-064` |
| `tests/conformance/cases/type-value-reject-unknown` | 已落（新增） | `E4-065` |
| `tests/conformance/cases/type-value-reject-arity` | 已落（新增） | `E4-066` |
| `tests/parity/diagnostics.tsv` | 已落 | `E4-057` |
| `tests/parity/diagnostic-basis.tsv` | 已落 | 无 `E4-057` 行 |
| `tests/parity/diagnostic-disposition.tsv` | 已落 | 无 `E4-057` 行 |
| `tools/test-shards.tsv` | 已落（包内文件变动，分片不变） | `semantics` |
| `fixtures/cli-parity/golden/self/help.out` | 已落 | `expand <文件>` |
| `fixtures/cli-parity/golden/self/expand-bad.out` | 已落 | `E3-014` |
| `seed/pin.toml` | 已落 | `rev = "52aa11dd` |
| `seed/bin.toml` | 已落 | `sources = "6c85687f` |

### 3. 消费方

| 路径 | 现况 | 落点锚 |
|---|---|---|
| `tree-sitter-pini/grammar.js` | 已落 | `at_builtin` |
| `tree-sitter-pini/src/grammar.json` | 已落（重生成） | `at_builtin` |
| `tree-sitter-pini/src/parser.c` | 已落（重生成） | 与 `grammar.js` 同版 |
| `tree-sitter-pini/src/node-types.json` | 已落（重生成） | `at_builtin` |
| `tree-sitter-pini/test/corpus/expressions.txt` | 已落 | `at builtins in unroll tables` |
| `tree-sitter-pini/queries/highlights.scm` | 已落 | `function.builtin` |
| `pini.nvim/queries/pini/highlights.scm` | 已落 | `function.builtin` |
| `pini.nvim/tests/highlight_smoke.lua` | 已落 | `highlight-at-` |
| `zed-pini/languages/pini/highlights.scm` | 已落 | `type.builtin` |
| `zed-pini/extension.toml` | 已落（grammar 钉版） | `commit =` |
