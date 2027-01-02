import Foundation
// 字符串引用计数走裸内存上的原子格（`Atomic<Int32>` 的布局与 `Int32` 同宽），
// 读写无需额外锁；`Synchronization` 在 Apple 平台与 Linux 工具链上都有。
import Synchronization
// 陷阱帧：任务体里任一处陷阱长跳回任务体出口的落点，只能落在 C 帧里。
import PiniRuntimeC

// POSIX 线程本地存储（`pthread_key_t`）的取用口。与 `Sources/PiniHost/Common/ThreadLocal.swift`
// 用同一套系统头，理由相同：`Thread.current.threadDictionary` 只在 Apple 平台存在，
// 而运行时组件是**跨平台**目标（见 `Package.swift`）。
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif
// MARK: - 并发原语的 C ABI 面
// 语义对齐解释器后端（`joinFuture` 三态归一化、`makeJoinAllFuture` fail-fast、`closeScope` 有界
// override、`checkCancellation`）。`status`：0 = `out` 已写；1 = 未取得 `Result`（取消/超时）；空句柄/越界一律 panic。

/// 类型化任务结果布局描述：整块 Result 的字节数、ok / err 载荷偏移与成员钩子。
/// 运行时只按字节搬运并回调钩子，不解释具体类型；描述由发射层在派发点给出。
internal struct _PiniResultLayout {
    let bytes: Int
    let okOffset: Int
    let okBytes: Int
    let okTag: Int32
    let errOffset: Int
    let errBytes: Int
    let retain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
    let release: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
    let okRetain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
    let okRelease: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
}

/// 裸指针 → 聚合成员钩子函数指针；空指针答 nil（不握份额的布局不需要钩子）。
internal func _piniHook(_ raw: UnsafeMutableRawPointer?) -> (@convention(c) (UnsafeMutableRawPointer) -> Void)? {
    guard let raw else { return nil }
    return unsafeBitCast(raw, to: (@convention(c) (UnsafeMutableRawPointer) -> Void).self)
}

/// 任务盒 —— 解释器后端 `FutureValue` 在 C ABI 面的对应物。
/// 继承 `_PiniBox` 是刻意复用：`_piniRegister` / `_piniReleaseShare` 那套份额计数与释放
/// 对任务句柄同样成立，故不另造第二套生命周期。 注意  不参与 COW，谁也不该对它发 ensure_unique。
internal final class _PiniTaskBox: _PiniBox {
    /// 阻塞 join 的等待 / 唤醒。
    /// 与 `FutureValue.wait()` 同构，但用 `NSCondition` 而非 `DispatchGroup`：后者为每个等待者引入一次队列
    /// 跳转，而等待者往往就是同后端上的发射代码。 行不通  所有状态改动都在本锁下 —— 否则丢唤醒。
    let cond = NSCondition()

    /// 是否已决（`ok` / `err` 之一已写入）。三槽在**未决**时无意义。
    var resolved = false
    /// 结果三槽：槽 0 = tag（`ok=0` / `err=1`）· 槽 1 = ok 载荷 · 槽 2 = err 载荷，
    /// 载荷一律**擦除为 i64 宽度**。
    ///  行不通  本层**不解释**它们的语义，只搬运 —— 解释权在发射层。
    var resultTag: Int64 = 0
    var okPayload: Int64 = 0
    var errPayload: Int64 = 0

    /// 协作式取消标志。 行不通  取消**不强杀** —— 与解释器后端一致：worker 在下一个检查点
    /// （`pini_task_is_cancelled`）自行提前结束，故取消是**最终一致**的。
    var cancelled = false

    /// 阻塞通道等待的唤醒令牌：取消置位时同步触发，等待者据此醒来读到取消位。
    let cancelToken = _PiniCancelToken()

    /// 取消树的边（照 `FutureValue`：**父强持有子、子弱引用父**，避免保留环）。
    weak var parent: _PiniTaskBox?
    var children: [_PiniTaskBox] = []

    // MARK: 任务体（`pini_task_spawn` 记入）

    /// 体的 wrapper / code / env（任务体实参，原样存下）。
    var wrapper: UnsafeMutableRawPointer?
    var code: UnsafeMutableRawPointer?
    var env: UnsafeMutableRawPointer?

    /// 类型化结果布局：派发点传入、运行时按字节搬运。
    var resultLayout: _PiniResultLayout?
    /// 运行时持有的结果缓冲：spawn 时按布局整块分配并清零，体直接写入；盒销毁或交还时释放。
    var resultBuffer: UnsafeMutableRawPointer?
    /// 缓冲里是否已写入合法 Result：体跑完置真；取消后未跑完为假，归还时跳过钩子。
    var resultValid = false

    /// 体是否已让出（wrapper 返回非 `0`）。
    ///  行不通  它不是结束状态：让出后 `future` 仍未决，由续跑方决出。记它只为让「体让出过」可被外部观测，
    /// 否则本层的让出是静默的。
    var suspended = false

    /// 体已经跑过（无论跑完还是让出）。防同一句柄被跑第二次。
    var bodyStarted = false

    // MARK: 可恢复帧

    /// 指向自己的句柄。 重要  只为**续跑**存在：决出方手里是「等待者盒子」，而起一条线程重入体需要
    /// 的是**句柄**（`_piniTaskRunBody` 的实参）⇒ 没有它就得反查登记表。
    var selfHandle: UnsafeMutableRawPointer?

    /// 我已经把控制流交还出去、正等 `awaiting` 决出。 行不通  它**不是**结束状态 —— `future` 仍**未决**。
    ///
    /// 弱引用：`awaiters` 反向持强引用，两者不成环（与 `parent` / `children` 同一套记账）。
    weak var awaiting: _PiniTaskBox?

    /// 正在等我决出的那些任务 —— 我决出或被取消时逐个**续跑**它们。
    var awaiters: [_PiniTaskBox] = []

    /// 体**正在跑**。防同一句柄被并发进入两次：续跑是**另一条线程**，与首次进入可能交错。
    var running = false

    /// 「决出方已经来叫过，但那时我还没让出」的**记号**（见 `_piniTaskResume`）。
    ///  行不通  它关的是一扇**丢唤醒**的窗，不是缓存：没有它，「等我的任务」会在窄缝里永远不再被调度。
    var resumePending = false

    /// 我此刻在就绪队列里等着被挑。
    ///  行不通  与 `suspended` 不是同一件事：后者说「体交出了控制流」，本位置说「已交给策略层、尚未被挑」
    /// —— 一个待挑的任务两者同时成立。它正是 `pini_task_state` 里「可跑」的落点；由入队写、出队清。
    var queued = false

    /// 帧是否已交还。幂等守卫 —— 「跑完」与「让出态被取消」两条路径都会来收，而**只能收一次**。
    var frameReleased = false

    /// 盒销毁：归还结果缓冲持有的份额并释放内存；没写入过合法结果时只释放内存。
    deinit {
        if let layout = resultLayout, let buffer = resultBuffer, resultValid {
            layout.release?(buffer)
        }
        resultBuffer?.deallocate()
    }
}

/// 句柄 → 任务盒。
/// 与 `pini_array_get` / `pini_dict_get` 同一条路：句柄是 `Unmanaged` 的裸指针，这里按具体子类取回
/// （`pini_dict_ensure_unique_at` 等处已是同一先例）。
internal func _piniTaskBox(_ h: UnsafeMutableRawPointer?) -> _PiniTaskBox? {
    guard let h else { return nil }
    return Unmanaged<_PiniTaskBox>.fromOpaque(h).takeUnretainedValue()
}

/// 写 `Result` 三槽（**唯一**写入点，避免三处各写各的）。
/// `out` 由调用方提供、至少 24 字节。
internal func _piniWriteResult(_ out: UnsafeMutableRawPointer?, tag: Int64, ok: Int64, err: Int64) {
    guard let out else { return }
    out.storeBytes(of: tag, toByteOffset: 0, as: Int64.self)
    out.storeBytes(of: ok, toByteOffset: 8, as: Int64.self)
    out.storeBytes(of: err, toByteOffset: 16, as: Int64.self)
}

/// 按标签与钩子给一段内联载荷加一份份额：聚合走成员钩子，其余走标签表。
internal func _piniRetainPayload(
    _ bytes: UnsafeRawPointer, tag: Int32, hooks: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
) {
    if _PiniTag(rawValue: tag) == .aggregate {
        hooks?(UnsafeMutableRawPointer(mutating: bytes))
        return
    }
    _piniRetainIfHandle(bytes, tag)
}

/// 把合成错误 `err(ErrorValue)` 写进类型化结果缓冲：整块清零、标签置一、错误箱指针落错误槽。
internal func _piniWriteTypedError(
    _ layout: _PiniResultLayout, to out: UnsafeMutableRawPointer, message: String, isCancel: Bool
) {
    memset(out, 0, layout.bytes)
    out.storeBytes(of: Int64(1), toByteOffset: 0, as: Int64.self)
    guard layout.errBytes == MemoryLayout<UnsafeMutableRawPointer>.size else {
        pini_panic(
            "Pini runtime error: typed task error slot is \(layout.errBytes) bytes; error values must be pointer-sized")
    }
    out.storeBytes(
        of: _piniMakeErrorValue(message, isCancel: isCancel),
        toByteOffset: layout.errOffset, as: UnsafeMutableRawPointer.self)
}

/// 类型化结果的一处视图：不装箱、不改份额，只按已决结果读判别式与载荷。
internal func _piniTypedResultTag(_ buffer: UnsafeMutableRawPointer) -> Int64 {
    buffer.load(fromByteOffset: 0, as: Int64.self)
}

/// 指针 → 不透明 i64 字（三槽的载荷宽度是 i64，句柄要按位型搬进去）。
internal func _piniWord(_ p: UnsafeMutableRawPointer) -> Int64 {
    Int64(bitPattern: UInt64(UInt(bitPattern: p)))
}

// MARK: - Result 的 err 载荷

/// 造一个 `ErrorValue` 枚举箱：头四格 + 标签 + 消息载荷，标签 0 普通、1 取消。
/// 消息存成只读带头串（rc == 0），随箱归还时空转；箱由名义箱分配器给出，份额走同一套计数。
internal func _piniMakeErrorValue(_ text: String, isCancel: Bool) -> UnsafeMutableRawPointer {
    guard let box = pini_nominal_alloc(40, 0) else {
        pini_panic("Pini runtime error: error box allocation failed")
    }
    box.storeBytes(of: Int32(isCancel ? 1 : 0), toByteOffset: 24, as: Int32.self)
    box.storeBytes(
        of: _piniStrConstant(text), toByteOffset: 32, as: UnsafeMutablePointer<CChar>.self)
    return box
}

/// 错误箱按三槽的字宽交出去：任务与 IO 的槽仍是 8 字节，指针按位型搬。
internal func _piniErrorWord(_ text: String, isCancel: Bool) -> Int64 {
    _piniWord(_piniMakeErrorValue(text, isCancel: isCancel))
}

/// 超时归约的消息文案；`nil` 的时限（`pini_task_join` 不设限）不会走到这里。
internal func _piniTimeoutText(_ timeoutMs: Int32?) -> String {
    "任务超时: \(timeoutMs ?? 0)ms"
}

/// `_pini_error_create("msg")` —— 陷阱帧自用的错误值构造；语言面构造已退标准库。
@_cdecl("_pini_error_create")
public func pini_error_create(_ message: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    _piniMakeErrorValue(message.map { String(cString: $0) } ?? "", isCancel: false)
}

/// 错误箱上的码：标签按基址加，或按静态码表查。无箱答 `0`。
@_cdecl("pini_error_code")
public func pini_error_code(
    _ box: UnsafeMutableRawPointer?, _ codes: UnsafePointer<Int32>?, _ base: Int32
) -> Int32 {
    guard let box else { return 0 }
    let tag = box.load(fromByteOffset: 24, as: Int32.self)
    if let codes { return codes[Int(tag)] }
    return base + tag
}

/// `calc_strerror` 的三个固定答案。进程期常驻：C 侧拿到的是静态地址， 行不通  不归调用方释放。
nonisolated(unsafe) private let _piniFixedErrorNames: (success: UnsafePointer<CChar>, unclassified: UnsafePointer<CChar>, cancelled: UnsafePointer<CChar>) = {
    func permanent(_ text: String) -> UnsafePointer<CChar> {
        let bytes = Array(text.utf8CString)
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count)
        buffer.initialize(from: bytes, count: bytes.count)
        return UnsafePointer(buffer)
    }
    return (permanent("success"), permanent("unclassified error"), permanent("cancelled"))
}()

/// 导出面的 `calc_strerror`：码 → 名字。固定码 `0`/`1`/`2` 先答，其余按表线性查（错误集通常几十条，
/// 线性扫比维护「表必须有序」这条隐式不变量便宜）。查不到答 NULL，是否兜底由 C 侧决定。
@_cdecl("pini_error_lookup")
public func pini_error_lookup(
    _ code: Int32, _ codes: UnsafePointer<Int32>?, _ names: UnsafePointer<UnsafePointer<CChar>?>?,
    _ count: Int32
) -> UnsafePointer<CChar>? {
    switch code {
    case 0: return _piniFixedErrorNames.success
    case 1: return _piniFixedErrorNames.unclassified
    case 2: return _piniFixedErrorNames.cancelled
    default: break
    }
    guard let codes, let names else { return nil }
    var index = 0
    while index < Int(count) {
        if codes[index] == code { return names[index] }
        index += 1
    }
    return nil
}

/// `e.message` / `print(e)` —— 错误箱的消息载荷。
/// 返回的是箱内的只读带头串， 行不通  调用方不得释放；指针在箱存活期内稳定。
/// 无箱答空串。
@_cdecl("pini_error_message")
public func pini_error_message(_ box: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let box else { return _piniEmptyCString }
    return box.load(fromByteOffset: 32, as: UnsafeMutablePointer<CChar>.self)
}

/// 无载荷 err 槽的空消息（进程期只读带头串，同样不归调用方释放）。
nonisolated(unsafe) private let _piniEmptyCString: UnsafeMutablePointer<CChar> = _piniStrConstant("")

/// 阻塞等待任务决出（或被取消）。
///
/// - Returns: `true` = 已决或被取消 · `false` = **超时**（`join_within` 用）。
internal func _piniTaskWait(_ box: _PiniTaskBox, timeoutMs: Int32?) -> Bool {
    box.cond.lock()
    defer { box.cond.unlock() }
    if box.resolved || box.cancelled { return true }
    guard let ms = timeoutMs else {
        while !box.resolved && !box.cancelled { box.cond.wait() }
        return true
    }
    let deadline = Date(timeIntervalSinceNow: Double(max(0, ms)) / 1000.0)
    while !box.resolved && !box.cancelled {
        if !box.cond.wait(until: deadline) { return false }
    }
    return true
}

/// 递归取消（照 `FutureValue.cancel()`）。
///  行不通  先取快照、解锁、再向下传播 —— 持锁递归会与剪枝的反向加锁（子 → 父）形成锁序死锁。
/// 解释器后端的 `cancel()` 也是这个形状。
internal func _piniTaskCancelBox(_ box: _PiniTaskBox) {
    box.cond.lock()
    if box.cancelled { box.cond.unlock(); return }
    box.cancelled = true
    let kids = box.children
    let wasSuspended = box.suspended
    if !wasSuspended { box.resumePending = true }
    box.cond.broadcast()   // 唤醒阻塞中的 join —— 它读到标志后归一为 err(CancelError)
    box.cond.unlock()
    // 阻塞在通道上的体收不到 `cond` 广播（等的是通道自己的条件变量），经令牌单独唤醒。
    box.cancelToken.trigger()
    // 等我的那些任务：我已经被取消 ⇒ 它们的等待应当**现在**归约为 `err(CancelError)`，
    // 而不是等我（永不）决出。它们醒来后走的是 `pini_task_await_typed` 的「已决 ⇒ 直线取值」那条路。
    _piniTaskResumeAwaiters(box)
    // 挂起中的任务走取消离场：唤醒等待者之后把挂起的任务交回队列续跑，由体在续跑入口查取消位并清理后退场；
    // 帧由离场体跑到终点后交还。置位与入队同在本锁区内，避免续跑线程带着半截状态进入体。
    if wasSuspended && !box.frameReleased {
        if _piniTaskOffer(box) { _piniTaskScheduleDrain() }
    }
    for k in kids { _piniTaskCancelBox(k) }
}

/// 取消是协作式的：调用点返回时，任务体可能还在自己的一步里。等它停下再走，
/// 免得进程退出时线程仍在运行时代码里；上限 200ms，等不到也不把 join 卡死。
internal func _piniTaskWaitQuiescent(_ box: _PiniTaskBox) {
    let deadline = Date().addingTimeInterval(0.2)
    while Date() < deadline {
        box.cond.lock()
        let running = box.running
        box.cond.unlock()
        if !running { return }
        Thread.sleep(forTimeInterval: 0.005)
    }
}

/// 从父 scope 剪枝（照 `FutureValue.detachFromParent`）。
///  行不通  加锁顺序是**子 → 父**，且**不同时持两把锁** —— 与取消传播（父 → 子）方向相反，
/// 同时持锁就会死锁。
internal func _piniTaskDetachFromParent(_ box: _PiniTaskBox) {
    box.cond.lock()
    let p = box.parent
    box.parent = nil
    box.cond.unlock()
    guard let p else { return }
    p.cond.lock()
    p.children.removeAll { $0 === box }
    p.cond.unlock()
}

// MARK: 进程级能力自述

/// 后端能力位图：启动时解析一次、此后固化（文件级 `let` 天然满足「不逐调用点判」与「进程内不变」）。
/// 位 0 = L0 调度 `1` · 位 1 = L1 让出 `2` · 位 2 = L2 抢占 `4`； 行不通  L2 一律不许宣称（登记不实现）。
/// 本后端宣称 L0 + L1（`pini_task_yield` 能真让出）；本 target 不依赖 `PiniCore`，故位值在此重述并由判据钉住一致。
internal enum ConcurrencyTierBits {
    static let dispatch: UInt32 = 1  // L0 调度
    static let yield: UInt32 = 2     // L1 让出
}

internal let _piniCapabilities: UInt32 =
    ConcurrencyTierBits.dispatch | ConcurrencyTierBits.yield  // L0 + L1（L2 永不给）

/// 后端能力位图。
@_cdecl("pini_capabilities")
public func pini_capabilities() -> UInt32 { _piniCapabilities }

// MARK: 协作式取消

/// 取消任务：**协作式**，不强杀，于下一检查点生效。
/// 取消沿取消树向下传播，并唤醒正阻塞在该任务上的 join。
@_cdecl("pini_task_cancel")
public func pini_task_cancel(_ h: UnsafeMutableRawPointer?) {
    guard let box = _piniTaskBox(h) else { return }
    _piniTaskCancelBox(box)
}

/// 取消检查点：回答当前任务是否已被取消。
/// 无参形态对应 `RuntimeOps.checkCancellation`；在岗的检查点是异步体入口与 `joinAll` 聚合，`sleep` 的
/// 检查点按片真查取消位。 行不通  无当前任务时回 `0` —— 与 `checkCancellation(nil)`「不做事」同义。
@_cdecl("pini_task_is_cancelled")
public func pini_task_is_cancelled() -> Int32 {
    guard let box = _piniTaskCurrent else { return 0 }
    box.cond.lock()
    let c = box.cancelled
    box.cond.unlock()
    return c ? 1 : 0
}

/// 从父 scope 剪枝、不再由父任务收回 —— fire-and-forget 的唯一合法出口。
@_cdecl("pini_task_detach")
public func pini_task_detach(_ h: UnsafeMutableRawPointer?) {
    guard let box = _piniTaskBox(h) else { return }
    _piniTaskDetachFromParent(box)
}

// MARK: spawn 与让出（任务族里仅有的两个**受形状影响**的符号）

/// 任务体的 wrapper 调用形态：两态（跑完 / 已让出）。
///  行不通  与 LazyRef / 给定块的 wrapper ABI 不同形是刻意的：那条统一 ABI 只返回单个 `ptr`，表达不了两态，
/// 而两态正是让出的全部内容。返回值 `0` = 体跑到底（三槽已写），非 `0` = 已让出（`out` 未写）。
internal typealias _PiniTaskBody = @convention(c) (
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
) -> Int32

/// 类型化结果的任务派发：布局描述随派发点传入，运行时按字节持有结果缓冲与成员钩子。
/// 与旧 `pini_task_spawn` 的唯一差别是结果缓冲与描述；调度、取消树与句柄生命周期同一条路。
@_cdecl("pini_task_spawn_typed")
public func pini_task_spawn_typed(
    _ wrapper: UnsafeMutableRawPointer?, _ code: UnsafeMutableRawPointer?,
    _ env: UnsafeMutableRawPointer?,
    _ resultBytes: Int32, _ okOffset: Int32, _ okBytes: Int32, _ okTag: Int32,
    _ errOffset: Int32, _ errBytes: Int32,
    _ retain: UnsafeMutableRawPointer?, _ release: UnsafeMutableRawPointer?,
    _ okRetain: UnsafeMutableRawPointer?, _ okRelease: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer {
    guard let wrapper else {
        pini_panic("Pini runtime error: task spawn got a null body wrapper")
    }
    _piniEnsureProcessExitHook()
    let total = Int(resultBytes)
    guard total >= 16, okOffset >= 0, errOffset >= 0,
        Int(okOffset) + Int(okBytes) <= total, Int(errOffset) + Int(errBytes) <= total
    else {
        pini_panic("Pini runtime error: typed task result layout does not fit its buffer")
    }
    let layout = _PiniResultLayout(
        bytes: total, okOffset: Int(okOffset), okBytes: Int(okBytes), okTag: okTag,
        errOffset: Int(errOffset), errBytes: Int(errBytes),
        retain: _piniHook(retain), release: _piniHook(release),
        okRetain: _piniHook(okRetain), okRelease: _piniHook(okRelease))
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 8)
    _ = buffer.initializeMemory(as: UInt8.self, repeating: 0, count: total)
    let box = _PiniTaskBox()
    box.wrapper = wrapper
    box.code = code
    box.env = env
    box.resultLayout = layout
    box.resultBuffer = buffer
    let h = _piniRegister(box)
    box.selfHandle = h
    if let parent = _piniTaskCurrent {
        _piniTaskAdopt(Unmanaged.passUnretained(parent).toOpaque(), h)
    }
    _piniSpawnTaskThread(h)
    return h
}

/// 类型化单任务 join：归一化同旧单任务 join，成功时把结果按布局拷贝给调用方并保留一份份额。
internal func _piniTaskJoinOneTyped(
    _ box: _PiniTaskBox, timeoutMs: Int32?, out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let layout = box.resultLayout else {
        pini_panic("Pini runtime error: typed join called on a legacy three-slot task")
    }
    let completed = _piniTaskWait(box, timeoutMs: timeoutMs)
    defer { _piniTaskDetachFromParent(box) }
    if !completed {
        _piniTaskCancelBox(box)
        _piniTaskWaitQuiescent(box)
        if let out {
            _piniWriteTypedError(layout, to: out, message: _piniTimeoutText(timeoutMs), isCancel: true)
        }
        return 1
    }
    box.cond.lock()
    let cancelled = box.cancelled
    let resolved = box.resolved
    let valid = box.resultValid
    let buffer = box.resultBuffer
    box.cond.unlock()
    if cancelled {
        _piniTaskWaitQuiescent(box)
        if let out { _piniWriteTypedError(layout, to: out, message: "任务已取消", isCancel: true) }
        return 1
    }
    guard resolved, valid, let buffer else {
        pini_panic("Pini runtime error: typed task join returned with neither an outcome nor a cancelling")
    }
    if let out {
        out.copyMemory(from: buffer, byteCount: layout.bytes)
        layout.retain?(out)
    }
    return 0
}

/// 阻塞取回类型化结果：`out` 是调用方按同一布局准备的 Result 槽。
@_cdecl("pini_task_join_typed")
public func pini_task_join_typed(
    _ h: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniTaskBox(h) else {
        pini_panic("Pini runtime error: task join got a null task handle")
    }
    return _piniTaskJoinOneTyped(box, timeoutMs: nil, out: out)
}

/// 带超时的类型化 join：超时归约为取消，错误结果按布局写进 `out`。
@_cdecl("pini_task_join_within_typed")
public func pini_task_join_within_typed(
    _ h: UnsafeMutableRawPointer?, _ ms: Int32, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniTaskBox(h) else {
        pini_panic("Pini runtime error: task joinWithin got a null task handle")
    }
    return _piniTaskJoinOneTyped(box, timeoutMs: ms, out: out)
}

/// 可让出的类型化等待：`2` = 本次会让出（`out` 不写）；其余沿用单任务 join 的状态码。
@_cdecl("pini_task_await_typed")
public func pini_task_await_typed(
    _ handle: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let target = _piniTaskBox(handle), target.resultLayout != nil else {
        pini_panic("Pini runtime error: typed await got a null or legacy task handle")
    }
    guard let current = _piniTaskCurrent,
        (_piniCapabilities & ConcurrencyTierBits.yield) != 0
    else {
        return _piniTaskJoinOneTyped(target, timeoutMs: nil, out: out)
    }
    target.cond.lock()
    let settled = target.resolved || target.cancelled
    if !settled {
        current.awaiting = target
        target.awaiters.append(current)
    }
    target.cond.unlock()
    if settled { return _piniTaskJoinOneTyped(target, timeoutMs: nil, out: out) }
    return 2
}

/// 起一条线程跑任务体。`Thread` 的闭包按 `@Sendable` 检查，裸指针不 Sendable ⇒ 以位模式过界。
/// 进程内地址不变，出界即重建指针；这样「指针归这条新线程独有」不必写成对类型系统的断言。
internal func _piniSpawnTaskThread(_ h: UnsafeMutableRawPointer) {
    let bits = UInt(bitPattern: h)
    let thread = Thread {
        guard let raw = UnsafeMutableRawPointer(bitPattern: bits) else { return }
        _piniTaskRunBody(raw)
    }
    //  重要  任务体可能跑深递归（如编译器类型解析），Foundation 线程默认栈偏小会在深层调用处溢出；
    // 栈尺寸与主线程对齐（8 MiB），任务线程与主线程可承载的递归深度一致。
    thread.stackSize = 8 << 20
    thread.start()
}

/// 体的一次运行：登记当前任务 → 调 wrapper → 按返回的两态收尾。
/// 首跑与续跑走同一条路径（续跑不需要第二个入口函数）。
///  注意  让出时不决出 `future` —— 那是续跑方的责任；本层只让这件事可观测（`box.suspended`）并计数。
internal func _piniTaskRunBody(_ h: UnsafeMutableRawPointer) {
    guard let box = _piniTaskBox(h), let wrapper = box.wrapper else { return }
    let restore = _piniTaskEnter(h)
    defer {
        restore()
    }
    box.cond.lock()
    //  行不通  这道闸从 L0 的「体已跑过就返回」放开为「**让出态允许续跑**」。
    // 不放开，续跑会被这里**静默吞掉**，而症状是「等待方永久阻塞」——不是崩溃，所以更需要闸本身
    // 开门见山。今天（L0）体从不中途返回，故放开的只是那条到不了的路径。
    let admitted = (!box.bodyStarted || box.suspended) && !box.frameReleased
    let concurrent = box.running
    box.bodyStarted = true
    box.suspended = false
    if admitted && !concurrent { box.running = true }
    box.awaiting = nil
    box.cond.unlock()
    guard admitted, !concurrent else { return }

    guard let out = box.resultBuffer else {
        pini_panic("Pini runtime error: task body entered without a result buffer")
    }
    let body = unsafeBitCast(wrapper, to: _PiniTaskBody.self)
    let status = body(box.code, box.env, out)

    box.cond.lock()
    box.running = false
    box.cond.unlock()

    if status == 0 {
        box.cond.lock()
        box.resultValid = true
        box.cond.unlock()
        let tag = _piniTypedResultTag(out)
        _piniTaskReleaseFrame(box)
        if tag == 0 {
            _piniTaskResolveOk(h, 0)
        } else {
            _piniTaskResolveErr(h, 0)
        }
        return
    }
    _piniTaskNoteYield()
    box.cond.lock()
    box.suspended = true
    //  重要  关上那扇丢唤醒的窗：若「决出方」在我交还控制流**之前**就已经来叫过（`resumePending`），
    // 它当时看到的还是一个没让出的任务、因而没起线程 ⇒ 记号的兑现责任落在这里。
    let resumeNow = box.resumePending
    box.resumePending = false
    box.cond.broadcast()
    box.cond.unlock()
    if resumeNow {
        // 兑现方式是**入队**：「谁跑下一个」归策略层，
        //  行不通  不在这里抢跑。 注意  这一处与 `_piniTaskResume` 的那一处是**同一个入队路径的两侧**：
        // 漏掉任何一侧，被漏的那条路上挑选顺序就退回决出顺序。
        if _piniTaskOffer(box) { _piniTaskScheduleDrain() }
    }
}

/// 问后端能否让出（查询语义）：它不执行让出 —— 让出是异步体的 `return`，由驱动器接住。
/// 返回 `1` = 能真让出；`0` = 合规降级，本次等待按占用处理（ 行不通  不是错误）。
/// 答案取自 L1 位，与解释器后端同源（`capabilities.supports(.yield)`），各后端由同一条规则决定。
@_cdecl("pini_task_yield")
public func pini_task_yield() -> Int32 {
    (_piniCapabilities & ConcurrencyTierBits.yield) != 0 ? 1 : 0
}

/// 帧的取用：一个概念、两种用途，区别只在 `bytes`。
/// `bytes > 0` 派发点用：新建一块属于运行时的帧（已清零，首字是续跑点、`0` = 首次进入，故不必再 store）；
/// `bytes == 0` 体内用：取当前任务的帧，无论第几次进入都是同一块。份额在运行时，否则取消路径上无人释放。
@_cdecl("pini_task_frame")
public func pini_task_frame(_ bytes: Int64) -> UnsafeMutableRawPointer? {
    guard bytes > 0 else {
        return _piniTaskCurrent?.env
    }
    let p = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: 8)
    _ = p.initializeMemory(as: UInt8.self, repeating: 0, count: Int(bytes))
    _piniAdoptFrame(p)
    return p
}

/// `sleep(ms)` 的原语层落点：按片睡，每片醒来查一次取消位。
///  行不通  不做成直通的 libc 睡眠：解释器后端把长睡拆片，取消在「一片之内」生效；直通会让各后端在取消时机
/// 上分岔。 注意  C ABI 面没有异常通道 ⇒ 发现取消只能提前结束睡眠，体仍会跑完；等待侧归约是同一套。
@_cdecl("pini_sleep")
public func pini_sleep(_ ms: Int32) {
    guard ms > 0 else { return }
    var remaining = Double(ms) / 1000.0
    let slice = 0.02
    while remaining > 0 {
        if _piniTaskCurrent?.cancelled == true { return }
        let step = min(slice, remaining)
        Thread.sleep(forTimeInterval: step)
        remaining -= step
    }
}

/// 往调用方结果缓冲写一个合成错误：整块清零、标签置一、错误箱指针落错误槽（错误槽须八字）。
internal func _piniWriteRawTypedError(
    _ out: UnsafeMutableRawPointer, bytes: Int, errOffset: Int, message: String, isCancel: Bool
) {
    memset(out, 0, bytes)
    out.storeBytes(of: Int64(1), toByteOffset: 0, as: Int64.self)
    out.storeBytes(
        of: _piniMakeErrorValue(message, isCancel: isCancel),
        toByteOffset: errOffset, as: UnsafeMutableRawPointer.self)
}

/// 类型化聚合 join：fail-fast 与旧聚合同规；成员 ok 载荷按各自布局取出、保留份额后装进新数组。
internal func _piniJoinAllTyped(
    _ handles: [UnsafeMutableRawPointer?], _ out: UnsafeMutableRawPointer?,
    resultBytes: Int, okOffset: Int, errOffset: Int,
    elemTag: Int32, elemRetain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?,
    elemRelease: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
) -> Int32 {
    guard let out else {
        pini_panic("Pini runtime error: typed joinAll got a null output buffer")
    }
    let n = handles.count
    var arr = pini_array_create(Int32(n))
    if elemTag == _PiniTag.aggregate.rawValue {
        pini_array_set_element_hooks(arr, elemRetain, elemRelease)
    }
    guard n > 0 else {
        memset(out, 0, resultBytes)
        out.storeBytes(of: Int64(0), toByteOffset: 0, as: Int64.self)
        out.storeBytes(of: arr, toByteOffset: okOffset, as: UnsafeMutableRawPointer.self)
        return 0
    }
    var boxes: [_PiniTaskBox] = []
    boxes.reserveCapacity(n)
    for i in 0..<n {
        guard let b = _piniTaskBox(handles[i]) else {
            pini_panic("Pini runtime error: task joinAll got a null member handle at \(i)")
        }
        guard b.resultLayout != nil else {
            pini_panic("Pini runtime error: typed joinAll got a legacy member handle at \(i)")
        }
        boxes.append(b)
    }
    for (i, box) in boxes.enumerated() {
        let layout = box.resultLayout!
        _ = _piniTaskWait(box, timeoutMs: nil)
        _piniTaskDetachFromParent(box)
        box.cond.lock()
        let cancelled = box.cancelled
        let resolved = box.resolved
        let valid = box.resultValid
        let buffer = box.resultBuffer
        box.cond.unlock()
        if cancelled {
            _piniTaskWaitQuiescent(box)
            for rest in boxes.dropFirst(i + 1) { _piniTaskCancelBox(rest) }
            pini_array_destroy(arr)
            _piniWriteRawTypedError(out, bytes: resultBytes, errOffset: errOffset, message: "任务已取消", isCancel: true)
            return 1
        }
        guard resolved, valid, let buffer else {
            pini_panic("Pini runtime error: typed joinAll member ended without an outcome")
        }
        if _piniTypedResultTag(buffer) != 0 {
            for rest in boxes.dropFirst(i + 1) { _piniTaskCancelBox(rest) }
            pini_array_destroy(arr)
            memset(out, 0, resultBytes)
            out.storeBytes(of: Int64(1), toByteOffset: 0, as: Int64.self)
            if layout.errBytes == MemoryLayout<UnsafeMutableRawPointer>.size {
                memcpy(out.advanced(by: errOffset), buffer.advanced(by: layout.errOffset), layout.errBytes)
                // 错误载荷是名义箱指针：按名义头格留份；按句柄表留份会把裸箱当 Swift 对象解。
                if let errBox = out.advanced(by: errOffset).load(as: UnsafeMutableRawPointer?.self) {
                    pini_nominal_retain(errBox)
                }
            } else {
                memcpy(
                    out.advanced(by: errOffset), buffer.advanced(by: layout.errOffset),
                    min(layout.errBytes, resultBytes - errOffset))
            }
            return 0
        }
        let width = max(1, layout.okBytes)
        let payload = UnsafeMutableRawPointer.allocate(byteCount: width, alignment: 8)
        memset(payload, 0, width)
        if layout.okBytes > 0 {
            memcpy(payload, buffer.advanced(by: layout.okOffset), layout.okBytes)
            _piniRetainPayload(payload, tag: layout.okTag, hooks: layout.okRetain)
        }
        arr = pini_array_set_unsafe(arr, Int32(i), payload, Int32(layout.okBytes), layout.okTag) ?? arr
        payload.deallocate()
    }
    memset(out, 0, resultBytes)
    out.storeBytes(of: Int64(0), toByteOffset: 0, as: Int64.self)
    out.storeBytes(of: arr, toByteOffset: okOffset, as: UnsafeMutableRawPointer.self)
    return 0
}

/// 类型化 joinAll 的字面量入口：成员句柄已排成连续区。
@_cdecl("pini_task_join_all_typed")
public func pini_task_join_all_typed(
    _ handles: UnsafeMutableRawPointer?, _ count: Int32, _ out: UnsafeMutableRawPointer?,
    _ resultBytes: Int32, _ okOffset: Int32, _ errOffset: Int32,
    _ elemTag: Int32, _ elemRetain: UnsafeMutableRawPointer?, _ elemRelease: UnsafeMutableRawPointer?
) -> Int32 {
    let n = Int(count)
    var list: [UnsafeMutableRawPointer?] = []
    if n > 0, let handles {
        let base = handles.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
        list = Array(UnsafeBufferPointer(start: base, count: n))
    }
    return _piniJoinAllTyped(
        list, out, resultBytes: Int(resultBytes), okOffset: Int(okOffset), errOffset: Int(errOffset),
        elemTag: elemTag, elemRetain: _piniHook(elemRetain), elemRelease: _piniHook(elemRelease))
}

/// 类型化 joinAll 的变量数组入口：句柄还在数组盒里，逐槽取出再走同一段聚合。
@_cdecl("pini_task_join_all_box_typed")
public func pini_task_join_all_box_typed(
    _ array: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?,
    _ resultBytes: Int32, _ okOffset: Int32, _ errOffset: Int32,
    _ elemTag: Int32, _ elemRetain: UnsafeMutableRawPointer?, _ elemRelease: UnsafeMutableRawPointer?
) -> Int32 {
    var handles: [UnsafeMutableRawPointer?] = []
    if let array {
        let box = Unmanaged<_PiniArrayBox>.fromOpaque(array).takeUnretainedValue()
        handles.reserveCapacity(box.count)
        for index in 0..<box.count {
            let slot = box.offset + index
            guard box.storage.isInitialized(slot) else {
                pini_panic("Pini runtime error: task joinAll got an uninitialized member at \(index)")
            }
            let cell = box.storage.slotPointer(slot)
            handles.append(cell.load(as: UnsafeMutableRawPointer?.self))
        }
    }
    return _piniJoinAllTyped(
        handles, out, resultBytes: Int(resultBytes), okOffset: Int(okOffset), errOffset: Int(errOffset),
        elemTag: elemTag, elemRetain: _piniHook(elemRetain), elemRelease: _piniHook(elemRelease))
}

// MARK: scope 收口

/// 关闭范围：收集 leaked 失败并上浮 —— `ok(v)` 翻 `err(aggregate)`，契约里的唯一有界 override。
///  注意  `out` 是 in-out（调用方先写自己的 `Result`）；「有界」两处：未完成的子任务被取消、不计 leaked；
/// 已有 `err` 的 `out` 不被覆盖（否则丢掉哪次失败）。聚合载荷是一条带失败条数的人读消息。
@_cdecl("pini_scope_close")
public func pini_scope_close(
    _ scope: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniTaskBox(scope) else {
        pini_panic("Pini runtime error: scope close got a null scope handle")
    }
    box.cond.lock()
    let kids = box.children
    box.children = []
    box.cond.unlock()

    var leaked = 0
    for kid in kids {
        kid.cond.lock()
        let finished = kid.resolved
        let tag = kid.resultTag
        kid.cond.unlock()
        // 未完成 ⇒ 取消，不计失败（①）。已 detach / 已 join 的子不在 `children` 里，
        // 天然不计入 —— 这正是「剪枝」与 scope 收口的衔接点。
        guard finished else { _piniTaskCancelBox(kid); continue }
        if tag == 1 { leaked += 1 }
    }

    guard let out, leaked > 0 else { return 0 }
    // ② 有界：只在 `out` 当前是 `ok` 时翻。已有 err ⇒ 原样保留。
    let currentTag = out.load(fromByteOffset: 0, as: Int64.self)
    guard currentTag == 0 else { return 0 }
    _piniWriteResult(out, tag: 1, ok: 0, err: _piniErrorWord("\(leaked) 个子任务失败", isCancel: false))
    return 0
}

// MARK: - 并发面的非导出入口
// 这些函数没有 `@_cdecl` ⇒ 不是 `pini_*` 导出符号，不计入 IR 契约清单。它们存在是为让「造盒 / 决出 /
// 认父 / 登记当前任务」各只有一个实现点，故判据与 `pini_task_spawn` 不会各造一套语义。

/// 当前线程正在跑的任务的线程本地存放位（`pini_task_is_cancelled` 的无参形态读它）。
///  注意  只存弱引用、不 retain：当前任务一定同时被别处持有，本存放位只是「谁在跑」的读数面、不参与计数；
/// 若在此 retain 就多出一条与注册表并行的持有边，还要再定义释放时机。线程退出由 POSIX 销毁器清位。
internal let _piniCurrentTaskKey: pthread_key_t = {
    var k = pthread_key_t()
    // Glibc 的销毁器形参可空、Darwin 不可空；语义相同，两处签名只能各写一遍。
    #if canImport(Glibc)
        let destructor: @convention(c) (UnsafeMutableRawPointer?) -> Void = { _ in }
    #else
        let destructor: @convention(c) (UnsafeMutableRawPointer) -> Void = { _ in }
    #endif
    pthread_key_create(&k, destructor)
    return k
}()

internal var _piniTaskCurrent: _PiniTaskBox? {
    get {
        guard let raw = pthread_getspecific(_piniCurrentTaskKey) else { return nil }
        return Unmanaged<_PiniTaskBox>.fromOpaque(raw).takeUnretainedValue()
    }
    set {
        pthread_setspecific(
            _piniCurrentTaskKey,
            newValue.map { Unmanaged.passUnretained($0).toOpaque() })
    }
}

/// 造一个**未决**任务盒并返回句柄。归还责任 = 调用方（用完经 `pini_handle_release` 归还）。
func _piniTaskMake() -> UnsafeMutableRawPointer {
    let box = _PiniTaskBox()
    let h = _piniRegister(box)
    box.selfHandle = h
    return h
}

/// 把任务标记为已决（`ok`）。写入方是任务体；类型化结果已在 `resultBuffer`，这里只翻状态与唤醒等待者。
func _piniTaskResolveOk(_ h: UnsafeMutableRawPointer?, _ payload: Int64) {
    guard let box = _piniTaskBox(h) else { return }
    box.cond.lock()
    if !box.resolved {
        box.resolved = true
        box.resultTag = 0
        box.okPayload = payload
        box.errPayload = 0
        box.cond.broadcast()
    }
    box.cond.unlock()
    // 决出方**续跑**在等我的那些任务 —— 这是 L1 的驱动侧（「决出方触发」）。
    // 放在锁外：续跑会入队，不该持锁做。
    _piniTaskResumeAwaiters(box)
}

/// 把任务标记为已决（`err`）。写入方是任务体。
func _piniTaskResolveErr(_ h: UnsafeMutableRawPointer?, _ payload: Int64) {
    guard let box = _piniTaskBox(h) else { return }
    box.cond.lock()
    if !box.resolved {
        box.resolved = true
        box.resultTag = 1
        box.okPayload = 0
        box.errPayload = payload
        box.cond.broadcast()
    }
    box.cond.unlock()
    _piniTaskResumeAwaiters(box)
}

// MARK: 可恢复帧与续跑

/// 运行时自有帧的地址集 —— 由 `pini_task_frame(bytes > 0)` 登记，交还时摘除。
/// 这张表的理由是归属：帧必须由运行时释放，而 `env` 也可能是调用方直接给的（单测把 Swift 对象指针当
/// 观测箱传进来）。 行不通  无条件释放后者会立即崩溃 ⇒ 只有本表登记过的才释放。
nonisolated(unsafe) private var _piniAllocatedFrames: Set<UInt> = []
internal let _piniAllocatedFramesLock = NSLock()

internal func _piniAdoptFrame(_ p: UnsafeMutableRawPointer) {
    _piniAllocatedFramesLock.lock()
    _piniAllocatedFrames.insert(UInt(bitPattern: p))
    _piniAllocatedFramesLock.unlock()
}

/// 交还任务的帧内存（`env` 那一块），幂等。
///  重要  真跑完（`status == 0`）与取消离场体跑完都来这里；帧槽与堆格指针都在帧块内，随整块归还。
internal func _piniTaskReleaseFrame(_ box: _PiniTaskBox) {
    box.cond.lock()
    guard !box.frameReleased else {
        box.cond.unlock()
        return
    }
    box.frameReleased = true
    let env = box.env
    box.env = nil
    box.cond.unlock()
    guard let env else { return }
    _piniAllocatedFramesLock.lock()
    let allocated = _piniAllocatedFrames.remove(UInt(bitPattern: env)) != nil
    _piniAllocatedFramesLock.unlock()
    if allocated { env.deallocate() }
}

/// 取走等待者快照并逐个交给队列（先快照、解锁、再动作 —— 与取消传播同一条定式，持锁递归会死锁）。
/// 这个函数是一次决出的全部后果，它做的是「把这一批交给策略层」， 行不通  不是「把这一批跑掉」。
///  重要  顺序是「先全部入队、再请挑选」，两步分开：否则第一个醒来的被挑走，顺序即退回决出顺序，策略无选择。
internal func _piniTaskResumeAwaiters(_ box: _PiniTaskBox) {
    box.cond.lock()
    let waiters = box.awaiters
    box.awaiters.removeAll()
    box.cond.unlock()
    var enqueuedAny = false
    for w in waiters {
        if _piniTaskResume(w) { enqueuedAny = true }
    }
    guard enqueuedAny else { return }
    _piniTaskScheduleDrain()
}

/// 让一个已让出的任务接着跑：改道之后「接着跑」= 交给策略层的队列， 行不通  不再起线程（起线程会让顺序
/// 完全由决出顺序决定，策略层没有可挑的余地）。`resolved` / `cancelled` 守卫挡「已收口，别再排队」。
///  重要  `resumePending` 不是优化：登记「在等谁」与标「已让出」隔着体的返回，缝里决出就没人叫醒 ⇒ 先挂记号。
internal func _piniTaskResume(_ box: _PiniTaskBox) -> Bool {
    box.cond.lock()
    let alive = !box.resolved && !box.cancelled
    let wasSuspended = box.suspended
    if alive && !wasSuspended { box.resumePending = true }
    box.cond.unlock()
    guard alive, wasSuspended else { return false }
    return _piniTaskOffer(box)
}

// MARK: 就绪队列的驱动面（决出 ⇒ 入队，由策略层决定谁跑）
//  行不通  与解释器后端同形：决出不再直接续跑体，而是把任务交给策略层的队列，再由挑选循环按策略顺序推进。
//  注意  句柄承载不同是架构使然：解释器用整数句柄 + 映射表，LLVM 的任务句柄本就是裸指针 ⇒ 零映射表。

/// 策略层的绑定记录：布局即 ABI——三个机器字（策略实例 · 「收下」入口 · 「选择下一个任务」入口）。
/// 发射层在派发点就地构造这三个字并把地址交进来。 行不通  本层不解释第一个字（它是默认实例的盒指针，只原样回传）。
/// 写成一个记录指针而非三个实参：形状只此一处，将来加一格只动那一处。
internal struct _PiniSchedBinding {
    /// 调策略层的「收下」：`(策略实例, 任务句柄) -> ()`。
    typealias Accept = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    /// 调策略层的「选择下一个任务」：`(策略实例) -> 任务句柄`，**`nil` = 队列空**。
    typealias Pick = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

    let sched: UnsafeMutableRawPointer?
    let accept: Accept?
    let pick: Pick?
}

/// 一次「问策略层要一个」的结果。
///  注意  「空」与「缺陷」必须分开（与解释器后端同一条纪律）：前者是正常状态（刚建好的队列就是空的），
/// 后者是策略给了从没发出过的句柄。混成一个读数就会把缺陷读成「暂时没活」⇒ 静默地什么都不做。
internal enum _PiniReadyTake {
    case task(UnsafeMutableRawPointer)
    case empty
    case unknown(UnsafeMutableRawPointer)
    /// 策略层答不出来（没绑、或答了个不是句柄的东西）。
    case defect(String)
}

/// 就绪队列 —— 元素是任务盒句柄（造盒时登记所得的那个裸指针）。
///  注意  写入方是决出方那条线程（决出 ⇒ 入队），读取方是挑选循环 ⇒ 由 `_piniReadyLock` 守护。
///  行不通  不能以「反正单线」或「同族状态已有隔离」为由省掉这层。
nonisolated(unsafe) private var _piniReadyQueue: [UnsafeMutableRawPointer] = []
internal let _piniReadyLock = NSLock()

/// 「趟」的两笔账（照解释器后端）：有人要挑 · 已经有一趟在挑。
/// 一批任务全部入队之后才请挑选，而请挑选可能落在另一条线程上（同一时刻可能有多批）⇒ 用「已有循环
/// 在跑就只记一笔」收成同一时刻只跑一趟，那一笔由收工的那趟兑现（见 `_piniTaskDrain` 尾部的对账）。
nonisolated(unsafe) private var _piniReadyRequested = false
nonisolated(unsafe) private var _piniReadyScheduled = false
nonisolated(unsafe) private var _piniReadyDraining = false

/// 进程内最近一次的绑定 —— 挑选循环用它问策略。
///  注意  今天只有一个调度实例（预置那份或用户替换的那份）⇒「用哪份绑定」不构成问题； 行不通  本层不做按调度器
/// 分组的多队列（那是设计里另立的一段，今天无对象）。
nonisolated(unsafe) private var _piniSchedBinding: _PiniSchedBinding?

/// 从绑定记录的三个字里读出它的三个字段（布局见 `_PiniSchedBinding`）。
internal func _piniReadBinding(_ p: UnsafeMutableRawPointer?) -> _PiniSchedBinding? {
    guard let p else { return nil }
    let sched = p.load(fromByteOffset: 0, as: UnsafeMutableRawPointer?.self)
    let acceptRaw = p.load(fromByteOffset: 8, as: UnsafeMutableRawPointer?.self)
    let pickRaw = p.load(fromByteOffset: 16, as: UnsafeMutableRawPointer?.self)
    guard let acceptRaw, let pickRaw else { return nil }
    return _PiniSchedBinding(
        sched: sched,
        accept: unsafeBitCast(acceptRaw, to: _PiniSchedBinding.Accept.self),
        pick: unsafeBitCast(pickRaw, to: _PiniSchedBinding.Pick.self))
}

/// 把调度器绑定交给运行时：`handle` 只作校验用（绑定存在运行时那一份上，不逐任务存——今天只有一个
/// 调度实例，逐任务存会得到没有读者的字段）；`binding` 传空即解绑（替身策略释放后绑定还在，后续入队
/// 会调到悬垂的函数指针）。返回 `0` = 已接受或已解绑，今天不定义别的取值。
@_cdecl("pini_task_bind_sched")
public func pini_task_bind_sched(
    _ handle: UnsafeMutableRawPointer?, _ binding: UnsafeMutableRawPointer?
) -> Int32 {
    guard _piniTaskBox(handle) != nil else { return 1 }
    _piniReadyLock.lock()
    defer { _piniReadyLock.unlock() }
    guard let binding else {
        _piniSchedBinding = nil
        return 0
    }
    guard let read = _piniReadBinding(binding) else { return 1 }
    _piniSchedBinding = read
    return 0
}

/// 任务的可观测态：四态、互斥（与「能力位查询」那种可叠加的位图不同族）。
/// `3` 已决 = 有结果或其取消已归约 · `1` 可跑 = 在就绪队列里 · `2` 等待中 = 体已交出控制流、等某个未来
/// 决出 · `0` 未起 = 体从未进入。 注意  一经采纳即成可观测承诺 ⇒ 改它须走破坏性流程。
@_cdecl("pini_task_state")
public func pini_task_state(_ h: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = _piniTaskBox(h) else { return 0 }
    box.cond.lock()
    let resolved = box.resolved
    let cancelled = box.cancelled
    let queued = box.queued
    let suspended = box.suspended
    let started = box.bodyStarted
    box.cond.unlock()
    // ① 取消按既有的归一读作**已决**（`wait` 那一侧就是把它归约成 `err(CancelError)`）。
    //  注意  四态表里没有「已取消」这一格 —— 如实登记， 行不通  不自行扩表。
    if resolved || cancelled { return 3 }
    if queued { return 1 }
    if suspended { return 2 }
    // ② 体正在跑 ⇒ 读作**可跑**：四态表里没有「正在被推进」这一格，而它的定义
    // （「该被执行器推进」）在这一刻仍然成立。 注意  由此本条**不能**用来区分「在队列里」与「正在跑」
    // —— 判据要区分的是「等待中」与「可跑」，那两格分得开。
    if started { return 1 }
    return 0
}

/// 把一个任务交给策略层的队列。
///  注意  调「收下」在锁外：那跑的是用户代码（策略是 Pini 值）， 行不通  不该持本层的锁调它。
/// 返回真的入了队 ⇒ `true`（入不了队时已就地处置）。
@discardableResult
internal func _piniTaskOffer(_ box: _PiniTaskBox) -> Bool {
    guard let h = box.selfHandle else { return false }
    _piniReadyLock.lock()
    let binding = _piniSchedBinding
    guard let binding else {
        _piniReadyLock.unlock()
        //  注意  没有策略层 ⇒ 降级为直接续跑， 行不通  不是把任务归约掉（纪律：无合格版本则降级，不失败）。
        // 具体用处：进程内直接调这一族符号的用法（判据就是这么做的）从不绑策略，归约会让他们从能跑变成不能跑。
        //  注意  ① 这条路上不置 `queued` ⇒ 可观测面读作「等待中」；② 解释器后端没有这条路径，两后端在此不对称。
        _piniSpawnTaskThread(h)
        return false
    }
    box.cond.lock()
    let already = box.queued
    box.queued = true
    box.cond.unlock()
    if !already { _piniReadyQueue.append(h) }
    _piniReadyLock.unlock()
    binding.accept?(binding.sched, h)
    return true
}

/// 请一趟挑选循环来把这批活挑完。**同一时刻只排一趟**。
internal func _piniTaskScheduleDrain() {
    _piniReadyLock.lock()
    if _piniReadyDraining || _piniReadyScheduled {
        _piniReadyRequested = true
        _piniReadyLock.unlock()
        return
    }
    _piniReadyScheduled = true
    _piniReadyLock.unlock()
    DispatchQueue.global().async { _piniTaskDrain() }
}

/// 问策略层「下一个是谁」。
internal func _piniTaskPick() -> _PiniReadyTake {
    _piniReadyLock.lock()
    let binding = _piniSchedBinding
    _piniReadyLock.unlock()
    guard let binding, let pick = binding.pick else {
        return .defect("没有绑定可用的策略层")
    }
    guard let answered = pick(binding.sched) else { return .empty }
    _piniReadyLock.lock()
    let known = _piniReadyQueue.contains(answered)
    _piniReadyLock.unlock()
    //  行不通  给了一个**从没发出去过**的句柄 ⇒ 缺陷， 行不通  不得读成「暂时没活」。
    guard known else { return .unknown(answered) }
    return .task(answered)
}

/// 驱动循环：**问策略要一个 ⇒ 推进它一次**，直到策略说没有下一个。
internal func _piniTaskDrain() {
    _piniReadyLock.lock()
    _piniReadyScheduled = false
    _piniReadyDraining = true
    _piniReadyLock.unlock()

    //  注意  策略给的答案**可不可信**要分开记：不可信时**不得**再排下一趟，
    // 否则「策略每次都答同一个我们不认识的句柄」会转成一个不停循环。
    var trustworthy = true
    drain: while true {
        switch _piniTaskPick() {
        case .task(let h):
            _piniReadyLock.lock()
            if let idx = _piniReadyQueue.firstIndex(where: { $0 == h }) {
                _piniReadyQueue.remove(at: idx)
            }
            _piniReadyLock.unlock()
            if let box = _piniTaskBox(h) {
                box.cond.lock()
                //  注意  在队列里等着的这段时间里它可能被取消 ⇒ **出队即丢弃**：
                // 一个从未被进入的体没有检查点，取消只能在**这里**被看见。
                box.queued = false
                let gone = box.cancelled
                box.cond.unlock()
                if !gone { _piniTaskRunBody(h) }
            }
        case .empty:
            break drain
        case .unknown(let h):
            trustworthy = false
            _piniReportSchedulerDefect("它点名了一个从未发出去过的句柄 \(h)")
            break drain
        case .defect(let why):
            trustworthy = false
            _piniReportSchedulerDefect(why)
            break drain
        }
    }

    _piniReadyLock.lock()
    _piniReadyDraining = false
    // 关掉那道窗：本循环据「策略说没有」收工时，另一边可能刚入了队、
    // 又因为「已经有一趟在跑」而只记了一笔 ⇒ 那一笔在这里兑现。
    let again = trustworthy && _piniReadyRequested && !_piniReadyScheduled
    _piniReadyRequested = false
    if again { _piniReadyScheduled = true }
    _piniReadyLock.unlock()
    if again {
        DispatchQueue.global().async { _piniTaskDrain() }
    }
}

/// 策略层坏了 —— 响亮说， 行不通  不静默降级成「没有下一个」。
///  注意  走 stderr 而非 stdout：这一层程序的 stdout 是被断言的东西（判据逐字节比它），混在一起会毁掉读数。
///  注意  与解释器后端的对应物一处不对称：那个后端打 stdout（本后端 stdout 承载 `printf` 的程序输出）。
internal func _piniReportSchedulerDefect(_ detail: String) {
    FileHandle.standardError.write(
        Data("[scheduler]  行不通  策略层给出的答案不可用，就绪队列停止驱动：\(detail)\n".utf8))
}

// MARK: 让出的可观测通道

/// 闸门：仅在环境变量置位时输出，未置位 ⇒ 零输出。
///  行不通  它是测试器械专用的观测面——不是 ABI、不是诊断通道、不是给用户的功能；本仓另有已登记的
/// 「诊断通道」缺口，二者不是一件事，这条声明正是防止有人把它当成那个缺口的补丁。
internal let _piniYieldReportEnabled: Bool = {
    guard let raw = ProcessInfo.processInfo.environment["PINI_YIELD_REPORT"] else { return false }
    return !(raw.isEmpty || raw == "0")
}()

nonisolated(unsafe) private var _piniYieldCount = 0
internal let _piniYieldCountLock = NSLock()

/// 体**真让出**一次（wrapper 返回非 `0`，且运行时已接受）。计数在闸门之外也累加 ——
/// 闸门只决定**打不打印**，不影响运行时行为。
internal func _piniTaskNoteYield() {
    guard _piniYieldReportEnabled else { return }
    _piniYieldCountLock.lock()
    _piniYieldCount += 1
    _piniYieldCountLock.unlock()
}

/// 进程退出时打一行汇总（经既有的退出钩子那条路径， 行不通  不新起退出路径）。
///  注意  汇总而非逐次：逐次打点会与程序自身输出交错 ⇒ 读数非确定；汇总一行逐字节可断言。
/// 代价如实说：只有置位的运行可见 ⇒「不置位时也让出」这一半测不到（跳过必须可见）。
internal func _piniReportYields() {
    guard _piniYieldReportEnabled else { return }
    _piniYieldCountLock.lock()
    let n = _piniYieldCount
    _piniYieldCountLock.unlock()
    FileHandle.standardError.write(Data("pini-yield-report: bodies-suspended=\(n)\n".utf8))
}

/// 认父（照 `FutureValue.addChild`）：父已取消 ⇒ 新子**立即**被取消（不漏网）。
/// `pini_task_spawn` 在此登记新任务。
func _piniTaskAdopt(_ parent: UnsafeMutableRawPointer?, _ child: UnsafeMutableRawPointer?) {
    guard let p = _piniTaskBox(parent), let c = _piniTaskBox(child) else { return }
    p.cond.lock()
    let parentAlreadyCancelled = p.cancelled
    if !parentAlreadyCancelled {
        c.parent = p
        p.children.append(c)
    }
    p.cond.unlock()
    if parentAlreadyCancelled { _piniTaskCancelBox(c) }
}

/// 登记「当前任务」（`pini_task_is_cancelled` 读它；`pini_task_spawn` 亦在此登记）。
/// - Returns: **恢复闭包** —— 调用方在体跑完后调它还原上一层（照 `RuntimeOps.enterTask`）。
func _piniTaskEnter(_ h: UnsafeMutableRawPointer?) -> () -> Void {
    let previous = _piniTaskCurrent
    _piniTaskCurrent = _piniTaskBox(h)
    return { _piniTaskCurrent = previous }
}

