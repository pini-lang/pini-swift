import Foundation
import PiniSemantics
import PiniSyntax
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
// 原子格在非 Darwin 平台借 `Atomic<Int64>` 落地；Darwin 的部署目标够不到该框架，走 OSAtomic 一族。
import Synchronization

/// 并发工作节点同时是取消节点：取消沿 `Future` 树传播，不另立 `CancelScope`。
/// 三重身份——结果载体（`resolve`/`reject`/`wait`）、取消节点（`isCancelled` + 递归 `cancel()`）、
/// 树节点（`parent`/`children`，spawn 时即建链，故子句柄被丢弃也不影响父取消时连带停止）。
public final class FutureValue: @unchecked Sendable {
    // 全部可变状态由 `lock` 保护；句柄的设计目的就是跨线程传递 ⇒ 手工声明，不由编译器推断。
    // MARK: - 同步原语（后端实现细节，并发后端抽象 / 并发调度脊柱 ）

    // `lock` 及其保护的 `wait` / `resolve` / `reject` 临界区，当前以 Foundation `NSLock`
    // 实现，属**后端实现细节**。将来跨平台后端以可移植同步原语（pthread / 原子 parking）
    // 替换时，仅需改动此处，不改变 `FutureValue` 的契约语义（取消树 / 结果传播不变）。
    private let lock = NSLock()
    public private(set) var isResolved: Bool = false
    public private(set) var result: Value? = nil
    public private(set) var error: RuntimeError? = nil
    private var waiters: [() -> Void] = []
    /// 挂起式等待（`whenResolved`）的续体回调，与 `waiters` 并行维护：
    /// 阻塞 `wait()` 用 `waiters`（无参回调），挂起 `whenResolved` 用 `suspendCallbacks`（携带 `Result` 值）。
    /// 零 Swift 并发运行时依赖，故不受平台限制。
    private var suspendCallbacks: [(Result<Value, RuntimeError>) -> Void] = []

    // MARK: - 结构化取消

    private var cancelled: Bool = false
    /// 父节点弱引用（父强持有子，子弱引用父，避免保留环）。
    public private(set) weak var parent: FutureValue?
    private var children: [FutureValue] = []
    private var cancelHandlers: [() -> Void] = []

    /// 是否已被取消（手动 `t.cancel()` / 父任务返回自动取消 / 超时归约取消）。
    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    public init() {}

    /// 登记子任务：在 spawn 时调用。若父已被取消，新子任务立即被取消（不漏网）。
    public func addChild(_ child: FutureValue) {
        lock.lock()
        if cancelled {
            lock.unlock()
            child.cancel()
            return
        }
        child.parent = self
        children.append(child)
        lock.unlock()
    }

    /// 当前仍登记在册的子任务快照，供父任务返回时自动取消使用。
    public func childrenSnapshot() -> [FutureValue] {
        lock.lock(); defer { lock.unlock() }
        return children
    }

    /// 是否已终结（resolve / reject 之一已发生）。线程安全读。
    public var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return isResolved
    }

    /// 已被 join 的子任务脱离父节点：其生命周期已被显式消费，不再受「父返回自动取消」约束。
    /// 同时起到剪枝作用，避免长生命周期任务的 `children` 无界增长。
    public func detachFromParent() {
        guard let p = parent else { return }
        p.removeChild(self)
    }

    private func removeChild(_ child: FutureValue) {
        lock.lock()
        children.removeAll { $0 === child }
        lock.unlock()
        child.parent = nil
    }

    /// 父返回自动取消：任务体结束（正常返回 / 抛错 / 被取消）时取消所有未 join 且未完成的子任务，
    /// 保证子任务生命周期不超出父任务。已 join 的子已脱钩不在册；已完成未 join 的子无占用，不取消。
    public func cancelUnjoinedChildren() {
        lock.lock()
        let kids = children
        children = []
        lock.unlock()
        for kid in kids where !kid.isFinished {
            kid.cancel()
        }
    }

    /// scope 收口：快照 `children` 后分区——未完成则 `cancel()`；已完成且为 `err(...)` 值或已 `reject` 的收集为 leaked。
    /// 已完成 `ok(...)` 不算泄漏：结果仍可读，取消不是追溯性失效。
    /// 返回 leaked 供 `return` 边界翻转成 `err(aggregate)`；已脱钩的子不在 `children`，天然不计入。
    public func closeScope() -> [Value] {
        lock.lock()
        let kids = children
        children = []
        lock.unlock()
        var leaked: [Value] = []
        for kid in kids {
            guard kid.isFinished else { kid.cancel(); continue }
            if let e = kid.error {
                // reject（运行时错误 / 取消）→ 以错误值形式计入 leaked
                leaked.append(.tagged(tag: 1, payloads: [.string(e.description)], name: "err"))
            } else if let r = kid.result, case .tagged(let tag, _, _) = r, tag == 1 {
                // resolve 成 err 值（errors-as-data 的失败）→ 计入 leaked；Result 的标签约定是一为 err
                leaked.append(r)
            }
        }
        return leaked
    }

    /// 递归取消：标记自身 → 唤醒所有阻塞的 `wait()` → 逐个递归取消子任务。
    /// 取消是协作式的：worker 不会被强杀，而是在下一个检查点（异步体入口 / join 前）看到标志后提前结束，
    /// 故取消是最终一致的。
    public func cancel() {
        lock.lock()
        if cancelled { lock.unlock(); return }
        cancelled = true
        let kids = children
        let ws = waiters
        let handlers = cancelHandlers
        waiters = []
        cancelHandlers = []
        lock.unlock()
        // 先唤醒本节点的等待者（阻塞中的 join 立即得到 CancelError），再向下传播。
        ws.forEach { $0() }
        kids.forEach { $0.cancel() }
        // 附加取消联动：`joinAll` 聚合节点据此取消其成员。成员不在子表中，
        // 因为它们的父作用域另有归属，不能被聚合节点篡改父链。
        handlers.forEach { $0() }
    }

    /// 注册取消联动回调：本节点被取消时触发（已取消则立即触发）。
    /// 用于「非父子关系但需随之取消」的联动，如 `joinAll` 聚合节点 → 其成员任务。
    public func onCancel(_ handler: @escaping () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return
        }
        cancelHandlers.append(handler)
        lock.unlock()
    }

    public func resolve(_ value: Value) {
        lock.lock()
        guard !isResolved else { lock.unlock(); return }
        isResolved = true
        result = value
        let ws = waiters
        let scs = suspendCallbacks
        waiters = []
        suspendCallbacks = []
        lock.unlock()
        ws.forEach { $0() }
        scs.forEach { $0(.success(value)) }
    }

    public func reject(_ error: RuntimeError) {
        lock.lock()
        guard !isResolved else { lock.unlock(); return }
        isResolved = true
        self.error = error
        let ws = waiters
        let scs = suspendCallbacks
        waiters = []
        suspendCallbacks = []
        lock.unlock()
        ws.forEach { $0() }
        scs.forEach { $0(.failure(error)) }
    }

    public func onResolved(_ waiter: @escaping () -> Void) {
        lock.lock()
        if isResolved {
            lock.unlock()
            waiter()
            return
        }
        waiters.append(waiter)
        lock.unlock()
    }

    /// 阻塞当前线程直至 resolve / reject / 被取消：resolve 返回值，reject 与取消都抛出运行时错误。
    /// 取消优先级高于结果——一旦 `cancelled`，即使 worker 随后正常 resolve，join 仍恒得取消错误，
    /// 保证「取消后结果确定」而非竞态。
    public func wait() throws -> Value {
        lock.lock()
        if cancelled {
            lock.unlock()
            throw FutureValue.cancelError()
        }
        if isResolved {
            let e = error
            let r = result
            lock.unlock()
            if let e = e { throw e }
            return r ?? .null
        }
        let group = DispatchGroup()
        group.enter()
        waiters.append { group.leave() }
        lock.unlock()
        group.wait()
        lock.lock()
        let wasCancelled = cancelled
        let e = error
        let r = result
        lock.unlock()
        if wasCancelled { throw FutureValue.cancelError() }
        if let e = e { throw e }
        return r ?? .null
    }

    /// 自建续体挂起，零 Swift 并发运行时依赖。已 resolve 时同步回调，否则登记续体待 resolve/reject 唤醒。
    /// 调用方随后应返回并释放 OS 线程，由 executor 驱动续体——这是 `await` 不阻塞线程的底层机制。
    /// 子任务被取消会自行 `reject`，回调自然得到 `.failure`，此处无需特判。
    func whenResolved(_ cb: @escaping (Result<Value, RuntimeError>) -> Void) {
        lock.lock()
        if isResolved {
            let outcome: Result<Value, RuntimeError> =
                error.map { .failure($0) }
                ?? (result.map { .success($0) } ?? .success(.null))
            lock.unlock()
            cb(outcome)
            return
        }
        suspendCallbacks.append(cb)
        lock.unlock()
    }

    /// 带超时的阻塞等待：期内完成则与 `wait()` 同语义；超时返回 `nil` 且不改变 Future 状态，
    /// 取消与否由调用方决定；等待期间被取消则抛出 `taskCancelled`。
    public func wait(timeout seconds: Double) throws -> Value? {
        lock.lock()
        if cancelled {
            lock.unlock()
            throw FutureValue.cancelError()
        }
        if isResolved {
            let e = error
            let r = result
            lock.unlock()
            if let e = e { throw e }
            return r ?? .null
        }
        let group = DispatchGroup()
        group.enter()
        waiters.append { group.leave() }
        lock.unlock()
        if group.wait(timeout: .now() + max(0, seconds)) == .timedOut {
            return nil
        }
        lock.lock()
        let wasCancelled = cancelled
        let e = error
        let r = result
        lock.unlock()
        if wasCancelled { throw FutureValue.cancelError() }
        if let e = e { throw e }
        return r ?? .null
    }

    static func cancelError(reason: String = "任务已被取消") -> RuntimeError {
        return .taskCancelled(reason: reason, location: SourceLocation(line: 0, column: 0, fileName: "<builtin>"))
    }
}

/// 值：按静态类型分派；标量与文本按值，聚合按值持载荷，计数族按下标进 `ValueTables`。
/// 值里只存下标，故值的拷贝不改计数；份额只随存储点的 `adopt` 与 `releaseOld` 动。
public enum Value {
    case int(Int)
    case float(Double)
    case string(String)
    /// `Char`：一个扩展字素簇。载荷类型是 `String`，与 `string` 同表示，故打印、拼接、
    /// 运行时段句柄等既有字符串路径无需转换即可套用；
    /// 「恰好一个字素」这条不变量由类型系统保证，不靠表示层。
    case char(String)
    case bool(Bool)
    /// 元组值。`labels[i]` 对应 `elements[i]` 的可选标签（nil 为位置元素；位置元组全为 nil 或空数组）。
    /// 与 `TypeAnnotation.tuple(labels:)` / `Expression.tuple(labels:)` 对齐，供 `.名称` 标签访问。
    case tuple(labels: [String?], elements: [Value])
    /// 可选与结果：标签含义由静态类型定，运行期不再分派类型，载荷逐项持值。
    /// `name` 只服务展示（`some` / `none` / `ok` / `err`），不参与判等与分派。
    case tagged(tag: Int, payloads: [Value], name: String?)
    /// 用户枚举：除标签与载荷外带用例名，展示与判等可直接读，不必回查类型表。
    case enumValue(caseName: String, tag: Int, payloads: [Value])
    /// 容器盒下标：数组、字典、集合各带种类码，盒在 `ValueTables.containers`。
    case collection(Int)
    /// 名义实例下标：对象与结构体同表，种类码区分，字段表在表项里。
    case record(Int)
    /// 闭包下标：函数体与捕获的捕获盒列表在表项里。
    case closure(Int)
    /// 捕获盒下标：被捕获的局部量搬进盒，槽里改写成本值，读写穿透到盒里。
    case cell(Int)
    case weakRef(Int)
    case lazyRef(Int)
    /// 原始指针 `*T` —— 引用语义承载（class），复制共享同一地址。
    case rawPointer(RawPointerValue)
    /// 互斥锁句柄：身份即句柄，非递归；语言面只经 `withLock` 进出。
    case mutex(MutexValue)
    /// 原子格句柄：8 字节格，按 `seq_cst` 读写；窄类型由调用点收放。
    case atomic(AtomicCellValue)
    case future(FutureValue)
    case null
}

/// 互斥锁句柄：非递归 `NSLock`，与运行时的 `_PiniMutex` 同规（不检测重入）。
public final class MutexValue: @unchecked Sendable {
    private let inner = NSLock()

    public init() {}

    public func lock() {
        inner.lock()
    }

    public func unlock() {
        inner.unlock()
    }
}

/// 原子格句柄：一块 8 字节格上的 `seq_cst` 读改写；`add` 答加完之后的值。
public final class AtomicCellValue: @unchecked Sendable {
    private let cell: UnsafeMutablePointer<Int64>

    public init(_ initial: Int64) {
        cell = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        cell.initialize(to: initial)
    }

    deinit {
        cell.deallocate()
    }

    /// 原子读：Darwin 无 `Synchronization`，用取加零的屏障原子操作代替裸读。
    public func load() -> Int64 {
        #if canImport(Darwin)
        return OSAtomicAdd64Barrier(0, cell)
        #else
        return UnsafeMutableRawPointer(cell).assumingMemoryBound(to: Atomic<Int64>.self).pointee
            .load(ordering: .sequentiallyConsistent)
        #endif
    }

    /// 原子写：同值块内 CAS 直到写入成功，保证读侧看不到裸写与非原子读的交错。
    public func store(_ value: Int64) {
        #if canImport(Darwin)
        var expected = load()
        while !OSAtomicCompareAndSwap64Barrier(expected, value, cell) {
            expected = load()
        }
        #else
        UnsafeMutableRawPointer(cell).assumingMemoryBound(to: Atomic<Int64>.self).pointee
            .store(value, ordering: .sequentiallyConsistent)
        #endif
    }

    /// 原子加：答加完之后的值。
    public func add(_ delta: Int64) -> Int64 {
        #if canImport(Darwin)
        return OSAtomicAdd64Barrier(delta, cell)
        #else
        return UnsafeMutableRawPointer(cell).assumingMemoryBound(to: Atomic<Int64>.self).pointee
            .add(delta, ordering: .sequentiallyConsistent).newValue
        #endif
    }

    /// 比较交换：当前值等于期望才写入新值并答真。
    public func compareExchange(expected: Int64, desired: Int64) -> Bool {
        #if canImport(Darwin)
        return OSAtomicCompareAndSwap64Barrier(expected, desired, cell)
        #else
        return UnsafeMutableRawPointer(cell).assumingMemoryBound(to: Atomic<Int64>.self).pointee
            .compareExchange(
                expected: expected, desired: desired, ordering: .sequentiallyConsistent
            ).exchanged
        #endif
    }
}

/// 变量槽指针：`&名` 的读写入口回到绑定所在的作用域层，不经内存地址。
/// `identity` 由环境身份与变量名拼成：同一变量的两次取址相等，不同变量不等。
/// 层被整体丢弃后读写报未定义，与悬垂指针同义。
public final class PointerSlot {
    public let read: () throws -> Value
    public let write: (Value) throws -> Void
    public let identity: String

    public init(read: @escaping () throws -> Value, write: @escaping (Value) throws -> Void, identity: String) {
        self.read = read
        self.write = write
        self.identity = identity
    }
}

/// `*T` 原始指针：`pointer` 是裸地址（C ABI），`elemType` 给 load/store 的编解码宽度，
/// `freesMemory` 表示解释器是否负责释放。`slot` 非 nil 时是槽指针，读写回到变量绑定，
/// `pointer` 只占位、不解引用也不可传给 C；引用语义下复制共享同一地址。
public final class RawPointerValue {
    public let pointer: UnsafeMutableRawPointer
    public let elemType: TypeAnnotation?
    /// 槽指针的读写入口；裸地址形态为 nil。
    public let slot: PointerSlot?
    private let freesMemory: Bool

    public init(
        pointer: UnsafeMutableRawPointer, elemType: TypeAnnotation?, freesMemory: Bool,
        slot: PointerSlot? = nil
    ) {
        self.pointer = pointer
        self.elemType = elemType
        self.freesMemory = freesMemory
        self.slot = slot
    }

    deinit {
        if freesMemory { pointer.deallocate() }
    }

    /// 指针算术（`p + n`）：按元素 stride 偏移（stride 从 elemType 推断，未知元素类型按 1 字节）。
    public func advanced(by count: Int) -> UnsafeMutableRawPointer {
        let stride = RawPointerValue.stride(of: elemType) ?? 1
        return pointer.advanced(by: stride * count)
    }

    /// `*T` 元素类型的字节宽度。nil = 未知（按 1 字节）。
    /// 标量宽度取自 `CPointerTarget`：`p + n` 的步长与 `load` / `store` 的编解码宽度必须是同一个数。
    public static func stride(of type: TypeAnnotation?) -> Int? {
        guard let t = type else { return nil }
        switch t {
        case .simple(let name, _):
            return CPointerTarget.width(of: name)
        case .pointer: return MemoryLayout<UnsafeMutableRawPointer>.size
        default: return nil
        }
    }

    /// 从值推断 `*T` 元素类型（槽指针的占位元素类型用）。int→I64、float→F64、bool→Bool。
    public static func elemType(for value: Value) -> TypeAnnotation? {
        switch value {
        case .int: return .simple(name: "I64", location: SourceLocation(line: 0, column: 0, fileName: "<builtin>"))
        case .float: return .simple(name: "F64", location: SourceLocation(line: 0, column: 0, fileName: "<builtin>"))
        case .bool: return .simple(name: "Bool", location: SourceLocation(line: 0, column: 0, fileName: "<builtin>"))
        default: return nil
        }
    }
}

extension Value: Equatable {
    /// 只比本层能直接比的部分：带标签值与元组按标签、载荷逐项比；计数族按下标比身份 ——
    /// 结构相等要读表，语言判等由 `ValueTables` 承担，不在这里猜。
    public static func == (lhs: Value, rhs: Value) -> Bool {
        switch (lhs, rhs) {
        case (.int(let l), .int(let r)): return l == r
        case (.float(let l), .float(let r)): return l == r
        case (.string(let l), .string(let r)): return l.utf8.elementsEqual(r.utf8)
        // `Char` 与 `String` 是相容对（同表示），比较一律按 UTF-8 字节序列 —— 与编译通道的
        // 「先比长度再 `memcmp`」同一条判据，不做规范等价。
        // 用 Swift 的 `==` 会让 NFD 的 `é` 与预组合的 `é` 相等，而编译产物上那两个字节不等。
        case (.char(let l), .char(let r)): return l.utf8.elementsEqual(r.utf8)
        case (.char(let l), .string(let r)): return l.utf8.elementsEqual(r.utf8)
        case (.string(let l), .char(let r)): return l.utf8.elementsEqual(r.utf8)
        case (.bool(let l), .bool(let r)): return l == r
        case (.tuple(_, let l), .tuple(_, let r)): return l == r
        case (.tagged(let lt, let lp, _), .tagged(let rt, let rp, _)): return lt == rt && lp == rp
        case (.enumValue(let ln, let lt, let lp), .enumValue(let rn, let rt, let rp)):
            return ln == rn && lt == rt && lp == rp
        case (.collection(let l), .collection(let r)): return l == r
        case (.record(let l), .record(let r)): return l == r
        case (.closure(let l), .closure(let r)): return l == r
        case (.cell(let l), .cell(let r)): return l == r
        case (.weakRef(let l), .weakRef(let r)): return l == r
        case (.lazyRef(let l), .lazyRef(let r)): return l == r
        case (.rawPointer(let l), .rawPointer(let r)):
            // 槽指针按变量身份比：槽形态没有可比的内存地址，按占位地址比会让两个不同变量相等。
            if let ls = l.slot, let rs = r.slot { return ls.identity == rs.identity }
            if l.slot != nil || r.slot != nil { return false }
            return l.pointer == r.pointer
        case (.future(let l), .future(let r)): return l === r
        case (.mutex(let l), .mutex(let r)): return l === r
        case (.atomic(let l), .atomic(let r)): return l === r
        case (.null, .null): return true
        default: return false
        }
    }
}
