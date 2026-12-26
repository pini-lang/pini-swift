# 编译期元信息与展开计划（2026-12-26）

判据一句话：新增内置类型 `type`（编译期类型值），类型元信息仅经 `comptime:` 块内 `@typeInfo(type 值)` 可见与可用；`@` 前缀分别承担编译期内建（`@typeInfo` / `@typeName` / `@compileError`）与声明标注；`ConstantType` 内置标记特征作为编译期准入；`unroll` 从字面量表扩到元信息表，并增加成员名位、用例名位、类型位替换；宿主与自举同判。

本件是本计划的唯一载体，摘要、约束锚、批次与台账都写在这里，不另起摘要件；只写现况与未来，读数与过程记入提交记录与 `docs/plans/readings/`。改动落 `pini-swift`（规范、宿主）与 `pini-bootstrap`（自举编译器各包）两仓，按「规范先钉判据、实现同轮配对」推进。

## 一、现况基线

| 面 | 现况 |
|---|---|
| 规范表述 | §1.1 概览·核心前提列「无反射、无元编程」；§1.4 是性质与依据 |
| 词法 | §2.6 关键字 40 个，无 `comptime`；§2.7 与 §13.1 文法把 `@` 列为保留待用记号；宿主词法已有 `.at` 记号，解析器未接；§7.5 提到开发者标注 `@cow`、`@inline`，未启用 |
| 消歧与文法 | §13.4 已有「行首定界符分派」等规则，无 `@` 条目 |
| 前端与语义接线 | `PiniSyntax.FrontEnd.passes` 只含常量折叠 → 展开，抛 `UnrollExpander.Failure`、返回 `Module`（值类型）；语义阶段不集中：语义入口各自构造 `SemanticAnalyzer`（共 10 处）与 `TypeChecker`（共 19 处），跨 CLI 各子命令、`ProgramRunner`、`DAPServer`、`ReplEvaluator`、`LSPServer`、`WorkspaceTestRunner`，分布不成对且行为分三类（首错抛、收集全量、跳过门禁：`ReplEvaluator` 与 `DAPServer` 不建 `SemanticAnalyzer`，`LSPServer` 遇结构错误整段跳过语义与类型，命令行部分子命令只跑语义门禁）；`TypeChecker.check(module:)` 把声明签名注册与函数体检查合成一体，中间无公共钩子，注册段已把字段表落进 `typeFieldsByName` 等状态（元信息导出有现成数据源）；入口在检查后把同一份模块交给 `IRLowerer`（`ProgramRunner.run` / `lowerTests` 各入口，全仓 `IRLowerer.lower` 十八处），改写后的树须回传才进降载 |
| 单态化 | 在 `PiniIR.IRLowerer` 做，位于类型检查之后；类型检查期泛型体按形参占位检查 |
| `unroll` | 宿主 `Sources/PiniSyntax/UnrollExpander.swift` 与自举 `packages/syntax/src/api/expansion.pini` 同构：表只认原地数组字面量，元素为标量或元组字面量，行模型为 `[[Expression]]`；模式名只在表达式位替换成标量字面量，宿主词法已丢反引号标记（`` `名` `` 解为普通标识符）；展开在类型检查之前（`FrontEnd.passes` 现为常量折叠 → 展开）；空表报错、行上限 256，码段 E3-014..018 |
| 编译期能力 | 无编译期块、无元信息查询、无 `type` 类型值；常量求值只有常量折叠（字面量一元 / 二元）与常量枚举的常量表达式（标量字面量、括号、一元 / 二元、常量间 `as`） |
| 类型准入 | `Raw` 是 C 兼容标记（宿主 `RawConformance.swift`、规范 §3.13），按结构逐字段校验；无 `ConstantType`；普通枚举、`String`、`Char`、集合、函数值、`object` 与含 `object` 字段的结构都不算 `Raw`；§3.1 明写 `Char` 不是标量 |
| 自举端 | 词法、语法、展开在 `packages/syntax`；`module-loader/unit.pini` 的 `buildUnit` 在解析后即做语法层展开并把树写入单元缓存；`packages/semantics/src/api/assembly.pini` 按包段 + 源摘要 / 接口摘要复用，按 AST 下标建 `exprTypes` 与分片，阶段依次为注册、resolve、fill、泛型实例化、体检查；AST 节点名字与类型只存源字节跨度（`start/end/nameStart/nameEnd`），无合成名存储或名字池，`expandUnrolls(ast, bytes)` 只回树；`exprTypes` 与表达式池同下标一一对应；`Ast` 为引用类型，单元树与内存缓存、上一轮状态与分片共享同一份；`GenericCall` 存表达式节点下标、`GenericInstance` 的实例体类型表按节点下标索引，改写 AST 即整体位移；`decodeRange` 以字节数组为首参（192 处）、`unitBytes` 132 处 |
| 关键字表 | 规范 §2.6、宿主 `Keyword` 枚举、自举 `packages/syntax/src/api/keywords.pini` 三处现有次序互异，各为 40 项；自举词法类别码按 `8 + 下标` 推导（index 0–33 → 8..41），末六项（index 34–39）特判为 92..97；自举 `packages/syntax/tests/lexer_test.pini` 有三处 40 项断言（全表项数与中英两表长度）；`isKeywordKind` 按硬编码区间 `8..41 \|\| 92..97` 判关键字（`token.pini`） |
| 诊断码 | E3 段当前最大 E3-022；E4 段承载类型类错误（含 E4-055，E4 最大到 E4-056）；自举 `packages/diagnostics/src/_internal/codes.pini` 由 `tools/gen-diagnostics-table.py` 从 `.seed/pini-swift` 的 zh 表生成，码表改后须先刷种子再生成；`PiniHost/Diagnostics/ErrorFormatter.swift` 另有 `unroll` 文案硬编码兜底 |
| 工具链 | `tree-sitter-pini/grammar.js`（含生成的 `parser.c` 与 `grammar.json`）、`pini.nvim/queries/pini/highlights.scm`、`zed-pini/languages/pini/highlights.scm` 维护关键字与 `unroll` 高亮；tree-sitter CLI 可用 |

## 二、已定约束（约束锚）

| 项 | 取值 |
|---|---|
| 规范表述 | 无运行期反射；编译期元信息仅经展开可见（改 §1.1 核心前提那一行；§1.4 为性质与依据，不动） |
| 内置类型 `type` | 新增内建类型名 `type`（非关键字，不占 §2.6 计数，与 `String` 等内建类型名同列）：值是具体类型的编译期类型值；只在 `comptime:` 块内存在，无运行期表示，不出块，不作运行期变量标注 / 形参 / 返回 / 实参 / 运行期容器元素（元信息数组与元组是编译期容器，不在此限）；`@typeInfo(值)` 与 `@typeName(值)` 以 `type` 值为入口，实参可直接写具体类型名，也可写块内 `type` 绑定 |
| 粒度 | 成员枚举 + 类型位给 `type` 值（不内联展开）：元信息里每个「类型」位置给的是 `type` 值，要下钻就对它再调 `@typeInfo`；单次查询产物有限，自引用类型不产生环 |
| 元信息拼写 | `@typeName` 的规范拼写即签名序列化中的类型文本（宿主 `SignatureSerializer.typeText`），不另立第二套拼写规则；元信息结构不取用户可见类型名，用户只经 `种类` 与字段名访问 |
| 编译期块 | 语句位关键字 `comptime:` + 缩进块；块体展平回块所在语句列表，产物里没有这个构造 |
| `@` 前缀 | 表达式位编译期内建 `@typeInfo(type 值)`、`@typeName(type 值)`、`@compileError(消息)`；声明位标注 `@名` / `@名(实参…)`。编译期内建与声明标注同属 `@` 名空间，按位置分派 |
| 关键字表 | §2.6 与 §13.1 增加 `comptime`（计数 40 → 41），追加在词表表尾（index 40）；中英两表与宿主 `Keyword` 枚举同在表尾追加；自举 `keywordKindIn` 增 `case 40`、`TokenKind` 增 `kwComptime`、类别码 98 落 `kindTag` / `kindFromTag` 与拼写表、`isKeywordKind` 区间上界 97 → 98，`lexer_test.pini` 三处 40 项断言改 41；中文同义候选「编译期」，以词表文件落定为准 |
| 展开挂接 | 统一语义前端接口：按 `prepare`（`TypeChecker` 拆出的注册声明签名段）→ `expand`（编译期展开段）→ `checkBodies`（检查函数体段）执行，回传展开后的 `Module` / `Package` 与检查器；接口带已钉的 `SemanticMode` 值类型（`collecting` 首错抛 / 收集全量、`semanticGate` 是否构造并运行 `SemanticAnalyzer`），各入口现状逐条照录、行为不变；`LSPServer` 的遇结构错误整段跳过留在调用前，不进模式；语义入口改走它，检查后的降载读回传件；`FrontEnd.passes` 保留字面量 `unroll` 的原位 |
| 替换位边界 | 块外字面量 `unroll` 留在语法层，只做表达式位替换；成员名位、用例名位、类型位与元信息表只在 `comptime:` 块内、语义展开段生效 |
| 泛型元信息 | 具体类型：`@typeInfo` / `@typeName` 只接受具体类型的 `type` 值；泛型形参不是 `type` 值，作实参报新码 |
| 准入 | 内置标记特征 `ConstantType`：`[[T\|impl ConstantType]]` 空实现块，声明准入、不做逐字段校验；内建遵循 12 个内建值类型（`I8` `I16` `I32` `I64` `U8` `U16` `U32` `U64` `F32` `F64` `Bool` `Char`；`Char` 按 §3.1 不是标量，并入同一张内建值类型表）、`String`、元组 / `Optional` / `Result`（分量皆遵循）。`Raw` 原义不动，两者互不蕴含；可作泛型约束 `T: ConstantType`（与其它特征同列约束位，只作检查，本轮不产生展开） |
| 计算力 | 受限编译期块：不调用普通函数；块内只可调用纯值内建 `len`（元信息数组、元组、字符串）与 `@compileError(消息)` 失败出口，并使用运算符；元信息值与 `type` 值不出块 |
| 编译期值来源 | 编译期值集合为闭包：字面量与常量枚举值、`type` 值、元信息值、`unroll` 替换位（表行为编译期值时）、`len` 的编译期结果，及它们的运算符闭包；集合外一律运行期值。只依赖编译期值的 `if` / `match` 在展开期求值选支 |
| 诊断溯源 | 展开产物每个节点带双来源：模板体源行 + 触发它的表行或元信息路径（字段序号 / 用例名）；诊断优先取最近的源内坐标并同时报出两者；位置按已钉「合成名存储」落展开点源跨度 |
| 名字与字符串边界 | 元信息的「名」是标识符，进入成员名位 / 用例名位按标识符 token 替换（不经文本回解析）；`@typeName` 的 `String` 只用于字符串位与 `@compileError` 消息，不进标识符位，语言不提供 String→标识符 的入口 |
| 元信息可见性 | 元信息列字段按展开所在位置的可见性级别（§4.10 四级：private / internal / package / public）过滤，不按「模块外」二值；反射不突破封装，展开产物不得触到不可见成员 |
| 自举展开位置 | 段内改写：`packages/semantics` 在 resolve 之后、fill 之前展开；改写前对改动单元拷贝树（`Ast` 是引用类型，与内存缓存、上一轮状态共享，不得就地改），改写后扩 `exprTypes` 槽（旧槽映射到新下标）并重建表达式 / 语句下标表、分片索引、`GenericCall` 节点下标与 `GenericInstance` 实例体类型表；合成名字 / 类型拼写按已钉「合成名存储」追加进 `unit.bytes` 尾部（不写 `unit.text`）；展开结果随段重算、不写单元缓存，依赖接口摘要已覆盖跨包类型变化 |
| 待定判据 | 「元信息模型」「合成名存储」「前端模式」已钉（见该章「已钉项」）；其余七项开工前先裁定，未钉前不开工 |
| 章法位置 | §2.7 `@` 由「保留待用」改为「编译期内建前缀与声明标注前缀」；`comptime` 为新增关键字，块形语法，理由写进候选节；`type` 入内建类型表（§3.1 旁或内建类型节）；`TypeKind` 入内建枚举（无载荷同构枚举，非常量枚举） |

## 三、待定判据（开工前须钉）

各项决定规范新增章与两仓实现边界；未钉前不开工。「元信息模型」「合成名存储」「前端模式」三项是其余各项的输入，已钉（见「已钉项」）；其余七项待钉（见「待钉项」），裁定前不回写规范与实现。

### 已钉项

| 项 | 卡点 | 裁定 |
|---|---|---|
| 元信息模型 | `@typeInfo` 返回值的类型、载荷字段名与字段类型、「内嵌组合」形态、种类不匹配时访问载荷字段的判定、`TypeKind` 用例拼写、`@typeName` 规范拼写归一规则均未定 | 只读内建结构形态，字段名取中文（公共 `种类`、`名称` 与载荷表列出的各载荷字段）；结构不取用户可见类型名，用户只经 `种类` 与字段名访问。`种类` 用内建无载荷同构枚举 `TypeKind`（不用常量枚举：§3.5 常量枚举的 `match` 按声明用例集强制穷尽且 `case _:` 不抵缺失，每处判别都要列全 16 例；普通枚举可用 `case _:` 兜底），用例逐种类列 16 个：标量、字符、指针、结构、对象、给定、枚举、元组、数组、切片、集合、字典、可选、结果、函数、字符串；不按载荷粗分组——`种类` 是唯一判别轴，对象与结构是引用 / 值之分，合并即丢判别信息。标量载荷为 `位宽`、`有无符号`、`是浮点`（浮点无符号位）。错种类访问载荷字段在展开期求值报新码。`type` 与 `TypeKind` 自身不在内建遵循名单里，`@typeInfo(type)` 按「类型未实现 ConstantType」报码。`@typeName` 规范拼写与签名序列化中的类型文本一致（宿主 `SignatureSerializer.typeText`），归一示例（空格、元组标签、限定名、函数类型、`using` 位、泛型实参）在规范新增章逐条列出，不另立第二套拼写规则。 |
| 合成名存储 | 自举 AST 名字与类型只存源字节跨度，`expandUnrolls(ast, bytes)` 只回树；替换位要写源里没有的文本（`@typeName` 拼写、合成泛型 / 元组类型、跨行名字），现状无处存放；`decodeRange` 以字节数组为首参（192 处），独立合成区要改大片签名 | 合成文本拼进 `unit.bytes` 尾部（源 `[0, 源字节长)`、合成 `[源字节长, …)`），不改 `unit.text`：`unitBytes` 在 `bytes` 为空时回退按 `text` 转字节，合成内容放进 `text` 会污染源文本或丢尾区；`CompilationUnit` 记源字节长作源内 / 合成分界；节点仍用跨度引用，`decodeRange` 签名与调用点不动；合成跨度只用于读名字与类型拼写，诊断的 `SourceLocation` 一律写展开点源跨度（渲染按 `unit.text` 切片不受影响）；展开结果随段携带、不写单元缓存。宿主 AST 全用 `String`，不涉及。 |
| 前端模式 | 语义入口行为分三类：首错抛（`check`）、收集全量（`checkCollecting`）、跳过门禁（`ReplEvaluator` 与 `DAPServer` 不跑 `SemanticAnalyzer`；`LSPServer` 遇结构错误整段跳过语义与类型；命令行部分子命令只跑语义门禁）；统一前端若只给一种模式会改现状并打翻 parity | 统一前端的 `prepare` / `expand` / `checkBodies` 带一个 `SemanticMode` 值类型，两字段：`collecting`（首错抛 / 收集全量）与 `semanticGate`（是否构造并运行 `SemanticAnalyzer`；口径写死为后者，不表示「是否做语义检查」——`ReplEvaluator`、`DAPServer` 不建 `SemanticAnalyzer` 但照常建 `TypeChecker`）。每条入口现状列一张表，开工前逐条照录，改后行为与既有测试及 parity 语料一致；`LSPServer` 的遇结构错误整段跳过留在调用前，不进模式参数。 |

### 待钉项

| 项 | 卡点 | 建议取值 |
|---|---|---|
| 反引号标记 | 宿主词法反转义后只剩 `identifier(String)`，AST 无从分辨 `` `名` ``；自举可按 `nameStart-1` 判，但合成名无源字节 | 标识符 / 成员名 / 用例标签的 AST 位带「来自反引号」标记（打印与折叠忽略该位）；自举以 `nameStart-1` 字节为反引号即真，合成区名字按未转义；块内外同一套替换命中规则（字面量表同样认该标记），不设块内 / 块外两套；该位只由替换命中判定读取，其它语义与打印不读 |
| 类型表达式 | `let t: type = 具体类型名`、`@typeInfo(具体类型名)` 要求表达式 / 实参位可写类型（含泛型、指针、元组），现行标识符表达式只有值名 | 类型值只许出现在 `type` 注解 `let` 的初值位与 `@typeInfo` / `@typeName` 的实参位；初值位与实参位按 `parseTypeAnnotation` 文法收类型表达式（含泛型实参、元组、指针、函数类型），不接受任意表达式；初值位只看类型名，实参位同名局部值优先（两处优先序不对称须在规范写明）；类型名取内建或已声明类型名；`type` 绑定以普通标识符表达式传给 `@typeInfo` / `@typeName` |
| 跨阶段归属 | 块外 `unroll ... in @typeInfo(...)` 先被语法展开器按「表非字面量」报 E3-014，到不了语义期；块外 `@` 表达式需解析器先收下 | 解析器收下 `@` 表达式与标注行；语法展开器遇到表表达式含 `@` 内建或 `comptime:` 块节点的 `unroll` 原样保留，由语义展开段报「元信息表须在 `comptime:` 块内」；新增码表逐码标归属阶段（语法展开 / 语义展开 / 检查） |
| 消歧边界 | `comptime:` 块内行首 `@typeInfo(...)` 是表达式（块内只有语句、无声明）；标注允许修饰的范围未定 | 行首独占一行的 `@名` 只认在声明前（顶层声明、类型体成员声明、实现块方法）；`comptime:` 块、函数体与语句位不认标注，行首 `@` 按表达式解析；不允许行尾标注（如 `let x = 1 @inline` 报非法位置新码） |
| 行模型值域 | `UnrollExpander.rows` 只回 `[[Expression]]` 且只认标量字面量；名字、`type` 值、布尔进替换位需新的编译期值域 | 新增编译期值域（标量 / 字符串 / `type` 值 / 元信息值 / 元信息数组 / 元组），元信息表求值产出 `[[CompileValue]]`；替换按目标位取对应形态（表达式位取字面量表达式、成员名 / 用例名位取名、类型位取 `type` 值）；块外字面量表仍走原 `[Expression]` 路径；该值域为内部实现形态，不进语言面类型表（语言面的编译期值类型只有 `type`） |
| 诊断分档 | `ConstantType` 未遵循与泛型形参作 `type` 值属类型 / 特征类错误（`Raw` 走 E4-055），现稿全放 E3 段 | `ConstantType` 未遵循、泛型形参作 `type` 值、`type` 值 / 元信息逃逸归 E4 段（接在 E4-056 之后）；`@` 出块、块嵌套 / `unroll` 嵌套、块内调普通函数或禁调内建、未知 `@` 名 / 未知标注、元信息表在块外归 E3 段（接在 E3-022 之后）；`@compileError` 求值触发与消息非编译期字符串归展开期（E3 段）；码段与归属阶段做成规范里同一张表 |
| 顶层块 | 宿主 `TopLevelDecl.statement` 存在，`comptime:` 能否在顶层语句位出现、产物摊回顶层语句列表未定；不做范围只禁「顶层声明生成」 | 允许语句位出现、产物摊回所在语句列表；仍不生成顶层声明 |

## 四、语法与语义

### 1. `@` 前缀空间

- **表达式位内建**：`@typeInfo(值)` 取类型元信息，`@typeName(值)` 取类型规范拼写（编译期字符串）；`值` 是 `type` 值（具体类型名或块内 `type` 绑定）。两者只许出现在 `comptime:` 块内，块外报错。`@compileError(消息)` 在展开期求值即失败（消息为编译期 `String`，可用 `@typeName` 拼出），位置落展开点；它是块内唯一的主动失败出口，没有它模板只能靠生成必然过不了检查的代码来表达「不支持此类型」。不设 `@field` 一类字符串反射内建；字段、用例的名字落地走展开期替换位。
- **声明位标注**：`@名` 或 `@名(实参…)` 独占一行，修饰紧随其后的一个声明，可连写多条；允许位置见待定判据「消歧边界」。本轮启用 §7.5 已提及的 `@cow`、`@inline` 两个名字，只登记不赋语义；不启用用户自定义标注，不定义装饰器展开语义。
- **名字空间**：`@` 后的名字与普通标识符分开，不与顶层名、局部名冲突；未知名字按所在位置报「未知编译期内建」或「未知标注」。
- **消歧按位置**：行首独占一行 `@名` 且后随声明头是标注；表达式内 `@名(…)` 是内建；`@` 与名字之间不留空白。此条挂进 §13.4 消歧规则表，与「行首定界符分派」同族。
- **与 `|` 的分工**：`|self`、`|own`、`|test`、`|unsafe` 与实现块 `|struct`、`|object`、`|impl`、`|trait` 仍是声明头语法修饰，由 `|` 承担；`@` 承担声明上方标注面，二者不改写对方。
- **装饰器预留**：Python 式装饰器将来长在「声明标注」这一格（标注把被修饰声明作实参生成替换体）；本轮把语法位、AST 节点、打印保真、名字空间一次做到位，不留二次开口。

### 2. `comptime:` 块

- 语句位 `comptime:` 加缩进块；块体是编译期展开单元，产物语句摊回块所在语句列表，产物里没有这个构造。
- 块内可写：编译期常量 `let`、`type` 绑定（`let t: type = 具体类型名`）、`@typeInfo` / `@typeName`、元信息属性访问、`unroll`、模板语句；允许调用的内建只有 `len` 与 `@compileError`（求值即失败）。
- 条件按值来源分：编译期值集合为闭包——字面量与常量枚举值、`type` 值、元信息值、`unroll` 替换位（表行为编译期值时）、`len` 的编译期结果，及它们的运算符闭包；集合外一律运行期值。只依赖编译期值的 `if` / `match` 在展开期求值选支；含运行期绑定的整条克隆进产物。
- 禁止：调用普通函数或 `len` / `@compileError` 之外的内建、`type` 值与元信息值逃出块、把元信息赋给运行期变量、块嵌套、`unroll` 嵌套。
- 按现有块文法规矩：`comptime:` 块体缩进 ≥1 层；打印器保真打印块，`fmt` 所走的 `syntaxOnly` 不跑展开。

### 3. `ConstantType` 内置特征

- 内置标记特征，无成员；遵循只走通用实现块空实现 `[[类型|impl ConstantType]]`，不认类型体 `实现:` 行。
- 可作泛型约束 `T: ConstantType`（与其它特征同列约束位，只作检查，不产生编译期展开；泛型体内按 T 展开不在本轮）。
- 判定是声明准入：写了实现块就算，不做逐字段结构校验（与 `Raw` 的逐字段判据不同，避免把带载荷枚举、含 `String` 字段的结构、`object` 引用挡在门外）。
- 内建遵循：12 个内建值类型全部（`I8` `I16` `I32` `I64` `U8` `U16` `U32` `U64` `F32` `F64` `Bool` `Char`）；`String`；元素全遵循的元组；分量全遵循的 `Optional<T>` 与 `Result<T, E>`。指针、集合、函数值、`object` 不内建遵循。
- 名义类型（结构、对象、给定、枚举三形态）写空实现块即遵循；未遵循的类型：
  - 对 `@typeInfo(T)` 报「类型未实现 ConstantType」；
  - 在 `comptime:` 块内作为值参与运算、比较、构造时报同码。
- 它是唯一准入：`Raw` 保持 C 兼容语义，不因实现 `ConstantType` 而改变 `*T` 目标、C 边界或 `Raw` 校验的判定。

### 4. 元信息模型

- 公共成员：`种类`（内建无载荷同构枚举 `TypeKind`，判别用 `match`，可 `case _:` 兜底）、`名称`（`String`，名义类型为声明名，匿名类型空串）；元信息结构不取用户可见类型名，用户只经 `种类` 与字段名访问；`@typeName` 的规范拼写与签名序列化中的类型文本一致（宿主 `SignatureSerializer.typeText`）。
- 种类（`TypeKind` 为无载荷同构枚举，非常量枚举——常量枚举的 `match` 强制列全声明集且 `case _:` 不抵缺失；16 个用例逐种类列，不按载荷粗分组）：标量、字符、指针、结构、对象、给定、枚举、元组、数组、切片、集合、字典、可选、结果、函数、字符串。
- 分种类载荷（「类型值」即 `type` 类型的值；并列种类的载荷同表所列，`TypeKind` 仍各立用例）：

| 种类 | 载荷 |
|---|---|
| 标量 | 位宽、有无符号、是浮点 |
| 字符 | 无载荷 |
| 指针 | 目标（类型值） |
| 结构 / 对象 / 给定 | `字段`（数组：名、类型值、有无初值、可见性、声明序）、内嵌组合 |
| 枚举 | `形态`（同构 / 联合 / 常量）、`用例`（数组：名、载荷类型值组、常量值）、底层类型值 |
| 元组 | `元素`（类型值、标签） |
| 数组 / 切片 / 集合 / 字典 | 元素类型值（字典为键、值类型值） |
| 可选 / 结果 | 内部类型值（结果为成功、错误两类型值） |
| 函数 | `参数`（名、类型值、有无默认、`using`、是否退面）、返回类型值、是否异步 |
| 字符串 | 无载荷 |

- 类型位给 `type` 值：每个「类型」位置给的是 `type` 值，不是内联的完整元信息；要下钻就对它再调 `@typeInfo`，要拼写就调 `@typeName`。递归类型（字段含自身或互指）因此不产生自引用，单次查询产物有限。
- 不设编译期递归：求值器不调用普通函数，`comptime:` 块与 `unroll` 均不可嵌套，故类型环不会被无限展开。
- 仅经展开可见：元信息值与 `type` 值不是运行期值，不能作变量标注、形参、返回、实参进入运行期代码，也不能作运行期容器元素（元信息数组与元组是编译期容器，不在此限）。
- 字段可见性遵循 §4.10：按展开所在位置的可见性级别（private / internal / package / public）过滤 `字段`，不按「模块外」二值；反射不突破封装，展开产物不得触到不可见成员。

### 5. 展开规则

- `unroll` 表位接受两类：现字面量表（数组字面量，元素为标量或元组字面量），与元信息表（`@typeInfo(T).字段`、`.用例` 这类数组，元素为元组）。
- 可替换位：表达式位（现状）；成员名位（`x.名` 的成员名、`x.名(...)` 的方法名）；用例名位（`match` 的 `case .名`、`.名` 构造的标签）；类型位（类型注解处，替换值按 `type` 值取规范拼写）。
- 替换命中规则：模式名在以上位置出现即替换；要保留同形原名写反引号转义（`` `名` ``），反引号标记不参与替换。
- 名字与字符串边界：元信息的「名」是标识符，进成员名位 / 用例名位的替换是标识符 token 替换（不经文本回解析）；`@typeName` 的 `String` 只用于字符串位与 `@compileError` 消息，不进标识符位，语言不提供 String→标识符 的入口。
- 空表规则分开：字面量空表仍报错；元信息表 0 行合法，展开 0 轮（空结构字段为零是合法类型）。
- 展开时机：块内 `unroll` 与新展开段随 `comptime:` 块进语义期——宿主挂统一语义前端的 `expand` 段（注册段之后、检查段之前）；自举在段内 resolve 之后、fill 之前，改写后扩 `exprTypes` 槽并重建下标表与分片（合成名承载按已钉「合成名存储」）。块外字面量 `unroll` 留在现有语法层（宿主 `FrontEnd.passes`、自举 `module-loader` 单元入口），位置与语义不变。
- 块内 `unroll` 与块外 `unroll` 共用同一套行上限（256）、模式名同名预检、重名预检与产物摊平规则；块外写元信息表按「须在 comptime 块内」报错。
- 一条规则：规范只定义一条 `unroll` 规则（行模型、替换位、码与文案），块外字面量表是它的退化情形；实现可分两段代码，口径只能一份。
- 行模型沿用字面量表：一行对应模式的一个分量组，单分量行可省略元组；元信息表的行是元信息分量（名字、`type` 值、标量常量、布尔），分量数不符报行错。
- 泛型：`@typeInfo` / `@typeName` 实参只能是具体类型；泛型形参名或带未绑定形参的类型作实参报新码。泛型体内按形参展开不在本轮，其落地约束记在「不做范围」。

### 6. 诊断码

- 新码段位按待定判据「诊断分档」裁定：类型 / 特征类错误接 E4 段末尾（当前最大 E4-056），展开与位置类错误接 E3 段末尾（当前最大 E3-022）；码表逐码标注归属阶段（语法展开 / 语义展开 / 检查）。
- 待归类的码项：非 `ConstantType` 类型查元信息 / 在块内作值、`type` 值或元信息逃出块、泛型形参作 `type` 值、`@typeInfo` / `@typeName` 出块、块内调普通函数或不允许的内建、块嵌套 / `unroll` 嵌套、未知 `@` 名字、未知标注、`@` 出现在非法位置、元信息表在块外、`@compileError` 求值触发 / 消息非编译期字符串 / 出块。
- 诊断溯源：展开产物节点带双来源（模板体源行 + 触发它的表行或元信息路径：字段序号 / 用例名）；诊断优先取最近的源内坐标并同时报出两者，位置按已钉「合成名存储」落展开点源跨度。
- 复用既有码：行数超限 256、字面量空表、模式名同名冲突、产物重名沿用 E3-014..018 与既有同码口径。
- 文案四处同批登记：`Sources/PiniSemantics/Resources/Diagnostics.zh.toml`、英文表、自举 `codes.pini`（由 `tools/gen-diagnostics-table.py` 生成）、`PiniHost/Diagnostics/ErrorFormatter.swift` 的硬编码兜底；诊断一致性检查（宿主 `tools/diagnostics-parity-check.py`、自举 `gen-diagnostics-table.py --check`）同批更新。

## 五、批次与改动面

推进按两条竖切：宿主竖切（规范定判 → 词法、语法与工具链 → 语义前端挂接接口 → `ConstantType` 判定与元信息导出 → 宿主展开竖切 → 宿主夹具与 parity）先通，拿到正负例夹具与 parity golden 后再动自举移植；段内改写落点与自举词法同批作为自举基座同期推进，不阻塞宿主竖切；门禁收口与台账随每条竖切收尾。各批判据均为开工前置门，不因并行放宽。

### 1. 规范定判

- 前置：「待定判据」章全部裁定；未钉前本批不开工。
- `docs/spec/pini-reference.md`：§1.1 概览·核心前提改表述（去掉「无反射、无元编程」绝对表述；§1.4 性质与依据不动）；§2.6 关键字加 `comptime`（计数 40 → 41）；§2.7 定界符表 `@` 由保留待用改为编译期内建与声明标注前缀；§3.1 内建类型表补 `type` 与 `TypeKind`；§3.12 / §3.13 补内置特征 `ConstantType` 与准入表；§4.6 / §4.7 补空实现块遵循写法；§7.5 `@cow` / `@inline` 归入标注并写明未启用语义；§13.1 词法关键字表、§13.2 语句文法（`comptime:` 块、`@` 表达式、声明标注）、§13.4 消歧表补 `@` 行；新增「编译期元信息与展开」章（`type` 类型值及出现位、`@` 内建含 `@compileError` 与失败表达、`comptime:` 块、编译期值来源闭包、元信息返回结构与字段表（含可见性按四级过滤）、`TypeKind` 用例拼写与枚举形态、`@typeName` 归一规则、名字与字符串边界、标注允许范围、展开规则（一条规则 + 字面量退化情形）、诊断溯源、诊断码及所属阶段）。
- `docs/spec/pini-glossary.toml` 补 `ConstantType`、`comptime`、`type`、`编译期元信息` 条目；判据：`tools/check-doc-links.sh` 通过。

### 2. 词法、语法与工具链

- 宿主 `Sources/PiniSyntax`：`Keyword` 枚举表尾加 `comptime`；词法认 `@` 后紧邻标识符；解析 `comptime:` 块节点、`@名(…)` 内建表达式、声明前标注行（只认顶层声明、类型体成员声明、实现块方法前）；AST 加对应节点并补 `type` 内建类型名；标识符 / 成员名 / 用例标签带反引号来源标记（按待定判据「反引号标记」）；`Printer` 保真打印（块、标注、`@` 内建）；`ConstantFolder`、`UnrollExpander`、`Desugar`、`SignatureSerializer` 的节点覆盖同批；`UnrollExpander` 对表表达式含 `@` 内建或 `comptime:` 块节点的 `unroll` 原样保留，不作 E3-014 报错。
- 自举 `packages/syntax`：`keywords.pini` 中英两表在表尾追加同位置（index 40，前 40 项不动），`keywordKindIn` 增 `case 40`、`TokenKind` 增 `kwComptime`、类别码 98 落 `kindTag` / `kindFromTag` 与拼写表、`isKeywordKind` 区间 92..97 扩到 92..98（`token.pini` 区间注释同改）；`lexer.pini`、`parser.pini`、`ast.pini`、`printer.pini`、`signature.pini` 同批，`lexer_test.pini` 三处 40 项断言（全表项数与中英两表长度）改 41；`expansion.pini` 的语法层展开只处理字面量表，含 `@` 内建或 `comptime:` 块节点的节点原样保留并交语义展开段报块外元信息表码。
- 工具链：`tree-sitter-pini/grammar.js` 关键字表与 `comptime_block` / `annotation` / `at_builtin` 节点并重生成；`pini.nvim/queries/pini/highlights.scm`、`indents.scm` 与 `zed-pini/languages/pini/highlights.scm` 同步 `@` 内建与标注高亮、`comptime` 关键字高亮。
- 判据：`fmt` 对含 `comptime:` 块与标注的输入保真输出原样；解析器与打印机对新增节点的往返用例通过；两仓关键字表同为 41 项且 `comptime` 同处表尾，自举关键字全表用例 41 项通过、`isKeywordKind` 对 `kwComptime` 为真且运算符与定界符区间判定不变；`@` 在块内行首按表达式解析、在声明前按标注解析的各一例通过；块外 `unroll ... in @typeInfo(...)` 由语法层透传到语义层（语法层不报 E3-014）。

### 3. 语义前端挂接接口（宿主前置）

- `Sources/PiniSemantics` 新增统一语义前端，收口单文件与包路径的 `prepare`（`TypeChecker` 拆出的注册段：声明签名、trait 预注册、内建登记）→ `expand`（展开段，本批为透传）→ `checkBodies`（检查段，保留 `checkCollecting` 行为），返回展开后的 `Module` / `Package` 与检查器；接口带已钉的 `SemanticMode` 值类型（`collecting` 首错抛 / 收集全量、`semanticGate` 是否构造并运行 `SemanticAnalyzer`），各入口现状逐条照录、行为不变（逐入口表随本批开工前落定，`LSPServer` 的遇结构错误整段跳过留在调用前）；CLI 各子命令、`ProgramRunner`、`DAPServer`、`ReplEvaluator`、`LSPServer`、`WorkspaceTestRunner` 改走统一前端，检查后的 `IRLowerer` 读前端回传的树而非入口手里的旧树。
- 判据：本批不接展开，既有 `swift test` 与 parity 语料结果不变；语义入口均不再自行拼装检查器顺序、不把检查前旧树交给 `IRLowerer`（以调用点清点为准）；`ProgramRunner` 的 `run` / `lowerTests` 走前端回传件；跳过门禁的入口（`ReplEvaluator`、`DAPServer`）与遇结构错误整段跳过的 `LSPServer` 行为照旧。

### 4. 段内改写落点（自举前置）

- `packages/semantics` 新增展开阶段：在 resolve 之后、fill 之前对每个待算单元改写 AST；改写前对改动单元拷贝树（`Ast` 是引用类型，与内存缓存、上一轮状态共享），改写后按新表达式池长度扩 `exprTypes` 槽并把旧下标映射到新下标、重建该单元表达式 / 语句下标表与分片索引；重建清单含 `GenericCall` 的节点下标、`GenericInstance` 的实例体类型表与分片内单元副本；按已钉「合成名存储」把合成名字 / 类型拼写追加进 `unit.bytes` 尾部（不写 `unit.text`；`CompilationUnit` 记源字节长作分界；节点仍用跨度引用，`decodeRange` 签名与调用点不动；合成跨度只用于读名字与类型拼写，诊断位置一律写展开点源跨度）；展开所需的跨包类型信息以依赖接口摘要为准，接口变化触发段重算；`module-loader` 保持语法层字面量展开与单元缓存，语义展开结果不写单元缓存。
- 判据：本批不接展开，自举 `tools/test.sh .`、`tools/parity.py --check --full` 无新增失败行；注入用例验证合成名读写往返、`exprTypes` 扩槽与旧→新下标映射、`GenericCall` 节点下标与 `GenericInstance` 实例体类型表的迁移、分片重建与段复用无回归；装载内存缓存与上一轮状态里的单元树未被改写。

### 5. `ConstantType` 判定与元信息导出

- 宿主 `Sources/PiniSemantics`：新增 `ConstantTypeConformance`（声明准入判据，读通用实现块中 `|impl ConstantType` 或 `|impl` 头里的特征列表；内建遵循表为一处常量）；新增 `type` 类型值与 `TypeKind` 内建无载荷同构枚举；在注册段之后提供「具体类型名 / `type` 值 → 元信息结构」的导出，覆盖名义类型与全部内建类型；泛型未实例化类型不作为可查对象，作实参报新码。
- 自举 `packages/semantics`：对应模块（建议独立 `meta.pini` 与 `constancy.pini`，挂到包登记表），从类型池与声明表导出同构的元信息结构；槽布局不参与（尺寸、对齐、字节偏移归后端，不进元信息）。
- 诊断：按「诊断码」节与待定判据「诊断分档」登记新码（含 `@compileError` 触发与消息非编译期字符串）；`ConstantType` 遵循写法的实现块检查与空实现块一致（块内不得有方法，与现有空实现块一致）。
- 诊断生成：先刷新种子（`bash tools/seed.sh` 或 `PINI_SEED_ROOT` 指认含新码的 `Sources/PiniSemantics/Resources/Diagnostics.zh.toml` 树），再跑 `tools/gen-diagnostics-table.py` 写 `codes.pini`，`--check` 通过。
- 判据：正例（枚举、结构、内联组合、带 `String` 字段、`object` 引用、泛型实例的具体类型、元组、容器、函数、递归类型）导出的元信息逐项一致且递归类型单次查询有限；`type` 绑定与直接写类型名等价；负例（未实现 `ConstantType` 的类型查元信息 / 在块内作值、泛型形参作 `type` 值、`type` 值出块）报新码，首条码与所属阶段符合诊断分档表。

### 6. 宿主展开竖切（求值器与替换位）

- 宿主：展开段挂统一语义前端 `expand`（注册段之后、检查段之前）；求值器按待定判据「行模型值域」实现受限子集（常量 `let`、`type` 绑定、元信息访问与判等、种类 `match` / 值来源分派的 `if`、`len`、`unroll`、模板克隆、`@compileError` 失败出口）；条件按「编译期值来源」闭包规则判定；展开产物节点带双来源（模板体源行 + 表行 / 元信息路径）供诊断；字段可见性按展开位置四级过滤；`unroll` 替换位扩到成员名位、用例名位、类型位（类型位按待定判据「类型表达式」取 `type` 值与规范拼写），块外字面量路径语义不变；反引号标记按待定判据不参与替换。
- 模板语义：条件按值来源分派（纯编译期值展开期选支，含运行期绑定整条进产物）；`comptime:` 块产物摊平在块原位置；`type` 值与元信息逃逸（赋给运行期变量、作形参或返回值）、块内调普通函数或 `len` 之外内建、块嵌套 / `unroll` 嵌套按「诊断码」节与待定判据「诊断分档」裁定报码。
- 判据：`相等` 示例（平坦结构，逐字段比较）在宿主解释器、宿主 LLVM 两通道输出一致；枚举穷尽 `match` 生成、字段类型下钻（对字段类型值再调 `@typeInfo`）生成各一例通过；空结构字段表展开 0 轮不报错；递归类型元信息查询有正例；`match info.种类` 的 `case _:` 兜底一例通过；`@compileError` 求值触发一例（消息含 `@typeName` 拼出的类型名）首条码落展开点，诊断同时报出模板体行与表行。

### 7. 自举移植与四通道一致

- 自举：`packages/semantics` 实现对应求值器与替换位，落「段内改写落点」批的段内改写入口；`packages/syntax/expansion.pini` 与其保持同一套规则与文案；元信息导出与求值器共用一套类型池读取。
- 判据：`相等` 示例与枚举穷尽 `match` 生成在自举 LLVM、自举 eval 两通道与宿主两通道输出一致（四通道）；正负例首条码四通道一致；自举 `tools/test.sh .`、`tools/conformance.py`、`tools/parity.py --check --full` 无新增失败行。

### 8. 夹具与 parity

- 宿主 `Tests/` 增加 `comptime` 块、`type` 值与元信息的单元测试（解析、打印、`ConstantType` 判定、元信息导出、展开正负例、表达式位 / 成员名位 / 用例名位 / 类型位替换、反引号不替换、`@compileError` 触发、诊断双坐标、`种类` 的 `case _:` 兜底）。
- 自举 `packages/syntax/tests` / `packages/semantics/tests` 对应测试；`fixtures/cli-parity/` 增加 `comptime` 块、`@` 内建（含 `@compileError`）与 `type` 绑定的用例与 golden（`cases.tsv`、`inputs/`、`golden/` 同批）；`tests/parity/{programs,runtime}.tsv` 重取无新增失败行。
- `examples/` 增加一例 `comptime` 展开示例与 `examples/README.md` 行集；`tools/examples-gate.py` 通过。

### 9. 门禁收口与台账

- 宿主：`swift test`、`tools/check-doc-links.sh`、`tools/check-comment-lint.py`、`tools/fmt-gate.py`、`tools/diagnostics-parity-check.py`、`ErrorFormatter` 新码硬编码兜底与 zh / en 两表同批。
- 自举：先刷种子（代价：种子检出更新到含新码的宿主提交），`tools/build.sh`、`tools/test.sh .`、`tools/gen-diagnostics-table.py --check`、`tools/conformance.py`、`tools/parity.py --check --full`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`。
- 台账：批次进度、读数、遗留问题记在本节；读数件落 `docs/plans/readings/2026-12-26-comptime-metainfo-readings.md`，过程与教训归提交记录。已收口批次的行直接删，不在此留旧账。

## 六、验收判据

- 待定裁定：「待定判据」章各项均已有裁定结果并回写本计划与规范章（已钉：元信息模型、合成名存储、前端模式；待钉：反引号标记、类型表达式、跨阶段归属、消歧边界、行模型值域、诊断分档、顶层块）；未裁定项不出现在规范条文里。
- 规范：§1.1 概览·核心前提、§2.6、§2.7、§3.1、§3.12、§3.13、§4.6、§4.7、§7.5、§13 各条款与新增章齐备（含元信息返回结构、字段表与四级可见性过滤、`TypeKind` 用例拼写与无载荷同构枚举形态、`@typeName` 归一规则与名字字符串边界、`@compileError`、编译期值来源闭包、诊断溯源、标注允许范围、诊断码所属阶段）；`tools/check-doc-links.sh` 通过；规范中不再出现「无反射、无元编程」的绝对表述。
- 前端接口：语义入口经统一语义前端 `prepare → expand → checkBodies`；接口带 `SemanticMode` 值类型（`collecting`、`semanticGate` 两字段），逐入口现状表照录且行为不变（跳过门禁与遇结构错误跳过的入口照旧）；检查后 `IRLowerer` 读到展开后的 `Module` / `Package`（`ProgramRunner` 的 `run` / `lowerTests` 覆盖）。
- `type` 值：块内 `let t: type = 点名` 后 `@typeInfo(t)` 与 `@typeInfo(点名)` 等价；`type` 值作运行期变量标注、形参、返回、实参或出块均报新码；泛型形参作 `@typeInfo` 实参报新码；`type` 只出现在 `let` 初值位与 `@typeInfo` / `@typeName` 实参位，其余位置报非法位置码。
- 正例：`[[点|impl ConstantType]]` 加 `相等` 函数（`comptime:` 块 + `unroll` 元信息表 + `a.字段` 成员名位）在宿主解释器、宿主 LLVM、自举 LLVM、自举 eval 四通道输出一致；枚举生成穷尽 `match`、字段类型值下钻、空结构 0 轮、元组与容器元信息、递归类型元信息各一例通过；顶层语句位 `comptime:` 块摊平一例（按待定判据「顶层块」裁定）。
- 负例：未实现 `ConstantType` 的类型被 `@typeInfo` 查或在块内作值、`@typeInfo` 出现在块外、`type` 值或元信息值赋给运行期变量、块内调普通函数或 `len` / `@compileError` 之外内建、块嵌套、`unroll` 嵌套、未知 `@` 名字、未知标注、元信息表写在块外、`@compileError` 出块或消息非编译期字符串，均报新码且首条码四通道一致；首条码所属阶段与诊断分档表一致（块外元信息表不落 E3-014）；字面量空表与行数超限保持原有码。
- 编译期失败与诊断溯源：块内 `@compileError(消息)` 展开期失败，首条码四通道一致、位置落展开点，消息可由 `@typeName` 拼出；诊断同时报出模板体行与触发它的表行 / 元信息路径。
- 元信息口径：`种类` 为无载荷同构枚举 16 用例，`match info.种类:` 可被 `case _:` 兜底；字段过滤按展开点可见性级别（一例：`_` 私有字段在类型外展开时不出现）；`@typeName` 与签名序列化类型文本一致；`@typeName` 的 `String` 不进标识符位（无 String→标识符 入口）。
- `Raw` 回归：`Raw` 的 `*T` 目标、C 边界与 E4-055 校验判定不变；实现 `ConstantType` 不改变任何 `Raw` 判定。
- 关键字与工具链：两仓关键字表 41 项且 `comptime` 同处表尾，自举 `kwComptime` 类别码 98、`isKeywordKind` 认出 98 且不吞相邻运算符与定界符、`lexer_test.pini` 三处断言改后通过；`tree-sitter-pini` 解析新增节点无误；`fmt` 保真；块内行首 `@` 与声明前 `@` 按位置分派；parity 语料无新增失败行。
- 自举段内改写：注入用例证明合成名读写往返、`exprTypes` 扩槽与旧→新下标映射、`GenericCall` 节点下标与 `GenericInstance` 实例体类型表迁移、改写后下标表与分片重建正确；改写前拷贝树，故内存缓存与上一轮状态里的单元树未被改写；单元缓存只存语法层结果与段复用无回归。
- 诊断生成：种子刷新后 `tools/gen-diagnostics-table.py --check` 通过，zh / en 表、`codes.pini`、`ErrorFormatter` 兜底与新码同批。

## 七、不做范围

- 泛型类型与泛型形参的编译期元信息查询（首轮只接具体类型的 `type` 值）；泛型体内按形参展开的落地约束：单态化在 `IRLowerer`（检查后）、展开在 `expand`（检查前），要按实例化展开须把展开移到实例化之后。
- 类型构造（Zig `@Type` 式的编译期造类型）、类型值的运行期表示或首类类型值、运行期反射与字符串键字段访问内建（`@field` 类）以及任何 String→标识符 入口（反射不得从 `@typeName` 绕回名字）。
- 字节布局、尺寸、对齐、偏移、位域、调用约定（归后端与槽布局契约）。
- 普通函数的编译期执行（完整 `comptime` 求值器）与 `len` / `@compileError` 之外的块内内建。
- 编译期日志内建（`@compileLog` 一类）与编译期打印输出。
- 顶层声明生成（`comptime:` 块只生成语句，不生成类型、函数、顶层常量）；嵌套字段类型的递归生成不在本轮（`相等` 只对平坦结构成立）——将来按类型生成具名方法的口子长在标注位（如 `@derive` 挂类型 / 实现块头），不放开 `comptime:` 产声明。
- 自引用或互指类型的编译期递归求值（类型位给 `type` 值，求值器无递归，不产生环）。
- 用户自定义标注与装饰器的展开语义（本轮只占语法位、AST 节点、名字空间与打印保真）。
