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
| 内建类型 | `Error` / `CancelError`，各带 `message: String` 字段；构造只收一个消息串 |
| 运行时表示 | 装箱的错误对象：消息、码、取消标志。构造入口 `pini_error_create` / `pini_cancel_error_create` |
| 枚举错误 | `pini_error_from_enum` 只读枚举的 tag 算码，关联值不进错误对象；消息填的是类型名 |
| 判定 | `isCancel(e)`，仅此一条 |
| 特征 | 内置特征 `错误`，空方法集；宿主 `TypeChecker` 与自举 `error_codes.pini` / `export_surface.pini` 都按名字匹配 `实现:` 行 |

### panic

| 项 | 现状 |
|---|---|
| 语言面 | 无签名、无内建表条目。正文只在运行期陷阱那一句里出现「显式 `panic`」 |
| 触发源 | 运行期陷阱（除零、越界、`match` 未穷尽）与 `assert` |
| 接住点 | **两处**：异步任务的壳 `__task_trap_` 经 `pini_trap_run` 落 `setjmp`，`longjmp` 回壳，三槽按 `err` 收场；解释器的 `evalDoPanic` 记 `E5-006` 并置 `failed`，整轮按 `err` 返回 |
| 其余位置 | 没有帧。`pini_trap_raise` 答 0，`pini_panic` 走 abort 或 exit |
| 展开 | 无。长跳不经过中间帧，`defer` 体与局部值释放都不执行 |
| 清理发射 | 两条通道都在出口内联：解释器的 `defers` 是发射期栈，`runDefers` 把块体就地展开；LLVM 的 `pendingCleanup` 同在出口与 `return` 前展开 |
| 测试面 | `assert` 在测试降载里登记失败并中止本测试；非断言的陷阱没有接住点 |

## 与终态的差距

五条：四条实现面，一条规范面。

- **panic 语言面**：补 `panic(消息)` 与 `unreachable` 两个构造，以及 `assert` 到条件 `panic` 的脱糖关系。
- **任务壳**：删 `__task_trap_` 与任务壳里 `pini_trap_run` 的调用，让任务里的陷阱也走到进程终止。
- **特征改名**：空方法集换成 `message()` 要求；`错误` 改名 `Error`；内建 `Error` / `CancelError`
  两个类型退场，具体值改由 `stdlib` 的 `ErrorValue` 实现（`MessageError()` / `CancelError()` 构造）；
  准入按「声明 + 方法集」两步。宿主 `TypeChecker` 与自举 `conformance.pini` 同句；
  `error_codes.pini` 与 `export_surface.pini` 只调它，不各写一份判定。
- **规则落点**：`defer` 体禁 `return` / `break` / `continue` 要加判据；返回值先求值在两通道已成立，
  只补行为判据。
- **规范口径**：「错误传播」一节明写任务内陷阱收进 `err`、进程继续；「defer」一节只写块退出执行。
  两条都与终态相反。按规范改动原则，先在原处加 `TODO(错误面)` 指向本件，实现落地后再订正原文。

## 终态行为

| 面 | 行为 |
|---|---|
| 语言内（同步、任务、`main`） | panic → 诊断与位置 → 进程终止。不跑 `defer`，任务不例外 |
| `\|c` 导出桩 | 同语言内：进程终止，不跑 `defer`。C 调用方要隔离就自己起子进程 |
| `pini test` 驱动器 | 每个用例套一个工具帧：`assert` 与越界都登记失败，跳到下一个用例 |

`pini test` 的工具帧是唯一接住点，只存在于测试降载；生产构建里任何陷阱都终止进程。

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
| `stdlib` | `src/api/error.pini` | **Pini 内的错误实现**：`ErrorValue` 枚举（`normal` / `cancelled`，各带消息），实现 `Error`；`MessageError()` / `CancelError()` 构造，`isCancel(e)` 读用例 |
| `syntax` | `src/api/token.pini` | `unreachable` 的记号类别与拼写 |
| `syntax` | `src/api/keywords.pini` | `unreachable` 进关键字词表 |
| `syntax` | `src/api/parser.pini` | 语句解析：`unreachable` 与 `pass` 同形；`panic(消息)` 走普通调用，不加语法 |
| `syntax` | `src/api/printer.pini` | `unreachable` 的格式化往返 |
| `syntax` | `src/api/signature.pini` | `unreachable` 的结构指纹语句名 |
| `semantics` | `src/_internal/conformance.pini` | 新增：特征满足（声明行 + 方法集），错误准入与其余 `实现:` 判定共用 |
| `semantics` | `src/api/error_codes.pini` | 错误准入与 C 面码表；`错误` → `Error`，码 1/2 留给 `ErrorValue` 的普通/取消两态 |
| `semantics` | `src/api/export_surface.pini` | `\|c` 返回位 `Result` 的错误位判据 |
| `semantics` | `src/api/control.pini` | `defer` 出口限制（禁 `return` / `break` / `continue`） |
| `semantics` | `src/api/body.pini` | 终止路径：`panic` / `unreachable` 算出口，不报缺返回 |
| `semantics` | `src/api/builtins.pini` | `panic(消息)` 签名与 `Error` 特征的方法集；错误类型不在编译器内置 |
| `ir` | `src/api/stmt.pini` | `deferStmt`、`panicStmt`；`unreachable` 复用同一节点，无消息 |
| `backend-llvm` | `src/_internal/bodies.pini` | 陷阱发射、返回值先求值 |
| `backend-llvm` | `src/_internal/task.pini` | 删任务壳陷阱帧 |
| `backend-llvm` | `src/_internal/testdriver.pini` | 工具帧与失败登记 |
| `backend-llvm` | `src/_internal/externs.pini` | 陷阱符号声明 |
| `backend-eval` | `src/_internal/dispatch.pini` | `evalDoPanic` 改为终止 |
| `backend-eval` | `src/api/run.pini` | 测试模式的工具帧 |
| `driver` | `src/api/test.pini` | 测试入口：选通道与清单，不实现帧 |
| `runtime-api` | `src/api/runtime.pini` | 陷阱与错误构造的符号面 |
| `diagnostics` | `src/_internal/codes.pini` | 新判据的码 |
| `diagnostics` | `src/_internal/text.pini` | 码的中英文案 |

`pini-swift` 的首代件另列，种子升版后只保留与自举同规的判定：`Sources/PiniSyntax`（词法与语句）、
`PiniSemantics/Type`（准入与 `ErrorValue` 解析）、`PiniIR` 的陷阱节点、
`PiniBackendLLVM/CodeGen/IREmitter.swift`（发射与测试驱动器）、
`PiniBackendEmbedded/EmbeddedMinBackend.swift`（解释）、`PiniRuntimeC/trap.c` 与
`PiniRuntime/PiniRuntime.swift`（终止）。后两件是运行时段实现，自举产物链接它，不随种子退役。

四条边界：

- `semantics` 的依赖面不新增 `ir` 或任何后端；`conformance.pini` 只读语法树与模块表。
- `ir` 只出节点：不判特征满足、不选陷阱策略。
- 两个后端互不依赖；终止在两条通道各一份实现：发射通道归运行时段（`PiniRuntimeC/trap.c`），
  解释通道归 `backend-eval` 的终止路径。同规不同实现，判据逐例同结论。
- 工具帧只在 `driver` 与测试驱动器装配；生产构建的生成路径上不出现。

不设 `packages/errors`：错误值、码表与检查各有现成归属，另立总包会把特征表与运行时段符号面
拉进同一条依赖边，包边界反而糊掉。

## 实施顺序

六批，按依赖排。每批先在宿主落、再在自举落：宿主 `swift test` 是秒级反馈，自举要过种子构建；
判据同一份，先在宿主证成，再在自举复现。

**文档先行**：按 **规范同步** 一节在四处加 `TODO(错误面)`，原文不动。验收：`docs/spec/pini-reference.md` 的
diff 只增 TODO 行。先做是防止实施期间按旧口径补文档。

**错误类型**：新增 `conformance.pini`；`error_codes.pini` 与 `export_surface.pini` 改调它；
`builtins.pini` 撤两个内建错误类型；新增 `stdlib` 的 `ErrorValue`；宿主 `TypeChecker` 按 stdlib 解析。
依赖：无。验收：改名收口、准入、`^T` 与标准库、C 面不回退四条判据。风险最大的一批 —— `^T` 默认
`E` 变更波及所有用 `^T` 的用例，本批一并改到位，不留到后批返工。

**panic 构造**：`unreachable` 落 syntax 五件，与 `pass` 同形；`panic(消息)` 进 `builtins.pini`；
`assert` 脱糖成带消息的条件 `panic`；`body.pini` 把两者算出口。`irPanicStmt` 已在
`ir/src/api/node.pini`，本批只确认消息字段与 `unreachable` 复用。依赖：错误类型。验收：三者同源
与终止路径两条判据。

**终止行为**：删 `backend-llvm/task.pini` 的任务壳与 `IREmitter.swift` 的对应生成；`dispatch.pini`
的 `evalDoPanic` 从记 `E5-006` 改为终止；`pini_trap_run` 保留，只由测试降载生成。依赖：panic 构造。
验收：panic 终止进程那条（含 `__task_trap_` 零命中）与工具帧，两条判据。第一步先把依赖「任务内
陷阱收 `err`」的既有用例列出来，同批改掉。

**defer 限制**：`control.pini` 的 `walkDeferStmt` 加出口检查，延迟体里出现 `return` / `break` /
`continue` 报检查期错；`diagnostics` 加码与中英文案。依赖：无，可与终止行为并批。验收：三条各
一例，正常退出的 LIFO 次序不受影响。

**全量验收**：跑 `bash tools/build.sh`、`bash tools/test.sh <root> --skip 自解析`、
`bash tools/test-gate.sh`、`python3 tools/conformance.py`、`python3 tests/architecture/check-deps.py`；
单包用 `pini test-llvm <pkg>`。依赖：前五批全绿。收口时移除规范 TODO、订正原文，逐条判据指到用例。

## 实施要点

### 错误面

自举侧三件同批：

- `stdlib/src/api/error.pini`：`ErrorValue` 是 `normal(String)` / `cancelled(String)` 的枚举，
  `实现: Error`；`MessageError()` / `CancelError()` 是构造入口，`isCancel(e)` 读用例。
- `semantics/_internal/conformance.pini`：`verifyTraitConformance` 收一步两检 —— 先看类型体的
  `实现:` 行是否声明 `Error`，再查该方法集是否满足 `message() -> (String,)`。没有声明的类型不进
  错误集，哪怕它恰好有同名方法。
- `error_codes.pini` 与 `export_surface.pini` 只调同一处。

`^T` 的默认 `E` 取 `ErrorValue`。宿主 `TypeChecker` 不再注册两个带字段的内建错误类型，改为按
stdlib 解析 `ErrorValue`；其余 `实现:` 判定共用 `conformance.pini`，不各写一套。运行时段自产的
错误（取消、超时、聚合）在边界包成 `ErrorValue`；语言面只有这一种错误值，C 码按用例取。

`^T` 依赖标准库的 `ErrorValue`：`--no-stdlib` 的构建不使用 `^T`。编译器自身源码已满足这条，
判据以零命中核。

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

「错误传播」「类型标记」与结果类型几节现在写的是两个内建类型（`Error` / `CancelError`）、
`e.message` 字段与空方法集 `错误`，以及任务内陷阱按 `err` 收场；「defer」一节只写块退出执行。
按权威规范的改动原则，未实现前保留原文，只在原处加 `TODO(错误面)`：写明终态（`Error` 只作特征
并带 `message()`；具体值由 `ErrorValue` 实现，`MessageError()` / `CancelError()` 作构造入口；
陷阱一律终止进程，不跑 `defer`，任务不例外）与承接本件。实现落地那批再把原文订正、去掉 TODO。

### 测试面

工具帧在自举的两条测试通道各落一份：`backend-llvm/testdriver.pini` 与 `backend-eval/run.pini`
按用例套帧，形态与现存的 `assert` 登记一致 —— 登记失败、跳到下一个用例。`driver/test.pini` 只
装配与选择，不实现帧。被中止用例的模块状态不再使用；这条只在 `pini test` 的降载里成立，生产构建
不生成。

### 判据

- panic 终止进程，不区分是否在任务里；`__task_trap_` 在非文档源码零命中，`pini_trap_run` 只出现在
  测试驱动器、测试代码与运行时自身，任务壳的生成路径上不再有它。
- 工具帧：用例里的陷阱停在工具帧、登记失败，不终止进程；下一个用例照常开始。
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
  `hasTextIn(..., "错误")` 作为判定零命中。
- 改名收口：`错误` 只在自然语言里出现；作为特征名，`errorTraitName`、`traits.contains(...)`、
  `实现: 错误` 三类标识符位零命中（源码、诊断、规范、计划）。内建类型表里 `Error` / `CancelError`
  两个名字零命中，`Result<T, Error>` 与 `Error("msg")` 在源码与示例里零命中；错误值只剩
  `ErrorValue` 与两个构造入口。既有写 `实现: 错误` 的样例补 `message()` 后全部通过；`稳定码` 的
  前置检查改读 `Error`。
- Pini 内的错误实现：`ErrorValue` 在 `stdlib/src/api/error.pini`，只有 `normal` / `cancelled` 两个
  用例；`message()` 与 `isCancel(e)` 是标准读口；`^T` 的默认 `E` 解析到它。
- `^T` 与标准库：`--no-stdlib` 构建的源码里，声明位与表达式位的 `^T` 零命中（注释不计）；
  带标准库的构建里 `^T` 解析到 `ErrorValue`。
- `assert`、`panic`、`unreachable` 三者同源：`assert` 脱糖成带消息的条件 `panic`，`unreachable`
  是无消息的 `panic`，诊断取位置；产物与陷阱同形。
- 规范：`TODO(错误面)` 在「错误传播」「类型标记」、结果类型与「defer」几节就位并指向本件；
  实现落地那批把原文订正，TODO 移除。
- C 面不回退：普通错误 1、取消 2；类型合并为 `ErrorValue` 后码按用例取，既有码值不变；判据换成
  `实现: Error` 后新进表的类型单列读数。
