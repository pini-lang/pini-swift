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
// MARK: - 进程族（LLVM 腿的外部工具调用）

/// 子进程句柄。归 `_PiniBox` 族是为了共用 share count 与登记表：`pini_process_release` 与容器句柄
/// 走同一条归还路径，不必为它单设一张活动表。不可分裂 —— 进程已经跑起来，复制句柄没有语义。
internal final class _PiniProcessBox: _PiniBox {
    let process: Process
    /// 收下的两路输出：capture 模式由临时文件读回并 strdup 到这里，直通模式留空。
    var outText: UnsafeMutablePointer<CChar>?
    var errText: UnsafeMutablePointer<CChar>?
    var outPath: String?
    var errPath: String?
    var outHandle: FileHandle?
    var errHandle: FileHandle?
    var status: Int32 = -1
    var settled = false

    init(process: Process) { self.process = process }

    override func cowCopy() -> _PiniBox { _piniInvariantFailure("进程句柄不可分裂") }

    deinit {
        outHandle?.closeFile()
        errHandle?.closeFile()
        if let outText { free(outText) }
        if let errText { free(errText) }
        if let outPath { try? FileManager.default.removeItem(atPath: outPath) }
        if let errPath { try? FileManager.default.removeItem(atPath: errPath) }
    }
}

/// 临时文件路径：两路输出落在系统临时目录，进程退出后读回并删除。
internal func _piniProcessTempPath(_ tag: String) -> String {
    NSTemporaryDirectory() + "pini_proc_\(tag)_\(UUID().uuidString)"
}

/// `processSpawn(argvText, capture) -> Proc` —— 起子进程：`argvText` 每行一个参数、首行可执行，
/// 含 `/` 按路径直起，否则经 `/usr/bin/env` 走 PATH；文本承载串表是权宜（集合过不了外部 ABI）。
/// `capture` 非零收两路输出，零则直通；起不来即陷阱。
@_cdecl("pini_process_spawn")
public func pini_process_spawn(
    _ argvText: UnsafePointer<CChar>?, _ capture: Int32
) -> UnsafeMutableRawPointer {
    guard let argvText else { pini_panic("Pini runtime error: processSpawn: 参数为空") }
    var items = String(cString: argvText)
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
    // 尾部换行会切出一个空项；参数表不以空项结尾，去掉它。中间的空项是合法参数，保留。
    if items.last == "" { items.removeLast() }
    guard let first = items.first, !first.isEmpty else {
        pini_panic("Pini runtime error: processSpawn: 参数为空")
    }
    let process = Process()
    if first.contains("/") {
        process.executableURL = URL(fileURLWithPath: first)
        process.arguments = Array(items.dropFirst())
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = items
    }
    let box = _PiniProcessBox(process: process)
    if capture != 0 {
        let outPath = _piniProcessTempPath("out")
        let errPath = _piniProcessTempPath("err")
        guard FileManager.default.createFile(atPath: outPath, contents: nil),
            FileManager.default.createFile(atPath: errPath, contents: nil),
            let outHandle = FileHandle(forWritingAtPath: outPath),
            let errHandle = FileHandle(forWritingAtPath: errPath)
        else {
            pini_panic("Pini runtime error: processSpawn: 无法创建输出临时文件")
        }
        process.standardOutput = outHandle
        process.standardError = errHandle
        box.outPath = outPath
        box.errPath = errPath
        box.outHandle = outHandle
        box.errHandle = errHandle
    }
    do {
        try process.run()
    } catch {
        pini_panic("Pini runtime error: processSpawn: 无法启动 \(first): \(error.localizedDescription)")
    }
    return _piniRegister(box)
}

/// 读回一路输出：文件缺失答空串，不把「没有输出」与「读失败」分成两个分支 ——
/// 两种情形对调用方都是没有字节可用。
internal func _piniProcessReadText(_ path: String?) -> UnsafeMutablePointer<CChar>? {
    guard let path, let data = FileManager.default.contents(atPath: path) else { return strdup("") }
    return strdup(String(decoding: data, as: UTF8.self))
}

/// `processWait(proc) -> i32` —— 等子进程结束并交退出码，按 shell 惯例归一：
/// 被信号杀死答 `128 + 信号`（`abort()` ⇒ 134），与宿主 `childExitStatus` 同规。
/// 同一个句柄可重复问，第二次起答同一次结算的结果。
@_cdecl("pini_process_wait")
public func pini_process_wait(_ handle: UnsafeMutableRawPointer?) -> Int32 {
    guard let handle else { return -1 }
    let box = Unmanaged<_PiniProcessBox>.fromOpaque(handle).takeUnretainedValue()
    if box.settled { return box.status }
    box.process.waitUntilExit()
    box.status =
        box.process.terminationReason == .uncaughtSignal
        ? 128 + box.process.terminationStatus : box.process.terminationStatus
    box.outHandle?.closeFile()
    box.errHandle?.closeFile()
    box.outHandle = nil
    box.errHandle = nil
    box.outText = _piniProcessReadText(box.outPath)
    box.errText = _piniProcessReadText(box.errPath)
    box.settled = true
    return box.status
}

/// `processStdout(proc) -> *u8` —— 收下的标准输出，NUL 结尾。视图归句柄所有，
/// 句柄释放后失效；调用方要留住就自己复制。
@_cdecl("pini_process_stdout")
public func pini_process_stdout(_ handle: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let handle else { return nil }
    let box = Unmanaged<_PiniProcessBox>.fromOpaque(handle).takeUnretainedValue()
    return box.outText
}

/// `processStderr(proc) -> *u8` —— 收下的标准错误，契约与 `pini_process_stdout` 同。
@_cdecl("pini_process_stderr")
public func pini_process_stderr(_ handle: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let handle else { return nil }
    let box = Unmanaged<_PiniProcessBox>.fromOpaque(handle).takeUnretainedValue()
    return box.errText
}

/// `processRelease(proc)` —— 归还句柄；最后一个份额归零时关文件、删临时文件、释放输出。
@_cdecl("pini_process_release")
public func pini_process_release(_ handle: UnsafeMutableRawPointer?) {
    _piniReleaseShare(handle)
}

// MARK: - 线程 / 同步 / 原子 / 时钟（语言面同步原语的底层）
// 四族十六条按运行时契约第 2 节登记。解释器自己的互斥与语言面 `Mutex` 共用这一层：
// 前者是解释器内部用，后者是用户可见的类型，实现只有这一份。

/// 句柄与裸指针互转：两侧都用 64 位位型，指针不参与计数。
@inline(__always) func _piniPtrToHandle(_ p: UnsafeMutableRawPointer) -> Int64 {
    Int64(Int(bitPattern: p))
}

@inline(__always) func _piniHandleToPtr(_ h: Int64) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer(bitPattern: Int(truncatingIfNeeded: h))
}

/// 线程入口的 C 形状：收一个 i64、无返回值。语言面不暴露线程，这条只给解释器用。
internal typealias _PiniThreadEntry = @convention(c) (Int64) -> Void

/// 一条已起线程的登记：入口与实参在跑完之前一直有效，`done` 供 join 等待。
/// 入口是裸指针而非函数类型，故本类跨线程传递不必再证 Sendable。
internal final class _PiniThreadRun: @unchecked Sendable {
    let entry: UnsafeMutableRawPointer
    let arg: Int64
    let done = DispatchSemaphore(value: 0)

    init(entry: UnsafeMutableRawPointer, arg: Int64) {
        self.entry = entry
        self.arg = arg
    }
}

/// 工作线程池：派发只入队、从不等线程空出，故父任务在池内派发子任务不自锁。
/// 宽度分两档：常驻档取 `max(4, 核数×2)`，用满即按需再起，到硬上限才排队。
///  行不通  只按常驻档排队：任务体会阻塞着等子任务，扇出超过它时队列只进不出，整池自锁。
internal final class _PiniWorkerPool: @unchecked Sendable {
    static let shared = _PiniWorkerPool()

    private let condition = NSCondition()
    private var queue: [_PiniThreadRun] = []
    /// 队首下标：出队只推进它，攒够一批再整体前移，免得每次出队都搬整个数组。
    private var head = 0
    private var started = 0
    /// 此刻正等活的线程数。派发时它为零就说明没有人能立刻接活。
    private var idle = 0
    private let residentWidth: Int
    private let hardWidth: Int

    private init() {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        residentWidth = max(4, cores * 2)
        hardWidth = max(64, cores * 8)
    }

    /// 硬上限：诊断面与直测取它作读数。
    var width: Int { hardWidth }

    /// 常驻宽度：空载时养着的线程数。
    var resident: Int { residentWidth }

    /// 派一条任务：入队即返回，队列长度只作背压，不阻塞派发方。
    func submit(_ run: _PiniThreadRun) {
        condition.lock()
        queue.append(run)
        // 没人空着就再起一条，直到硬上限；常驻档满了也照起，这正是解自锁的那一步。
        if idle == 0 && started < hardWidth {
            started += 1
            let worker = Thread { [weak self] in self?.drain() }
            worker.stackSize = 1 << 20
            worker.start()
        }
        condition.signal()
        condition.unlock()
    }

    /// 取活：空队列即等；取到就解锁再跑，跑完才回来取下一条。
    private func drain() {
        while true {
            condition.lock()
            while head >= queue.count {
                idle += 1
                condition.wait()
                idle -= 1
            }
            let run = queue[head]
            head += 1
            if head >= 64 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            condition.unlock()
            unsafeBitCast(run.entry, to: _PiniThreadEntry.self)(run.arg)
            run.done.signal()
        }
    }
}

/// `threadSpawn(entry, arg)` —— 派一条任务跑 `entry(arg)`，答句柄；入口为空答 `0`。
/// 上层只依赖「入口会被调用一次」：是否新起线程、栈多大，都属实现自选 —— 当前落工作线程池。
@_cdecl("pini_thread_spawn")
public func pini_thread_spawn(_ entry: UnsafeMutableRawPointer?, _ arg: Int64) -> Int64 {
    guard let entry else { return 0 }
    let run = _PiniThreadRun(entry: entry, arg: arg)
    _PiniWorkerPool.shared.submit(run)
    return _piniPtrToHandle(Unmanaged.passRetained(run).toOpaque())
}

/// `threadJoin(handle)` —— 等这条线程跑完，答 `0`；句柄非法答 `-1`。
/// 注意  join **消费**句柄，只许一次；第二次会读到已释放的对象。
@_cdecl("pini_thread_join")
public func pini_thread_join(_ handle: Int64) -> Int32 {
    guard let p = _piniHandleToPtr(handle) else { return -1 }
    let run = Unmanaged<_PiniThreadRun>.fromOpaque(p).takeRetainedValue()
    run.done.wait()
    return 0
}

/// `threadRelease(handle)` —— 不等线程跑完就归还句柄，供不需要 join 的派发方用。
/// 池在入队时就自己持了一份引用，故调用方一交回就能放；不交回则这条登记活到进程收场。
///  注意  归还之后不得再 `threadJoin` 同一个句柄。
@_cdecl("pini_thread_release")
public func pini_thread_release(_ handle: Int64) {
    guard let p = _piniHandleToPtr(handle) else { return }
    Unmanaged<_PiniThreadRun>.fromOpaque(p).release()
}

/// `threadSelf()` —— 当前线程的标识，只供诊断与取锁次序自检比较相等性。
/// 跨平台取值方式不同，故按系统头分开：两边都只保证「同一线程答同一个数」。
@_cdecl("pini_thread_self")
public func pini_thread_self() -> Int64 {
    #if canImport(Darwin)
    return Int64(Int(bitPattern: pthread_self()))
    #else
    return Int64(bitPattern: UInt64(pthread_self()))
    #endif
}

/// 互斥的非递归实现：`pthread_mutex_t` 放在堆上，因为它的地址必须固定，
/// 而 Swift 的 `inout` 在类字段上取址会与独占访问冲突。
internal final class _PiniMutex: @unchecked Sendable {
    let raw: UnsafeMutablePointer<pthread_mutex_t>

    init() {
        raw = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
        pthread_mutex_init(raw, nil)
    }

    deinit {
        pthread_mutex_destroy(raw)
        raw.deallocate()
    }
}

/// 条件变量的同一套摆放：与 `_PiniMutex` 成对使用，等待时原子释放对方的锁。
internal final class _PiniCond: @unchecked Sendable {
    let raw: UnsafeMutablePointer<pthread_cond_t>

    init() {
        raw = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
        _piniCondInit(raw)
    }

    deinit {
        pthread_cond_destroy(raw)
        raw.deallocate()
    }
}

/// 条件变量创建：非 Darwin 平台按 `CLOCK_MONOTONIC` 建，使定时等待与单调毫秒同源；
/// Darwin 的定时等待走相对时长接口，时钟由内核取单调钟，属性表无需设置。
internal func _piniCondInit(_ raw: UnsafeMutablePointer<pthread_cond_t>) {
    #if canImport(Darwin)
    pthread_cond_init(raw, nil)
    #else
    var attr = pthread_condattr_t()
    pthread_condattr_init(&attr)
    pthread_condattr_setclock(&attr, Int32(CLOCK_MONOTONIC))
    pthread_cond_init(raw, &attr)
    pthread_condattr_destroy(&attr)
    #endif
}

/// 在已持锁的 mutex 上等最多 `ms` 毫秒；答真表示超时，假表示被唤醒。
/// 调用方持锁进入；返回时仍持锁，与 `pthread_cond_wait` 的契约一致。
internal func _piniCondTimedWait(
    _ cond: UnsafeMutablePointer<pthread_cond_t>,
    _ mutex: UnsafeMutablePointer<pthread_mutex_t>,
    ms: Int64
) -> Bool {
    if ms <= 0 { return true }
    #if canImport(Darwin)
    var rel = timespec(tv_sec: Int(ms / 1000), tv_nsec: Int((ms % 1000) * 1_000_000))
    return pthread_cond_timedwait_relative_np(cond, mutex, &rel) == ETIMEDOUT
    #else
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    let totalNanos = Int64(ts.tv_nsec) + (ms % 1000) * 1_000_000
    ts.tv_sec += Int(ms / 1000) + Int(totalNanos / 1_000_000_000)
    ts.tv_nsec = Int(totalNanos % 1_000_000_000)
    return pthread_cond_timedwait(cond, mutex, &ts) == ETIMEDOUT
    #endif
}

/// `mutexNew()` —— 造一把未持有的锁，答句柄；造不出来答 `0`。
@_cdecl("pini_mutex_new")
public func pini_mutex_new() -> Int64 {
    _piniPtrToHandle(Unmanaged.passRetained(_PiniMutex()).toOpaque())
}

/// `mutexLock(m)` —— 取锁；已被别的任务持有时阻塞。答 `0` 成功、`-1` 句柄非法。
@_cdecl("pini_mutex_lock")
public func pini_mutex_lock(_ m: Int64) -> Int32 {
    guard let p = _piniHandleToPtr(m) else { return -1 }
    return pthread_mutex_lock(Unmanaged<_PiniMutex>.fromOpaque(p).takeUnretainedValue().raw)
}

/// `mutexUnlock(m)` —— 释锁；未持有时释锁即未定义，这里不查也不拦。
@_cdecl("pini_mutex_unlock")
public func pini_mutex_unlock(_ m: Int64) -> Int32 {
    guard let p = _piniHandleToPtr(m) else { return -1 }
    return pthread_mutex_unlock(Unmanaged<_PiniMutex>.fromOpaque(p).takeUnretainedValue().raw)
}

/// `mutexGuard(m, mode)` —— 解释面一个入口承担取与放：`mode` 零取锁、非零释锁。
/// 单独立名而不复用 `mutexLock` / `mutexUnlock`：解释面的按名分发认不得那两个名字，
/// 登记同名字会让分发表的实现原地递归到它自己。
@_cdecl("pini_mutex_guard")
public func pini_mutex_guard(_ m: Int64, _ mode: Int32) -> Int32 {
    return mode == 0 ? pini_mutex_lock(m) : pini_mutex_unlock(m)
}

/// `mutexFree(m)` —— 归还锁句柄；句柄归零即销毁底层互斥。
@_cdecl("pini_mutex_free")
public func pini_mutex_free(_ m: Int64) {
    guard let p = _piniHandleToPtr(m) else { return }
    Unmanaged<_PiniMutex>.fromOpaque(p).release()
}

/// `condNew()` —— 造一个条件变量，答句柄。
@_cdecl("pini_cond_new")
public func pini_cond_new() -> Int64 {
    _piniPtrToHandle(Unmanaged.passRetained(_PiniCond()).toOpaque())
}

/// `condWait(cond, mutex)` —— 原子地释放 `mutex` 并等到一次信号，醒来时重新持有它。
/// 两个参数必须成对：`cond` 上的信号只对持有同一把 `mutex` 的等待者有意义。
@_cdecl("pini_cond_wait")
public func pini_cond_wait(_ cond: Int64, _ mutex: Int64) -> Int32 {
    guard let cp = _piniHandleToPtr(cond), let mp = _piniHandleToPtr(mutex) else { return -1 }
    let c = Unmanaged<_PiniCond>.fromOpaque(cp).takeUnretainedValue()
    let m = Unmanaged<_PiniMutex>.fromOpaque(mp).takeUnretainedValue()
    return pthread_cond_wait(c.raw, m.raw)
}

/// `condSignal(c)` —— 唤醒一个等待者；没有等待者即无操作。
@_cdecl("pini_cond_signal")
public func pini_cond_signal(_ cond: Int64) {
    guard let cp = _piniHandleToPtr(cond) else { return }
    pthread_cond_signal(Unmanaged<_PiniCond>.fromOpaque(cp).takeUnretainedValue().raw)
}

/// `condBroadcast(c)` —— 唤醒全部等待者，供取消与收尾用。
@_cdecl("pini_cond_broadcast")
public func pini_cond_broadcast(_ cond: Int64) {
    guard let cp = _piniHandleToPtr(cond) else { return }
    pthread_cond_broadcast(Unmanaged<_PiniCond>.fromOpaque(cp).takeUnretainedValue().raw)
}

/// `condTimedWait(cond, mutex, ms)` —— 原子释锁并等至多 `ms` 毫秒，醒来时重新持锁。
/// 答零表示被信号唤醒，非零表示超时或参数非法；`ms <= 0` 不进入等待、直接答非零。
@_cdecl("pini_cond_timedwait")
public func pini_cond_timedwait(_ cond: Int64, _ mutex: Int64, _ ms: Int32) -> Int32 {
    guard let cp = _piniHandleToPtr(cond), let mp = _piniHandleToPtr(mutex) else { return -1 }
    if ms <= 0 { return 1 }
    let c = Unmanaged<_PiniCond>.fromOpaque(cp).takeUnretainedValue()
    let m = Unmanaged<_PiniMutex>.fromOpaque(mp).takeUnretainedValue()
    return _piniCondTimedWait(c.raw, m.raw, ms: Int64(ms)) ? 1 : 0
}

/// 原子格的取址：三个原子类型在运行时统一按 8 字节格摆放，宽度差异由语言面截断。
@inline(__always) func _piniAtomicCell(_ p: UnsafeMutableRawPointer) -> UnsafeMutablePointer<Int64> {
    p.assumingMemoryBound(to: Int64.self)
}

/// `atomicNew(initial)` —— 在堆上造一个 8 字节格并写入初值，答**格的地址**（不是对象句柄）。
/// 返回地址而非句柄，是为了让四法直接收同一个值：读写都按格子，不经一层解引用。
@_cdecl("pini_atomic_new")
public func pini_atomic_new(_ initial: Int64) -> Int64 {
    let cell = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    cell.initialize(to: initial)
    return Int64(Int(bitPattern: UnsafeMutableRawPointer(cell)))
}

/// `atomicFree(cell)` —— 归还 `atomicNew` 分配的格；重复归还即未定义行为。
@_cdecl("pini_atomic_free")
public func pini_atomic_free(_ cell: Int64) {
    guard let raw = _piniHandleToPtr(cell) else { return }
    _piniAtomicCell(raw).deallocate()
}

/// `atomicLoad(p)` —— 原子读，序 `seq_cst`。
/// 行不通  Darwin 的部署目标是 12，`Synchronization` 用不了，故走对齐 8 字节的单指令读。
@_cdecl("pini_atomic_load_i64")
public func pini_atomic_load_i64(_ p: UnsafeMutableRawPointer?) -> Int64 {
    guard let p else { return 0 }
    #if canImport(Darwin)
    return _piniAtomicCell(p).pointee
    #else
    return p.assumingMemoryBound(to: Atomic<Int64>.self).pointee.load(ordering: .sequentiallyConsistent)
    #endif
}

/// `atomicStore(p, v)` —— 原子写，序 `seq_cst`；对齐 8 字节写在两平台都是单指令。
@_cdecl("pini_atomic_store_i64")
public func pini_atomic_store_i64(_ p: UnsafeMutableRawPointer?, _ v: Int64) {
    guard let p else { return }
    #if canImport(Darwin)
    _piniAtomicCell(p).pointee = v
    #else
    p.assumingMemoryBound(to: Atomic<Int64>.self).pointee.store(v, ordering: .sequentiallyConsistent)
    #endif
}

/// `atomicAdd(p, n)` —— 原子加，答**加完之后**的值；计数与序号发号器靠这条。
@_cdecl("pini_atomic_add_i64")
public func pini_atomic_add_i64(_ p: UnsafeMutableRawPointer?, _ n: Int64) -> Int64 {
    guard let p else { return 0 }
    #if canImport(Darwin)
    return OSAtomicAdd64Barrier(n, _piniAtomicCell(p))
    #else
    return p.assumingMemoryBound(to: Atomic<Int64>.self).pointee.add(n, ordering: .sequentiallyConsistent).newValue
    #endif
}

/// `atomicCas(p, expected, new)` —— 当前值等于 `expected` 时写 `new` 并答 `1`，否则答 `0`。
@_cdecl("pini_atomic_cas_i64")
public func pini_atomic_cas_i64(_ p: UnsafeMutableRawPointer?, _ expected: Int64, _ new: Int64) -> Int32 {
    guard let p else { return 0 }
    #if canImport(Darwin)
    return OSAtomicCompareAndSwap64Barrier(expected, new, _piniAtomicCell(p)) ? 1 : 0
    #else
    let cell = p.assumingMemoryBound(to: Atomic<Int64>.self)
    let r = cell.pointee.compareExchange(expected: expected, desired: new, ordering: .sequentiallyConsistent)
    return r.exchanged ? 1 : 0
    #endif
}

/// `monotonicMillis()` —— 单调时钟的毫秒读数，只用于算间隔，不是墙钟。
@_cdecl("pini_monotonic_millis")
public func pini_monotonic_millis() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
}

// MARK: - 取消令牌与通道句柄（语言面 `Chan` 的运行时底座）

/// 取消令牌：协作式取消位加一张唤醒表。任务被取消时置位并触发全部唤醒动作，
/// 阻塞在通道等待上的线程据此醒来读到取消位，返回取消错误。
internal final class _PiniCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var nextId = 0
    private var wakers: [Int: () -> Void] = [:]

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// 登记唤醒动作；已取消时不登记并答 -1，调用方据此立即收场（不在持锁时回调）。
    func addWaker(_ body: @escaping () -> Void) -> Int {
        lock.lock()
        if cancelled {
            lock.unlock()
            return -1
        }
        let id = nextId
        nextId += 1
        wakers[id] = body
        lock.unlock()
        return id
    }

    func removeWaker(_ id: Int) {
        guard id >= 0 else { return }
        lock.lock()
        wakers.removeValue(forKey: id)
        lock.unlock()
    }

    func trigger() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        let actions = Array(wakers.values)
        wakers.removeAll()
        lock.unlock()
        for action in actions { action() }
    }
}

/// 线程本地绑定的取消令牌（自举解释器按任务绑定）；未绑定时取当前运行时任务的令牌。
internal let _piniBoundCancelKey: pthread_key_t = {
    var k = pthread_key_t()
    #if canImport(Glibc)
        let destructor: @convention(c) (UnsafeMutableRawPointer?) -> Void = { _ in }
    #else
        let destructor: @convention(c) (UnsafeMutableRawPointer) -> Void = { _ in }
    #endif
    pthread_key_create(&k, destructor)
    return k
}()

internal var _piniBoundCancelToken: _PiniCancelToken? {
    get {
        guard let raw = pthread_getspecific(_piniBoundCancelKey) else { return nil }
        return Unmanaged<_PiniCancelToken>.fromOpaque(raw).takeUnretainedValue()
    }
    set {
        pthread_setspecific(
            _piniBoundCancelKey,
            newValue.map { Unmanaged.passUnretained($0).toOpaque() })
    }
}

/// 当前线程生效的取消令牌：显式绑定优先，其次当前运行时任务。
internal var _piniActiveCancelToken: _PiniCancelToken? {
    if let bound = _piniBoundCancelToken { return bound }
    return _piniTaskCurrent?.cancelToken
}

/// 令牌句柄造出：不透明指针，持有者负责 `pini_cancel_token_free`。
@_cdecl("pini_cancel_token_new")
public func pini_cancel_token_new() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(_PiniCancelToken()).toOpaque()
}

/// 触发令牌：置取消位并唤醒全部登记动作，幂等。
@_cdecl("pini_cancel_token_trigger")
public func pini_cancel_token_trigger(_ token: UnsafeMutableRawPointer?) {
    guard let token else { return }
    Unmanaged<_PiniCancelToken>.fromOpaque(token).takeUnretainedValue().trigger()
}

/// 令牌是否已取消。
@_cdecl("pini_cancel_token_is_cancelled")
public func pini_cancel_token_is_cancelled(_ token: UnsafeMutableRawPointer?) -> Int32 {
    guard let token else { return 0 }
    return Unmanaged<_PiniCancelToken>.fromOpaque(token).takeUnretainedValue().isCancelled ? 1 : 0
}

/// 把令牌绑定到调用线程；空指针即解绑。
@_cdecl("pini_cancel_token_bind")
public func pini_cancel_token_bind(_ token: UnsafeMutableRawPointer?) {
    guard let token else {
        _piniBoundCancelToken = nil
        return
    }
    _piniBoundCancelToken = Unmanaged<_PiniCancelToken>.fromOpaque(token).takeUnretainedValue()
}

/// 归还令牌句柄。
@_cdecl("pini_cancel_token_free")
public func pini_cancel_token_free(_ token: UnsafeMutableRawPointer?) {
    guard let token else { return }
    Unmanaged<_PiniCancelToken>.fromOpaque(token).release()
}

/// 通道句柄：一把互斥锁、一只条件变量、按固定宽度步进的字节队列与关闭位。
/// 元素份额由调用方按「发送成功才接管」的口径进出：入队只搬字节、出队只交还字节；
/// 销毁时队列残留元素按标签与钩子逐份归还。
internal final class _PiniChanBox: @unchecked Sendable {
    let mutex: UnsafeMutablePointer<pthread_mutex_t>
    let cond: UnsafeMutablePointer<pthread_cond_t>
    let elemBytes: Int
    let elemTag: Int32
    let capacity: Int
    var queue: [UnsafeMutableRawPointer] = []
    var closed = false
    var hooks: _PiniArrayHooks?
    private var observers: [Int: () -> Void] = [:]
    private var nextObserver = 1

    init(elemBytes: Int, elemTag: Int32, capacity: Int) {
        self.elemBytes = elemBytes
        self.elemTag = elemTag
        self.capacity = capacity
        mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
        pthread_mutex_init(mutex, nil)
        cond = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
        _piniCondInit(cond)
    }

    deinit {
        for slot in queue {
            _piniChanReleaseElement(slot, tag: elemTag, hooks: hooks)
            pini_fast_free(slot)
        }
        pthread_cond_destroy(cond)
        cond.deallocate()
        pthread_mutex_destroy(mutex)
        mutex.deallocate()
    }

    func lock() { pthread_mutex_lock(mutex) }
    func unlock() { pthread_mutex_unlock(mutex) }

    /// 持锁时广播并在解锁后调用：返回观察者快照，调用方解锁后逐个执行。
    func notifyLocked() -> [() -> Void] {
        pthread_cond_broadcast(cond)
        return Array(observers.values)
    }

    /// 持锁时登记观察者（多路等待的唤醒口）。
    func addObserverLocked(_ body: @escaping () -> Void) -> Int {
        let id = nextObserver
        nextObserver += 1
        observers[id] = body
        return id
    }

    func removeObserverLocked(_ id: Int) {
        observers.removeValue(forKey: id)
    }

    /// 入队一份字节副本：调用方已交出元素份额，本层只分配槽并搬入。
    func enqueueLocked(_ bytes: UnsafeRawPointer) {
        let slot = pini_fast_alloc(UInt64(elemBytes))
        guard let slot else {
            pini_panic("Pini runtime error: channel element allocation failed")
        }
        memcpy(slot, bytes, elemBytes)
        queue.append(slot)
    }

    /// 出队一份字节：调用方取得元素份额；本层释放槽本身、不归还元素。
    func dequeueLocked(into out: UnsafeMutableRawPointer?) {
        let slot = queue.removeFirst()
        if let out { memcpy(out, slot, elemBytes) }
        pini_fast_free(slot)
    }
}

/// 按元素标签与聚合钩子归还一份队列残留元素（只用于通道销毁）。
internal func _piniChanReleaseElement(
    _ slot: UnsafeMutableRawPointer, tag: Int32, hooks: _PiniArrayHooks?
) {
    if _PiniTag(rawValue: tag) == .aggregate {
        hooks?.release?(slot)
    } else {
        _piniReleaseIfHandle(slot, tag)
    }
}

/// 把通道句柄从不透明指针还原；空指针答 nil。
@inline(__always) func _piniChanBox(_ p: UnsafeMutableRawPointer?) -> _PiniChanBox? {
    guard let p else { return nil }
    return Unmanaged<_PiniChanBox>.fromOpaque(p).takeUnretainedValue()
}

/// 写一条错误箱到调用方槽：取消类与否由 `isCancel` 定，槽是 8 字节字。
internal func _piniChanWriteError(
    _ outErr: UnsafeMutableRawPointer?, text: String, isCancel: Bool
) {
    guard let outErr else { return }
    let box = _piniMakeErrorValue(text, isCancel: isCancel)
    outErr.storeBytes(of: _piniWord(box), as: Int64.self)
}

/// 阻塞等待至多 `timeoutMs`（负值不限时）：调用方持锁进入，返回时仍持锁。
/// 持锁时先登记取消唤醒，醒来与返回都注销；超时答真。
internal func _piniChanWaitLocked(
    _ box: _PiniChanBox, timeoutMs: Int32, deadline: Int64?, wakerId: inout Int
) -> Bool {
    if wakerId < 0, let token = _piniActiveCancelToken {
        let id = token.addWaker {
            box.lock()
            pthread_cond_broadcast(box.cond)
            box.unlock()
        }
        if id < 0 { return false }
        wakerId = id
    }
    if let deadline {
        let remaining = deadline - Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        if remaining <= 0 { return true }
        return _piniCondTimedWait(box.cond, box.mutex, ms: remaining)
    }
    pthread_cond_wait(box.cond, box.mutex)
    return false
}

/// 通道构造：`capacity` 零为无界、正数为有界、负值陷阱；`elemBytes` 须为正。
@_cdecl("pini_chan_create")
public func pini_chan_create(
    _ elemBytes: Int32, _ elemTag: Int32, _ capacity: Int32
) -> UnsafeMutableRawPointer {
    guard elemBytes > 0 else {
        pini_panic("Pini runtime error: channel element width must be positive (got \(elemBytes))")
    }
    guard capacity >= 0 else {
        pini_panic("Pini runtime error: channel capacity must be non-negative (got \(capacity))")
    }
    let box = _PiniChanBox(
        elemBytes: Int(elemBytes), elemTag: elemTag, capacity: Int(capacity))
    return Unmanaged.passRetained(box).toOpaque()
}

/// 登记聚合元素的成员保留 / 归还钩子，与数组同规、须在首次写入前登记。
@_cdecl("pini_chan_set_element_hooks")
public func pini_chan_set_element_hooks(
    _ chan: UnsafeMutableRawPointer?,
    _ retain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?,
    _ release: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
) {
    guard let box = _piniChanBox(chan) else { return }
    box.lock()
    if retain == nil && release == nil {
        box.hooks = nil
    } else {
        box.hooks = _PiniArrayHooks(retain: retain, release: release)
    }
    box.unlock()
}

/// 通道关闭：幂等；只置关闭位并唤醒等待者，队列残留仍可被接收完。
@_cdecl("pini_chan_close")
public func pini_chan_close(_ chan: UnsafeMutableRawPointer?) {
    guard let box = _piniChanBox(chan) else { return }
    box.lock()
    box.closed = true
    let observers = box.notifyLocked()
    box.unlock()
    for observer in observers { observer() }
}

/// 关闭位只读查询。
@_cdecl("pini_chan_is_closed")
public func pini_chan_is_closed(_ chan: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = _piniChanBox(chan) else { return 0 }
    box.lock()
    let value = box.closed
    box.unlock()
    return value ? 1 : 0
}

/// 当前队列元素数。
@_cdecl("pini_chan_len")
public func pini_chan_len(_ chan: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = _piniChanBox(chan) else { return 0 }
    box.lock()
    let value = box.queue.count
    box.unlock()
    return Int32(value)
}

/// 归还通道句柄；残留元素逐份归还（不用于语言面，句柄惰性由运行时段持有）。
@_cdecl("pini_chan_release")
public func pini_chan_release(_ chan: UnsafeMutableRawPointer?) {
    guard let chan else { return }
    Unmanaged<_PiniChanBox>.fromOpaque(chan).release()
}

/// 发送的公共主体：`status` 0 成功接管份额、1 已关闭、2 取消或超时、3 未发送（非阻塞满/关）。
/// `blocking` 假时 `timeoutMs` 不参与等待；`writeErrors` 假时不写错误槽（`trySend` 用）。
internal func _piniChanSendCore(
    _ chan: UnsafeMutableRawPointer?, _ bytes: UnsafeRawPointer?, _ tag: Int32,
    timeoutMs: Int32, blocking: Bool, writeErrors: Bool, outErr: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniChanBox(chan), let bytes else { return 1 }
    if tag != box.elemTag {
        pini_panic("Pini runtime error: channel element tag mismatch (\(tag) vs \(box.elemTag))")
    }
    let deadline: Int64? = timeoutMs < 0 ? nil : Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) + Int64(timeoutMs)
    box.lock()
    var wakerId = -1
    defer {
        if wakerId >= 0 { _piniActiveCancelToken?.removeWaker(wakerId) }
        box.unlock()
    }
    while true {
        if let token = _piniActiveCancelToken, token.isCancelled {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "任务已取消", isCancel: true)
            return 2
        }
        if box.closed {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "通道已关闭", isCancel: false)
            return 1
        }
        if box.capacity == 0 || box.queue.count < box.capacity {
            box.enqueueLocked(bytes)
            let observers = box.notifyLocked()
            box.unlock()
            for observer in observers { observer() }
            box.lock()
            return 0
        }
        if !blocking {
            return 3
        }
        if let deadline, Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) >= deadline {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "等待发送超时: \(timeoutMs)ms", isCancel: true)
            return 2
        }
        if deadline != nil, timeoutMs == 0 {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "等待发送超时: 0ms", isCancel: true)
            return 2
        }
        let timedOut = _piniChanWaitLocked(box, timeoutMs: timeoutMs, deadline: deadline, wakerId: &wakerId)
        if timedOut {
            if let token = _piniActiveCancelToken, token.isCancelled {
                _piniChanWriteErrorIf(writeErrors, outErr, text: "任务已取消", isCancel: true)
            } else {
                _piniChanWriteErrorIf(writeErrors, outErr, text: "等待发送超时: \(timeoutMs)ms", isCancel: true)
            }
            return 2
        }
    }
}

/// 只在需要错误槽时写错误，`trySend` 不写。
internal func _piniChanWriteErrorIf(
    _ write: Bool, _ outErr: UnsafeMutableRawPointer?, text: String, isCancel: Bool
) {
    if write { _piniChanWriteError(outErr, text: text, isCancel: isCancel) }
}

/// 接收的公共主体：`status` 0 成功交出份额、1 已关闭且排空、2 取消或超时、3 无数据（非阻塞）。
internal func _piniChanRecvCore(
    _ chan: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?,
    timeoutMs: Int32, blocking: Bool, writeErrors: Bool, outErr: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniChanBox(chan) else { return 1 }
    let deadline: Int64? = timeoutMs < 0 ? nil : Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) + Int64(timeoutMs)
    box.lock()
    var wakerId = -1
    var result: Int32 = 3
    var observers: [() -> Void] = []
    while true {
        if let token = _piniActiveCancelToken, token.isCancelled {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "任务已取消", isCancel: true)
            result = 2
            break
        }
        if !box.queue.isEmpty {
            box.dequeueLocked(into: out)
            observers = box.notifyLocked()
            result = 0
            break
        }
        if box.closed {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "通道已关闭", isCancel: false)
            result = 1
            break
        }
        if !blocking {
            result = 3
            break
        }
        if timeoutMs == 0 {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "等待接收超时: 0ms", isCancel: true)
            result = 2
            break
        }
        if let deadline, Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) >= deadline {
            _piniChanWriteErrorIf(writeErrors, outErr, text: "等待接收超时: \(timeoutMs)ms", isCancel: true)
            result = 2
            break
        }
        let timedOut = _piniChanWaitLocked(box, timeoutMs: timeoutMs, deadline: deadline, wakerId: &wakerId)
        if timedOut {
            if let token = _piniActiveCancelToken, token.isCancelled {
                _piniChanWriteErrorIf(writeErrors, outErr, text: "任务已取消", isCancel: true)
            } else {
                _piniChanWriteErrorIf(writeErrors, outErr, text: "等待接收超时: \(timeoutMs)ms", isCancel: true)
            }
            result = 2
            break
        }
    }
    if wakerId >= 0 { _piniActiveCancelToken?.removeWaker(wakerId) }
    box.unlock()
    for observer in observers { observer() }
    return result
}

/// `chanSend(chan, bytes, tag, outErr)` —— 有界满时阻塞；成功接管元素份额。
@_cdecl("pini_chan_send")
public func pini_chan_send(
    _ chan: UnsafeMutableRawPointer?, _ bytes: UnsafeRawPointer?, _ tag: Int32,
    _ outErr: UnsafeMutableRawPointer?
) -> Int32 {
    return _piniChanSendCore(
        chan, bytes, tag, timeoutMs: -1, blocking: true, writeErrors: true, outErr: outErr)
}

/// `chanRecv(chan, outBytes, outErr)` —— 空时阻塞；成功交出一份元素份额。
@_cdecl("pini_chan_recv")
public func pini_chan_recv(
    _ chan: UnsafeMutableRawPointer?, _ outBytes: UnsafeMutableRawPointer?,
    _ outErr: UnsafeMutableRawPointer?
) -> Int32 {
    return _piniChanRecvCore(
        chan, outBytes, timeoutMs: -1, blocking: true, writeErrors: true, outErr: outErr)
}

/// `chanTrySend(chan, bytes, tag)` —— 非阻塞发送：答 0 已入队，答 1 未发送（满或关闭）。
@_cdecl("pini_chan_try_send")
public func pini_chan_try_send(
    _ chan: UnsafeMutableRawPointer?, _ bytes: UnsafeRawPointer?, _ tag: Int32
) -> Int32 {
    return _piniChanSendCore(
        chan, bytes, tag, timeoutMs: 0, blocking: false, writeErrors: false, outErr: nil) == 0 ? 0 : 1
}

/// `chanTryRecv(chan, outBytes)` —— 非阻塞接收：答 0 取到元素，答 1 无数据或已关闭。
@_cdecl("pini_chan_try_recv")
public func pini_chan_try_recv(
    _ chan: UnsafeMutableRawPointer?, _ outBytes: UnsafeMutableRawPointer?
) -> Int32 {
    return _piniChanRecvCore(
        chan, outBytes, timeoutMs: 0, blocking: false, writeErrors: false, outErr: nil) == 0 ? 0 : 1
}

/// `chanSendWithin(chan, bytes, tag, ms, outErr)` —— 限时发送：负值无限、零值只试一次。
@_cdecl("pini_chan_send_within")
public func pini_chan_send_within(
    _ chan: UnsafeMutableRawPointer?, _ bytes: UnsafeRawPointer?, _ tag: Int32,
    _ ms: Int32, _ outErr: UnsafeMutableRawPointer?
) -> Int32 {
    if ms == 0 {
        let status = _piniChanSendCore(
            chan, bytes, tag, timeoutMs: 0, blocking: true, writeErrors: true, outErr: outErr)
        return status
    }
    return _piniChanSendCore(
        chan, bytes, tag, timeoutMs: ms, blocking: true, writeErrors: true, outErr: outErr)
}

/// `chanRecvWithin(chan, outBytes, ms, outErr)` —— 限时接收：负值无限、零值只试一次。
@_cdecl("pini_chan_recv_within")
public func pini_chan_recv_within(
    _ chan: UnsafeMutableRawPointer?, _ outBytes: UnsafeMutableRawPointer?,
    _ ms: Int32, _ outErr: UnsafeMutableRawPointer?
) -> Int32 {
    return _piniChanRecvCore(
        chan, outBytes, timeoutMs: ms, blocking: true, writeErrors: true, outErr: outErr)
}

/// 多路等待的共享等待点：一把锁、一只条件变量与一个「被唤醒过」标志。
/// 观察者只置标志并广播，因此登记期间到等待前状态怎么变都不会丢唤醒。
internal final class _PiniSelectPoint: @unchecked Sendable {
    let mutex: UnsafeMutablePointer<pthread_mutex_t>
    let cond: UnsafeMutablePointer<pthread_cond_t>
    var signalled = false

    init() {
        mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
        pthread_mutex_init(mutex, nil)
        cond = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
        _piniCondInit(cond)
    }

    deinit {
        pthread_cond_destroy(cond)
        cond.deallocate()
        pthread_mutex_destroy(mutex)
        mutex.deallocate()
    }

    func notify() {
        pthread_mutex_lock(mutex)
        signalled = true
        pthread_cond_broadcast(cond)
        pthread_mutex_unlock(mutex)
    }
}

/// `chanSelect(handles, count, timeoutMs, outIndex, outPresent, outBytes, outErr)` ——
/// 在一个等待点上等多个通道：就绪取下标最小者，关闭排空答 `present = 0`，
/// 超时与取消答状态 2；`timeoutMs` 负值不限、零值非阻塞。
@_cdecl("pini_chan_select")
public func pini_chan_select(
    _ handles: UnsafeMutableRawPointer?, _ count: Int32, _ timeoutMs: Int32,
    _ outIndex: UnsafeMutableRawPointer?, _ outPresent: UnsafeMutableRawPointer?,
    _ outBytes: UnsafeMutableRawPointer?, _ outErr: UnsafeMutableRawPointer?
) -> Int32 {
    let total = Int(count)
    guard let handles, total > 0 else {
        _piniChanWriteError(outErr, text: "select 没有通道", isCancel: false)
        return 1
    }
    let rawHandles = handles.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    var boxes: [_PiniChanBox] = []
    boxes.reserveCapacity(total)
    for index in 0..<total {
        guard let box = _piniChanBox(rawHandles[index]) else {
            _piniChanWriteError(outErr, text: "select 通道句柄为空", isCancel: false)
            return 1
        }
        boxes.append(box)
    }
    let point = _PiniSelectPoint()
    var observerIds = [Int](repeating: -1, count: total)
    for (index, box) in boxes.enumerated() {
        box.lock()
        observerIds[index] = box.addObserverLocked { point.notify() }
        box.unlock()
    }
    var wakerId = -1
    if let token = _piniActiveCancelToken {
        wakerId = token.addWaker { point.notify() }
    }
    defer {
        if wakerId >= 0 { _piniActiveCancelToken?.removeWaker(wakerId) }
        for (index, box) in boxes.enumerated() where observerIds[index] >= 0 {
            box.lock()
            box.removeObserverLocked(observerIds[index])
            box.unlock()
        }
    }
    let deadline: Int64? = timeoutMs < 0 ? nil : Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) + Int64(timeoutMs)
    while true {
        if let token = _piniActiveCancelToken, token.isCancelled {
            _piniChanWriteError(outErr, text: "任务已取消", isCancel: true)
            return 2
        }
        // 先取到「本层这次扫描需要的状态」再决定；任一就绪即按最小下标返回。
        for (index, box) in boxes.enumerated() {
            box.lock()
            if let token = _piniActiveCancelToken, token.isCancelled {
                box.unlock()
                _piniChanWriteError(outErr, text: "任务已取消", isCancel: true)
                return 2
            }
            if !box.queue.isEmpty {
                box.dequeueLocked(into: outBytes)
                let observers = box.notifyLocked()
                box.unlock()
                for observer in observers { observer() }
                outIndex?.storeBytes(of: Int32(index), as: Int32.self)
                outPresent?.storeBytes(of: Int32(1), as: Int32.self)
                return 0
            }
            if box.closed {
                box.unlock()
                outIndex?.storeBytes(of: Int32(index), as: Int32.self)
                outPresent?.storeBytes(of: Int32(0), as: Int32.self)
                return 0
            }
            box.unlock()
        }
        if timeoutMs == 0 {
            _piniChanWriteError(outErr, text: "等待通道超时: 0ms", isCancel: true)
            return 2
        }
        if let deadline {
            let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
            if now >= deadline {
                _piniChanWriteError(outErr, text: "等待通道超时: \(timeoutMs)ms", isCancel: true)
                return 2
            }
        }
        pthread_mutex_lock(point.mutex)
        if point.signalled {
            point.signalled = false
            pthread_mutex_unlock(point.mutex)
            continue
        }
        if let deadline {
            let remaining = deadline - Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
            let timedOut = _piniCondTimedWait(point.cond, point.mutex, ms: remaining)
            point.signalled = false
            pthread_mutex_unlock(point.mutex)
            if timedOut {
                _piniChanWriteError(outErr, text: "等待通道超时: \(timeoutMs)ms", isCancel: true)
                return 2
            }
        } else {
            pthread_cond_wait(point.cond, point.mutex)
            point.signalled = false
            pthread_mutex_unlock(point.mutex)
        }
    }
}
