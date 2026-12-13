# Pini 错误处理面计划

错误面已定形：**不恢复**，不做错误集，`Error` 是内置特征；panic 终止**进程**，不跑 `defer`，也不跑
`deinit`。可预期失败走 `Result`。本件是实施计划：裁定在前，终态行为、终态目录与实施要点在后。

## 已裁

| 项 | 裁定 |
|---|---|
| 恢复 | 不做。不提供 recover 块、recover 函数，或任何「panic 之后继续执行」的构造 |
| panic 语义 | 意料之外。终止进程，此后状态无定义，不得继续使用 |
| 终止粒度 | **进程**。理由：无法保证 panic 必定发生在任务体内，任务粒度接不住同步代码那一半 |
| panic 路径 | 不执行任何用户代码：`defer` 与 `deinit` 都不跑，ARC 释放也不跑 |
| panic 后的清理 | 不做。进程内资源由 OS 回收，进程外资源靠事务语义、幂等与外部 supervisor |
| `defer` 的位置 | 体里禁止 `return`；`break` / `continue` 同样禁止。延迟体不得改变出口 |
| 返回值的求值 | 先算返回值，再跑 `defer`，最后返回。`defer` 里改局部量不影响已算好的返回值 |
| `assert` | 带条件的 `panic`：条件不成立即终止，带断言消息。它是**不变量声明**，不是错误处理 |
| `unreachable` | **总是 trap**，不做「ReleaseFast 下是 UB」那一档。行为可预测优先于优化 |
| 错误集 | 不做。`Result<T, E>` 的 `E` 保持单一具体类型 |
| 错误值表示 | 标准库声明的名义枚举；值是指针，指向名义箱：头四格 + 标签 + 消息载荷，箱里没有码格 |
| 结果错误槽 | 第三槽的类型就是 `E` 的 IR 类型。错误类型都是名义类型，故实为指针；宽度随 `E` 走 |
| C 码 | 不进箱。导出桩按静态错误类型与标签算：`ErrorValue` 普通 1、取消 2，其余按错误集码表 |
| `errdefer` | 不做。失败是显式 `return .err(...)`，回滚写在 return 前；panic 路径不跑任何延迟体，它比 `defer` 多的只是糖 |
| `Error` | 内置特征，要求实现 `message() -> (String,)`；具体错误值由 Pini 标准库的 `ErrorValue` 实现，编译器不再内置带字段的错误类型。准入先看声明行、再查方法集 |
| 特征满足 | **显式**：类型声明写 `实现: Error`，走 `verifyTraitConformance`。不做「有 `message()` 就自动满足」 |
| 测试面 | `pini test` 驱动器为每个用例套一个**工具帧**（带标记的陷阱帧）：越界登记失败、跳到下一个用例。这是工具行为，不进语言语义 |
| 示例 | 本件不自造语法示例。示例以参考文档与 `examples/` 为准 |

显式满足的理由：「鸭子」在 Pini 里落在结构等价（类型等价看字段），不在 trait 满足。Go 的 `error`
靠接口的运行时擦除做到隐式，Pini 没有那一层；把「有 `message()` 就当错误」搬过来，会让恰好有
同名方法的业务类型被误判，也与其余 trait 的显式模型不一致。

### 名字分工

`Error` 只作特征，不再有同名内建类型；`实现: Error` 读特征表，`Result<T, E>` 的 `E` 写具体类型。
`Result<T, Error>` 与 `Error("msg")` 不再成立。

具体错误值由 Pini 标准库的 `ErrorValue` 实现，是个只有两个用例的枚举：`normal(String)` 与
`cancelled(String)`。`message()` 读消息，`isCancel(e)` 读用例；`MessageError()` 与 `CancelError()`
是构造入口，不另立类型。`^T` 的默认 `E` 取 `ErrorValue`。

`ErrorValue` 是公开类型，`Result<T, ErrorValue>` 可直接写；`^T` 是它的简写，两者同型。

## 不承诺恢复的理由

恢复的承诺兑现不了。panic 只在一种情况下触发：某个不变量已经被破坏。此时栈上的状态可能半改 ——
字段写了前一半、锁拿了没放、索引越过了容器尾。在这些前提上继续执行，语言无法保证任何结果；
「恢复成功」只是把崩溃推迟到下一次访问。

恢复还会改变写法。只要一个函数可能被某个 recover 域包住，它的每个调用点都要考虑「崩了怎么办」；
防御性样板会从边界向内扩散，最后每个入口都挂一层捕获。这不是使用不当，是构造本身的激励方向。

于是「不恢复」写成承诺而不是省略：**panic 之后的状态无定义**。这条同时挡住将来以「只是接一下」
为名的补丁。

同一条理由适用于清理。跑 `defer` 就是在无定义的状态上执行用户代码：延迟体可能读半改的字段、
再拿一次已经拿着的锁、再分配一次内存。语言若只承诺「延迟体会被调用」而不管它看到什么，等于
把风险转给规约，而规约拦不住写错的人。崩溃路径上不执行用户代码，panic 语义回到一句可讲清的话。

## 现况

### 错误值

| 项 | 现状 |
|---|---|
| 类型声明 | `ErrorValue` 由标准库声明为 `normal(String)` / `cancelled(String)` 两用例的枚举；`^T` 与 `Result<T, ErrorValue>` 同型 |
| 值表示 | 仍是运行时段私有的 `_PiniErrorBox`（消息、取消标志、码），与声明的枚举布局不一致 |
| 结果槽 | 第三槽仍是擦除的 `i64`；`Result` 的 IR 类型只记 ok 实参，错误实参不进类型 |
| 构造 | `MessageError` / `CancelError` 是编译器内建调用，落 `pini_error_create` / `pini_cancel_error_create` |
| 读取 | `e.message()` 落 `pini_error_message`，`isCancel(e)` 落 `pini_error_is_cancel`；两者都按错误对象解 |
| 枚举错误 | 宿主经 `pini_error_from_enum` 转成错误对象，关联值不进制，消息填类型名，码按 tag 与码表算；自举没有这条路径，`emitResultConstruct` 对所有 `ptr` 载荷一律调 `pini_error_create` |
| C 码 | 存在错误对象里，导出桩调 `pini_error_code(i64)` 取 |
| 检查 | 自举的 `err` 只查实参个数：载荷类型不对位，写全 `Result<T, E>` 时 `E` 也不参与比对；`try` 的 err 半写死 `ErrorValue`；宿主按 `E` 校验 |

槽与声明的枚举不同型：对错误值直接 `match` 在降载期报「裸值匹配的绑定」；用例构造在检查期能过，
降载期同样没有可用路径。经 `Result` 的正常路径不受影响：`err(...)` 的绑定、`isCancel`、`message()`
都走旧错误对象。

### panic

| 项 | 现状 |
|---|---|
| 语言面 | 无签名、无内建表条目。正文只在运行期陷阱那一句里出现「显式 `panic`」 |
| 触发源 | 运行期陷阱（除零、越界、`match` 未穷尽）与 `assert` |
| 接住点 | 解释通道按用例套帧：测试模式登记失败、`halted` 停掉本用例。发射通道只有**异步任务壳**在测试降载里经 `pini_trap_run` 落 `setjmp`；测试驱动器直接调用例，没有逐用例帧。生产构建不生成帧 |
| 其余位置 | 没有帧。`pini_trap_raise` 答 0，`pini_panic` 走 abort 或 exit |
| 展开 | 无。长跳不经过中间帧，`defer` 体与局部值释放都不执行 |
| 清理发射 | 两条通道都在出口内联：解释器的 `defers` 是发射期栈，`runDefers` 把块体就地展开；LLVM 的 `pendingCleanup` 同在出口与 `return` 前展开 |
| 测试面 | `assert` 在测试降载里登记失败并中止本测试；同步用例里的陷阱没有帧，会走 `pini_panic` 终止进程。生产构建里任何陷阱都终止进程 |

## 与终态的差距

七条：五条实现面，一条检查面，一条规范面。

- **结果实参对位**：自举的 `err` 只查元数，载荷与 `E` 不对位；`Result<T, E>` 的 `E` 也不参与实参比对。
  先补这一条：载荷必须可赋给 `E`。
- **形态切换**：`Result` 第三槽按 `E` 出类型，`ErrorValue` 按名义枚举映射，错误对象换枚举箱。
  与「码出箱」同批：箱子去掉码格后，码没有别的载体。
- **读取与构造退标准库**：`message()` / `isCancel()` / `MessageError()` / `CancelError()` 写成
  `stdlib` 的普通 Pini；编译器内建表与两后端的专属路径退场。
- **份额**：错误槽进资源规则；运行时段自产的箱同样计数。
- **panic 语言面**：补 `panic(消息)` 与 `unreachable` 两个构造，以及 `assert` 到条件 `panic` 的脱糖关系。
  脱糖之前先把逐用例工具帧落进发射通道的测试驱动器：没有帧，测试里第一个失败断言会终止进程。
- **除零口径**：解释通道的整数除零仍记 `E5-004`、按任务失败上浮，没走陷阱终止；发射通道已按陷阱处理。
- **规范口径**：`ir-contract` 的擦除口径与 `runtime-abi` 的错误字、陷阱两节随形态切换订正，
  符号清单与计数同批改；`pini-reference` 的 §2.6 / §13.1 关键字表补 `unreachable`，
  §3.9 的「内建错误值」与 `TODO(err 载荷还型)`、§8.4 的 `TODO(错误面)`、§11.4 的 `E4-001` 行同批收口。

## 终态行为

| 面 | 行为 |
|---|---|
| 语言内（同步、任务、`main`） | panic → 诊断与位置 → 进程终止。不跑 `defer`，任务不例外 |
| `\|c` 导出桩 | 同语言内：进程终止，不跑 `defer`。C 调用方要隔离就自己起子进程 |
| `pini test` 驱动器 | 每个用例套一个工具帧：`assert` 与越界都登记失败，跳到下一个用例 |

`pini test` 的工具帧是唯一接住点，只存在于测试降载；生产构建里任何陷阱都终止进程。

`Result<T, E>` 的第三槽存 `E` 本身，不再擦成一个机器字。`E` 是枚举或名义类型时（错误值都属于
这一类），槽里是箱指针；`Result<T, I32>` 这类普通和类型按 `E` 的实际映射出槽。对错误值可以直接
`match`，用例构造与载荷读取与其余枚举同规。

`ErrorValue` 的值是标准库声明的名义枚举：`normal(String)` 与 `cancelled(String)`。`message()` 与
`isCancel(e)` 都在标准库里用 `match` 写，不经编译器内建。运行时段自产的错误（取消、超时、聚合）
也造同一个枚举箱，标签按取消态取。

C 面只看导出边界：导出桩按静态错误类型算码，`ErrorValue` 普通 1、取消 2，其余按错误集码表；
错误值本身不带码。

`^T` 展开为 `Result<T, ErrorValue>`；`MessageError()` 与 `CancelError()` 都产出 `ErrorValue`，取消态由
`isCancel` 判。`Error` 只出现在约束位与 `实现:` 行，不出现在类型位。

`panic` 路径不执行任何用户代码，`defer` 与 `deinit` 同档。进程即将终止，内存由 OS 回收；延迟体
与 `deinit` 里若有进程外副作用，那是设计问题 —— 崩溃路径不该承担资源收尾，规范已有「信任开发者
不在析构中做长耗时操作」这一条，与此同源。

## `defer` 规则

`defer` 只在正常退出路径执行：`return`、`break`、`continue`、块结束，以及 `try-else` 的 err 分支。
同一作用域内按登记逆序执行，与局部值释放共用一条清理栈 —— 次序就是规范 §6.5 那一条，本件不另立。

panic 路径不执行 `defer`，也不执行 `deinit`。延迟体可能读半改的字段、再拿一次已经拿着的锁、
再分配一次内存；既然状态无定义，就不在它上面跑用户代码。进程内资源由 OS 回收，进程外的资源
（临时文件、事务、分布式锁）靠事务语义、幂等与外部 supervisor 收尾，不靠崩溃时的清理代码。

`defer` 体不得 `return` / `break` / `continue`：延迟体在出口之后运行，改变出口会让每个带清理的
函数有多条难以追踪的退出路径。检查期拒绝。

返回值先求值：末句表达式在 `defer` 之前算好，`defer` 改局部量不影响返回值。这条属于正常退出，
与 panic 路径无关。

## 终态目录

错误面不新开包：特征与码表归 `semantics`，节点归 `ir`，发射归 `backend-llvm`，解释归 `backend-eval`，
测试装配归 `driver`，符号面归 `runtime-api`，诊断归 `diagnostics`。终态指 `pini-bootstrap`（默认
`pini`）；`pini-swift` 是首代种子，同一份判据先行落，不另立规则。下表是必需件，按此建或改，
不自行增删文件名与职责。

| 包 | 文件 | 职责 |
|---|---|---|
| `stdlib` | `src/api/error.pini` | **Pini 内的错误实现**：`ErrorValue` 枚举（`normal` / `cancelled`，各带消息），实现 `Error`；`message()` 读载荷，`isCancel(e)` 读用例，`MessageError()` / `CancelError()` 是构造入口 |
| `semantics` | `src/api/expr_infer.pini` | `err` 的载荷按期望 `E` 定型；`ok` 的 `E` 由期望补 |
| `semantics` | `src/api/expr_check.pini` | 载荷对 `E` 的可赋值判据 |
| `ir` | `src/api/type_map.pini` | 结果两个实参都进类型；错误值按名义枚举映射，不按名擦除 |
| `ir` | `src/api/cface.pini` | 导出项的错误码基址、标签位与码表 |
| `syntax` | `src/api/token.pini` | `unreachable` 的记号类别与拼写 |
| `syntax` | `src/api/keywords.pini` | `unreachable` 进关键字词表 |
| `syntax` | `src/api/parser.pini` | 语句解析：`unreachable` 与 `pass` 同形；`panic(消息)` 走普通调用，不加语法 |
| `syntax` | `src/api/printer.pini` | `unreachable` 的格式化往返 |
| `syntax` | `src/api/signature.pini` | `unreachable` 的结构指纹语句名 |
| `semantics` | `src/api/conformance.pini` | 新增：特征满足（声明行 + 方法集），错误准入与其余 `实现:` 判定共用 |
| `semantics` | `src/api/error_codes.pini` | 错误准入与 C 面码表；`错误` → `Error`，码 1/2 留给 `ErrorValue` 的普通/取消两态 |
| `semantics` | `src/api/export_surface.pini` | `\|c` 返回位 `Result` 的错误位判据 |
| `semantics` | `src/api/control.pini` | `defer` 出口限制（禁 `return` / `break` / `continue`） |
| `semantics` | `src/api/body.pini` | 终止路径：`panic` / `unreachable` 算出口，不报缺返回 |
| `semantics` | `src/api/builtins.pini` | `panic(消息)` 签名与 `Error` 特征的方法集；错误类型不在编译器内置 |
| `ir` | `src/api/stmt.pini` | `deferStmt`、`panicStmt`；`unreachable` 复用同一节点，无消息 |
| `backend-llvm` | `src/_internal/types.pini` | 结果第三槽按 `E` 的映射出拼写 |
| `backend-llvm` | `src/_internal/cface.pini` | 导出桩按静态错误类型取码 |
| `backend-llvm` | `src/_internal/bodies.pini` | 陷阱发射、返回值先求值、结果构造与读取 |
| `backend-llvm` | `src/_internal/task.pini` | 删任务壳陷阱帧 |
| `backend-llvm` | `src/_internal/testdriver.pini` | 工具帧与失败登记 |
| `backend-llvm` | `src/_internal/externs.pini` | 陷阱与枚举箱符号声明 |
| `backend-eval` | `src/_internal/dispatch.pini` | `evalDoPanic` 改为终止 |
| `backend-eval` | `src/api/run.pini` | 测试模式的工具帧 |
| `driver` | `src/api/test.pini` | 测试入口：选通道与清单，不实现帧 |
| `runtime-api` | `src/api/runtime.pini` | 陷阱与枚举箱构造、取码的符号面 |
| `diagnostics` | `src/_internal/codes.pini` | 新判据的码 |
| `diagnostics` | `src/_internal/text.pini` | 码的中英文案 |

`pini-swift` 的首代件另列，种子升版后只保留与自举同规的判定：`Sources/PiniSyntax`（词法与语句）、
`PiniSemantics/Type`（准入与 `ErrorValue` 解析）、`PiniIR`（陷阱节点、结果构造与错误槽类型）、
`PiniBackendLLVM/CodeGen/IREmitter.swift`（发射、导出桩与测试驱动器）、
`PiniBackendEmbedded/EmbeddedMinBackend.swift`（解释）、`PiniHost/Interpreter`（枚举值形态）、
`PiniRuntimeC/trap.c` 与 `PiniRuntime/PiniRuntime.swift`（终止、枚举箱与取码）。后两件是运行时段实现，
自举产物链接它，不随种子退役。

四条边界：

- `semantics` 的依赖面不新增 `ir` 或任何后端；`conformance.pini` 只读语法树与模块表。
- `ir` 只出节点：不判特征满足、不选陷阱策略。
- 两个后端互不依赖；终止在两条通道各一份实现：发射通道归运行时段（`PiniRuntimeC/trap.c`），
  解释通道归 `backend-eval` 的终止路径。同规不同实现，判据逐例同结论。
- 工具帧只在 `driver` 与测试驱动器装配；生产构建的生成路径上不出现。

不设 `packages/errors`：错误值、码表与检查各有现成归属，另立总包会把特征表与运行时段符号面
拉进同一条依赖边，包边界反而糊掉。

## 实施顺序

七批，按依赖排。前四批先在宿主落、再在自举落：宿主 `swift test` 是秒级反馈，自举要过种子构建；
判据同一份，先在宿主证成，再在自举复现。panic 构造与除零收口两批与迁移无依赖，顺序可换；
全量验收收尾。

**结果实参对位**：自举 `expr_infer.pini` 的 `err` 取期望 `Result` 的错误实参，载荷按它定型；
`expr_check.pini` 补可赋值判据。既有 `err(裸串)` 的用例按新口径改，`Result<I32, I32>` 保留作
普通和类型的回归。依赖：无。验收：载荷与 `E` 不符报 `E4-001`；`ok` 仍由期望补 `E`；两仓同结论。

**形态切换**：`Result` 第三槽按 `E` 出类型（IR 两个实参都留），`ErrorValue` 按名义枚举映射，
错误对象换名义箱，导出桩按静态类型取码。三件同一批，中途没有可运行的绿点：箱子去掉码格后
码没有别的载体，槽与箱也必须同时换。运行时段改了箱布局，先在 `pini-swift` 手工
`swift build -c release --disable-sandbox` 重建种子与运行时段库 —— `tools/seed.sh` 在
`PINI_SEED_ROOT` 指认检出且戳记相符时不重建，旧运行时会与新发射错位。
依赖：结果实参对位。验收：`match e` 可用、C 面码不回退、`pini_error_from_enum` 与
`pini_error_with_code` 零命中；`ErrorValue` 的 C 码按基址加标签算（普通 1、取消 2），
用户枚举按基址或标签与码表算。

**读取退标准库**：`message()`、`isCancel()`、`MessageError()`、`CancelError()` 写进 `stdlib`；
两仓撤内建表条目与后端专属路径。依赖：形态切换。验收：四个名字在内建表零命中，既有错误用例
逐例同结论。

**份额**：错误槽进资源规则 —— 构造时移交，覆盖与退帧释放；运行时段自产的箱同样计数。
依赖：读取退标准库。验收：循环造错不增长；任务取消、超时、聚合三处的箱归零。

**panic 构造**：先在发射通道的测试驱动器里按用例套帧 —— 同步用例的陷阱登记失败、跳下一个，
再落 `unreachable` 五件（与 `pass` 同形）、`panic(消息)` 进 `builtins.pini`；`assert` 脱糖成带消息的
条件 `panic`；`body.pini` 把两者算出口。`irPanicStmt` 已在 `ir/src/api/node.pini`，本批只确认
消息字段与 `unreachable` 复用。依赖：无；但工具帧必须先于 `assert` 脱糖。
验收：三者同源；测试里失败断言不终止进程；生产 panic 不跑 `defer` / `deinit`。

**除零收口**：两条解释通道的整数除零都改走陷阱出口 —— 测试模式登记本用例失败，生产模式终止进程；
自举 `backend-eval` 与宿主解释器同改；`陷阱吸收` 与 `等待失败` 两条既有用例按新口径改写。依赖：无。
验收：除零不再折进任务 `err`，测试降载里只登记失败。

**全量验收**：跑 `bash tools/build.sh`、`bash tools/test.sh <root> --skip 自解析`、
`bash tools/test-gate.sh`、`python3 tools/conformance.py`、`python3 tests/architecture/check-deps.py`；
单包用 `pini test-llvm <pkg>`。依赖：前六批全绿。收口时移除规范 TODO、订正原文，逐条判据指到用例。

## 实施要点

### 错误面

自举侧先落检查面与声明：

- `semantics/src/api/expr_infer.pini` 与 `expr_check.pini`：`err` 的 `E` 取期望，无期望取载荷类型；
  载荷必须可赋给 `E`。`ok` 的 `E` 由期望补。`resultType` 的单实参默认 `ErrorValue` 不变，另开
  双实参入口供 `err` 用。
- `semantics/src/api/conformance.pini`：特征准入收一步两检 —— 先看类型体的
  `实现:` 行是否声明 `Error`，再查该方法集是否满足 `message() -> (String,)`。没有声明的类型不进
  错误集，哪怕它恰好有同名方法。宿主侧同名判据是 `TypeChecker.verifyTraitConformance`。
- `error_codes.pini` 与 `export_surface.pini` 只调同一处。

**槽**：`Result<T, E>` 的 IR 类型保留两个实参；第三槽的拼写取 `E` 的映射类型。错误值（`ErrorValue`
与用户错误枚举）都是名义类型，故槽里是 `ptr`；`Result<T, I32>` 这类普通和类型槽是 `i32`。任务三槽的
错误位固定是 `ErrorValue`，按 `ptr` 收发；导出位的 `E` 由导出面限定为错误类型。

**箱**：`ErrorValue` 的值是名义箱 `{ i32 强计数, i32 弱计数, i32 类型标识, ptr 旁表, i32 标签, ptr 消息 }`，
标签 0 `normal`、1 `cancelled`，消息在偏移 32。运行时段自产的箱同布局，类型标识填 0 —— 枚举值没有
动态类型判定，这一格不被读。

**构造与读取**：`MessageError` / `CancelError` 在 `stdlib` 里写成 `.normal(...)` / `.cancelled(...)`；
`message()` 与 `isCancel(e)` 用 `match` 读用例。标准库内部用前导点，不依赖裸用例名。编译器不再为这
四个名字开内建表条目，两后端也不再有专属发射路径。`err` 的载荷直接入槽，不再装箱。

**码**：箱里没有码格。导出桩取第三槽的箱指针，按静态错误类型算码：`ErrorValue` 基址 1，标签即
普通/取消；用户错误类型按错误集码表与标签。导出项因此带上错误类型码基址、是否带标签与码表，
由 `export_surface.pini` 从 `error_codes.pini` 取，不另算一份。`pini_error_from_enum` 与
`pini_error_with_code` 退场，`pini_error_code` 改收箱指针与静态码表。

**运行时段**：取消、超时、`joinAll` 聚合三处不再造私有错误对象，改按枚举箱布局造 `ErrorValue`；
消息复制自持，取消态写标签 1。解释通道在同三处造枚举值，形态与发射通道一致。

**份额**：错误槽与其余聚合槽同规 —— 构造成 `err` 时移交，覆盖与退帧释放；运行时段造的箱以同一套
计数收发，不另开释放路径。

`^T` 的默认 `E` 取 `ErrorValue`。`^T` 依赖标准库：`--no-stdlib` 的构建不使用 `^T`、`MessageError`、
`isCancel`。编译器自身源码已满足这条，判据以零命中核。

### 终止

删任务壳的陷阱帧，`pini_panic` 直接走「诊断 + 退出」。不展开，不跑 `defer`，也不跑 `deinit`：
从陷阱点到进程终止之间没有用户代码。`panic`、`unreachable`、`assert` 三者同形，诊断取位置。

工具帧是唯一接住点：交回 `pini_trap_run` 的 `setjmp`，按登记的失败收场，不再终止进程。
`pini_trap_run` 本身不删，它退到工具面（测试驱动器）继续用，只是任务壳不再生成调用。
注意 工具帧只由 `pini test` 的降载生成，生产构建不生成。

落点按 **终态目录** 一表：自举 `backend-llvm/task.pini` 删壳、`bodies.pini` 只改陷阱发射；
解释通道 `backend-eval/dispatch.pini` 把 `evalDoPanic` 改为终止，`run.pini` 保测试工具帧；终止实现
归 `PiniRuntimeC/trap.c` 与 `PiniRuntime.swift`，`runtime-api/runtime.pini` 只登记符号。

### 规范同步

`ir-contract` 的 `result(ok:)` 行、节点 15、节点 58 与 `tryStmt` 行写的是「错误槽类型擦除 / 错误字」；
`runtime-abi` §3.3 写的是「错误字是类型擦除的一个机器字，只有 `is_cancel` 与 `message` 两个入口」。
这些是形态切换的直接对象，随该批一并订正：第三槽是 `E` 的类型，错误值是名义枚举指针，读取走
标准库的 `message()` / `isCancel()`，码在导出边界算。

`runtime-abi` §3.4 的陷阱节与 §2 的符号清单同批改：任务壳不再套帧，`pini_trap_run` 只服务测试工具面；
删两个枚举码符号、退掉三个旧构造与取消判读符号，清单数与「清单数 = 导出数」的自检一并更新。

`pini-reference` 的关键字表在 `unreachable` 落地时改两处计数（§2.6 与 §13.1）；`panic(消息)` 与
`unreachable` 的语言面语义同批补进语句与错误传播两节。§8.4 的 `TODO(错误面)` 在读取退标准库那批
移除，原文按终态改写；§3.9 的「内建错误值」和 `TODO(err 载荷还型)`、§11.4 的 `E4-001` 行同批收口。

### 测试面

工具帧在两条通道各落一份：自举 `backend-llvm/testdriver.pini` 与 `backend-eval/run.pini` 按用例套帧，
宿主 `IREmitter` 的测试驱动器同规；形态与现存的 `assert` 登记一致 —— 登记失败、跳到下一个用例。
解释通道已有按用例的失败登记，缺的是发射通道的逐用例帧：它今天只有异步任务壳在测试降载里套帧，
同步用例的陷阱会终止进程，所以这一步必须先于 `assert` 脱糖。`driver/test.pini` 只装配与选择，
不实现帧。被中止用例的模块状态不再使用；这条只在 `pini test` 的降载里成立，生产构建不生成。

帧接住陷阱后仍按三槽 Result 收场，消息走运行时段保留的最小读口；测试驱动器读该消息登记失败。
这样任务体的三槽契约与工具帧保持同一形态，不必为测试另立一套返回。

### 判据

- panic 终止进程，不区分是否在任务里；`__task_trap_` 在非文档源码零命中，`pini_trap_run` 只出现在
  测试驱动器、测试代码与运行时自身，任务壳的生成路径上不再有它。
- 工具帧：用例里的陷阱停在工具帧、登记失败，不终止进程；下一个用例照常开始。同步用例与异步任务体
  同判据；发射通道的测试驱动器不再直接调用例。
- 落点：自举侧错误准入只在 `conformance.pini` 一处判定；`error_codes.pini` 与 `export_surface.pini`
  只调用，不各写一份字符串匹配。宿主 `TypeChecker` 按同一判定。
- 包边界：`semantics` 的 `[require]` 不新增 `ir` 或后端；`backend-eval` 与 `backend-llvm`
  互不依赖；`packages/errors` 零命中。
- `defer` 零输出：带 `defer` 打印的用例在 panic 路径没有任何 `defer` 输出；生产构建只产出诊断与
  位置，测试降载只登记失败。`deinit` 同样零输出。正常退出的 LIFO 次序由 §6.5 的既有用例覆盖。
- `defer` 限制：延迟体里写 `return` / `break` / `continue` 报检查期错。
- 返回值：`defer` 改局部量后，返回值仍是 `defer` 之前算出的那个；两条通道同判据。
- 终止路径：非空返回函数以 `panic(...)` 或 `unreachable` 收尾时不报缺返回。
- 准入：`Error` 的准入是一步两检 —— `实现:` 行声明 `Error`，且方法集满足 `message() -> (String,)`；
  宿主与自举同句。只有方法、没有声明的类型不进错误集。`traits.contains("错误")` 与自举的
  `hasTextIn(..., "错误")` 作为判定零命中；`ErrorValue` 不再走 `builtinErrorTypeName` 特判。
- 改名收口：`错误` 只在自然语言里出现；作为特征名，`errorTraitName`、`traits.contains(...)`、
  `实现: 错误` 三类标识符位零命中（源码、诊断、规范、计划）。内建类型表里 `Error` / `CancelError`
  两个名字零命中，`Result<T, Error>` 与 `Error("msg")` 在源码与示例里零命中；错误值只剩
  `ErrorValue` 与两个构造入口。既有写 `实现: 错误` 的样例补 `message()` 后全部通过；`稳定码` 的
  前置检查改读 `Error`。
- 错误槽：`Result<T, ErrorValue>` 的第三槽在 IR 与 LLVM 里是 `ptr`，`Result<T, I32>` 的第三槽是 `i32`；
  「错误字」「类型擦除为一个机器字」在代码与两份契约里零命中。
- 结构化读：`match e` 对 `ErrorValue` 可直接解构，`normal` / `cancelled` 两用例都读得到消息；
  两通道同结论。直接构造用例同样可用。
- 枚举错误：`err(自定义枚举)` 的载荷原样进槽，关联值不丢；`e.message()` 调该类型自己的方法。
- 实参对位：`err` 的载荷与 `E` 不符报 `E4-001`；`ok` 由期望补 `E`；两仓同结论。
- `try` 的 err 半：任意 `E` 都收，绑定类型随 `E`；`Result<T, I32>` 也能 try。
- 标准库读口：`message()`、`isCancel()`、`MessageError()`、`CancelError()` 在内建表与两后端的
  专属路径零命中；实现只在 `stdlib/src/api/error.pini` 一处。`print(e)` 不再走内部名
  `pini.err.message`，改调 `message()`。
- 旧符号：`pini_error_from_enum`、`pini_error_with_code`、`_PiniErrorBox` 零命中；
  `pini_error_create`、`pini_cancel_error_create`、`pini_error_is_cancel` 退场；
  `pini_error_code` 只收箱指针与静态码表，`pini_error_message` 只为工具帧保留。
- 份额：循环造错不增长；任务取消、超时、聚合、IO 失败与陷阱帧的箱归零。
- Pini 内的错误实现：`ErrorValue` 在 `stdlib/src/api/error.pini`，只有 `normal` / `cancelled` 两个
  用例；`message()` 与 `isCancel(e)` 是标准读口；`^T` 的默认 `E` 解析到它。
- `^T` 与标准库：`--no-stdlib` 构建的源码里，声明位与表达式位的 `^T` 零命中（注释不计）；
  带标准库的构建里 `^T` 解析到 `ErrorValue`。
- `assert`、`panic`、`unreachable` 三者同源：`assert` 脱糖成带消息的条件 `panic`，`unreachable`
  是无消息的 `panic`，诊断取位置；产物与陷阱同形。
- 规范：`ir-contract` 的结果槽与错误节点三条、`runtime-abi` §2 / §3.3 / §3.4 已按终态订正，
  清单数等于导出数；`pini-reference` 的 §2.6 / §13.1 / §3.9 / §8.4 / §11.4 同批收口；
  `TODO(错误面)` 与 `TODO(err 载荷还型)` 为零。
- C 面不回退：`ErrorValue` 普通 1、取消 2，按基址加标签算；用户错误类型的码值不变；
  导出桩不再调 `pini_error_code(i64)` 与 `pini_error_from_enum`。
