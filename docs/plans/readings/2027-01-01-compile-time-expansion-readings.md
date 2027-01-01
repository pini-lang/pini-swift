# 编译期求值展开读数（2027-01-01）

对应设计稿 `docs/plans/archive/2027-01-01-type-value-design.md` 与执行计划 `docs/plans/archive/2027-01-01-compile-time-expansion-exec-plan.md`。取证与盘点只读；事实带来源与适用版本，未核实项标「需核实」。

注意 本件是取证与盘点读数；其中当时的设计建议（「Zig 取证」第 4 节的映射表、「规范账」里的 `comptime` 关键字与 §4.8 草案）已被同日定稿的「型值窄口」收缩，现行设计以设计稿为准：只留 `Type`、`T: Type`、`@members`、`@field` 与 `unroll` 表位放宽；求值器、`comptime` 关键字、配额、描述符进二期候选。

## 一、Zig 取证

钉定版本：最新发布为 0.15.1（GitHub Releases API，2025-08-29 发布，取证日 2027-01-01）；另取 0.11.0、0.13.0、0.14.0、0.14.1、0.15.0 与 main 分支的 `lib/std/builtin.zig` 对照版本漂移。文档取 0.15.1 语言参考（https://ziglang.org/documentation/0.15.1/）。

### 1. 类型是 comptime 值

- 原文：「In Zig, types are first-class citizens. They can be assigned to variables, passed as parameters to functions, and returned from functions. However, they can only be used in expressions which are known at compile-time, which is why the parameter T in the above snippet must be marked with comptime.」
- comptime 参数两条含义：「At the callsite, the value must be known at compile-time, or it is a compile error.」「In the function definition, the value is known at compile-time.」
- 条件已知的 `if` / `switch` 隐式内联并跳过未选分支分析：「Zig implicitly inlines if expressions when the condition is known at compile-time, and the compiler guarantees that it will skip analysis of the branch not taken.」
- comptime 块内规则：「All variables are comptime variables.」「All if, while, for, and switch expressions are evaluated at compile-time, or emit a compile error if this is not possible.」「All code with runtime side effects or depending on runtime values emits a compile error.」「All function calls cause the compiler to interpret the function at compile-time, emitting a compile error if the function tries to do something that has global runtime side effects.」
- 编译期调外部函数直接报错，原文报错样例：`error: comptime call of extern function`。
- 结论：类型值只存在于编译期表达式；「类型成为值」与「编译期求值」在 Zig 是同一套机制的两面。

### 2. 类型信息面（0.15.1 `std.builtin.Type`）

- `@typeInfo(comptime T: type) std.builtin.Type`：「Provides type reflection.」「Type information of structs, unions, enums, and error sets has fields which are guaranteed to be in the same order as appearance in the source file.」decls 同样保序。
- `Type` 是带载荷的联合，24 个 variant：`type`、`void`、`bool`、`noreturn`、`int`、`float`、`pointer`、`array`、`@"struct"`、`comptime_float`、`comptime_int`、`undefined`、`null`、`optional`、`error_union`、`error_set`、`@"enum"`、`@"union"`、`@"fn"`、`@"opaque"`、`frame`、`@"anyframe"`、`vector`、`enum_literal`。
- 主要载荷字段（0.15.1 `lib/std/builtin.zig`）：
  - `Struct { layout, backing_integer, fields: []const StructField, decls: []const Declaration, is_tuple }`；`StructField { name, type, default_value_ptr, is_comptime, alignment }`，附 `defaultValue()` 取默认值。
  - `Enum { tag_type, fields: []const EnumField, decls, is_exhaustive }`；`EnumField { name, value: comptime_int }`。
  - `Union { layout, tag_type: ?type, fields: []const UnionField, decls }`。
  - `Int { signedness, bits }`、`Float { bits }`、`Pointer { size, is_const, is_volatile, alignment, address_space, child, is_allowzero, sentinel_ptr }`、`Array { len, child, sentinel_ptr }`、`Optional { child }`、`ErrorUnion { error_set, payload }`、`ErrorSet = ?[]const Error`、`Fn { calling_convention, is_generic, is_var_args, return_type, params }`、`Opaque { decls }`、`Vector { len, child }`、`Declaration { name }`。
- 反构造与配套查询：
  - `@Type(comptime info: std.builtin.Type) type`：「This function is the inverse of @typeInfo. It reifies type information into a type.」可用类别含 type、noreturn、void、bool、整数、浮点、指针、comptime_int、comptime_float、数组、optional、error set、error union、vector、opaque、anyframe、struct、enum、enum literal、union、函数。
  - `@hasDecl(comptime Container: type, comptime name: []const u8) bool`：只查声明不查字段；跨文件私有声明判否。
  - `@hasField(comptime Container: type, comptime name: []const u8) bool`：查 struct / union / enum 字段名，不含函数、变量、常量。
  - `@field(lhs: anytype, comptime field_name: []const u8)`：按编译期字符串取字段或声明。
  - `@FieldType(comptime Type: type, comptime field_name: []const u8) type`：取字段类型；`@typeName(T)` 返回全限定名；`@TypeOf(...)` 返回类型。
- 编译期循环：
  - `inline while`：「While loops can be inlined. This causes the loop to be unrolled, which allows the code to do some things which only work at compile time, such as use types as first class values.」
  - `inline for`：「The capture value and iterator value of inlined for loops are compile-time known.」
  - 文档只推荐两种用途：语义必须编译期执行，或基准证明展开显著更快。
- 版本漂移（`lib/std/builtin.zig` 实读）：0.11.0 与 0.13.0 的标签写成 `Struct` / `Enum` / `Union`；0.14.0 起改为 `@"struct"` / `@"enum"` / `@"union"` / `@"fn"` / `@"opaque"`；0.15.1 与 main 的 `Struct` 仍持 `fields: []const StructField` 数组，未改平行数组；main 的 variant 集合与 0.15.1 一致。反射字段拼写会随版本变，「一次钉死」须自己承担。

### 3. 求值规则与边界

- 副作用与外部依赖在 comptime 一律报错（见第 1 节引文与 `comptime call of extern function` 样例）。
- 分支配额：默认 1000 个回跳。文档原文：「The compiler is supposed to notice that evaluating this function at compile-time took more than 1000 branches, and thus emits an error and gives up. If the programmer wants to increase the budget for compile-time computation, they can use a built-in function called @setEvalBranchQuota to change the default number 1000 to something else.」
- `@setEvalBranchQuota(comptime new_quota: u32) void`：「Increase the maximum number of backwards branches that compile-time code execution can use before giving up and making a compile error. If the new_quota is smaller than the default quota (1000) or a previously explicitly set quota, it is ignored.」配例报错：`evaluation exceeded 1000 backwards branches` 并提示 `use @setEvalBranchQuota() to raise the branch limit from 1000`。
- 错误信息带 comptime 调用栈：文档样例给出 `note: called at comptime here (7 times)` 与逐层 `called at comptime here`。
- 已知缺陷：0.15.1 文档自承有符号整数无基例的 comptime 递归会栈溢出而不是按配额报错（「there is a design flaw in the compiler causing it to stack overflow instead of having the proper behavior here」）；`ziglang/zig#1949`（「inline loop in a function called at comptime is checked against wrong eval branch quota」）状态为 closed / completed。配额的作用域与错误体验是公认难点。
- 诊断内建：`@compileError(comptime msg: []const u8) noreturn` 在语义分析期报错；`@compileLog(...)` 打印并让构建失败，防误留。

### 4. 对 Pini 的映射判断

| Zig 机制 | Pini 现况 | 取舍 |
|---|---|---|
| 类型为值（`type`、comptime 参数） | 无；§4.11「类型名不进值位」；§4.6 `::own` 以类型名作接收者做静态派发 | 采纳：新增 `Type` 值；§4.11 改为「类型名只在编译期位是值」；`::own` 接收者位保持原义 |
| `@typeInfo` | 无 | 采纳为 `类型信息(T)` 内建；载荷按 Pini 类型类别重裁，不照抄 24 个标签 |
| `@Type` 反构造 | 无；Pini 类型为名义类型（带名类型块） | 二期候选（`造类型`），首版不做 |
| `@field` | 无 | 采纳为 `取字段(值, 编译期字段名)` |
| `@hasDecl` / `@hasField` / `@FieldType` | 无 | 首版不收；`类型信息` 的字段 / 用例列表足够，后续按需补 |
| `inline for` / `inline while` | 已有 `unroll`：语句位、表须就地字面量、上限 256 轮、语法层展开 | 吸收：表放宽为编译期已知数组，模式名在体内 comptime-known；旧上限与诊断兼容 |
| comptime 参数 / 变量 / 表达式 | 无；参数位只有 `using` 一种前缀 | 采纳 `comptime` 关键字（参数前缀、表达式 / 块位）；§4.8 参数前缀规则随之改 |
| 分支配额 | `unroll` 256 轮固定上限 | 另设求值总配额（默认值 + 显式提高内建）；`unroll` 256 首版保留 |
| `@compileError` / `@compileLog` | 无 | 首版不引；求值失败与类型错误走现有诊断通道 |
| comptime 分配、指针与地址、`anytype` | 未定 | 首版只收纯值计算（标量、字符串、数组、字典、元组、枚举、结构、可选、结果）；指针、地址、`anytype` 不做 |

## 二、Swift 取证（一页）

来源：SE-0382（表达式宏，Swift 5.9 已实现）、SE-0389（附加宏，Swift 5.9 已实现）、SE-0397（独立声明宏，Swift 5.9 已实现）、Swift 书 Macros 章（swiftlang/swift-book main）。取证日 2027-01-01。

- 定位：语法层编译期变换。Macros 章原文：「Use macros to generate code at compile time.」「Expanding a macro is always an additive operation: Macros add new code, but they never delete or modify existing code.」「Both the input to a macro and the output of macro expansion are checked to ensure they're syntactically valid Swift code.」
- 形态与角色：freestanding expression（SE-0382）、freestanding declaration（SE-0397，返回 `[DeclSyntax]`，可用在任何允许声明的位置）、attached（SE-0389 列 peer、member、memberAttribute、accessor、conformance；当前 Swift 书已出现 `@attached(extension, conformances: OptionSet)` 示例，extension 角色已落地）。
- 两阶段检查：宏参数先类型检查，展开结果再以结果类型为上下文检查；嵌套宏由外向内展开；attached 各角色独立展开、都只看原文（SE-0389）。
- 边界（反证）：宏实现只拿到语法节点与 `MacroExpansionContext`（`makeUniqueName`、`diagnose`、`location`）；SE-0382 明写没有类型信息 API，计划中的 `MacroExpansionContext.type(of:)` 未落地；看不到父节点；沙箱禁文件与网络；宏不是一等值。
- 可借经验：
  - `names:` 预声明新名字（`named`、`arbitrary`、`overloaded`、`prefixed`、`suffixed`；声明宏只许 `named` 与 `arbitrary`）便于工具索引与可预期性；
  - `-dump-macro-expansions` 可看展开，对应 `pini expand` 的可见性诉求；
  - `context.diagnose` 带源位发诊断；同宏递归禁止；
  - 输入输出都过正常检查，宏实现是可独立测试的程序。
- 明确不借：外部可执行插件 + swift-syntax 版本耦合（不可自举）；仅语法、读不到类型信息（Pini 要类型信息，只能走求值模型）；非卫生靠 `makeUniqueName` 补。
- 结论：Swift 的展开面证明「只做语法改写」拿不到类型，体验层（可见、可诊断、正常检查）可借；实现模型不借。

## 三、现况盘点（六笔账）

### 场景账

| 场景 | 所需编译期能力 | 首版覆盖 |
|---|---|---|
| 泛型字段级方法（相等、描述等） | 类型信息（字段名 / 类型）+ 编译期循环 + `取字段` + 单态化 | 覆盖 |
| 枚举用例表、常量表 | 类型信息（用例名 / 常量值）+ 编译期计算 + 常量物化 | 覆盖 |
| 按类型类别分派 | 类型信息 + `match` | 覆盖 |
| 泛型体内按编译期值分支 | `comptime` 求值 + 编译期常量条件 | 覆盖 |
| 生成字段 / 成员（§3.13 预告的「编译期展开生成」） | `造类型` 或声明生成 | 不覆盖，二期；首版不做声明值、不做挂载位 |
| C 互操作生成面 | 构建期翻译器（现成） | 保持现状，不并入语言求值器 |

### 设施账

- 泛型单态化：宿主在降载期做，`IRLowerer.lowerGenericFuncCall` 用 `specializedSourceName` 找已登记实例，`G10SpecializationState` 持 `funcSpecializations` / `structSpecializations` / `enumSpecializations` / 给定特化；`TypeSubstitutor` 做类型代入；`TypeEnvironment.lookupSpecializedMethod` 查特化方法。即「AST 克隆 + 类型代入 + 再定型」的现成通路，编译期求值可与它共用实例缓存与代入。
- 自举侧：`packages/semantics/src/api/generic.pini` 等语义文件承担泛型检查；`ir` 包降载。两仓同判。
- `unroll`：宿主 `PiniSyntax/UnrollExpander.swift`，`rowLimit = 256`，错误种类含表非字面量（E3-014）、空表（E3-017）、超限（E3-018）、分量不符、模式重名与局部声明跨轮冲突；`PiniSyntax/FrontEnd.swift` 的 `passes` 顺序为常量折叠后展开，注释写明「展开须落在类型检查之前」。自举 `syntax.expandUnrolls` 在 `module-loader` 的 `buildUnit` 里、语义检查之前。
- 常量枚举常量表达式：语义检查 `constant_enum` 一档，仅标量字面量与标量运算，不含变量、调用与跨枚举引用（§4.5、§3.5）。
- `given`：运行期默认实例，惰性、恰一次、共享可变；不是编译期设施（§4.11）。
- C `::macro`：宿主 `PiniHost/FFI/ForeignMacroEvaluator.swift` 在构建期跑 `cc -E` 探针求值；不进语言求值器。

### 通道账

| 面 | 宿主 `PiniHost/Interpreter` | 自举 `packages/backend-eval` |
|---|---|---|
| 入口 | `IRExecutor.prepare(module:)` / `run(module:)` / `callFunction(named:args:)` | 只有 `evalRunModule` / `evalRunTest` / `evalRunModuleDebug`；无按名传参调用入口 |
| 消费对象 | `IRModule` | `IrModule` |
| 值种类 | 21 种：int、float、string、char、bool、tuple、tagged、enumValue、collection、record、closure、cell、weakRef、lazyRef、rawPointer、mutex、atomic、chan、condvar、future、null | 13 种：none、int64、f64、boolean、text、tagged、collection、record、weakRef、slotRef、closure、lazyRef、future |
| 运行期能力 | 全量（FFI、任务、并发、给定） | 全量 IR 族在册，但未支持类别 / 指令 / 算子报 `E5-011`；FFI 只兑现 libc 白名单；指针是槽坐标 |
| 状态与配额 | 无 quota / fuel 类设施（检索 0 处） | 无 quota；模块单例挂在给定块面板上；实例 / 给定 / 闭包 / 弱引用 / 惰性引用表只追加，测试前手动重置 |
| 编译期专属值 | 无 Type 值、无类型描述、无声明值 | 同左 |
| 规模 | Interpreter 目录约 6755 行 Swift | `backend-eval` 源码约 7991 行 Pini |

结论：两侧运行期求值通道都消费 IR、不消费 AST，值模型里没有编译期专属种类；宿主 `IRType` 32 个 case（与 `docs/spec/ir-contract.md` 计数一致）里没有类型值一类。**「IR 求值」被否**：编译期构造（类型值、类型信息、编译期循环）在降载时已被消去，降载后的 IR 表达不了它们；把类型值加进 IR 又会让它落进后端，违反运行期零表示。编译期求值须在定型 AST / 语义层做（「语法求值」）。

### 管线账

- 宿主：`FrontEnd.passes`（`ConstantFolder` → `UnrollExpander`）在解析入口内跑完 → `SemanticAnalyzer.analyze` → `evaluateForeignMacros` → `TypeChecker.check` → `IRLowerer.lower` → `IRValidator.check` → `IRExecutor.run`。`pini expand` 走 `parseOrReport` 后直接 `Printer.print`，拿的是 pass 后的树。检查序列在多个入口各写一遍：`PiniCLI/main.swift` 多处、`PiniHost/Run/ProgramRunner.swift`、`WorkspaceTestRunner.swift`、`ReplEvaluator.swift`、`DAPServer.swift`、`LSPServer.swift`。
- 自举：`module-loader` 的 `buildUnit`：`parseFile` → `expandUnrolls` → 单元；`driver/check.pini` 各项语义检查；`driver/assemble.pini` 与 `artifacts.pini` 调 `ir.lowerWorkspace`；`backend-eval` 供 `test` / `debug`。
- 插入点：编译期求值落在类型检查期（宿主 `TypeChecker` / 自举 `semantics`）；`类型信息` 读已定型声明，被求值函数按需先检查。`unroll` 泛化后表可为编译期表达式，其展开需从语法层移入语义层（或语义层回调克隆），连带影响 `pini expand`（现为语法后打印）与 `fmt` 路径。
- 环：本设计首版不生成声明，无「产物回灌类型检查」环；只有常量物化与单态化。类型信息对「尚未定型声明」的读取应报错而不是等待。

### 规范账

- 新章：建议新设「编译期求值」章（跨类型、表达式、语句、求值，单列一章比塞进第 3 或第 4 章清楚）；编号迁移面在「落规范」时算，§13 文法同步。
- §1.1 改写稿（拟）：「无运行期反射；有限元编程：类型是编译期值，编译期求值只发生在编译期，确定、无外部效应、有配额，运行期零表示」。
- §2.6 关键字：新增 `comptime`（40 变 41）；`Type` 按内建类型名处理（与 `I32`、`String` 同列，不进关键字表）。
- §4.6：`::own` 的 `类型.名字()` 静态派发保持；首版 `Type` 值不设成员面，`类型信息` / `取字段` 走自由内建 → 与接收者位无冲突。
- §4.8：参数前缀规则由「只有 `using` 一种」改为「`comptime` 与 `using` 两种」；`using` 仍居参数表尾，`comptime` 形参位置待定形。
- §4.11：类型名值位条文改为「类型名在编译期位产出 `Type` 值；运行期位仍拒」。
- §3.11 / §5.4：泛型调用面保持显式类型实参，不动；泛型形参在体内按编译期类型值可用。
- §11.4：编译期求值错误归 E4 段追加（append-only），不新设域；具体编号在「落规范」分配。
- 术语表新词条候选：类型值、编译期求值、类型信息、有限元编程、求值配额。

### 消费方账

- 宿主：`Sources/PiniSyntax/Lexer/Token.swift` 的 `Keyword` 表与 `Lexer` / `Parser` / `Printer` / `SignatureSerializer`；`Sources/PiniSemantics/Resources/Diagnostics.{zh,en}.toml`；`PiniHost/LSP` 的诊断发布与补全。
- 自举：`packages/syntax` 的 `token.pini` / `keywords.pini` / `parser.pini` / `printer.pini`；`packages/diagnostics` 模板与 `tools/data/diagnostics-messages.tsv` 生成链；`lsp` 包。
- 编辑器：`tree-sitter-pini/grammar.js` 关键字表与 `unroll_statement` 等规则及生成物；`pini.nvim/queries/pini/{highlights,indents,folds}.scm`；`zed-pini/languages/pini` 查询与内置 grammar。
- 命令：`pini expand` / `pini fmt` 的宿主与自举两份实现。

## 四、需核实（留待定形或落规范）

- 自举语义包各检查项与宿主 `TypeChecker` / `SemanticAnalyzer` 的一一对应（本轮只读入口与文件名，未逐项比对）。
- `pini expand` 若迁入语义期，宿主 `FmtCommand.swift` 与自举 `driver/fmt.pini` 的调用面改动量。
- 编译期错误归 E4 段之后，与既有 E4 编号是否冲突（需查 TOML 现有最大号）。
- 类型信息是否暴露跨模块可见性、默认值、`::own` / `::self` 成员名单（首版信息面尺寸在「定形」裁）。
