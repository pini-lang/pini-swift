# 声明分隔符与标签语法调整计划（2026-12-31）

判据一句话：所有语法位的 `|` 改成 `::`，控制流标签写作 `标签::if` / `标签::while` / `标签::for`；函数块头、闭包与关键字块的行尾 `:` 保持现状；旧写法按「警告期 → 报错期 → 清理期」三阶段退场，清理期结束时移除为此增加的过渡措施。

本件是本计划的唯一载体，只写现况与未来；读数与过程记入提交记录与 `docs/plans/readings/`。状态：七批全部完成，本件归档。改动落 `pini-swift`（规范、宿主）与 `pini-bootstrap`（自举编译器各包），并同步 `tree-sitter-pini`、`pini.nvim`、`zed-pini` 三个语法消费方；按「规范先钉判据、实现同轮配对」推进。未开工前不改规范与源码。

## 一、现况基线

| 面 | 现况 |
|---|---|
| 规范 | §2.7 把 `\|` 的角色写作「按位或 / 声明修饰分隔符 / 标签分隔符 / 联合类型分隔符」，其中「联合类型分隔符」在 §13.2 没有对应产生式；§2.9、§4.1–§4.11、§5.9、§6.3、§9.2、§9.4、§9.7 的示例与条文大量使用 `名称\|func`、`[名称\|struct]`、`[[名称\|impl]]`、`名称\|self`、`对外名\|c`、`printf\|varargs`、`红\|case`、`标签\|while` 等写法；§13.1 的定界符表没有 `::`；§13.2 的 `func-signature` 末尾带 `[':' func-body]`，`func-literal` 末尾带 `':' func-body`；§13.4 的 3.6、3.13、3.14、3.19 按 `IDENT '\|'` 消歧 |
| 宿主词法与解析 | `Lexer.swift` 只产出单字符 `.colon` 与 `.pipe`（`\|\|` 归 `.logicalOr`，`\|=` 归 `.orAssign`），没有 `::` 记号；`Parser.swift` 的 `.pipe` 承担声明修饰、类型块通用头、实现块通用头、导出条目目标、foreign 符号标志、枚举 `\|case`、方法行判定与标签；具名函数体依赖尾冒号开块（`sawColon` 校验，缺失报 `E2-005_r01` / `E2-005_r02`）；闭包 `parseFuncLiteral` 强制 `expect(.colon)`；`isBareFunctionDeclStart`、`isFreeFunctionDeclStart`、`isSelfMethodStart`、`isBareFunctionWithBodyStart` 等前瞻函数按 `.pipe` 与尾冒号判定 |
| 宿主打印与诊断 | `Printer.swift` 输出 `[名称\|关键字]`、`[[名称\|impl]]`、`名称\|修饰符`、`名称\|c`、`名称\|varargs`、`名称\|标签`，并在带体函数签名行补 `:`；`Diagnostics.{zh,en}.toml` 有 18 条含 `\|` 语法示例的文案，`E2-005_r01/r02` 明示「签名行需以冒号结尾」，`E2-007_r25` 动态拼接 `\|标志` |
| 自举实现 | `packages/syntax` 的 `token.pini` 以 `opBitOr` 同时承担按位或与全部声明分隔角色，没有 `::` 记号；`lexer.pini` 不产出 `::`；`parser.pini` 约 25 处 `opBitOr` 判定覆盖顶层函数、类型块、实现块、导出目标、foreign 标志、枚举用例、方法行与标签；`printer.pini` 按旧写法输出；`ParseResult.warnings` 类型为 `Array<LexWarning>`，只承接词法警告，语法层还没有警告通道；诊断模板在 `tools/data/diagnostics-messages.tsv`，经 `tools/gen-diagnostics-messages.py` 生成 `messages.pini` |
| 其它消费方 | `tree-sitter-pini/grammar.js` 约 15 条规则以 `\|` 表达声明位与标签，`function_declaration` 尾部写死 `':' choice($.block, seq($._statement, ...))`；`pini.nvim/queries/pini/{highlights,indents,folds,locals}.scm` 与测试样例；`zed-pini` 内置一份 grammar 副本与 `pini.wasm`，`languages/pini/config.toml` 的 `increase_indent_pattern = ":\\s*$"` 依赖冒号触发缩进 |
| 语料规模 | 工作区共 660 个 `.pini` 文件，其中约 636 个含函数/方法修饰位、310 个含块头关键字位、17 个含 foreign 标志、9 个含导出目标、7 个含控制流标签；另有 Swift 测试内嵌源码字符串、`Sources/PiniSyntax/Resources/stdlib.pini` 宿主副本与多份生成物 |

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| `::` 覆盖范围 | 全部语法位 `\|` 改成 `::`：顶层自由函数修饰 `名::func` / `名::test` / `名::unsafe`；块内方法与特征签名 `名::self` / `名::own`；类型块头 `[点::struct]` / `[计数器::object]` / `[颜色::enum]` / `[可比较::trait]` / `[配置::given]` / `[文件::import]` / `[文件::export]` / `[libc::foreign]`；实现块头 `[[点::struct]]` / `[[计数器::object]]` / `[[形状::trait]]` / `[[点::impl]]` / `[[盒<T>::impl 可比较+可描述, T: 可比较]]`；导出条目目标 `对外名::c = 原符号` / `公开名::pini = 原符号`；foreign 符号标志 `printf::varargs` / `EOF::macro` / `名::readonly`（可叠加）；枚举用例显式标记 `红::case`；控制流标签 `标签::if` / `标签::while` / `标签::for` |
| 运算符边界 | 按位或 `a \| b`、按位或赋值 `\|=`、逻辑或 `\|\|` 保持原样，不改成 `::`；`\|` 在规范中只留运算符角色，「联合类型分隔符」一句删除 |
| 标签 | `break 标签` / `continue 标签` 的写法不变；标签只可落在 `if` / `while` / `for` 三类结构上，范围不变 |
| 冒号规则 | 行尾 `:` 全部保持现状：带体具名函数（自由函数、`::self` / `::own` 方法、特征默认实现）、闭包 `func (...) -> T:` 与 `func (...) => T:`、`if` / `elif` / `else` / `while` / `for` / `step` / `match` / `try ... else err:` / `defer:` / `unroll (名, …) in <表>:` 等关键字块仍写 `:`；类型标注、字段、参数、返回标签、match 绑定、切片中的 `:` 全部不动 |
| 词法记号 | 新增 `::` 单记号，只认相邻两字符 `::`（中间有空白仍是两个 `:`）；单 `:` 仍是原记号；`\|\|` 与 `\|=` 仍优先于单 `\|`。现语法不存在合法的相邻双冒号，取最长匹配不与既有写法冲突 |
| 双仓同判 | 宿主与自举对同一源码的接受/拒绝、诊断严重度与文案同判；生成物（诊断表、消息资源、`stdlib.pini` 副本、tree-sitter parser）与源码同轮更新，不手改生成物 |
| 规范口径 | 权威规范只写最终新语法，不写过渡期与实现状态；本计划承载警告期、报错期、清理期的排期与过渡措施 |
| 过渡退场 | 警告期：旧 `\|` 写法继续可编译，每处出 warning；报错期：旧 `\|` 写法拒绝并给定向报错；清理期：移除过渡识别分支、临时诊断键与仅服务于过渡的测试，旧写法落回普通解析错误 |

## 三、修改前后片段示例

以下按语法面给出改前与改后片段；标注「不变」的片段前后完全相同。

### 1. 顶层自由函数

改前：

```
距离|func(a: 点, b: 点,) -> F64:
    let dx = a.x - b.x
    let dy = a.y - b.y
    return sqrt(dx * dx + dy * dy)

处理|func() => ():
    return

写入内存|unsafe(目标: *I8, 数据: [I32],) -> ():
    return

核对|test() -> ():
    return

main|func() -> ():
    return
```

改后（仅修饰分隔符改 `::`，行尾 `:` 与缩进体写法不变）：

```
距离::func(a: 点, b: 点,) -> F64:
    let dx = a.x - b.x
    let dy = a.y - b.y
    return sqrt(dx * dx + dy * dy)

处理::func() => ():
    return

写入内存::unsafe(目标: *I8, 数据: [I32],) -> ():
    return

核对::test() -> ():
    return

main::func() -> ():
    return
```

### 2. 类型块、实现块、成员与特征签名

改前：

```
[点|struct]
x: I32 = 0
y: I32 = 0

[计数器|object]
数值: I32 = 0

[颜色]
红|case: U8 = 1
绿: U8 = 2
蓝: U8 = 4

[可比较|trait]
比较|self(其他: own,) -> I32

[配置|given]
阈值: I32 = 0

[当前文件|import]
别名 = "路径"

[当前文件|export]
对外名|c = 原符号
公开名|pini = 原符号

[libc|foreign]
printf|varargs: (String,) -> (I32,)
EOF|macro: I32

[[点|struct]]
距离|self() -> F64:
    return 0.0

[[形状<T>|impl 可比较, T: 可比较]]
比较|self(其他: 形状,) -> I32:
    return 0

<<可比较>>
比较|self(其他: own,) -> I32:
    return 0
```

改后：

```
[点::struct]
x: I32 = 0
y: I32 = 0

[计数器::object]
数值: I32 = 0

[颜色]
红::case: U8 = 1
绿: U8 = 2
蓝: U8 = 4

[可比较::trait]
比较::self(其他: own,) -> I32

[配置::given]
阈值: I32 = 0

[当前文件::import]
别名 = "路径"

[当前文件::export]
对外名::c = 原符号
公开名::pini = 原符号

[libc::foreign]
printf::varargs: (String,) -> (I32,)
EOF::macro: I32

[[点::struct]]
距离::self() -> F64:
    return 0.0

[[形状<T>::impl 可比较, T: 可比较]]
比较::self(其他: 形状,) -> I32:
    return 0

<<可比较>>
比较::self(其他: own,) -> I32:
    return 0
```

注意 `[颜色]` 缺省枚举糖形、`(点)` / `{计数器}` / `<可比较>` / `((点))` / `<<可比较>>` 等括号糖形不含 `|`，写法不变；`实现: 可比较` 行、字段冒号与常量枚举用例的 `名: 类型 = 值` 不变。

### 3. 闭包（不变）

闭包按关键字规则保留行尾 `:`，含单行体：

```
let 加倍 = func (n: I32,) -> I32:
    return n * 2

let 立即 = func (n: I32,) -> (I32,): return n + 1

let 异步取 = func (n: I32,) => I32:
    return n
```

### 4. 控制流与关键字块（不变）

`if` / `elif` / `else` / `while` / `step` / `for` / `match` / `case` / `try ... else` / `defer` / `unroll` 仍以行尾 `:` 开块：

```
if 条件:
    处理()
elif 另一条件:
    处理()
else:
    处理()

while 条件:
    处理()
step:
    步进()

match 值:
    case .有(内容):
        处理(内容)
    case _:
        pass

try 操作() else 错误:
    return

defer:
    释放()

unroll (项,) in 表:
    处理(项)
```

### 5. 控制流标签

改前：

```
main|func() -> ():
    outer|while 条件:
        inner|for (项,) in 列表:
            if 项 == 0:
                break outer
            else:
                continue inner
    guard|if 条件:
        break guard
    return
```

改后：

```
main::func() -> ():
    outer::while 条件:
        inner::for (项,) in 列表:
            if 项 == 0:
                break outer
            else:
                continue inner
    guard::if 条件:
        break guard
    return
```

`break 标签` / `continue 标签` 写法不变；标签仍只落在 `if` / `while` / `for` 上。

### 6. 运算符边界（不变）

按位或、按位或赋值与逻辑或保持单/双 `|` 写法：

```
let 位或 = a | b
a |= b
let 逻辑或 = c || d
```

### 7. 旧写法在过渡阶段的表现

以 `main|func() -> ():` 为例：

- 警告期：仍可编译运行，但该行产出 warning，文案指出旧写法与替换写法 `main::func() -> ():`，并提示后续会报错；`pini fmt` 输出新写法；
- 报错期：该行直接报错并给同一迁移提示，`check` / `run` / `build` / `fmt` 均拒绝；
- 清理期：临时识别与提示移除后，该行按普通语法错误被拒绝，不再输出专门迁移文案。

## 四、修改预案

### 1. 语言面与规范（pini-swift/docs/spec/pini-reference.md）

- **§2.6 关键字**：说明块头关键字修饰位改在 `::` 之后，`struct` / `object` / `enum` / `trait` / `given` / `impl` 与 `import` / `export` / `foreign` 的放行规则不变。
- **§2.7 运算符与定界符**：定界符表加入 `::`；多重角色表的 `\|` 行只保留「按位或」，删除声明修饰分隔符、标签分隔符、联合类型分隔符三项；`:` 行维持现有说明。
- **§2.9 行首消歧**：通用块头示例全部改成 `[名称::关键字]` / `[[名称::关键字]]`，等价表按新写法重列，消歧锚点段改为按 `::` 后关键字定型。
- **§4.1–§4.11 声明**：类型块头表、实现块头表、给定/导入/导出/外部块、成员方法与特征签名示例全部改 `::`；§4.8 修饰符表 `::self` / `::own` / `::test` / `::unsafe`，函数签名行尾 `:` 规则保持不变；§4.7 的通用实现块头与特征遵循示例改 `[[盒<T>::impl 可比较+可描述, T: 可比较]]`。
- **§5.9 函数字面量**：闭包 `func (...) -> I32:` 与 `func (...) => I32:` 的冒号规则不动。
- **§6.3 控制流**：标签语法改为 `标签::控制流关键字`，示例改 `outer::while` / `inner::while` / `outer::if`；定向规则表不变；`break 标签` / `continue 标签` 不变。
- **§9.2、§9.4、§9.7**：标题与示例改 `::unsafe 函数`、`[libc::foreign]`、`printf::varargs`、`EOF::macro`、`名称::readonly`、`对外名::c`、`公开名::pini`；`\\|macro` / `\\|varargs` 文案同步；`build.pini` 示例的 `[cstr::given]` 同步；`|c` 条目约束不变。
- **§13.1 词法文法**：`DELIMITER` 增加 `'::'`；词法说明补最长匹配次序：`\|\|`、`\|=`、`::` 优先于单 `\|` 与单 `:`。
- **§13.2 语法文法**：
  - `import-decl` / `export-decl` / `struct-decl` / `object-decl` / `enum-decl` / `given-decl` / `trait-decl` / `impl-decl` / `foreign-decl` 的 `'\|'` 全改 `'::'`；
  - `export-item ::= IDENT [ '::' ('c' \| 'pini') ] '=' IDENT`；
  - `enum-case ::= IDENT ['::' 'case'] ...`；`foreign-symbol ::= IDENT { '::' ('readonly' \| 'macro' \| 'varargs') } ':' type-annotation`；
  - `modifier ::= 'func' \| 'self' \| 'own' \| 'test' \| 'unsafe' \| 'foreign'`；`bare-func-decl ::= IDENT ['::' modifier] ['<' generic-params '>'] func-signature`；`method-decl ::= IDENT ['::' ('self' \| 'own')] func-signature`；`trait-method ::= IDENT ['::' ('self' \| 'own')] func-signature`；
  - `func-signature` 与 `func-literal` 的 `':' func-body` 保持原样；`control-block` 保留 `':'`；
  - `if-stmt` / `while-stmt` / `for-stmt` 的 `[IDENT '\|']` 改 `[IDENT '::']`。
- **§13.4 消歧规则**：3.6 裸函数判定按 `IDENT '::' modifier` 与既有签名/冒号规则；3.13 标签消歧改「语句位置 `IDENT '::'` 后跟控制流关键字」；3.14 实现块成员改 `::self` / `::own`；3.19 通用实现块头改 `[[名::impl]]` 等；补一条 `::` 与 `:` 的最长匹配说明。
- **不动项**：行尾 `:` 的全部规则、括号糖形（`(名称)` / `{名称}` / `<名称>` / `((名称))` / `{{名称}}` / `<<名称>>` / `[[名称]]`）及其与通用形的等价关系、§11.4 诊断码登记规则、`TODO(中文关键字)`、其它语言语义条文不改；`docs/spec/pini-glossary.toml` 只有在术语定义引用旧写法时同步。

### 2. 宿主实现（pini-swift）

| 面 | 改动 |
|---|---|
| Token 与词法 | `Token.swift` 增加 `.doubleColon` 记号（含位置、文本、描述）；`Lexer.swift` 在 `:` 分支前瞻下一字符，`::` 归 `.doubleColon`，单 `:` 维持 `.colon`；`\|\|`、`\|=`、`\|` 分支不动；词法单测补 `::`、`: :`、`:::` 边界 |
| 解析器 | `Parser.swift` 把语法位 `.pipe` 判定切到 `.doubleColon`：裸函数修饰、类型块通用头、实现块通用头、方法/特征签名修饰、导出条目目标、foreign 标志、枚举 `::case`、标签；表达式位保留 `.pipe`（按位或、`\|=` 归赋值解析）；泛型参数约束处对 `.pipe` 的报错保留但文案改指 `::` 不用作约束；更新 `isBareFunctionDeclStart`、`isFreeFunctionDeclStart`、`isSelfMethodStart`、`isBareFunctionWithBodyStart` 的前瞻中 `.pipe` 判定；`isMethodLine` 类判定同步 |
| 冒号与函数体 | 不改冒号规则：`sawColon` 校验、`E2-005_r01/r02`、具名函数体由行尾 `:` 开缩进块、闭包 `parseFuncLiteral` 强制 `expect(.colon)`、具名函数单行体不支持，全部保持现状 |
| 标签 | `parseStatement` 识别 `IDENT '::' (if\|while\|for)`，`::` 后非控制流关键字按错误处理；缺名诊断改为行首 `::` 后跟控制流关键字；常驻解析器的标签字段不变 |
| 过渡警告通道 | 警告期与报错期需要解析层能出 warning：`ParseResult` 暂增过渡警告列（或在过渡期内统一包装诊断），`FrontEnd` 的 `Outcome`、`PiniCLI` 的 `emit*Warnings`、`PiniHost/LSP/DiagnosticPublisher`、工作区装载与测试执行器按同一口径输出；过渡警告带 `temp` 前缀的键/标识，不混入词法警告类型；清理期整列移除 |
| 打印与格式化 | `Printer.swift` 把全部语法位输出改 `::`：`labelPrefix` 输出 `名::`；`funcSignature` 修饰符前缀 `::`；导入/导出/类型块/实现块/foreign 符号头改 `::`；`write(funcDecl:)` 继续在带体函数签名行补 `:`；`funcLiteral` 与控制流输出保持冒号；`pini fmt` 读到旧 `\|` 写法时在警告期/报错期按过渡口径处理，输出始终为新写法 |
| 诊断资源与文案 | `Diagnostics.{zh,en}.toml` 全量更新含旧 `\|` 写法的文案与占位符；`E2-005_r01/r02` 冒号提示保持不变；`E2-007_r25` 标志枚举改 `::`；`E2-008_r01` 改 `::` 提示；警告期新增临时警告文案键与报错期定向错误文案键，均用 `temp` 前缀并两语言同步登记；清理期删除临时键 |
| 测试与语料 | 单测覆盖新 `::` 语法各类位与标签；新增旧 `\|` 写法矩阵（警告期 warning 不阻断、报错期 error 阻断）；保留函数头尾冒号的既有测试并补确认用例；更新 `FormatterLayoutTests`、解析/打印/诊断语言测试；用脚本迁移 `examples/`、`Tests` 内嵌源码与 `Resources/stdlib.pini`，迁移后人工抽检 |

### 3. 自举实现（pini-bootstrap）

| 面 | 改动 |
|---|---|
| 记号与词法 | `token.pini` 新增 `doubleColon` 记号种类与文本/名称映射，注释把 `opBitOr` 的声明分隔角色移出；`lexer.pini` 按最长匹配产出 `::`；`keywords.pini` 不改（`::` 不是关键字）；词法/记号测试补计数与边界 |
| 解析器 | `parser.pini` 把 `opBitOr` 的声明/标签用途切到 `doubleColon`，按位或优先级与赋值解析保持在 `opBitOr`；覆盖 `parseTopLevel` 的自由函数分支、特性体、块头、实现块头、特征签名、方法行判定、`parseMethodLines`、`parseFunctionDecl` 修饰位、导出目标、foreign 标志、枚举用例、标签、`isMethodLine` 等待；函数体冒号、闭包冒号与无体签名规则保持不变 |
| 打印器 | `printer.pini` 把全部语法位输出改 `::`；具名函数、闭包与控制流的冒号输出保持现状；签名序列化与 `SIG\|...` 字符串格式只随语法位调整，不误改输出分隔符 |
| 解析警告与诊断 | `ParseResult.warnings` 现只装 `LexWarning`：过渡警告另设独立列（或改为按 `Diagnostic.severity = severityWarning` 走诊断列），确保 `check` / `run` / `test` / `build` 下游按严重度分流、warning 不阻断；过渡文案进 `tools/data/diagnostics-messages.tsv`，跑 `gen-diagnostics-messages.py` 生成 `messages.pini`；错误码表若新增正式码，跑 `gen-diagnostics-table.py` 并两仓同轮 |
| 语料迁移 | `stdlib/`、`packages/`、`lsp/`、`fixtures/`、`tests/conformance/` 下 `.pini` 迁移；迁移只改语法位 `\|` → `::`，不碰字符串字面量、注释、冒号与位或表达式；`packages/syntax/tests` 与各包断言里的内嵌源码字符串逐条同步 |
| 构建与自举 | 宿主双收落地并合并后更新 `seed/pin.toml` 的 `rev`；用新种子构建自举，按 `tools/selfhost.sh` 跑首代→次代→三代验证；升级种子不得早于宿主能同时接受新旧写法的提交；清理期同步移除仅过渡使用的字段/诊断 |
| 门禁 | `tools/test.sh`、`tools/conformance.py`、`tools/parity.py`、`tools/fmt-gate.py`、`tools/diagnostics-cjk-scan.py`、`tools/selfhost.sh` 与注释门禁 |

### 4. 编辑器与工具消费方

- **tree-sitter-pini**：`grammar.js` 增加 `'::'` 记号，替换 `import_block` / `export_block` / `export_entry` / `foreign_block` / `foreign_symbol` / `given_block` / 四类类型声明 / `impl_block` / `variant_declaration` / `function_declaration` / `method_declaration` / `labelled_statement` 的 `'|'`；`function_declaration` 与 `method_declaration` 的冒号与块规则保持不变；重生成 `src/grammar.json`、`src/parser.c`、`src/node-types.json` 与测试语料；`queries/highlights.scm` 按需补 `::` 与标签捕获。
- **pini.nvim**：`queries/pini/highlights.scm` 保留位或 `|` 高亮并按需补 `::`；`indents.scm` 与冒号缩进逻辑不改（函数头仍以 `:` 开块）；`tests/fixtures/sample.pini`、`lua/pini/health.lua` 与 smoke 脚本中的内嵌源码改新写法。
- **zed-pini**：同步内置 `grammars/pini` 的 grammar 与查询、重编 `pini.wasm`；`languages/pini/config.toml` 的 `increase_indent_pattern = ":\\s*$"` 保持不变；`tests/fixtures/demo-workspace` 与 `scripts/check_grammar.py` / `check.sh` 同步。
- **一致性**：`tree-sitter-pini`、`zed-pini/grammars/pini` 与 nvim 使用的解析器保持同一版 grammar，避免编辑器解析结果分叉。

### 5. 旧写法三阶段过渡

三阶段共用同一组 `temp` 前缀过渡诊断键与识别分支；阶段推进只改触发行为与清理范围，不重新设计语法。

**警告期**

- 行为：新写法为主；旧写法（旧 `|` 声明位与旧标签 `标签\|while`）继续解析并产同形 AST，但每处旧写法各出一条 warning，不合并、不阻断 `check` / `run` / `test` / `build` / `fmt`，退出码不变；文案同时给出旧片段、替换写法（如 `名|func` → `名::func`、`[点|struct]` → `[点::struct]`、`outer|while` → `outer::while`）与「后续版本将报错」。
- 展示：CLI 在每个入口输出警告并汇总本次条数；LSP 以 warning 诊断发布；`pini fmt` 输入旧写法照常输出新写法，帮助就地迁移。
- 实现：宿主与自举解析器在语法位同时接受 `.doubleColon` / `.pipe`（仅限制在过渡分支，且只对合法旧位置生效）；新增的解析警告通道只服务本阶段与下一阶段；临时文案键以 `temp` 前缀登记，不占正式错误码段。
- 出口条件（转报错期）：规范定稿并合入；宿主新语法、打印器、格式化、诊断与测试全绿；自举同口径落地，`stdlib/`、`packages/`、`lsp/`、`fixtures/`、`tests/conformance/` 全部迁到新写法；`seed/pin.toml` 钉到新宿主并完成首代→次代自洽；三个编辑器消费方同步；全量门禁通过。

**报错期**

- 行为：旧写法不再产出 AST，遇到即按语法错误拒绝并给定向报错，文案指出旧写法、正确新写法与对应语法位；退出码非零；`check` / `run` / `test` / `build` / `fmt` 全部拒绝旧写法。
- 实现：警告分支从「接受并继续」切为「立即报定向错误」；保留旧写法的位置识别仅用于生成定向文案；新增旧写法必须报错的负例矩阵；正式语料与负例中不再有可编译的旧写法。
- 出口条件（转清理期）：全仓 `.pini`、示例、fixtures、生成模板、编辑器样例与文档示例均无旧写法；只保留用于验证报错的少量负例；负例外无任何依赖旧写法的构建或测试路径。

**清理期**

- 行为：移除旧的过渡识别与报错分支后，旧写法不再被特殊识别，按新语法自然落入普通解析错误；不再输出专门的迁移文案。
- 实现：删除宿主与自举解析器的旧写法接受/定向报错分支、`temp` 前缀警告与错误文案键、临时解析警告通道（若只为本次新增）、仅断言迁移文案的测试、诊断 tsv 与生成物中的临时条目；负例改为断言普通解析错误；若曾登记正式错误码，按 §11.4 保留码位不复用、只移除活跃路径。
- 出口条件：源码与资源中检索不到 `temp` 过渡键或旧写法分支；全量门禁与自举自洽通过；本计划归档到 `docs/plans/archive/`。

## 五、批次与状态

| 批次 | 内容 | 状态 |
|---|---|---|
| 规范定稿 | 改 `docs/spec/pini-reference.md` §2.6–§2.9、§4、§5.9、§6.3、§9、§13；钉 `::` 新写法，删除 `\|` 的声明/标签/联合类型角色表述；冒号规则全部保持现状 | 已完成 |
| 宿主双收 | `Token`/`Lexer` 增 `::`；`Parser` 切语法位与标签、冒号规则不变；过渡解析警告通道；`Printer` 输出新写法且保留冒号；诊断资源与文案；单元与示例同步 | 已完成 |
| 自举双收 | `token`/`lexer`/`parser`/`printer` 对齐；过渡警告与诊断模板；`stdlib`、`packages`、`lsp`、`fixtures`、conformance 迁移 | 已完成 |
| 编辑器同步 | `tree-sitter-pini` grammar 重生成；`pini.nvim` 查询与样例；`zed-pini` 内置 grammar、wasm 与夹具 | 已完成 |
| 语料收口 | 两仓全部 `.pini` 与测试内嵌源码迁移；更新 `seed/pin.toml`；`tools/selfhost.sh` 验首代→次代→三代；全量门禁通过，警告期收口 | 已完成 |
| 报错期切换 | 旧写法从 warning 切 error 并给定向迁移文案；补负例矩阵；全仓旧写法清零 | 已完成 |
| 清理期收尾 | 移除过渡分支、`temp` 文案键、临时警告通道与迁移测试；负例改断言普通解析错误；归档计划 | 已完成 |

## 六、验证与门禁

- `pini-swift`：`swift test`；docs 改动跑 `tools/check-doc-links.sh`；格式化用例覆盖所有 `::` 声明位与标签，确认函数头、闭包与控制流的行尾 `:` 与缩进体输出不变。
- `pini-bootstrap`：`tools/test.sh`、`tools/conformance.py`、`tools/parity.py`、`tools/fmt-gate.py`、`tools/diagnostics-cjk-scan.py`、`tools/selfhost.sh`；诊断表与消息生成物由脚本重生成，禁止手改。
- 编辑器：`tree-sitter-pini` 的 grammar 测试与重生成检查；`pini.nvim` 的 smoke/高亮/缩进测试；`zed-pini` 的 `scripts/check_grammar.py` / `check.sh` 与 fixture 解析。
- 验收矩阵必含：九类 `::` 声明/条目/标签写法；位或 `a \| b`、`\|=`、`\|\|` 行为不变；具名函数体尾 `:` 仍必需；闭包带冒号可解析（含单行体）；`if`/`while`/`for`/`match`/`try ... else err:`/`defer:`/`unroll ...:` 冒号仍必需；警告期旧 `\|` 写法 warning 且可运行、报错期旧 `\|` 写法 error 且阻断、清理期旧 `\|` 写法报普通解析错误；两仓同判与中英文诊断一致。
