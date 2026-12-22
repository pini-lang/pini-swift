# Pini 并发库与通道计划（2026-12-22）

判据一句话：在语言内标准库建立并发模块，引入内建泛型通道 `Chan<T>` 与常用同步构件（`WaitGroup`、`Semaphore`、`Once`、`Barrier`），并让阻塞、关闭、取消、超时与多路等待在宿主种子与自举实现的解释、LLVM 通道上语义一致。

本件是本次改造的唯一计划载体，只写现况与未来；读数、过程与教训记入提交记录与 `readings/`，本件不预填。

## 一、现况基线

| 面 | 现况 |
|---|---|
| 异步与任务 | `=>` 标记异步函数（体内同步写法、`ok`/`err` 承载结果），`wait` 只许同步体、`await` 只许异步体的四类顶层语句位，`detach`、`cancel`、`joinAll`、`joinWithin`、`isCancel`、`sleep`；`Future<T, Error>` 与 `Result<T, ErrorValue>` 已定 |
| 同步原语 | 规范 §8.8 只有 `Mutex.withLock` 与 `AtomicI32` / `AtomicI64` / `AtomicBool` 的 `load` / `store` / `add` / `cas`；明确不做 lock/unlock 手配对、`tryLock`、读写锁与弱序 |
| 跨任务约束 | `object` 引用类型不得越过 `=>` 边界（`E4-013`）；可跨任务共享的并发对象只能是不透明句柄（inert 份额，如 `Mutex`、`Atomic*`、`Future`）或只持有这类句柄的值 struct；取消是协作式的 |
| 运行时 ABI | `docs/spec/runtime-abi.md` 登记 159 个符号；`pini_cond_*` 族已导出但语言面无入口；任务、锁、原子、时钟族已就绪 |
| 实现落差 | `pini-bootstrap`（默认 `pini`，自举实现）的解释通道与 LLVM 发射面均接通 `Mutex.withLock` 与原子四法；`pini-swift`（规范与计划落点兼 Swift 宿主种子）只有类型与内建表，`withLock` 无降载、执行与发射，LLVM 发射面无同步符号，原子解释执行用宿主堆格近似 |
| 标准库 | `pini-bootstrap/stdlib/src/api/{core,algorithms,error}.pini` 与 `pini-swift/Sources/PiniSyntax/Resources/stdlib.pini` 均无并发模块；两份副本分别服务自举构建与宿主种子 |
| 占位 | 宿主 `TypeChecker` 与 `TypeInference` 在 `wait`/`await` 处有名为 `Chan`、按两形参写的操作数判定；`Chan` 未登记为内建类型，也无实现，不是现况能力 |
| 任务线程 | 宿主解释器 `TaskScheduler` 池宽 `max(4, 核数×2)`，`spawn` 在调用线程同步等信号量；宿主运行时 `_PiniWorkerPool` 硬上限 `max(64, 核数×8)`，满宽后只排队不起线程；自举解释器每任务一条线程，无池上限 |
| 取消机制 | 宿主解释器走 `FutureValue.cancelHandlers`；宿主 LLVM 走运行时 `_PiniTaskBox.cancelled` 与 join 唤醒；自举解释器走 `EvalTask.cancelRequested`（`evalCancelHandle`），不经运行时任务 ABI；三套互不相通，阻塞在原生条件变量上的线程收不到取消 |

注意 `pini-swift` 改动 `Sources/` 后须合回其 `main` 再在 `pini-bootstrap` 升种子；未升种子前，宿主种子编不过含新内建类型的自举语料。两份标准库副本需同批同步，否则宿主与自举的输出会分叉。

## 二、目标架构与约定

### 1. 分层落位

- **运行时原语层**：`Sources/PiniRuntime/PiniRuntime.swift` 新增通道句柄 `_PiniChanBox`：构造录入元素宽度与标签、队列按固定宽度搬字节、聚合元素登记 retain/release 钩子（沿用数组元素 ABI）；新增 `pini_chan_*` 族；任务取消经「取消唤醒」通知阻塞的通道等待者（见 §2.4）；`Condvar` 复用既有 `pini_cond_*`，仅补 `pini_cond_timedwait`，且 `pini_cond_new` 改以 `CLOCK_MONOTONIC` 属性建条件变量，定时等待与 `pini_monotonic_millis` 同钟（「时钟口径」）。新符号同批登记进 `docs/spec/runtime-abi.md` 并更新符号总数与零调用点表。
- **句柄拼写**：不透明句柄的 IR 拼写统一 `ptr`；新通道族 C 符号收/回 `ptr`；既有锁、条件变量族维持 `Int64` 句柄签名，发射层在调用点按现有口径在 `ptr` 与 `Int64` 之间转换。
- **编译器语言层**：新增内建泛型不透明类型 `Chan<T>`（IR 类型 `.chan(element:)`，份额类 inert，LLVM 拼写 `ptr`）与内建 `Condvar`（inert 句柄）。宿主 Swift 编译器与自举编译器同形落地；每侧两条执行通道（解释与 LLVM）都要支持构造、成员调用、元素搬运钩子与结果回填。新发射声明按「未使用则 IR 逐字节不变」的既有契约条件出现。`docs/spec/ir-contract.md` 的类型与节点计数及生成表同批更新，`tools/ir-contract-check.py` 保持通过。
- **标准库层**：自举仓新增 `stdlib/src/api/concurrency.pini`（标准库装配按目录扫描，入口 `core.pini` 排最前，新文件自动纳入）；宿主仓在 `Sources/PiniSyntax/Resources/stdlib.pini` 尾部增补同内容段落；两处同步维护。构件以持有句柄的值 struct 提供，可跨任务传递且不触 `E4-013`。
- **规范与示例层**：`docs/spec/pini-reference.md` 第 8 章新增通道一节（含「元素边界」与「超时口径」）并在 §8.8 补 `Condvar`；`examples/README.md` 映射表登记新示例；新示例配逐字节 golden。

### 2. 通道接口约定

| 成员 | 签名 | 语义 |
|---|---|---|
| 构造 | `Chan<T>()` | 无界队列，发送不因容量阻塞 |
| 构造 | `Chan<T>(capacity: I32)` | 有界队列，容量须大于零；非正容量走运行时陷阱 |
| 发送 | `send(value: T) -> Result<(), ErrorValue>` | 有界且已满时阻塞；成功 `ok(())` |
| 接收 | `recv() -> Result<T, ErrorValue>` | 空时阻塞；关闭且队列已空后持续以非取消 err 返回；成功 `ok(v)` |
| 关闭 | `close() -> ()` | 幂等；关闭后不再接受发送，已入队元素仍可被接收完 |
| 判关 | `isClosed() -> Bool` | 只读状态 |
| 计数 | `len() -> I32` | 当前队列中的元素数 |

- **失败分流**：取消（任务被 `cancel` 或被 `joinWithin` 超时归约）返回 `isCancel` 为真的 err；已关闭返回非取消 err。`send` / `recv` 的非取消 err 只有「已关闭」一类，不使用消息文案作契约。
- **超时口径**：`select` 的 `timeoutMs` 负值一直等、零值非阻塞、正值限时；`sendWithin` / `recvWithin` 同规（负值一直等、零值只试一次不等待、正值限时），超时与取消同构返回取消 err；`Condvar.waitWithin` 的 `ms <= 0` 不进入等待、直接答假。所有毫秒超时按单调钟计。
- **元素所有权**：`send` 把元素的一份份额移入队列，`recv` 把一份份额交给调用方；标量按字节搬运，`String` / 集合 / 枚举等计数族按既有份额规则移交，聚合元素（含计数成员的元组、含句柄或枚举的结构体）走元素钩子逐成员保留与归还。
- **元素边界**：元素类型不得含 `object`（含嵌套于 struct 字段、容器、元组与泛型实参），类型层在 `Chan<...>` 类型与 `send` 实参处拒收并给专用诊断码（宿主两份诊断资源与自举诊断包同批登记）；理由与 `E4-013` 一致——可变引用不得借 inert 句柄跨任务共享。含 inert 句柄（`Mutex`、`Condvar`、`Atomic*`、`Chan`）的值 struct 不是 `object`，可跨任务传递与作为元素。
- **份额回退**：`pini_chan_send` 仅在状态 0 接管元素份额；状态 1/2（已关闭、已取消）不消费元素，份额留在调用方由发射层释放。`pini_chan_recv` 仅在状态 0 写出元素并移交一份份额，非零时结果缓冲未定义、调用方不得读。`trySend` 答假、`tryRecv` 答 nil 时同规不消费。
- **通道 ABI**：`pini_chan_create(elemBytes, elemTag, capacity)` 录入元素宽度与标签并分配句柄，`capacity` 为 `0` 无界、正数有界、负数走运行时陷阱；`pini_chan_set_element_hooks(chan, retain, release)` 与数组同规、须在首次写入前登记；`pini_chan_send(chan, bytes, tag, outErr)`、`pini_chan_recv(chan, outBytes, outErr)` 沿用数组元素 ABI。`pini_chan_select(handles, count, timeoutMs, outIndex, outPresent, outBytes, outErr)` 的 `outPresent` 区分有值（1）与已关闭且排空（0，语言面答 `nil`）；状态码 `0` 成功、`1` 已关闭、`2` 已取消，非零时写 `outErr`，为零时不碰它。
- **`wait` / `await` 不变**：只接受 `Future`，不把 `Chan` 当可等待对象；宿主 `TypeChecker` / `TypeInference` 中两形参 `Chan` 的占位判定按 `Chan<T>` 单形参登记并删去可 join 分支。
- **多路成员**：`trySend`、`tryRecv`、`sendWithin`、`recvWithin` 与 `select` 归「多路等待」批，接口见该批；多路成员共用同一状态码与「份额回退」约定。

### 3. Condvar 与库构件约定

- `Condvar()` 构造不透明句柄；方法 `wait(mutex: Mutex)`（阻塞，调用时须持有该锁，释锁与重新持锁由运行时原子完成）、`waitWithin(mutex: Mutex, ms: I32) -> Bool`（超时答假）、`notify()`、`notifyAll()`。须在同一把锁的 `withLock` 闭包体内调用，误用不做静态检测与运行期诊断，与 §8.8 的死锁不自查同规。
- **构造分派**：`Chan<T>()` 与 `Chan<T>(capacity: I32)` 同名重载由内建构造表按元数与标签分派（宿主类型层构造解析与自举 `builtins.pini` 构造签名各补分支）；显式类型实参沿用 `Array<T>()` 与泛型盒构造的既有路径；`Condvar()` 与 `Mutex()` 同为零参直构。
- **跨句柄形参**：`Condvar.wait` / `waitWithin` 的 `mutex: Mutex` 是内建方法接收另一类句柄，宿主 `TypeAnnotation` 与自举 `BuiltinShape` 各加句柄形参兼容规则，不得走 `Any` 放宽。
- 条件变量等待不承诺被任务取消打断（与取锁阻塞同规）；通道的阻塞 `send` / `recv` 承诺可被取消唤醒并返回取消 err。
- 构件：`WaitGroup`（`add`、`done`、`wait`）、`Semaphore`（`acquire`、`release`、`tryAcquire`）、`Once`（`run(f)`）、`Barrier`（`wait`）。`WaitGroup()` 与 `Once()` 零参直构；`Semaphore` 与 `Barrier` 经同文件工厂函数 `makeSemaphore(permits)`、`makeBarrier(parties)` 创建。字段为 `Mutex`、`Condvar`、`AtomicI32` 句柄，默认字段按每个实例新建句柄；若后端对默认字段表达式有限制，改用同文件工厂函数补口，不改 `object`。
- 运行时新增 `pini_cond_timedwait(cond, mutex, ms) -> i32` 供 `waitWithin`（超时答非零、成功答零，`pini_cond_new` 按「时钟口径」以 `CLOCK_MONOTONIC` 建条件变量）；`notify` 落到 `pini_cond_signal`，`notifyAll` 落到 `pini_cond_broadcast`。

### 4. 取消唤醒与阻塞上限

- **取消唤醒**：`Chan` 的阻塞 `send` / `recv` / `select` 与 `sendWithin` / `recvWithin` 承诺被任务取消（手动 `cancel` 或 `joinWithin` 超时归约）及时唤醒并返回取消 err；`Condvar.wait` / `waitWithin` 不承诺。三条任务实现各自接同一语义：
  - 宿主运行时：`_PiniTaskBox` 增唤醒登记表（受其 `cond` 保护），`_piniTaskCancelBox` 置位取消后遍历触发；通道等待进入 pthread 等待前把「广播通道条件变量」登记到当前任务，醒来与正常返回都注销，被唤醒后先读取消位答状态 2。
  - 宿主解释器：通道等待经 `currentFuture?.onCancel` 登记广播；醒来先查 `FutureValue.isCancelled`，答 `CancelError`。
  - 自举解释器：`evalCancelHandle`（手动取消与超时归约同口）置位时触发等待表；eval 把通道等待的唤醒句柄或取消令牌交给运行时登记，取消或超时广播唤醒，结算仍由 eval 账目负责。
- **阻塞上限**：阻塞等待占 OS 线程，不承诺让出式等待。宿主解释器 `TaskScheduler.spawn` 改为入队派发（不在调用线程等信号量），池线程按需增长到与宿主运行时同口径的硬上限 `max(64, 核数×8)`；自举解释器每任务一线程不受此限。规范与示例声明该上限；示例与常规测试同时阻塞在通道上的任务数不超过 8，压力用例在上限内验证「取消唤醒」，超过硬上限的阻塞并发不进承诺（非目标）。

### 5. 时钟口径与句柄拼写

- **时钟口径**：`Condvar.waitWithin`、`sendWithin`、`recvWithin`、`select` 的毫秒超时统一按单调钟计；条件变量在创建时设 `CLOCK_MONOTONIC` 属性，与 `pini_monotonic_millis` 同源。
- **句柄拼写**：`.chan` / `.condvar` 的 LLVM 拼写均为 `ptr`；`pini_chan_*` 收/回 `ptr`；既有 `pini_mutex_*` / `pini_cond_*` 签名不改（`Int64` 句柄），发射层按现有口径转换。

## 三、批次与改动面

### 1. 宿主补齐

让宿主种子在 §8.8 同步原语上与自举实现追平，使并发库在宿主 `run` 与 `run-llvm` 可运行、可验收。

- `Sources/PiniIR/IR/IRLowerer.swift`：`Mutex.withLock` 降成取锁—调闭包—释锁三段控制流，闭包全部正常出口在释锁前收口；`defer` 在锁闭包内按既有规则先于释锁展开。
- `Sources/PiniHost/Interpreter/{Dispatch,Code,Value,IRExecutor}.swift` 与 `Sources/PiniHost/Runtime/RuntimeOps.swift`：`Value` 增 `Mutex` / 原子句柄形态并覆盖打印、相等与释放分派；补 `Mutex` 值与 `withLock` 执行；宿主解释器原子操作走真正的 `seq_cst` 原子，`load` / `store` 不再裸 `pointee` 读写。
- `Sources/PiniBackendLLVM/CodeGen/BuiltinInventory.swift` 与 `IREmitter.swift`：登记并发射 `pini_mutex_new` / `pini_mutex_lock` / `pini_mutex_unlock` 与 `pini_atomic_new` / `pini_atomic_load_i64` / `pini_atomic_store_i64` / `pini_atomic_add_i64` / `pini_atomic_cas_i64`；声明按使用条件出现；`pini_mutex_*` 的 `Int64` 句柄与 IR `ptr` 按「句柄拼写」转换。
- 测试：`Tests/PiniTests/SyncPrimitiveTests.swift` 新增锁互斥、闭包各出口释锁、原子争用加不丢更新的用例。

完成判据：同一并发用例在宿主 `run` 与 `run-llvm` 输出一致且与自举两条通道一致；`swift test` 全绿；不碰同步原语的程序 IR 不变。

### 2. 通道原语

- 规范：`docs/spec/pini-reference.md` 第 8 章新增通道条款（构造、成员、阻塞与唤醒、关闭与排空、取消与超时、元素边界、示例）；`docs/spec/runtime-abi.md` 登记 `pini_chan_create`、`pini_chan_set_element_hooks`、`pini_chan_send`、`pini_chan_recv`、`pini_chan_select`、`pini_chan_close`、`pini_chan_is_closed`、`pini_chan_len` 并更新总数、族表与零调用点表；`docs/spec/ir-contract.md` 的 IRType/节点计数与生成表同步更新。状态码与签名按「通道 ABI」：`create` 收 `elemBytes`/`elemTag`/`capacity`，`send` 仅在状态 0 接管份额，`select` 带 `outPresent` 区分有值与已关闭排空。
- 运行时：`_PiniChanBox` 持锁、条件变量、固定宽度字节队列、容量、关闭位与等待者记账；`pini_chan_create` 录入元素宽度/标签/容量，等待队列支持无界与正容量有界；阻塞等待按「取消唤醒」在任务侧登记并在醒来或返回时注销，取消时唤醒并返回状态 2；`pini_chan_send` / `pini_chan_recv` 只搬字节，份额交接与「份额回退」按「通道接口约定」执行；`pini_chan_set_element_hooks` 与数组同规，须在首次写入前登记；`pini_chan_select` 单等待点持多通道唤醒登记，锁序按句柄地址固定。
- 宿主编译器：`PiniSemantics/Common/BuiltinRegistry.swift`（`Chan` 构造两形态与成员声明、`containerPlaceholders` 增 `Chan: ["T"]`）、`TypeChecker.swift`（`builtinTypesWithMembers` 增 `Chan`、构造分派、对象元素拒收）、`TypeInference.swift`、`PiniIR/IR/{IRNode,IRLowerer,IRShare,IRValidator,IRPrinter}.swift`、`PiniBackendLLVM/CodeGen/{BuiltinInventory,IREmitter}.swift`、`PiniHost/Interpreter/{Dispatch,Code,Value,IRExecutor,TaskScheduler}.swift`、`PiniHost/Runtime/RuntimeOps.swift`；`TaskScheduler.spawn` 按「阻塞上限」改入队派发并上浮池上限。
- 自举编译器：`packages/semantics/src/api/{builtins,type,annotation,expr_check,expr_infer,call}.pini`、`packages/ir/src/api/{type_map,node,expr,lower,validate,share,snapshot}.pini`、`packages/runtime-api/src/api/runtime.pini`（通道外部块与文件头符号计数）、`packages/backend-eval/src/_internal/{foreign,builtin,code,dispatch,tables,value,debug}.pini`、`packages/backend-llvm/src/_internal/{builtins,bodies,externs,types,glue}.pini`；自举 eval 取消唤醒按「取消唤醒」接同一等待表。
- 诊断：对象元素拒收的新诊断码同批改 `pini-bootstrap/packages/diagnostics` 与宿主两份诊断资源（`Sources/PiniSemantics/Resources/Diagnostics.zh.toml` / `Sources/PiniSemantics/Resources/Diagnostics.en.toml`）及自举发码表。
- 示例：`examples/concurrency-channel.pini`（生产者—消费者）、`examples/concurrency-channel-close.pini`（关闭与排空）、`examples/concurrency-channel-element.pini`（`String` 与结构体元素跨任务传递，输出确定）；登记 `examples/README.md` 映射表并补 golden。

完成判据：两侧实现的解释与 LLVM 通道均跑通无界/有界阻塞、关闭排空、取消唤醒；手动 `cancel` 与 `joinWithin` 超时两路都在限时内返回 `isCancel` 为真的 err；聚合元素跨通道无泄漏与双释放，失败 `send` 按「份额回退」不泄漏；含 `object`（含嵌套）的元素类型与 `send` 实参在两侧编译器均被拒收；`Chan` 两形态构造与 `select` 的 `outPresent`/空通道阻塞按约定；并发阻塞数不超过「阻塞上限」声明；`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/ir-contract-check.py` 等式成立；一致性语料新增合法与非法用例。

### 3. 同步构件

- 规范：`docs/spec/pini-reference.md` §8.8 增 `Condvar` 类型与成员语义、持锁要求与误用不检测；`docs/spec/runtime-abi.md` 增 `pini_cond_timedwait` 并更新计数与「时钟口径」；`docs/spec/ir-contract.md` 补 `.condvar` 的类型计数。
- 运行时：`pini_cond_timedwait` 实现（超时答非零，成功答零；等待前由运行时原子释锁、返回前重新持锁；`pini_cond_new` 改以 `CLOCK_MONOTONIC` 建条件变量，定时等待与 `pini_monotonic_millis` 同钟）。
- 编译器：宿主与自举两侧按 `Mutex` 同形补 `Condvar` 的类型登记、构造、成员降载与发射，含「跨句柄形参」规则（`wait(mutex: Mutex)` / `waitWithin(mutex: Mutex, ms: I32)`）；`IRNode` 增 `.condvar` 并同步各穷举开关与 IR 契约表；同步符号发射按需出现。
- 标准库：自举新增 `stdlib/src/api/concurrency.pini`，宿主 `stdlib.pini` 追加同内容段落；实现 `WaitGroup`、`Semaphore`、`Once`、`Barrier`，全部内部状态由 `Mutex` + `Condvar` + `AtomicI32` 守护。
- 示例：`examples/concurrency-waitgroup.pini`、`examples/concurrency-semaphore.pini`、`examples/concurrency-once.pini`、`examples/concurrency-barrier.pini`，输出确定并配 golden；登记映射表。

完成判据：四个构件的示例在宿主与自举各两条通道输出一致；结构体跨任务传递合法（不报 `E4-013`）；`waitWithin` 超时返回假、`ms <= 0` 不等待答假、`notify` 与 `notifyAll` 唤醒正确；条件变量定时等待按单调钟计且 `Condvar.wait` 不被取消打断；两份标准库内容一致。

### 4. 多路等待

- 规范：通道成员增加 `trySend(value: T) -> Bool`（已满或已关闭答假，配 `isClosed` 分流）、`tryRecv() -> Optional<T>`（空或已关闭答 nil，配 `isClosed` 分流）、`sendWithin(value: T, ms: I32) -> Result<(), ErrorValue>`、`recvWithin(ms: I32) -> Result<T, ErrorValue>`（毫秒语义按「超时口径」，超时与任务取消同构，返回取消 err）；自由函数 `select(channels: Array<Chan<T>>, timeoutMs: I32) -> Result<(I32, Optional<T>), ErrorValue>`：`timeoutMs` 负值一直等、零值非阻塞；多个通道同时就绪取下标最小者；就绪通道已关闭且已排空时答 `ok((下标, nil))`，有值答 `ok((下标, some(值)))`，超时与取消返回取消 err。注意  `trySend` 答假后读 `isClosed` 再决定是否重试自带竞态，不作语义承诺。
- 运行时：新增 `pini_chan_select(handles, count, timeoutMs, outIndex, outPresent, outBytes, outErr) -> i32`，在一个等待点上持有多个通道的就绪通知，保证无丢唤醒；`outPresent` 为 1 时有值、0 时已关闭排空并对应 `nil`；等待按「取消唤醒」登记，取消时及时返回状态 2；`trySend` / `tryRecv` 不消费元素的「份额回退」同「通道 ABI」。
- 编译器：两侧补 `trySend` / `tryRecv` / `sendWithin` / `recvWithin` 成员与 `select` 自由函数的类型推断、降载与发射（参照 `joinWithin` 的通配实参推断与 `joinAll` 的字面量/变量双形态）；`trySend` / `tryRecv` 的非消费语义在发射层按「份额回退」处理。
- 示例：`examples/concurrency-select.pini`（就绪优先的确定输出、关闭通道事件）、超时与取消用例进各侧测试面；登记映射表并补 golden。

完成判据：`select` 就绪下标优先与超时/取消语义在四条通道一致；`trySend` / `tryRecv` 不阻塞且答假/答 nil 时元素份额不流失；`sendWithin` / `recvWithin` 超时与毫秒边界按「超时口径」返回取消 err；`select` 的 `outPresent` 两类事件与超时归约正确；ABI 计数与内建清单同步更新。

### 5. 门禁收口

- 文档：`examples/README.md` 映射表补全新示例与稳定性级别；`docs/spec/runtime-abi.md` 的族表、符号总数与零调用点表与实现对齐；`docs/spec/ir-contract.md` 的类型与节点计数与实现对齐；自举 `runtime-api` 文件头符号计数同步。
- 两仓顺序：宿主补齐与通道原语先在 `pini-swift` 合入 `main` 并升种子，再在 `pini-bootstrap` 同步 `seed/pin.toml` 与 `seed/bin.toml` 后跑自举全量；每批两仓各一笔主题互指对方仓名与主题。
- 门禁：先跑廉价前提（`seed-bin-check`、清夹具 `.build` 与锁目录、产物不旧于源码）；再跑 `tools/check-doc-links.sh`、`swift test`、`tools/examples-gate.py`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/ir-contract-check.py`、`tools/check-comment-lint.py`；自举侧 `bash tools/build.sh`、`bash tools/test.sh .`、`python3 tools/conformance.py`、`bash tools/selfhost.sh`、`python3 tools/parity.py --check --full`（同步 `tests/parity/channels.tsv` 等能力表）、`tools/diagnostics-parity-check.py` 与诊断及 IR 契约生成器核对。读数与新生成表差异记入 `readings/`。

## 四、验收判据

- 无界队列发送不阻塞；有界队列满时发送阻塞、空时接收阻塞，被唤醒后按入队顺序收到元素。
- 关闭幂等；关闭后接收方先取完已入队元素再收非取消 err；关闭后发送收非取消 err。
- 「取消唤醒」：四条通道上，阻塞在 `send` / `recv` / `select` 上的任务被手动 `cancel` 或 `joinWithin` 超时归约后在限时内醒来，收到 `isCancel` 为真的 err；`Condvar.wait` / `waitWithin` 不被取消打断。
- 「阻塞上限」：示例与常规测试同时阻塞在通道上的任务数不超过 8；并发阻塞数在「阻塞上限」声明的硬上限内不死锁。
- 标量、`String`、含计数成员的结构体元素跨通道发送接收后内容正确，不泄漏、不双释放；聚合元素钩子生效；失败 `send` 与 `trySend` / `tryRecv` 答假、答 nil 时按「份额回退」份额不流失。
- 「元素边界」：含 `object`（含嵌套）的元素类型与 `send` 实参在宿主与自举两编译器均被拒收并报专用诊断码；含 inert 句柄的值 struct 可跨任务传递且不报 `E4-013`。
- `WaitGroup` 计数归零唤醒全部等待者；`Semaphore` 许可数与互斥获取正确、`tryAcquire` 不阻塞；`Once` 闭包只执行一次且并发调用者都等到完成；`Barrier` 恰在全员到达后放行；`Condvar.waitWithin` 超时答假、`ms <= 0` 不等待答假、`notify` 与 `notifyAll` 唤醒正确。
- `select` 就绪通道下标最小优先、已关闭排空通道答 `nil`、超时与取消返回取消 err；`trySend` / `tryRecv` 不阻塞；`sendWithin` / `recvWithin` 的毫秒语义按「超时口径」，超时归约为取消；`Chan` 两形态构造（显式类型实参与容量标签）均可用。
- 所有示例在宿主与自举的解释、LLVM 通道输出逐字节一致（含 golden）；全量改动面门禁通过；`docs/spec/runtime-abi.md` 符号核对、内建清单核对与 `docs/spec/ir-contract.md` 契约核对等式成立；不碰并发的程序 IR 与发射不变。

## 五、风险与非目标

| 风险 | 处置 |
|---|---|
| 阻塞的 `recv` / `send` / `select` 占用 OS 线程，宿主任务池有硬上限，超过即挂 | 规范与示例声明「阻塞上限」；宿主解释器 `spawn` 改入队派发并把池上限上浮到与运行时同口径 `max(64, 核数×8)`；示例与常规测试并发阻塞数不超过 8；不承诺让出式通道等待，超上限阻塞并发不进承诺 |
| 「取消唤醒」在宿主运行时、宿主解释器、自举解释器三套任务机制各有入口，漏接任一处则该通道阻塞任务永不醒 | 按「取消唤醒」逐引擎接入并各自补取消唤醒用例；手动 `cancel` 与 `joinWithin` 超时两路在四条通道都测 |
| 元素含 `object` 会借 inert 句柄从通道跨任务共享可变引用 | 「元素边界」类型层拒收（含嵌套字段/容器/元组/泛型实参），两编译器诊断与非法语料同步 |
| 失败 `send` / `trySend` / `select` 的份额归属不清会漏份额或双释放 | 「份额回退」与 `out` 未定义约定写进 ABI，标量、`String`、结构体三类元素在失败路径各测 |
| 泛型元素 ABI 的 retain/release 钩子易漏份额或双释放 | 以标量、`String`、含计数成员的结构体三类元素跨通道对照，四条通道都测 |
| 两套编译器与两份标准库副本漂移 | 宿主先补齐并升种子；种子宿主测试与两仓一致性语料兜底；两份标准库同批同步 |
| 标准库结构体的默认字段求值或跨任务复制在后端存在未覆盖边界 | 「同步构件」批先用薄探针在两侧四条通道验证句柄字段值与跨任务传递，再铺开四个构件；不行则用同文件工厂函数补口 |
| `Condvar` 在未持锁时调用属于未定义用法 | 规范明示不做静态与运行期检测，与 §8.8 死锁不自查同规 |
| 多路等待的等待者跨多个通道注册存在丢唤醒与锁序死锁风险 | 运行时单等待点持多通道通知，锁序按句柄地址固定；丢唤醒压力用例进自举测试 |

非目标（遵循 §8.8 与既有并发模型边界）：读写锁、`tryLock`、lock/unlock 手配对、更弱内存序、抢占与公平性、异质通道 `select`、发送侧 `select`、可让出式通道等待；`wait` / `await` 语法与只接 `Future` 的约定不改。

## 六、已确认决策

- 通道形态取内建泛型 `Chan<T>`（非标准库薄封装）：类型安全、元素搬运与钩子有统一落点，并与宿主既有 `Chan` 占位对齐为单形参。
- 接收只走方法调用（`send` / `recv` 等），`wait` / `await` 保持只接 `Future`；占位判定同步清理。
- 范围按「宿主补齐」「通道原语」「同步构件」「多路等待」「门禁收口」全部推进，含 `select` 多路等待。
- 「取消唤醒」：三条任务实现各自接同一语义，阻塞 `Chan` 操作可被手动 `cancel` 与 `joinWithin` 超时唤醒；`Condvar.wait` / `waitWithin` 不承诺被取消打断。
- 「元素边界」：通道元素不得含 `object`（含嵌套），与 `E4-013` 同规在类型层拒收；只持 inert 句柄的值 struct 可作元素并跨任务传递。
- 「阻塞上限」：阻塞等待占 OS 线程、不做让出式等待；规范声明硬上限 `max(64, 核数×8)`，示例与常规测试并发阻塞数不超过 8，超上限不进承诺。
- 「份额回退」：`send` 仅在状态 0 接管元素份额，失败与非阻塞答假不消费元素；`recv` 非零状态不写结果缓冲。
- 「构造分派」：`Chan<T>()` 与 `Chan<T>(capacity: I32)` 同名重载由内建构造表按元数与标签分派。
- 「时钟口径」：条件变量与通道的毫秒超时统一按单调钟计。
- 「句柄拼写」：新通道族与 `.chan` / `.condvar` 的 LLVM 拼写统一 `ptr`，既有锁与条件变量族维持 `Int64` 签名并在发射层转换。
