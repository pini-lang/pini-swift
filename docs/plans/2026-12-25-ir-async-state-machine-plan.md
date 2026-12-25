# IR 级异步状态机改造计划（2026-12-25）

判据一句话：把异步函数体的挂起与恢复在共享 IR 上一次性成形为显式状态机（帧槽表、块与跳转、挂起点、续跑入口），四条执行通道只做机械翻译，使 `await` 的位置、结果载荷、让出与取消清理各只有一处定义、各后端给出逐字节一致的结论。

本件是本次改造的唯一计划载体，只写现况与未来；读数、过程与教训记入提交记录与 `docs/plans/readings/`，本件不预填。

本件写在 `pini-swift`（规范与判据落点）；改动落 `pini-swift`（规范、宿主、运行时）与 `pini-bootstrap`（自举编译器与标准库外的各包）两仓，按「规范先定判据、实现同轮配对」推进。

## 一、现况基线

| 面 | 现况 |
|---|---|
| IR 形态 | `join(future:type:form:)` 只是表达式节点，`form` 区分 `await` 与 `wait`。IR 里没有「可恢复体」的表示：宿主异步函数是 `IRFunction.isAsync` 加语句树 `IRBlock`，自举是 `IrFunction.isAsync` 加节点池语句表 |
| 状态机合成 | 宿主 LLVM 在 `IREmitter` 发射期合成：`frameMode = .resumable`、帧序、让出点、体 wrapper 均由发射器现推；只接受体顶层四类语句根（`blockDepth == 1`），其余位置触发内部致命错。自举 LLVM 在 `backend-llvm/src/_internal/task.pini` 用 `awaitChunks` / `awaitResults` / `awaitIndex` 同样在发射期按语句顺序拼续跑块 |
| 解释通道 | 宿主解释器 `Code.swift` 把 `.join` 两种形态都编译成阻塞指令，`Dispatch.runAsync` 跑完才结算，`await` 不让出。自举 eval 的 `evalDoJoin` 置 `blocked` 后在 `evalTaskAwait` 条件变量上阻塞，`yieldCount` 只计数，工作线程不归还 |
| 位置规则 | `await` 只许异步体内、位于体那一层的四类顶层语句根（裸表达式语句、`var` 初值、`match` 判别式、`try-else` 操作数），越界报 `E6-010`；上下文错报 `E6-009`。宿主 `TypeChecker` 与 `IRLowerer`、自举 `expr_check.pini` 各自独立判定，能力普查与诊断码表同列 `E6-010` |
| 结果载荷 | 任务结果三槽 `{tag, ok, err}` 全按 `i64` 擦除。宿主 LLVM 的 `isSingleWordPayload` 拒收元组 / Optional / 嵌套 Result 载荷并触发致命错；自举 LLVM 不拒收，产出 `ptrtoint { i32, i32 } to i64` 这类非法 IR。同一程序在宿主解释器可运行。三槽约定同时在 `_PiniTaskBox` 与 `pini_task_spawn` / `pini_task_join` / `pini_task_await` / `pini_task_join_within` / `pini_task_join_all` 的 ABI 里 |
| 帧 | 运行时 `pini_task_frame` 分配帧头；`pini_task_slot` 每次取槽追加一块，靠 `frameCursor` 重放，布局与字节数由发射层逐次决定；运行时只搬运不解释 |
| 取消清理 | 取消挂起中的任务时 `_piniTaskCancelBox` 直接 `_piniTaskReleaseFrame` 释放帧内存，不执行 `defer` 与局部归还；解释器侧同样不经过清理 |
| 校验入口 | 宿主 `IRValidator` 只在 CLI 的发射与测试发射路径调用，`ProgramRunner.run`（`pini run`）与 REPL / 调试入口未过校验器；自举各装配入口统一 `ir.validateModule` |
| 能力面 | `pini_capabilities` 宣称 L0 + L1；`EmbeddedMinBackend` 对 `join` 报 concurrency 族不支持；宿主解释器与自举 eval 实际不具备让出 |

实测缺口（可复现）：元组载荷的 `await` / `wait` 在 `pini-swift` 的 `run-llvm` 触发 `IREmitter` 致命错，在自举 `compile` 产出被 clang 拒绝的非法 IR，在宿主解释器输出正确结果；`await` 嵌在 `if` 体内由 `check` 报 `E6-010`。

注意 `pini-swift` 改 `Sources/` 后须合回 `main` 并在 `pini-bootstrap` 升种子；未升种子前，自举构建仍用旧宿主运行时，旧符号面不得先删。

## 二、脚手架与可行性

结论：共享 IR 与四条执行通道所需的并发机制在仓内已基本齐备（线程池、就绪队列与调度绑定、挂起续跑协议、帧整块分配、元素份额钩子、取消与唤醒、pc 驱动解释器），本计划不新增外部 C 依赖；需要新建的只有四处——IR 可恢复体与异步成形道次、类型化结果缓冲、取消离场的运行时与续跑接线、两条解释通道的「挂起即退出、结算即续跑」。外部库只作设计参照。

### 1. 现成脚手架（已核对源码）

| 需要的能力 | 现成脚手架 | 落点 | 本计划的用法 |
|---|---|---|---|
| 工作线程池 | `_PiniWorkerPool`：常驻 `max(4, 核数×2)`、硬上限 `max(64, 核数×8)`、按需起线程；宿主解释器 `TaskScheduler` 同口径；自举 eval 经 `pini_thread_spawn` 派发 `evalTaskEntry` | `PiniRuntime.swift`、`TaskScheduler.swift`、自举 `dispatch.pini` | 原样沿用，不改宽度策略 |
| 就绪队列与调度绑定 | `_piniReadyQueue`（`NSLock` 保护的数组）；`_PiniSchedBinding` 三字绑定（策略实例、收下、挑选）经 `pini_task_bind_sched` 交给运行时；`_piniTaskResumeAwaiters` 先全入队再请挑选 | `PiniRuntime.swift` | `suspend` 让出与取消入队复用同一队列与挑选循环 |
| 挂起续跑协议 | `pini_task_await` 已用返回 `2` 表示「本次会让出」；任务盒已有 `suspended`、`resumePending`、`awaiting` / `awaiters`、`running`；`_piniTaskRunBody` 已把 wrapper 非零返回当作已挂起并保留帧 | `PiniRuntime.swift` | 新 `suspend` 节点沿用该协议，运行时不必新增状态位 |
| 整帧分配与归还 | `pini_task_frame(bytes)` 在 `bytes > 0` 时一次分配清零块并登记到 `_piniAllocatedFrames`，`bytes == 0` 取当前任务帧；`_piniTaskReleaseFrame` 幂等交还 `env` 与槽块 | `PiniRuntime.swift` | 帧槽偏移由 IR 给出后直接调 `pini_task_frame(整帧字节)`，`pini_task_slot` 族随之退役；不需要新分配器 |
| 结果份额与聚合钩子 | `_PiniTag` 九值（含 `str` / `char` / `handle` / `aggregate`）；`_piniRetainIfHandle` / `_piniReleaseIfHandle`；`pini_array_set_element_hooks` / `pini_chan_set_element_hooks` 已用「retain、release 两个 `@convention(c)` 回调加元素字节指针」约定承载聚合成员份额；`pini_task_spawn` 已带 `elemBytes` / `elemTag` 两参 | `PiniRuntime.swift` | 结果缓冲沿用同一标签与钩子约定（扩参或同族新符号归「运行时承载」批定案） |
| 取消与唤醒 | `_piniTaskCancelBox`：置 `cancelled`、`cond.broadcast()`、`cancelToken.trigger()`、递归取消子任务、等待者入队 | `PiniRuntime.swift` | 只改 `wasSuspended` 分支：现在直接交还帧，改为置位后把任务入队续跑离场块（次序仍是先置位、再入队） |
| 宿主解释器骨架 | `Dispatch` 已是 `pc` 驱动的 `frames: [Frame]` 加共享 `SlotTable`，`loop(stopDepth:)` 取指分派；`.spawn` 已为任务体另建子 `Dispatch`（值表共用）；`FutureValue` 已有 `suspendCallbacks` 与 `whenResolved(_:)` 续体口（当前零调用） | `Dispatch.swift`、`Frame.swift`、`Value.swift` | 挂起即退出循环并保住子 `Dispatch`；续跑由 `whenResolved` 回调把任务交回队列再进循环；执行器不重写 |
| 自举 eval 骨架 | `EvalFrame` 已有 `pc`、`returnPc`、`slotBase`、`cleanBase`；`EvalMachine.frames` 是数组，`evalRunUntil` 遇 `blocked` 退出主循环；每个任务自带 `EvalMachine`（`EvalTask.machine`）；`evalUnwindCancel` 已存在 | 自举 `frame.pini`、`dispatch.pini` | 挂起即退出 `evalTaskDrive` 归还线程，结算方重新派发同一条任务；离场块落地后 `evalUnwindCancel` 只做帧回退，清理归离场块 |
| 让出观测 | 宿主 `PINI_YIELD_REPORT=1` 于退出时打印 `pini-yield-report: bodies-suspended=N`；自举 `yieldCount` 与 `driver` 测试报告同口径输出同一行 | `PiniRuntime.swift`、自举 `dispatch.pini`、`driver/src/api/test.pini` | 四条通道沿用同一输出行，跨通道门禁只比该数 |

### 2. 需要新建的四处

1. **IR 可恢复体与异步成形道次**：仓内没有「帧槽表 / 块与跳转 / 续跑入口」的 IR 表示，也没有中端 IR→IR 道次（宿主 `IRLowerer` 与自举 `lower` 都是单趟降载）。两仓各增一个道次：宿主新增 `Sources/PiniIR/IR/AsyncStateMachine.swift`，自举新增 `packages/ir/src/api/async_form.pini`，契约先行。
2. **类型化结果缓冲**：现状结果是 `_piniResultSlotsBytes = 24` 的三槽，`_piniTaskRunBody` 每次进入体在栈上分配并经 `out` 交给 wrapper，跑完即读后丢弃；`_PiniTaskBox` 没有结果缓冲字段；`pini_task_join_all` 把成员载荷按 `.i64` 装入数组。任务盒须改持按 IR 布局描述的结果缓冲，写入、读取、无人取走归还都经钩子，三槽退役。
3. **取消离场的续跑接线**：现状挂起态取消直接 `_piniTaskReleaseFrame`，四条通道都不跑 `defer` 与局部归还。运行时须改为入队续跑，成形道次生成离场块，解释器与两条 LLVM 通道接同一续跑入口。
4. **解释通道的挂起接线**：宿主 `Dispatch.runAsync` 是「跑完才 `future.resolve`」，`.join` 编译成阻塞指令（`Code.swift` 注释自述让出留给帧序列化那一批）；自举 `evalTaskDrive` 在 `blocked` 后调 `evalTaskAwait` 在条件变量上等，线程不归还。两处须改为「挂起即退出、结算回调入队续跑」，`wait` 保持阻塞。

可行性判断：骨架不用重写，四条通道的改动都是局部接线；工作量集中在两块编译器的成形道次与校验规则、以及运行时的结果缓冲。无阻塞性前提缺失。

### 3. 外部 C 库取舍

| 候选 | 提供什么 | 取舍 |
|---|---|---|
| libco / boost.context / libdill / libmill | 有栈协程与汇编级栈切换 | 不取：本计划走无栈状态机，栈切换与 ARC 堆帧、多后端（含嵌入式后端）相斥；引入即换路线 |
| libuv | 事件循环、全局线程池、跨平台唤醒与定时器 | 本轮不取：其线程池是固定宽度 FIFO 且与文件系统、DNS 共用（默认 4 线程、上限 1024、栈 8 MiB），完成回调只在 loop 线程；本仓已有可增长池与条件变量唤醒。将来做非阻塞 IO 或 Windows 支持时再单独立项评估 |
| concurrencykit（ck） | `ck_ring` 有界多生产者多消费者环、`ck_fifo`、`ck_ec` 事件计数 | 只作参照不引入：就绪队列若成为争用点可换 `ck_ring` 式无锁环，唤醒可参照 `ck_ec`；其 C 源与多架构汇编不随本计划入库 |
| 并发内存分配器（mimalloc 等） | 并发分配器 | 不取：已有 `pini_fast_alloc` |
| 结论 | | 本计划不新增外部 C 依赖；外部库只作就绪队列、唤醒、取消边界的参照（例如 libuv 的「取消只对未开始任务有效、已开始返回忙」与我们的协作式取消不同，不照搬） |

## 三、目标架构与约定

### 1. 可恢复体（IR 形态）

- **异步成形**：新增一个中端 IR→IR 道次「异步成形」。它在降载漏斗的最后一步运行（宿主 `IRLowerer.lower(module:...)` 出口；自举 `lowerWorkspaceSliced` / `assembleModule` 出口），只改写 `isAsync == true` 的函数；同步函数与不含异步函数的模块逐字节不变。所有通道（解释、LLVM、测试、REPL、调试、自举各后端）读到的都是成形后的同一份 IR。
- **可恢复体的 IR 表示**（节点与字段名以 `docs/spec/ir-contract.md` 首笔提交定案，候选如下）：
  - 函数级：`frameSlots`（帧槽表：槽号、变量名、类型）与 `resumeEntries`（挂起点编号到续跑块号的映射）。异步函数的所有局部（含形参、临时量与跨挂起的中间量）登记在帧槽表，槽号连续、按确定性次序分配。
  - 语句级新增五个节点：块标号 `markBlock(id)`、无条件跳转 `jumpBlock(id)`、条件跳转 `branchBlock(condition, thenBlock, elseBlock)`、挂起 `suspend(site, future, handleVar, resultVar, resultType)`、续跑取回 `resumeBind(site, handleVar, resultVar, resultType)`。
  - 表达式级新增一个节点：取消查询 `taskCancelled`（Bool，读当前任务取消位）。只由异步成形使用，用户源码不直接构造。
  - 成形之后：异步体内不再出现 `join(form: awaits)`；`wait` 仍以 `join(form: waits)` 只留在同步体（含同步闭包）。
  - 计数基线随这六个节点更新：表达式 64 → 65，语句 18 → 23，合计 82 → 88。契约新开第 2.21 节收取消查询（不插入既有小节，免得重排节点类别码），第 3 节第 19–23 号收五个语句节点，族映射与能力普查工具同步支持语句级归类（挂起、续跑取回、取消查询归 `concurrency`；块标号、跳转与条件跳转归 `controlFlow`）。
- **不可变式**：跨挂起不保留任何 SSA 值。凡活过挂起点的值都在帧槽里，续跑块按帧槽重取；成形为每个挂起点合成句柄与结果两个帧临时量。
- **A-normal 化**：`await` 出现在任意表达式位置时，成形把含挂起的子表达式提为块内独立语句，结果落帧临时量；求值序、短路与陷阱次序按语言语义保留（`match` 主语只求值一次，循环变量、迭代器与匹配主语入帧）。挂起只发生在语句边界，表达式求值本身不跨挂起。
- **控制流与清理（按需展开）**：只把跨挂起点（直接或嵌套含挂起）的语句链展开为块与跳转；体内不含挂起节点的结构化语句（`if`、`while`、`for`、`match`、`try`、`defer`）原样留在成形体里，由后端既有结构化路径执行（复用容器遍历与匹配语义，不另造迭代原语）。展开区里的 `defer` 体与局部归还在每条离开作用域的边上显式物化为语句（正常落空、`break`、`continue`、`return`、错误路径），挂起边不执行清理。后端不得为可恢复体展开区维护自己的清理栈；清理次序按契约第 7.4 节的语义在成形时确定。
- **入口分派**：进入可恢复体先读帧的续跑字；`0` 走普通入口，非零按 `resumeEntries` 跳到对应续跑块；续跑块首条是 `resumeBind`，随后接续挂起点之后的语句。后端只为运行时生成一层薄 wrapper：以帧作 env 调体，按体是否留下续跑点回报「跑完」或「已挂起」。
- **校验规则**：`IRValidator`（自举 `validate.pini`）是唯一持守处，新规则以 `E6-011` 报告并按规则键区分，至少覆盖：挂起只在异步可恢复体；成形后的异步体内无 `join(.awaits)`；块标号唯一、跳转目标存在、终结语句之后无同块语句；续跑表与挂起点一一对应且块首为匹配的 `resumeBind`；帧槽号唯一连续、帧槽表覆盖体内全部变量且类型与读写一致；跨挂起值均入帧；`resumeBind` 与 `taskCancelled` 只在可恢复体的合法位置；`wait` 只在同步体。每条规则配阴性夹具，证明它会响。

### 2. 挂起、让出与合规降级

- 契约只定语义：`suspend` 求值 future；目标已决（或本轮不让出）时把 `Result` 写入结果帧槽并继续下一条语句；目标未决且后端具备让出能力（L1）时把挂起点写入帧续跑字后从体返回「已挂起」，不写结果、不跑清理、不结算 Future。
- 后端不得自行决定能不能让出：能力位由后端能力声明给出。不具备 L1 的后端必须按「原地阻塞取回结果」执行 `suspend`，语义与让出相同、只差线程是否归还，不拒绝程序、不产出不同结果。
- 四条执行通道在本计划完成后都具备 L1：宿主解释器与自举 eval 改为任务驱动式挂起；两条 LLVM 通道保留运行时让出协议，但由 IR 块驱动，不再自行找让出点。
- 让出观测统一：同一观测口径（运行时汇总行或测试报告字段）对四条通道可用，只在「体真让出一次」时加一；合规降级不计。示例与常规用例的让出计数是确定值。

### 3. 任务结果载荷

- 异步函数的 `Result<T, ErrorValue>` 按 `T` 的实际类型传输，不再擦成单个 `i64`：标量按值；计数族按份额；聚合按成员钩子逐项保留与归还——沿用 `_PiniTag` 标签语义与 `pini_array_set_element_hooks` / `pini_chan_set_element_hooks` 已有的「retain、release 回调加元素字节指针」份额 ABI。
- 运行时持有结果缓冲：派发时录入 IR 结算的结果布局（字节数、标签、保留与归还钩子；`pini_task_spawn` 既有的 `elemBytes` / `elemTag` 两参本就预留作载荷描述，本计划把用途归位并补钩子参或由同族新符号承接，签名的定案归「运行时承载」批）。任务体写入结果缓冲的一份份额；等待方取走这一份；无人取走时（`detach` 或结果不被消费）由运行时按钩子归还。
- `joinAll` 的聚合数组按成员结果标签与钩子构造（元素为聚合时挂同一对钩子）；`wait`、`await`、`joinWithin`、`joinAll` 共读同一套结果布局与份额规则。旧的三槽 `i64` 约定在两侧发射器切换完成前保留，收口时删除并重取零调用点表。
- 类型层不再有「聚合载荷不支持」：`check` 能过的结果类型，四条执行通道都能跑。

### 4. 取消离场

- 取消在挂起点生效时任务不静默丢帧：运行时置取消位、立刻唤醒等待者（按既有语义给 `err(CancelError)`），并把挂起任务入队续跑。续跑入口见取消位跳到 IR 生成的「取消离场块」：按作用域逆序执行该挂起点已物化的清理（`defer` 体、局部归还），再以 `err(CancelError)` 收束；帧在离场后归还。
- 取消离场块由异步成形成对挂起点生成，与该挂起点的正常清理链同源，每个作用域只清理一次。检查点仍按规范只保留异步体入口与 `sleep` 分片，不引入抢占；阻塞在锁或条件变量上的等待仍不承诺被取消打断。
- 取消离场是用户可见行为（`defer` 与 `deinit` 是否执行）；规范同步写清，四条通道一致。

### 5. 语言面与一致性

- **位置放开**：`await` 可写在异步体内任意位置（块内语句、循环体与条件、`match` 分支、`try-else` 操作数、实参、二元与一元表达式等）；求值序、短路、陷阱次序与副作用按语言既定语义保留。上下文约束不变：同步体与同步闭包内仍报 `E6-009`，`wait` 仍只在同步体。
- `E6-010` 随位置约束一并删除：宿主两份诊断资源、错误格式化与类型错误项，自举诊断包、`expr_check` 与诊断对照表同批移除；规范 §8.2 的位置条款在两条编译器都放开后按新语义改写。
- **各后端义务**：只消费成形后的 IR；不得在发射器中合成帧、续跑块、等待块或第二次判定载荷能否传输；能力不足的后端在能力选型处以既有 family 拒收（`embedded_min` 仍不支持 concurrency），不得在发射中途以致命错拒绝或产出非法目标码。
- 非执行后端（dump / json / c 的结构面）按通用字段印出新节点与新函数字段；能力矩阵、节点计数与 IR 契约表同批重取。
- **通道准入统一**：四条执行通道在消费 IR 前都过 `IRValidator`；宿主 `ProgramRunner.run`、REPL 与调试入口补齐校验，与发射路径同判。

## 四、批次与改动面

### 1. 形态契约

先把可恢复体的语义与规则写进权威载体，再落两套 IR 的骨架。

- 宿主：`docs/spec/ir-contract.md` 新增可恢复体条目、六个节点行、计数、校验规则、A-normal 化与清理物化约定；`Sources/PiniIR/IR/IRNode.swift` 与 `IRModule.swift` 增节点与函数级字段；`IRValidator.swift` 增规则与阴性夹具。
- 自举：`packages/ir/src/api/{node,expr,stmt,lower,snapshot}.pini` 增节点、`IrFunction` 字段与快照字段；`validate.pini` 增规则；`packages/ir/src/_internal/contract_table.pini` 由 `tools/gen-ir-contract-table.py` 重取；能力普查与生成器的语句级族映射同步。
- 判据：`tools/ir-contract-check.py` 与自举生成器核对通过；新增阴性夹具逐条报对应规则键；非异步程序的 IR 与旧产物逐字节相同（结构快照或发射文本对照）。

### 2. 运行时承载

运行时只新增能力与结果 / 帧协议，不判断语言语义。

- `Sources/PiniRuntime/PiniRuntime.swift`：任务盒持 IR 布局描述的结果缓冲与钩子；结算、等待、`joinWithin`、`joinAll` 按新布局搬运与移交份额；帧走 `pini_task_frame(整帧字节)` 的整块分配（已有），槽由发射层按 IR 帧槽表算偏移，`pini_task_slot` 族退出；`_piniTaskCancelBox` 的挂起态分支改为置位后把任务入队续跑，等待者立即唤醒，帧只在真正离场或跑完后归还。
- 自举：`packages/runtime-api/src/api/runtime.pini` 外部声明与文件头符号计数同步。
- 规范：`docs/spec/runtime-abi.md` 的任务族表、族计数与零调用点表同批更新；份额归属（结果写入方一份、等待方取走、无人取走归还）写进 ABI。
- 测试：`Tests/PiniTests/ThreadPoolTests.swift` 与新增运行时直测覆盖标量、`String`、含计数成员结构体、元组、Optional、嵌套 Result 的结果往返与份额平衡；`detach` 与不消费结果的归还；取消在挂起态立即唤醒等待者并入队；帧整块归还幂等。
- 判据：`swift test` 全绿；`tools/runtime-abi-check.py` 计数等式成立；钩子与份额用例在零泄漏断言下通过。

### 3. 宿主通道

- 新增 `Sources/PiniIR/IR/AsyncStateMachine.swift`：异步成形道次，直接按全表达式位置实现（A-normal 化、块与跳转、帧槽表、清理物化、取消离场块）；在 `IRLowerer.lower(module:...)` 出口调用。
- 位置与诊断：`TypeChecker.swift` 与 `IRLowerer.swift` 去掉 `allowedAwaitAt` 与位置码 `E6-010`，保留上下文判据；`Diagnostics.{zh,en}.toml`、`TypeError.swift`、`ErrorFormatter.swift` 与相关测试移除该项。
- 宿主解释器：`Sources/PiniHost/Interpreter/{Code,Dispatch,Value,IRExecutor}.swift`。翻译新增语句为指令（块标号落指令下标、跳转、条件跳转、挂起、续跑取回、取消查询）；任务执行改为「跑完 / 已挂起」两态，挂起时保留任务自己的子 `Dispatch`（槽表与帧栈都在堆上）并归还工作线程，目标结算后经 `FutureValue.whenResolved` 回调把任务交回队列续跑；`wait` 仍为阻塞；取消剪枝走同一续跑入口。
- 宿主 LLVM：`Sources/PiniBackendLLVM/CodeGen/{IREmitter,BuiltinInventory}.swift`。删除发射期自成的帧模式、让出点、`isSingleWordPayload` 与续跑块合成；按 IR 块逐块发射，帧槽按 IR 帧槽表取址，入口按 `resumeEntries` 分派，`suspend` 走新结果协议，`resumeBind` 走续跑取回；`wait` 的阻塞路径维持。
- 宿主入口：`ProgramRunner`、REPL、调试入口在装配前补 `IRValidator.check`，与发射路径同判。
- 示例与测试：新增 `Tests/PiniTests/AsyncStateMachineTests.swift`（IR 形态结构断言、解释与 LLVM 输出对照、让出观测计数）；新增覆盖 `if`、循环、`match` 分支、`try` 操作数、实参与表达式内 `await` 的合法示例并配 golden；原 `E6-010` 非法语料改判为合法或移除；`tools/examples-gate.py` 的并发示例通过。
- 判据：全部并发示例与新加对照夹具在 `pini run` 与 `pini run-llvm` 输出逐字节相同；具备 L1 的两条宿主通道在同一夹具上让出计数相同；元组载荷不再触发致命错；嵌套与表达式位置 `await` 可用且求值序一致；同步体与同步闭包内仍报 `E6-009`；非异步程序发射文本不变。

### 4. 自举通道

- IR 与校验：`packages/ir/src/api/{node,stmt,lower,validate,snapshot}.pini` 补齐成形后的形态、规则与快照；新增 `packages/ir/src/api/async_form.pini` 承载异步成形 pass（与宿主同范围：全位置 A-normal 化、清理物化、离场块），在 `lowerWorkspaceSliced` / `assembleModule` 出口调用；`contract_table.pini` 与生成器按新契约重取。
- 自举 eval：`packages/backend-eval/src/_internal/{code,dispatch,frame,tables,value}.pini`。新增语句翻译为指令，块标号与跳转复用既有 `opJump` / `opJumpIf`；`evalTaskDrive` 在 `blocked` 后退出并把线程归还，结算方经句柄行重新派发同一任务（任务自带 `EvalMachine`）；删除 `evalDoJoin` 对 `await` 的阻塞特判（`wait` 保持阻塞）；`evalUnwindCancel` 只做帧回退，清理由离场块执行；`yieldCount` 与运行时同一观测口径。
- 自举 LLVM：`packages/backend-llvm/src/_internal/{task,bodies,emit,externs,builtins,types}.pini` 与 `api/emit.pini`。删除 `awaitChunks` / `awaitResults` / `awaitIndex` 合成；按 IR 块发射，帧与结果协议与宿主同形；`join(.awaits)` 不再出现在发射输入。
- 结构后端：`backend-dump`、`backend-json`、`backend-c` 打印新节点与函数字段；能力普查与通道表重取。
- 诊断与示例：`packages/semantics/src/api/expr_check.pini` 去位置判定；`packages/diagnostics/src/_internal/codes.pini` 与诊断资源移除 `E6-010`；`tests/parity/diagnostics.tsv`、`diagnostic-disposition.tsv` 等由工具重取；`examples/README.md` 映射同步。
- 测试：`bash tools/build.sh`、`bash tools/test.sh .`、`python3 tools/conformance.py`；自举 eval 与 LLVM 的并发用例与宿主同结论；元组载荷经 `compile` 成功运行；嵌套与表达式位置 `await` 两通道输出与宿主一致。
- 判据：同一并发语料在宿主两通道与自举两通道输出一致；两条自举通道的让出计数与宿主同口径；不再有非法 LLVM 产出；`parity.py --check` 相关表自洽。

### 5. 取消离场

- 成形道次生成的取消离场块在本批接线生效：续跑入口先查取消位，经 `taskCancelled` 分支进离场块；离场块执行该点作用域链的物化清理后返回合成的 `err(CancelError)`。
- 宿主与自举的运行时、解释 / eval 驱动、两条 LLVM 通道接入同一续跑路径：取消挂起任务时标记取消、立即唤醒等待者、入队续跑离场；任务离场后归还帧与结果缓冲；不重复结算、不重复清理。
- 测试：挂起中取消触发 `defer` 与 `deinit` 恰一次、释放计数归零、等待者及时得 `err(CancelError)`；`joinWithin` 超时取消同路；父子取消树、`detach` 后取消各一例；四通道输出逐字节一致。
- 判据：上述用例四通道一致；无重复释放、无泄漏；取消路径不改变同步阻塞等待的既有行为。

### 6. 门禁收口

- 规范按事实订正：`docs/spec/pini-reference.md` §8.2 改写位置条款（删四形态与体那一层，写任意位置与求值序保留，删 `E6-010` 提及）、§8.3 与 §8.6 写取消离场清理一次后以 `err(CancelError)` 收束并清理挂起形态的失效描述；`docs/spec/runtime-abi.md` 重取任务族表、符号总数与零调用点表（删旧三槽任务族与 `pini_task_slot`）；`docs/spec/ir-contract.md` 计数与自举 `contract_table.pini` 重取。
- 文档与表：重取 `tests/parity/{channels,diagnostics,programs,runtime}.tsv` 与宿主 `examples/gate-baseline.tsv` / golden；`examples/README.md` 映射补齐；读数写入 `docs/plans/readings/` 对应件。
- 跨通道异步门禁：新增或扩展脚本把异步语料（示例加新增夹具）一次跑过四条执行通道，比对标准输出、退出码与让出计数（具备 L1 的通道之间计数一致，降级通道只比输出），任何一列不一致即红；同时断言 `await` 用例不再落入发射期拒收与致命错。
- 门禁清单：宿主 `swift test`、`tools/examples-gate.py`、`tools/ir-contract-check.py`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/check-comment-lint.py`、`tools/check-doc-links.sh`、`tools/host-profile-check.py`；自举 `bash tools/build.sh`、`bash tools/test.sh .`、`python3 tools/conformance.py`、`python3 tools/parity.py --check --full`、`tools/gen-ir-contract-table.py --check`、诊断与 IR 契约生成器核对。
- 两仓顺序：宿主按「形态契约 → 运行时承载 → 宿主通道 → 自举通道 → 取消离场 → 门禁收口」落 `main` 并升种子；每一批两仓各一笔主题互指对方仓名与主题；旧符号与旧诊断码只在本批删除。

## 五、验收判据

- 可恢复体在 IR 中显式可见：两块编译器的异步函数都只产出帧槽表、块与跳转、挂起点与续跑入口；后端源码里不再有发射期自成的帧、续跑点与载荷宽度判定。
- 四条执行通道（宿主解释器、宿主 LLVM、自举 eval、自举 LLVM）对全部异步语料输出、退出码逐字节一致；非法程序的诊断码在四条通道一致。
- 让出：四条通道都宣称 L1，同一夹具的让出计数一致；无 L1 的合规降级通道（能力位关闭或合成后端）只比输出，结果不变。
- 载荷：标量、`String`、含计数成员结构体、元组、Optional、嵌套 Result 的返回与 `await` / `wait` / `joinWithin` / `joinAll` 在四条通道都正确；份额无泄漏、无双重归还。
- 位置：块内、循环、`match`、`try`、实参与表达式内的 `await` 可用且求值序一致；同步体与同步闭包内仍报 `E6-009`；`E6-010` 在两仓诊断与文档中不再存在。
- 取消：挂起态取消执行清理恰一次后以 `err(CancelError)` 收束；等待者及时得该错误；四条通道一致。
- 回归：同步函数与不含异步函数的程序，其 IR、发射产物与输出与改动前逐字节相同。
- 两仓全部门禁通过，工作区干净，旧符号与零调用点表收口，种子与首代产物清单同步。

## 六、风险与非目标

| 风险 | 处置 |
|---|---|
| A-normal 化改变求值序、短路或陷阱发生点 | 契约写清求值序与陷阱去留；用带副作用日志与除零夹具逐表达式形态对照四条通道 |
| 清理物化在各出口边放大代码量或重复执行 | 成形记录作用域链，每条出口边只挂一次；`defer` / `deinit` 计数用例与验证器结构规则兜底 |
| 取消离场与正常运行路径重复结算或重复清理 | 运行时状态机统一由取消标记驱动续跑；等待者在标记时立即唤醒；重复取消、重复入队用例压测 |
| 结果缓冲与钩子的份额错误（尤其聚合与 `detach` 不消费） | 沿用元素钩子 ABI 与零泄漏直测；四条通道同一套份额用例；发射层不得自行释放或省略钩子 |
| 两套编译器（Swift 与 Pini）的成形结果漂移 | 同一契约规则与同一套阴性夹具；语料只比行为与诊断码，IR 结构按规则断言，不做跨编译器文本对比 |
| 旧符号删除过早导致自举构建断裂 | 新符号为终态、旧符号保留至两侧切换完成；宿主先合 `main` 并升种子，再切自举；收口批删旧并重取计数 |
| 异步体局部全量上帧带来的内存增大 | 属正确性优先的保守选择；帧随任务完成或取消离场归还；活跃变量裁减若做，也只在成形道次内做，不由后端裁 |
| 让出观测不一致导致「输出相同」掩盖让出缺失 | 统一观测口径与计数判据；四条通道各自报告，跨通道门禁显式比对 |

非目标（沿用既有并发模型边界）：有栈协程与栈切换；抢占与公平性；把 `wait` 改为非阻塞；可让出式通道 / 锁等待；锁与条件变量等待被取消打断；异步闭包（闭包体内 `await` 仍报 `E6-009`）；异质通道 `select` 与发送侧 `select`；调度器语言面接口（未递交）；`embedded_min` 的并发支持；死锁检测；改变结构化并发与失败上浮语义。

## 七、已确认决策

- **形态归属**：可恢复体用「块与跳转 + 帧槽表 + 续跑入口」的 IR 形态表达；由共享 IR 层的一个中端道次一次性成形，后端只翻译。
- **成形入口**：成形在两个降载漏斗的最后一步无条件运行；只改 `isAsync` 函数，同步路径与同步 IR 逐字节不变。
- **帧归属**：异步体的局部与形参全量登记帧槽表（帧布局是 IR 事实，后端只算字节偏移不改槽位）；活跃变量裁减如做，留在成形道次。
- **让出归能力位**：`suspend` 语义由契约定；能否真让出由后端能力位定，不能让出时原地阻塞取回结果、语义不变；四条执行通道在本计划完成后都具备 L1。
- **载荷归类型**：异步结果按 IR 的 `Result<T, ErrorValue>` 实际类型经运行时结果缓冲传输与归还；单字擦除约定退役。本轮直接做类型化结果缓冲，不先走「类型层诊断拒绝聚合载荷」的过渡。
- **取消归离场**：挂起态取消走取消离场块，清理恰一次后以 `err(CancelError)` 收束；本轮纳入。
- **位置与上下文**：`await` 本轮一步放开到全部表达式位置，`E6-010` 删除；`E6-009` 与最近体原则保留。
- **能力边界**：无并发能力的后端在能力选型处拒收，不在发射中途拒绝；结构后端只打印不执行。
- **脚手架来源**：线程池、就绪队列、挂起续跑协议、整帧分配、份额钩子与解释器骨架均复用仓内既有物（见「脚手架与可行性」）；本轮不新增外部 C 依赖，外部库只作设计参照。

本计划无待决项，可按批次开工。
