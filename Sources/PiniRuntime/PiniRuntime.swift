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

/// 运行时侧的不可达断言：C ABI 路径不能抛错，前提被上游保证时以原消息崩溃。
@inline(__always)
internal func _piniInvariantFailure(_ message: String) -> Never {
    fatalError(message)
}

// MARK: - 并发后端抽象：集合 / COW 运行时 shim（Swift 实现，C ABI 边界）

// MARK: - 显式 share count 与写时复制（COW）基础设施
// 句柄的 share count 住在运行时而非 ARC：LLVM 后端里 `var b = a` 只把不透明句柄（裸 `ptr`）复制到另一个
// alloca 槽，ARC 看不见这次别名 ⇒ `isKnownUniquelyReferenced` 恒真；故按 `shares` 判分裂：别名点 retain、写前 ensure_unique。

// 份额契约（codegen 与运行时的分工）：`pini_*_create` 产出 shares == 1 的 box，归还责任随句柄走 —— 变量槽或
// 被写入的父容器。写入口只搬字节、不 retain，故调用方须自带一份（别名先 retain），入口必消费：落槽则接管、
// 不落槽（重复元素 / 既有键）则归还。box `deinit` 对句柄型元素递减一份 share。

/// 份额格的原子读。独占判定只信它：裸读可能把已被减走的份额读回旧值。
/// 对齐的 8 字节读在 arm64 / x86_64 上是单指令，故 Darwin 侧普通读即为原子读。
@inline(__always) func _piniShareLoad(_ cell: UnsafeMutablePointer<Int64>) -> Int64 {
    #if canImport(Darwin)
    return cell.pointee
    #else
    return UnsafeMutableRawPointer(cell)
        .assumingMemoryBound(to: Atomic<Int64>.self).pointee
        .load(ordering: .acquiring)
    #endif
}

/// 份额格的原子加，返回**加完之后**的值。份额与存储引用数都按 64 位记，故两者共用本条。
///  注意  `OSAtomicAdd64Barrier` 与 32 位同规、答新值；`Synchronization` 的 `add` 答元组，取后一半。
@inline(__always) func _piniShareAdd(_ cell: UnsafeMutablePointer<Int64>, _ delta: Int64) -> Int64 {
    #if canImport(Darwin)
    return OSAtomicAdd64Barrier(delta, cell)
    #else
    return UnsafeMutableRawPointer(cell)
        .assumingMemoryBound(to: Atomic<Int64>.self).pointee
        .add(delta, ordering: .acquiringAndReleasing).newValue
    #endif
}

/// 份额格的原子比较交换：当前值等于 `expected` 时写 `desired`，答是否交换成功。
/// 判独占与转移份额必须合成一次比较交换：分两步会让两条任务都判共享、都减，原格多记一份而永不归零。
@inline(__always) func _piniShareCas(
    _ cell: UnsafeMutablePointer<Int64>, _ expected: Int64, _ desired: Int64
) -> Bool {
    #if canImport(Darwin)
    return OSAtomicCompareAndSwap64Barrier(expected, desired, cell)
    #else
    return UnsafeMutableRawPointer(cell)
        .assumingMemoryBound(to: Atomic<Int64>.self).pointee
        .compareExchange(expected: expected, desired: desired, ordering: .acquiringAndReleasing)
        .exchanged
    #endif
}

/// 所有容器 box 的公共基类：携带 share count 与深拷协议。
/// 以基类承载使 `pini_handle_*` 系列可类型无关地操作任意容器句柄（`fromOpaque` 后动态转型），
/// 无需 IR 侧按类型分派 retain/split，也免去查三张 live 表的 O(n) 判型。
internal class _PiniBox {
    /// 持有此句柄的「变量槽」数目（显式 share count）。创建时为 1；别名点递增，分裂或销毁递减。
    /// 计数内联在对象槽里，用 `withUnsafeMutablePointer` 取地址后走同一组原子原语。
    var sharesValue: Int64 = 1

    /// 当前份额，只读。独占断言与诊断取这里。
    var shares: Int { Int(shareLoad()) }

    /// 原子读份额。
    @inline(__always) func shareLoad() -> Int64 {
        withUnsafeMutablePointer(to: &sharesValue) { _piniShareLoad($0) }
    }

    /// 原子加份额，返回加后的值。
    @inline(__always) func shareAdd(_ delta: Int64) -> Int64 {
        withUnsafeMutablePointer(to: &sharesValue) { _piniShareAdd($0, delta) }
    }

    /// 份额比较交换：判独占与转移份额须合成一次。
    @inline(__always) func shareCas(_ expected: Int64, _ desired: Int64) -> Bool {
        withUnsafeMutablePointer(to: &sharesValue) { _piniShareCas($0, expected, desired) }
    }

    /// 深拷自身用于 COW 分裂：新 box `shares == 1`，且对每个 `tag == .handle` 的
    /// 嵌套元素调用 retain（内层由此变为共享，后续内层写会再次分裂——即「递归分裂」）。
    func cowCopy() -> _PiniBox { _piniInvariantFailure("_PiniBox.cowCopy 未实现") }
}

/// 新建 box 的句柄：`passRetained` 交出一份持有，句柄份额归零时归还。
/// 创建与销毁只动本 box 自己的原子计数，不共享任何全局状态。
internal func _piniRegister(_ box: _PiniBox) -> UnsafeMutableRawPointer {
    return Unmanaged.passRetained(box).toOpaque()
}

/// 递减句柄的 share count；归零则释放那份持有（release 触发 `deinit`，会递归回到本函数）。
/// 计数走原子，减一与判零是同一次操作；同一句柄释放两次，第二次读的是已回收的盒。
internal func _piniReleaseShare(_ h: UnsafeMutableRawPointer?) {
    guard let h else { return }
    let box = Unmanaged<_PiniBox>.fromOpaque(h).takeUnretainedValue()
    guard box.shareAdd(-1) <= 0 else { return }
    Unmanaged<_PiniBox>.fromOpaque(h).release()
}

/// 元素 box 内容若为可计数引用（嵌套句柄或字符串），递增其计数；供 `cowCopy` 用：字节复制会让两个
/// 容器持有同一内层值，必须计入共享。`.str` 与 `.handle` 同走这一条通道，差别只在计数住在哪
/// （容器在 `_PiniBox.shares`，字符串在自己的头格）；常量串的 retain 是无操作，故不必分辨。
internal func _piniRetainIfHandle(_ elemBox: UnsafeRawPointer, _ tag: Int32) {
    if _PiniTag(rawValue: tag) == .str {
        pini_str_retain(elemBox.load(as: UnsafeMutablePointer<CChar>?.self))
        return
    }
    guard _PiniTag(rawValue: tag) == .handle else { return }
    let inner = elemBox.load(as: UnsafeMutableRawPointer?.self)
    guard let inner else { return }
    _ = Unmanaged<_PiniBox>.fromOpaque(inner).takeUnretainedValue().shareAdd(1)
}

/// 元素 box 内容若为可计数引用（嵌套句柄或字符串），递减其计数（供 `deinit` / `releaseAllElements`）。
/// `tag` 必须与 box 内容一致：`.str` 与 `.handle` 记在不同计数上，错 tag 会让两族的计数互串。
internal func _piniReleaseIfHandle(_ elemBox: UnsafeRawPointer, _ tag: Int32) {
    if _PiniTag(rawValue: tag) == .str {
        pini_str_release(elemBox.load(as: UnsafeMutablePointer<CChar>?.self))
        return
    }
    if _PiniTag(rawValue: tag) == .char {
        pini_char_release(elemBox.load(as: Int64.self))
        return
    }
    guard _PiniTag(rawValue: tag) == .handle else { return }
    _piniReleaseShare(elemBox.load(as: UnsafeMutableRawPointer?.self))
}

/// 分配并 memcpy 一个元素 box（运行时拥有，稳定指针）。
internal func _piniAllocBox(_ src: UnsafeRawPointer, _ bytes: Int) -> UnsafeMutableRawPointer {
    guard let buf = pini_fast_alloc(UInt64(bytes)) else {
        pini_panic("Pini runtime error: element box allocation failed")
    }
    buf.copyMemory(from: src, byteCount: bytes)
    return buf
}

/// 写入前确保句柄独占：`shares <= 1` 原样返回；否则分裂出深拷副本并返回**新句柄**。
///
/// 调用方（codegen 或运行时 `set`）**必须**使用返回值替换原句柄槽，否则写入会落在旧 box 上。
internal func _piniEnsureUnique(_ h: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
    let box = Unmanaged<_PiniBox>.fromOpaque(h).takeUnretainedValue()
    // 判独占与转移份额合成一次比较交换：分两步会让两条任务都判共享、都减，原格多记一份
    while true {
        let current = box.shareLoad()
        if current <= 1 { return h }
        if box.shareCas(current, current - 1) {
            return _piniRegister(box.cowCopy())
        }
    }
}

/// 聚合元素钩子：只有带份额成员的聚合数组才分配，标量数组不付两份闭包槽的常驻代价。
internal final class _PiniArrayHooks {
    let retain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
    let release: (@convention(c) (UnsafeMutableRawPointer) -> Void)?

    init(retain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?, release: (@convention(c) (UnsafeMutableRawPointer) -> Void)?) {
        self.retain = retain
        self.release = release
    }
}

/// 数组元素存储：一段按元素宽度步进的连续缓冲，可由切片视图共享；长度在 box 的 `count` 上。
/// 独立成层是为 `append`：契约要求产出新数组、输入不变，而发射形态 append → destroy(旧) → store(新)
/// 当场丢弃旧句柄 ⇒ 深拷退化成二次方；`refs == 1` 就地增长，否则深拷。对外函数均经 `@_cdecl` 导出 C ABI。
internal final class _PiniArrayStorage {
    /// 连续元素缓冲：每槽按 `stride` 步进直接 memcpy 元素字节；容量以 `capacity` 为准。
    var buffer: UnsafeMutableRawPointer?
    /// 槽容量（可大于持有者 count，供就地追加）。
    var capacity: Int
    /// 每槽字节宽度；零表示尚未定宽（`create(len)` 后等第一次写入）。
    var stride: Int
    /// 元素类型标签（与 `_PiniTag` 对齐）；首槽写入时定下，同数组后写须一致。
    var tag: Int32
    /// 聚合元素的成员钩子：`tag == .aggregate` 的槽里是内联结构体，逐成员保留与归还的布局知识
    /// 只在发射层 ⇒ 由它合成的两个函数装进独立小对象登记；标量数组为 nil，不占两份闭包槽。
    var hooks: _PiniArrayHooks?
    /// 初始化位图：前 64 槽内联在 `initWord`，超出部分落到 `extraBits` 的后续字。
    ///  注意  没有独立记录就不能区分「写了零值的槽」与「尚未写过的槽」，释放与读取都会串。
    var initWord: UInt64 = 0
    var extraBits: UnsafeMutablePointer<UInt64>?
    var extraWords: Int = 0
    /// 持有本存储的 **box 数**（由 `_PiniArrayBox` 的初始化器与反初始化器成对增减）。
    /// 计数内联在对象槽里，用 `withUnsafeMutablePointer` 取地址后走同一组原子原语。
    ///  行不通  不借 ARC / `isKnownUniquelyReferenced` 判定，要的是一个能被判据数出来的计数。
    var refsValue: Int64 = 0

    /// 当前持有本存储的 box 数，只读。独占断言与诊断取这里。
    var refs: Int { Int(refsNow()) }

    @inline(__always) func refsNow() -> Int64 {
        withUnsafeMutablePointer(to: &refsValue) { _piniShareLoad($0) }
    }

    @inline(__always) func refAdd(_ delta: Int64) -> Int64 {
        withUnsafeMutablePointer(to: &refsValue) { _piniShareAdd($0, delta) }
    }

    deinit {
        if let buffer { pini_fast_free(buffer) }
        if let extraBits { extraBits.deallocate() }
    }

    init(capacity: Int) {
        self.capacity = max(capacity, 0)
        stride = 0
        tag = -1
        ensureBitsCapacity(self.capacity)
    }

    /// 槽初始化位：槽号越界或未写过答假。
    @inline(__always) func isInitialized(_ slot: Int) -> Bool {
        guard slot >= 0 && slot < capacity else { return false }
        let word = slot >> 6
        let bit = UInt64(1) << UInt64(slot & 63)
        if word == 0 { return (initWord & bit) != 0 }
        guard let extraBits, word - 1 < extraWords else { return false }
        return (extraBits[word - 1] & bit) != 0
    }

    /// 标槽已写：槽号越界即越界写，调用方先过边界检查。
    @inline(__always) func markInitialized(_ slot: Int) {
        let word = slot >> 6
        let bit = UInt64(1) << UInt64(slot & 63)
        if word == 0 {
            initWord |= bit
        } else if word - 1 < extraWords, let extraBits {
            extraBits[word - 1] |= bit
        }
    }

    /// 清槽初始化位：覆盖写前用于释放旧值。
    @inline(__always) func clearInitialized(_ slot: Int) {
        let word = slot >> 6
        let bit = UInt64(1) << UInt64(slot & 63)
        if word == 0 {
            initWord &= ~bit
        } else if word - 1 < extraWords, let extraBits {
            extraBits[word - 1] &= ~bit
        }
    }

    /// 连续前 `count` 槽置已写：供连续填写的构造路径一次标完，省逐槽位操作。
    func markFirstInitialized(_ count: Int) {
        let n = min(max(count, 0), capacity)
        if n >= 64 {
            initWord = ~UInt64(0)
        } else if n > 0 {
            initWord = (UInt64(1) << UInt64(n)) - 1
        }
        guard n > 64 else { return }
        ensureBitsCapacity(n)
        let fullWords = (n - 64) / 64
        var w = 0
        while w < fullWords {
            extraBits![w] = ~UInt64(0)
            w += 1
        }
        let rem = (n - 64) % 64
        if rem > 0 {
            extraBits![fullWords] = (UInt64(1) << UInt64(rem)) - 1
        }
    }

    /// 位图随容量扩：只在越过首 64 槽且容量增长时分配或重分配。
    func ensureBitsCapacity(_ newCapacity: Int) {
        let words = (newCapacity + 63) / 64
        let extra = words > 1 ? words - 1 : 0
        guard extra > extraWords else { return }
        let fresh = UnsafeMutablePointer<UInt64>.allocate(capacity: extra)
        fresh.initialize(repeating: 0, count: extra)
        if let old = extraBits {
            for i in 0..<extraWords { fresh[i] = old[i] }
            old.deallocate()
        }
        extraBits = fresh
        extraWords = extra
    }

    /// 定宽定标签并确保缓冲存在：首次写入时以该宽与标签为准，之后须一致。
    func ensureLayout(width: Int, elemTag: Int32) {
        if stride == 0 {
            stride = width
            tag = elemTag
            ensureBitsCapacity(capacity)
            if capacity > 0 && buffer == nil {
                buffer = pini_fast_alloc(UInt64(capacity * width))
            }
            return
        }
        if stride != width {
            pini_panic("Pini runtime error: array element width mismatch (\(width) vs stored \(stride))")
        }
        if tag != elemTag {
            pini_panic("Pini runtime error: array element tag mismatch (\(elemTag) vs stored \(tag))")
        }
    }

    /// 扩容到至少容纳 `needed` 个槽（容量倍增）；已有元素字节随缓冲搬移，位图一并迁移。
    func grow(to needed: Int) {
        if needed <= capacity && (buffer != nil || stride == 0) { return }
        if stride == 0 {
            if needed > capacity { capacity = needed }
            return
        }
        var newCapacity = max(capacity, 1)
        while newCapacity < needed { newCapacity *= 2 }
        guard let grown = pini_fast_alloc(UInt64(newCapacity * stride)) else {
            pini_panic("Pini runtime error: array storage allocation failed")
        }
        if let old = buffer, capacity > 0 {
            memcpy(grown, old, capacity * stride)
            pini_fast_free(old)
        }
        buffer = grown
        capacity = newCapacity
        ensureBitsCapacity(newCapacity)
    }

    /// 槽地址：仅供已定宽且槽在容内时取，调用方先检查边界与初始化位。
    @inline(__always) func slotPointer(_ slot: Int) -> UnsafeMutableRawPointer {
        guard let buffer, stride > 0, slot >= 0 && slot < capacity else {
            pini_panic("Pini runtime error: array element \(slot) is uninitialized")
        }
        return buffer.advanced(by: slot * stride)
    }

    /// 归还一格已初始化槽的元素份额；标量 tag 为无操作，句柄 / 串 / 聚合逐类归还。
    func releaseSlot(_ slot: Int) {
        guard isInitialized(slot) else { return }
        let ptr = slotPointer(slot)
        if _PiniTag(rawValue: tag) == .aggregate {
            hooks?.release?(ptr)
        } else {
            _piniReleaseIfHandle(ptr, tag)
        }
        clearInitialized(slot)
    }

    /// 保留一格已初始化槽的元素份额；深拷搬字节后逐份补计数。
    func retainSlot(_ slot: Int) {
        let ptr = slotPointer(slot)
        if _PiniTag(rawValue: tag) == .aggregate {
            hooks?.retain?(ptr)
        } else {
            _piniRetainIfHandle(ptr, tag)
        }
    }

    /// 深拷 `[offset, offset + count)` 成一块**新存储**（COW 分裂 / 切片分离专用）。
    /// 只拷活跃区间内已写的槽，计数与聚合元素逐份 retain；新存储从 0 起排槽。
    func deepCopy(count: Int, from offset: Int = 0) -> _PiniArrayStorage {
        let n = max(count, 0)
        let copy = _PiniArrayStorage(capacity: n)
        copy.hooks = hooks
        copy.stride = stride
        copy.tag = tag
        if n > 0 && stride > 0 {
            copy.buffer = pini_fast_alloc(UInt64(n * stride))
        }
        for i in 0..<n {
            let s = offset + i
            guard stride > 0, isInitialized(s), let src = buffer, let dst = copy.buffer else { continue }
            memcpy(dst.advanced(by: i * stride), src.advanced(by: s * stride), stride)
            copy.markInitialized(i)
            copy.retainSlot(i)
        }
        return copy
    }

    /// 归还本存储拥有的全部已写槽（**最后一个**持有者离开时调用）。
    ///  注意  遍历整个容量：被追加过的槽可能超出该持有者的长度，却仍由本存储拥有；
    ///  位图只标已写槽，故不会碰空闲容量里的未初始化字节。
    func releaseAllElements() {
        var slot = 0
        let total = min(capacity, ((extraWords + 1) * 64))
        while slot < total {
            if isInitialized(slot) {
                let ptr = slotPointer(slot)
                if _PiniTag(rawValue: tag) == .aggregate {
                    hooks?.release?(ptr)
                } else {
                    _piniReleaseIfHandle(ptr, tag)
                }
            }
            slot += 1
        }
        initWord = 0
    }
}

/// 数组句柄背后的真实存储：**长度**（`count`）+ 一块（可与兄弟 box 共享的）`_PiniArrayStorage`。
internal final class _PiniArrayBox: _PiniBox {
    /// 元素存储。 注意  可与 `append` 产出的兄弟 box **共享**（`refs > 1`）⇒ 写入前须先分裂。
    var storage: _PiniArrayStorage
    /// 本数组的**长度**（元素个数）。
    ///  注意  与 `storage.capacity` 不是一回事：容量可因追加而更大，也可被更长的
    ///  兄弟 box 共享 ⇒ 一切越界判定（get / set / ensure_unique_at）**只认本字段**。
    var count: Int
    /// 活跃区间起点：普通数组恒 0，切片视图为底层存储内的偏移。
    var offset: Int
    /// 是否切片视图：视图写前必须按区间分离，分离后归零并清标记。
    var isView: Bool

    init(count: Int) {
        let n = max(count, 0)
        storage = _PiniArrayStorage(capacity: n)
        self.count = n
        offset = 0
        isView = false
        _ = storage.refAdd(1)
    }

    /// 承接一块已有存储（追加的就地增长路径 · 深拷之后的绑定）。
    ///  注意  与 `init(count:)` 同规：**初始化即计入一份 `refs`**，与 `deinit` 成对。
    init(reusing storage: _PiniArrayStorage, count: Int) {
        self.storage = storage
        self.count = count
        offset = 0
        isView = false
        _ = storage.refAdd(1)
    }

    /// 切片视图：共享底层存储并记录 `[offset, offset + count)` 区间。
    init(viewOf storage: _PiniArrayStorage, offset: Int, count: Int) {
        self.storage = storage
        self.offset = offset
        self.count = count
        isView = true
        _ = storage.refAdd(1)
    }

    override func cowCopy() -> _PiniBox {
        _PiniArrayBox(reusing: storage.deepCopy(count: count, from: offset), count: count)
    }

    deinit {
        guard storage.refAdd(-1) <= 0 else { return }
        storage.releaseAllElements()
    }
}

/// 写入前确保 box 持有独立连续存储：视图按活跃区间分离，共享存储深拷一份私有存储。
/// 与 `_piniEnsureUnique`（变量槽别名）是两件事：那层管「同一句柄被两个槽持有」，这层管
/// 「容器之间共享同一块存储」。缺任一层就会出现「改一个数组、另一个跟着变」。
internal func _piniArraySeparate(_ box: _PiniArrayBox) {
    if box.isView || box.offset != 0 {
        let old = box.storage
        let fresh = old.deepCopy(count: box.count, from: box.offset)
        _ = fresh.refAdd(1)
        box.storage = fresh
        box.offset = 0
        box.isView = false
        guard old.refAdd(-1) > 0 else {
            old.releaseAllElements()
            return
        }
        return
    }
    guard box.storage.refs > 1 else { return }
    let old = box.storage
    let fresh = old.deepCopy(count: box.count, from: 0)
    _ = fresh.refAdd(1)
    box.storage = fresh
    // 减一与判零同一次操作：归零说明旧存储再无持有者，元素须在这里归还。
    guard old.refAdd(-1) > 0 else {
        old.releaseAllElements()
        return
    }
}

// MARK: - 数组运行时（I32 元素特化）

/// 运行时致命错误：消息写到 stderr，进程以退出码 1 终止（解释器通道同码）。
/// `exit` 会 flush 标准流 ⇒ 陷阱之前的输出必然落地；`abort` 不 flush；`PINI_PANIC_ABORT` 非空时改走它。
/// stderr 在 Glibc 里是可变全局量，直接引用按共享可变状态判错 ⇒ 走 `write(2, …)`，绕开 stdio 的全局表。
internal func _piniWriteStderr(_ text: String) {
    var bytes = Array(text.utf8)
    bytes.withUnsafeMutableBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        var offset = 0
        while offset < buf.count {
            let n = write(2, base + offset, buf.count - offset)
            if n <= 0 { break }
            offset += n
        }
    }
}

/// 打印语句的独占门：一次 `print` 的多段 `printf` 必须连成一段，否则并发下两行的字节会互相插进去。
/// 可重入：聚合值打印是递归的，求值期间的用户代码也可能再打印。
internal let _piniPrintLock = NSRecursiveLock()

@_cdecl("pini_print_lock")
public func pini_print_lock() {
    _piniPrintLock.lock()
}

@_cdecl("pini_print_unlock")
public func pini_print_unlock() {
    _piniPrintLock.unlock()
}

/// `trapRun(body, code, env, out)` —— 生成代码的任务体壳经它跑体，体内陷阱收成该任务的 err。
/// 转发不多留状态：长跳只跨体内部的帧，本帧在体的整个运行期一直等着返回。
@_cdecl("pini_trap_run")
public func pini_trap_run(
    _ body: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?)
        -> Int32,
    _ code: UnsafeMutableRawPointer?,
    _ env: UnsafeMutableRawPointer?,
    _ out: UnsafeMutableRawPointer?
) -> Int32 {
    pini_trap_run_c(body, code, env, out)
}

/// 陷阱出口：在任务体里就把消息交给 trap 帧、长跳回任务体出口，以 err 收场；
/// 不在任务体里（初始化、收尾、宿主直调）仍写 stderr 并退出进程。
/// 注意  先问 C 层再接：接住那条路不分配任何 Swift 对象，长跳跳过本帧因此不留悬垂。
@_cdecl("pini_panic")
public func pini_panic(_ msg: UnsafePointer<CChar>?) -> Never {
    if pini_trap_raise(msg) != 0 {
        // 接住即长跳，这一句到不了；写出来只为给 `Never` 一个出口。
        exit(1)
    }
    if let msg { _piniWriteStderr(String(cString: msg)) }
    _piniWriteStderr("\n")
    if let flag = getenv("PINI_PANIC_ABORT"), flag.pointee != 0 {
        abort()
    }
    exit(1)
}

// MARK: 句柄通用原语（类型无关的 share count / COW 分裂）

/// 别名绑定（`var b = a`、容器传参等）：递增 share count，使后续任一侧的写触发分裂。
/// codegen 在容器句柄被复制进新变量槽时发射本调用；不发射则退化为「共享且原地改」（错误语义）。
/// 份额走原子；不校验在册：传入的必须是仍存活的容器句柄，否则计数改到已回收的对象上。
@_cdecl("pini_handle_retain")
public func pini_handle_retain(_ h: UnsafeMutableRawPointer?) {
    guard let h else { return }
    _ = Unmanaged<_PiniBox>.fromOpaque(h).takeUnretainedValue().shareAdd(1)
}

/// 写入前的独占化：共享则深拷分裂并返回**新句柄**，独占则原样返回。
/// 调用方必须把返回值写回持有该句柄的变量槽（值语义要求）。
@_cdecl("pini_handle_ensure_unique")
public func pini_handle_ensure_unique(_ h: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let h else { return nil }
    return _piniEnsureUnique(h)
}

/// 嵌套写路径的中间层独占化：确保 `parent[i]` 处的嵌套句柄独占，并就地更新父槽。
/// 不能拆成 ensure_unique + `pini_array_set`：后者会 `_piniReleaseIfHandle(old)` 再递减一次同一份 share，
/// 导致内层提前回收。故只改写句柄字节、不释放旧句柄；前置条件是 `parent` 已独占，违反即 panic 暴露缺陷。
@_cdecl("pini_array_ensure_unique_at")
public func pini_array_ensure_unique_at(_ arr: UnsafeMutableRawPointer?, _ i: Int32) -> UnsafeMutableRawPointer? {
    guard let arr else { return nil }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(arr).takeUnretainedValue()
    guard box.shares <= 1 else {
        pini_panic("Pini runtime error: pini_array_ensure_unique_at requires a unique parent handle (shares=\(box.shares))")
    }
    _piniArraySeparate(box)
    let idx = Int(i)
    guard idx >= 0, idx < box.count else {
        pini_panic("Pini runtime error: array index \(idx) out of bounds (size \(box.count))")
    }
    let slotIndex = box.offset + idx
    guard box.storage.isInitialized(slotIndex) else {
        pini_panic("Pini runtime error: array element \(idx) is uninitialized")
    }
    guard _PiniTag(rawValue: box.storage.tag) == .handle else {
        pini_panic("Pini runtime error: array element \(idx) is not a nested container handle")
    }
    let slot = box.storage.slotPointer(slotIndex)
    let old = slot.load(as: UnsafeMutableRawPointer.self)
    let new = _piniEnsureUnique(old)
    // `_piniEnsureUnique` 已把本槽的 share 转移给 new，故仅改写字节、不再 release old。
    if new != old { slot.storeBytes(of: new, as: UnsafeMutableRawPointer.self) }
    return new
}

/// 当前 share count（仅供测试/诊断，IR 不发射）。
@_cdecl("pini_handle_shares")
public func pini_handle_shares(_ h: UnsafeMutableRawPointer?) -> Int32 {
    guard let h else { return 0 }
    return Int32(Unmanaged<_PiniBox>.fromOpaque(h).takeUnretainedValue().shares)
}

/// 释放一份 share（归零则回收）。三个类型化 `pini_*_destroy` 均委托至此。
/// 与 `pini_handle_retain` 成对；多减一次就是双释放，这里不查在册。
@_cdecl("pini_handle_release")
public func pini_handle_release(_ h: UnsafeMutableRawPointer?) {
    _piniReleaseShare(h)
}

/// 创建长度为 `len` 的数组，返回不透明句柄。元素缓冲在首次写入时按 `elemBytes` 一次分配。
@_cdecl("pini_array_create")
public func pini_array_create(_ len: Int32) -> UnsafeMutableRawPointer {
    return _piniRegister(_PiniArrayBox(count: Int(len)))
}

/// 给数组登记聚合元素的成员钩子：深拷时逐成员保留、销毁时逐成员归还。
///  注意  必须在第一次写入之前调用（创建后立刻）；存储已被共享时登记只落在当前 box 上，
/// 兄弟 box 各自带自己的那一份 —— 而元素类型相同的数组本就该有同一对函数。
@_cdecl("pini_array_set_element_hooks")
public func pini_array_set_element_hooks(
    _ arr: UnsafeMutableRawPointer?,
    _ retain: (@convention(c) (UnsafeMutableRawPointer) -> Void)?,
    _ release: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
) {
    guard let arr else { return }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(arr).takeUnretainedValue()
    if retain == nil && release == nil {
        box.storage.hooks = nil
    } else {
        box.storage.hooks = _PiniArrayHooks(retain: retain, release: release)
    }
}

/// 数组长度（元素个数）。
@_cdecl("pini_array_len")
public func pini_array_len(_ arr: UnsafeMutableRawPointer?) -> Int32 {
    guard let arr else { return 0 }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(arr).takeUnretainedValue()
    return Int32(box.count)
}

/// 读取下标 `i` 处的元素槽，返回连续缓冲里的稳定 `ptr`，codegen 据此 `load T`；越界或槽未初始化
/// 经 `pini_panic` 终止（与解释器报错一致）。稳定期到该槽被 `pini_array_set` 重写、本数组被扩容/释放；
/// 与兄弟数组共享存储的写入不会动到它（那条路先分裂成私有存储）。
@_cdecl("pini_array_get")
public func pini_array_get(_ arr: UnsafeMutableRawPointer?, _ i: Int32) -> UnsafeMutableRawPointer {
    guard let arr else {
        pini_panic("Pini runtime error: array index \(Int(i)) out of bounds (size 0)")
    }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(arr).takeUnretainedValue()
    let idx = Int(i)
    guard idx >= 0, idx < box.count else {
        pini_panic("Pini runtime error: array index \(idx) out of bounds (size \(box.count))")
    }
    let storage = box.storage
    let slotIndex = box.offset + idx
    guard storage.isInitialized(slotIndex) else {
        pini_panic("Pini runtime error: array element \(idx) is uninitialized")
    }
    return storage.slotPointer(slotIndex)
}

/// 写下标 `i`：两层分裂后把 `src` 的 `elemBytes` 字节 memcpy 进目标槽、先释放该槽旧值，返回须写回的句柄。
/// 份额由调用方自带：本入口只搬字节，覆盖或销毁时按 tag 归还旧元素 —— 少带即悬垂，多带即泄漏。
/// Swift 名带 `_unsafe`；C 符号仍是 `pini_array_set`，生成 IR 不受影响。
@_cdecl("pini_array_set")
public func pini_array_set_unsafe(
    _ arr: UnsafeMutableRawPointer?, _ i: Int32, _ src: UnsafeRawPointer,
    _ elemBytes: Int32, _ elemTag: Int32
) -> UnsafeMutableRawPointer? {
    guard let arr else {
        _piniReleaseIfHandle(src, elemTag)
        pini_panic("Pini runtime error: array index \(Int(i)) out of bounds (size 0)")
    }
    let target = _piniEnsureUnique(arr)
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(target).takeUnretainedValue()
    //  重要  两层分裂都必须在写入**之前**：一层管变量槽别名（上一行），一层管容器存储共享（本行）。
    _piniArraySeparate(box)
    let idx = Int(i)
    guard idx >= 0, idx < box.count else {
        pini_panic("Pini runtime error: array index \(idx) out of bounds (size \(box.count))")
    }
    let n = Int(elemBytes)
    guard n > 0 else { return target }
    let slotIndex = box.offset + idx
    let storage = box.storage
    storage.ensureLayout(width: n, elemTag: elemTag)
    storage.releaseSlot(slotIndex)
    let dst = storage.slotPointer(slotIndex)
    memcpy(dst, src, n)
    storage.markInitialized(slotIndex)
    return target
}

/// 追加一个元素，返回新数组（调用方须用返回值替换原句柄）；输入与其内容不受影响，空句柄视作空数组。
/// 与 `pini_array_set` 分工：后者写既有容器（写前必分裂），前者产出新容器，故须补 `_piniArraySplitStorage`。
/// 份额：新数组接管 `src` 那一份，本入口只搬字节、不 retain；别名那份由发射层补。
@_cdecl("pini_array_append")
public func pini_array_append_unsafe(
    _ arr: UnsafeMutableRawPointer?, _ src: UnsafeRawPointer,
    _ elemBytes: Int32, _ elemTag: Int32
) -> UnsafeMutableRawPointer {
    let width = Int(elemBytes)
    guard width > 0 else {
        pini_panic(
            "Pini runtime error: pini_array_append needs a positive element width (from the codegen element ABI)")
    }
    let source = arr.map { Unmanaged<_PiniArrayBox>.fromOpaque($0).takeUnretainedValue() }
    let count = source?.count ?? 0
    // 分岔点：普通数组且存储独占（`refs == 1`）⇒ 就地增长，旧元素不动，只有追加那格写进缓冲
    // ⇒ 单次摊销 O(1)。切片视图与共享存储走下面的独立存储深拷路，输入不受影响。
    if let source, !source.isView, source.offset == 0, source.storage.refs == 1 {
        let storage = source.storage
        storage.ensureLayout(width: width, elemTag: elemTag)
        storage.grow(to: count + 1)
        storage.releaseSlot(count)
        let dst = storage.slotPointer(count)
        memcpy(dst, src, width)
        storage.markInitialized(count)
        return _piniRegister(_PiniArrayBox(reusing: storage, count: count + 1))
    }
    // 存储被共享、切片视图或输入为空句柄：把活跃区间搬进一块**自己独占**的新存储，再接上新元素。
    let fresh = _PiniArrayStorage(capacity: count + 1)
    if let source {
        let old = source.storage
        fresh.hooks = old.hooks
        if old.stride > 0 {
            fresh.stride = old.stride
            fresh.tag = old.tag
            fresh.buffer = pini_fast_alloc(UInt64((count + 1) * old.stride))
            for i in 0..<count {
                let s = source.offset + i
                guard old.isInitialized(s), let sb = old.buffer, let db = fresh.buffer else { continue }
                memcpy(db.advanced(by: i * old.stride), sb.advanced(by: s * old.stride), old.stride)
                fresh.markInitialized(i)
                fresh.retainSlot(i)
            }
        }
    }
    fresh.ensureLayout(width: width, elemTag: elemTag)
    fresh.grow(to: count + 1)
    fresh.releaseSlot(count)
    let dst = fresh.slotPointer(count)
    memcpy(dst, src, width)
    fresh.markInitialized(count)
    return _piniRegister(_PiniArrayBox(reusing: fresh, count: count + 1))
}

/// 释放数组句柄的一份 share；归零才真正回收，并按元素 tag 逐格归还。
/// 与兄弟数组共享元素存储时，归还推迟到最后一个持有者离开。
@_cdecl("pini_array_destroy")
public func pini_array_destroy(_ arr: UnsafeMutableRawPointer?) {
    _piniReleaseShare(arr)
}

/// 从数组或切片句柄创建共享视图：边界按当前长度折尾并夹紧，空区间得独立空句柄。
/// 视图共享底层存储并记录偏移与长度，不移动、不复制、不 retain 元素槽。
@_cdecl("pini_array_slice")
public func pini_array_slice(
    _ arr: UnsafeMutableRawPointer?, _ hasStart: Int32, _ start: Int32,
    _ hasEnd: Int32, _ end: Int32
) -> UnsafeMutableRawPointer {
    guard let arr else { return _piniRegister(_PiniArrayBox(count: 0)) }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(arr).takeUnretainedValue()
    let total = box.count
    var lo = hasStart != 0 ? Int(start) : 0
    var hi = hasEnd != 0 ? Int(end) : total
    if lo < 0 { lo += total }
    if hi < 0 { hi += total }
    lo = min(max(lo, 0), total)
    hi = min(max(hi, 0), total)
    guard hi > lo else {
        return _piniRegister(_PiniArrayBox(count: 0))
    }
    let view = _PiniArrayBox(viewOf: box.storage, offset: box.offset + lo, count: hi - lo)
    return _piniRegister(view)
}

/// 把切片活跃区间复制到从 0 起下标的新数组句柄；计数与聚合元素逐份 retain。
@_cdecl("pini_slice_to_array")
public func pini_slice_to_array(_ arr: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer {
    guard let arr else { return _piniRegister(_PiniArrayBox(count: 0)) }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(arr).takeUnretainedValue()
    let n = box.count
    let fresh = _PiniArrayBox(count: n)
    fresh.storage.hooks = box.storage.hooks
    let base = box.offset
    let old = box.storage
    fresh.storage.stride = old.stride
    fresh.storage.tag = old.tag
    if n > 0 && old.stride > 0 {
        fresh.storage.buffer = pini_fast_alloc(UInt64(n * old.stride))
    }
    for i in 0..<n {
        let s = base + i
        guard old.stride > 0, old.isInitialized(s), let sb = old.buffer, let db = fresh.storage.buffer else { continue }
        memcpy(db.advanced(by: i * old.stride), sb.advanced(by: s * old.stride), old.stride)
        fresh.storage.markInitialized(i)
        fresh.storage.retainSlot(i)
    }
    return _piniRegister(fresh)
}

// MARK: - 懒加载引用语义（LazyRef，LLVM 端：once 锁 + 缓存）

/// LazyRef 的引用语义承载：闭包 code/env + 元素类型 + once 锁 + 缓存 box，惰性物化恰一次、地址稳定。
/// 闭包调用走 codegen 的类型特化 wrapper（统一 `ptr` 返回，规避 I32/F64/指针的返回寄存器差异），
/// 运行时取回后 memcpy 到堆缓存。不参与 COW 分裂、复制共享同一 box，进程内不归还、随进程退出回收。
internal final class _PiniLazyRefBox: _PiniBox {
    let wrapper: UnsafeMutableRawPointer?
    let code: UnsafeMutableRawPointer?
    let env: UnsafeMutableRawPointer?
    let elemBytes: Int
    let elemTag: Int32
    let lock = NSLock()
    var initialized = false
    var cached: UnsafeMutableRawPointer? = nil

    init(
        wrapper: UnsafeMutableRawPointer?, code: UnsafeMutableRawPointer?, env: UnsafeMutableRawPointer?,
        elemBytes: Int, elemTag: Int32
    ) {
        self.wrapper = wrapper
        self.code = code
        self.env = env
        self.elemBytes = elemBytes
        self.elemTag = elemTag
        super.init()
    }

    deinit {
        if let c = cached { c.deallocate() }
    }
}

/// 创建 LazyRef：`pini_lazyref_create(wrapper, code, env, elemBytes, elemTag)` → 不透明句柄。
/// `wrapper` = codegen 生成的类型特化装箱函数（`ptr (ptr code, ptr env, ptr out) -> ptr`，统一 ABI）；
/// `code` = 初始化闭包 code（wrapper 内部调用）；`env` = 闭包捕获环境。
@_cdecl("pini_lazyref_create")
public func pini_lazyref_create(
    _ wrapper: UnsafeMutableRawPointer?,
    _ code: UnsafeMutableRawPointer?,
    _ env: UnsafeMutableRawPointer?,
    _ elemBytes: Int32,
    _ elemTag: Int32
) -> UnsafeMutableRawPointer {
    return _piniRegister(
        _PiniLazyRefBox(
            wrapper: wrapper, code: code, env: env,
            elemBytes: Int(elemBytes), elemTag: elemTag))
}

/// 同步阻塞获取 `.value`（once）：首访加锁调用 `wrapper(code, env, out)` 求值并缓存，后续返回缓存。
/// 返回元素 box 指针（运行时拥有、稳定），codegen 据此 `load T`。
@_cdecl("pini_lazyref_value")
public func pini_lazyref_value(_ h: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer {
    guard let h else { pini_panic("Pini runtime error: lazyref handle is null") }
    let box = Unmanaged<_PiniLazyRefBox>.fromOpaque(h).takeUnretainedValue()
    box.lock.lock()
    defer { box.lock.unlock() }
    if let c = box.cached { return c }
    guard let wrapper = box.wrapper, let code = box.code else {
        pini_panic("Pini runtime error: lazyref initializer is null")
    }
    // wrapper ABI：`ptr (ptr code, ptr env, ptr out) -> ptr`——运行时分配堆输出 box，
    // wrapper 写入 T 并返回 out；规避「wrapper 内 alloca 返回栈地址」逃逸 UB。
    let buf = UnsafeMutableRawPointer.allocate(byteCount: box.elemBytes, alignment: MemoryLayout<Int>.alignment)
    let invoke = unsafeBitCast(wrapper, to: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer) -> UnsafeMutableRawPointer).self)
    _ = invoke(code, box.env, buf)
    box.cached = buf
    box.initialized = true
    return box.cached!
}

/// 释放 LazyRef 的一份 share（归零才回收）。
///  注意  发射器目前**不产出**本调用点：LazyRef 句柄不归还，循环里反复创建会累积到退出。
@_cdecl("pini_lazyref_destroy")
public func pini_lazyref_destroy(_ h: UnsafeMutableRawPointer?) {
    _piniReleaseShare(h)
}

// MARK: - 弱引用（WeakRef，LLVM 端：对象头旁表 + 存活标记）

/// 一个对象的弱引用旁表：存活标记由名义箱归零时改写，读取只问这一个布尔。
/// 表随对象首次被弱引用时建，进程期内不回收 —— 与 LazyRef 句柄同一条边界，回收时机留给运行时替换。
internal final class _PiniWeakEntry {
    let object: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var alive = true

    init(object: UnsafeMutableRawPointer) {
        self.object = object
    }

    func markDead() {
        lock.lock()
        alive = false
        lock.unlock()
    }

    func liveObject() -> UnsafeMutableRawPointer? {
        lock.lock()
        defer { lock.unlock() }
        return alive ? object : nil
    }
}

/// 安装旁表指针的全局锁：两个线程同时给同一对象建表时只留一份。
internal let _piniWeakTableLock = NSLock()

internal final class _PiniWeakRefBox: _PiniBox {
    let entry: _PiniWeakEntry

    init(entry: _PiniWeakEntry) {
        self.entry = entry
    }
}

/// 建弱引用：`pini_weak_create(object)` → 不透明句柄。不增加强计数，只把对象头第三格
/// （弱引用旁表指针）装上；同一对象的多条弱引用共用一张表。
@_cdecl("pini_weak_create")
public func pini_weak_create(_ object: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer {
    guard let object else { pini_panic("Pini runtime error: weak target is null") }
    _piniWeakTableLock.lock()
    let slot = object.advanced(by: 16).assumingMemoryBound(to: UInt.self)
    var raw = slot.pointee
    if raw == 0 {
        let entry = _PiniWeakEntry(object: object)
        raw = UInt(bitPattern: Unmanaged.passRetained(entry).toOpaque())
        slot.pointee = raw
    }
    _piniWeakTableLock.unlock()
    guard let pointer = UnsafeMutableRawPointer(bitPattern: raw) else {
        pini_panic("Pini runtime error: weak table pointer is null")
    }
    let entry = Unmanaged<_PiniWeakEntry>.fromOpaque(pointer).takeUnretainedValue()
    return _piniRegister(_PiniWeakRefBox(entry: entry))
}

/// 读弱引用：目标存活答对象指针，已销毁答空指针。调用方把非空结果包成 `some` 并留一份计数。
@_cdecl("pini_weak_value")
public func pini_weak_value(_ h: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let h else { return nil }
    let box = Unmanaged<_PiniWeakRefBox>.fromOpaque(h).takeUnretainedValue()
    return box.entry.liveObject()
}

/// 释放弱引用句柄的一份 share；旁表本身随对象或进程存活，不在本入口回收。
@_cdecl("pini_weak_destroy")
public func pini_weak_destroy(_ h: UnsafeMutableRawPointer?) {
    _piniReleaseShare(h)
}

// MARK: - 默认实例取用（契约 §2.46）

/// 「某类型的默认实例」的存放位盒。
/// 与 `_PiniLazyRefBox` 的差别只在持有物：那边持 wrapper/code/env（一个闭包的调用面），这边只需要
/// `initFn` 与字节数——「谁来跑各字段初值」由发射层合成的具名函数承担；锁与缓存同形（语义要求相同）。
internal final class _PiniGivenSlotBox {
    let initFn: UnsafeMutableRawPointer?
    let bytes: Int
    let lock = NSLock()
    var cached: UnsafeMutableRawPointer? = nil

    init(initFn: UnsafeMutableRawPointer?, bytes: Int) {
        self.initFn = initFn
        self.bytes = bytes
    }
}

/// 保护「判空 + 建盒 + 写 slot」这一段的全局锁。
/// 必须是独立于盒内锁的第二级：两个线程同时看到空 slot 会各建一个盒，同一类型就物化出两个实例、
/// 地址不稳定，而地址稳定是契约语义。建盒之后物化仍归盒内锁管（那才是「恰一次」的地方）。
internal let _piniGivenSlotLock = NSLock()

/// 取某类型的默认实例：`slot` 是发射层定义的静态全局（`@__given_<T>`），首调时由 `initFn` 写入初值，
/// 此后永远返回同一地址。`init_fn` 的 ABI 为 `ptr (ptr out) -> ptr`：运行时把分配好的输出缓冲交给它，
/// 它写入 T 并返回该缓冲。 行不通  不得持 `_piniGivenSlotLock` 调 `initFn`（初值可能取用另一类型的默认实例 ⇒ 自死锁）。
@_cdecl("pini_given_get")
public func pini_given_get(
    _ slot: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
    _ initFn: UnsafeMutableRawPointer?,
    _ bytes: Int
) -> UnsafeMutableRawPointer {
    guard let slot else { pini_panic("Pini runtime error: given slot is null") }
    let boxPtr: UnsafeMutableRawPointer
    _piniGivenSlotLock.lock()
    if let existing = slot.pointee {
        boxPtr = existing
    } else {
        let fresh = Unmanaged.passRetained(_PiniGivenSlotBox(initFn: initFn, bytes: bytes)).toOpaque()
        slot.pointee = fresh
        boxPtr = fresh
    }
    _piniGivenSlotLock.unlock()

    let box = Unmanaged<_PiniGivenSlotBox>.fromOpaque(boxPtr).takeUnretainedValue()
    box.lock.lock()
    defer { box.lock.unlock() }
    if let cached = box.cached { return cached }
    guard let initFn else { pini_panic("Pini runtime error: given initializer is null") }
    let buf = UnsafeMutableRawPointer.allocate(
        byteCount: box.bytes, alignment: MemoryLayout<Int>.alignment)
    // 头格写一份「永久持有」：隐式取用交出的是这个盒本身，取用方会按名义值 retain/release 它。
    // 头不初始化（裸 allocate 是垃圾）时，那份计数从垃圾值起算，减到零就把程序级盒销毁了。
    buf.storeBytes(of: Int32(1), toByteOffset: 0, as: Int32.self)
    let invoke = unsafeBitCast(
        initFn, to: (@convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer).self)
    _ = invoke(buf)
    box.cached = buf
    return buf
}

nonisolated(unsafe) private var _piniRuntimeCleaned = false

/// 进程收尾入口：保留导出以稳住 ABI；容器句柄在份额归零当场回收，退出期内存由系统回收。
/// 幂等：程序入口与退出钩子都会调，先到的那次生效。
@_cdecl("pini_runtime_cleanup")
public func pini_runtime_cleanup() {
    if _piniRuntimeCleaned { return }
    _piniRuntimeCleaned = true
}

/// 归还空闲页：让系统分配器把已释放的空闲页还给内核；构建收尾调用，避免峰值留成常驻。
@_cdecl("pini_memory_relieve")
public func pini_memory_relieve() -> Int64 {
    #if canImport(Darwin)
    return Int64(malloc_zone_pressure_relief(nil, 0))
    #elseif canImport(Glibc)
    return Int64(pini_alloc_relieve())
    #else
    return 0
    #endif
}

/// 进程退出钩子：打让出观测汇总后走收尾入口。
internal func _piniAtExitCleanup() {
    _piniReportYields()
    pini_runtime_cleanup()
}

internal let _piniAtExitToken = atexit(_piniAtExitCleanup)

/// 保证进程退出钩子真的被登记。
/// Swift 全局 `let` 惰性初始化：`atexit(_piniAtExitCleanup)` 仅在该声明被求值时发生，没有读者就永不生效。
/// 由首个真实并发入口（`pini_task_spawn`）触发 ⇒ 不用任务的程序不挂退出汇总钩子。
internal func _piniEnsureProcessExitHook() {
    _ = _piniAtExitToken
}

// MARK: - 字典 / 集合 运行时

/// box 内容的类型标签：用于跨后端一致地比较键/元素相等性（与指针身份解耦）。
/// 解决了 `generateStringLiteral` 不为相同文本复用全局（每次新建 `@.strN`）导致的
/// 「字符串键指针在两处不一致」问题——运行时按 tag 解释字节，字符串按 C 串内容比较。
internal enum _PiniTag: Int32 {
    case i32 = 0
    case double = 1
    case bool = 2
    case str = 3
    case handle = 4
    /// 不透明的 i64 字：8 字节载荷字，其类型身份不在本层（由发射层解释）。
    /// 用途单一：`pini_task_join_all` 的聚合结果是「成员 ok 载荷」的数组，而载荷被擦除为 i64 宽度。
    ///  行不通  不是 `.i32`（比较宽度 4）也不是 `.handle`（COW 会把字里的位型当句柄 retain/release）。
    case i64 = 5
    /// 裸指针（`*T` / 任务句柄）：不参与计数，比较按指针值；与 `str` 分开，销毁时才不会把指针当串释放。
    case rawPtr = 6
    /// `Char`：八字节按值，指针形态指向一条带头串；销毁时按它的计数归还。
    case char = 7
    /// 内联结构体（`Optional` / `Result` / 元组）：元素字节就是聚合本身，宽度由发射层给出。
    ///  注意  成员份额不按 tag 猜 —— 布局在发射层，故深拷与销毁都经该数组登记的两个回调。
    case aggregate = 8
}

/// 两个 box 的内容相等性（按 tag 解释字节）。字符串按 C 串内容比较，与指针身份无关。
internal func _piniBoxesEqual(_ a: UnsafeRawPointer, _ aTag: Int32, _ b: UnsafeRawPointer, _ bTag: Int32) -> Bool {
    guard aTag == bTag else { return false }
    switch _PiniTag(rawValue: aTag) ?? .i32 {
    case .i32: return a.load(as: Int32.self) == b.load(as: Int32.self)
    case .double: return a.load(as: Double.self) == b.load(as: Double.self)
    case .bool: return a.load(as: UInt8.self) == b.load(as: UInt8.self)
    case .str:
        let pa = a.load(as: UnsafePointer<CChar>.self)
        let pb = b.load(as: UnsafePointer<CChar>.self)
        return strcmp(pa, pb) == 0
    case .handle:
        return a.load(as: UnsafeRawPointer.self) == b.load(as: UnsafeRawPointer.self)
    case .i64:
        // 不透明 i64 字按位型比较。（当前无调用点：聚合数组只被搬运、不被比较；
        // 补这一支是为了让 switch 穷尽，并让将来拿它做键时不至静默落进 .i32 的窄读。）
        return a.load(as: Int64.self) == b.load(as: Int64.self)
    case .rawPtr:
        return a.load(as: UnsafeRawPointer.self) == b.load(as: UnsafeRawPointer.self)
    case .char:
        // `Char` 按值比较：内联形态整字相等，指针形态要按字节内容判，不能比地址。
        return a.load(as: Int64.self) == b.load(as: Int64.self)
            || pini_char_equal(a.load(as: Int64.self), b.load(as: Int64.self)) == 1
    case .aggregate:
        // 聚合按字节判等要宽度，而这里只有 tag ⇒ 字典 / 集合的键不收聚合（发射层已拒绝）。
        return false
    }
}

// MARK: 字典

/// 键哈希：FNV-1a 过键字节，再混入 tag —— 同字节不同 tag（布尔与整数）因此落进不同桶。
/// 只决定「进哪一桶」，命中与否仍由 `_piniBoxesEqual` 复核，故哈希碰撞只影响快慢、不影响答案。
internal func _piniDictHash(_ key: UnsafeRawPointer, _ keyBytes: Int, _ keyTag: Int32) -> Int {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    let bytes = key.assumingMemoryBound(to: UInt8.self)
    for i in 0..<keyBytes {
        h ^= UInt64(bytes[i])
        h = h &* 1_099_511_628_211
    }
    h ^= UInt64(bitPattern: Int64(keyTag)) &* 0x9e37_79b9_7f4a_7c15
    return Int(truncatingIfNeeded: h)
}

/// 找同键条目：只扫同哈希那一桶，桶内逐条复核键；未命中答 nil。
internal func _piniDictFind(
    _ box: _PiniDictBox, _ key: UnsafeRawPointer, _ keyBytes: Int, _ keyTag: Int32
) -> Int? {
    guard let bucket = box.buckets[_piniDictHash(key, keyBytes, keyTag)] else { return nil }
    for idx in bucket where _piniBoxesEqual(key, keyTag, box.entries[idx].key, box.entries[idx].keyTag) {
        return idx
    }
    return nil
}

/// 字典真实存储：每条目记「键 box（运行时拥有、稳定指针）+ 键 tag + 值 box + 值宽度」。
/// 键/值查找走 `_piniBoxesEqual`（tag + 字节内容），与 LLVM 端 boxed-raw 模型一致，天然支持任意宽度键/值。
/// 键/值各以「运行时拥有的稳定 `ptr`」承载，使 `pini_dict_key_at`/`pini_dict_val_at` 可安全返回指针。
internal final class _PiniDictBox: _PiniBox {
    struct Entry {
        let key: UnsafeMutableRawPointer
        let keyTag: Int32
        let keyBytes: Int
        var val: UnsafeMutableRawPointer
        var valTag: Int32
        var valBytes: Int
    }
    var entries: [Entry] = []
    /// 键索引：键哈希 → 条目下标。条目表仍按插入序排，迭代与 `*_at` 取值都看它；
    /// 本表只把「找哪一个条目」从全表线性扫缩到同哈希那一桶。
    var buckets: [Int: [Int]] = [:]

    override func cowCopy() -> _PiniBox {
        let copy = _PiniDictBox()
        copy.entries = entries.map { e in
            _piniRetainIfHandle(e.key, e.keyTag)
            _piniRetainIfHandle(e.val, e.valTag)
            return Entry(
                key: _piniAllocBox(e.key, e.keyBytes), keyTag: e.keyTag, keyBytes: e.keyBytes,
                val: _piniAllocBox(e.val, e.valBytes), valTag: e.valTag, valBytes: e.valBytes)
        }
        // 下标只跟条目位置有关，条目逐条同序复制，故索引原样搬过去即可。
        copy.buckets = buckets
        return copy
    }

    deinit {
        for e in entries {
            _piniReleaseIfHandle(e.key, e.keyTag)
            _piniReleaseIfHandle(e.val, e.valTag)
            pini_fast_free(e.key)
            pini_fast_free(e.val)
        }
    }
}

/// 创建空字典，返回不透明句柄。
@_cdecl("pini_dict_create")
public func pini_dict_create() -> UnsafeMutableRawPointer {
    return _piniRegister(_PiniDictBox())
}

/// 字典条目数。
@_cdecl("pini_dict_len")
public func pini_dict_len(_ dict: UnsafeMutableRawPointer?) -> Int32 {
    guard let dict else { return 0 }
    return Int32(Unmanaged<_PiniDictBox>.fromOpaque(dict).takeUnretainedValue().entries.count)
}

/// 写键值：`val` 的 `valBytes` 字节 memcpy 进新箱（替换先释放旧值），按 (keyBytes, keyTag) 经 `_piniBoxesEqual`
/// 定位条目。写前 `_piniEnsureUnique` 分裂，返回须写回的句柄；空句柄或零宽 panic。
/// 份额：值落槽即接管一份、覆盖时先还旧值；键只在首次插入时接管，键已存在则新键就地归还。
@_cdecl("pini_dict_set")
public func pini_dict_set_unsafe(
    _ dict: UnsafeMutableRawPointer?,
    _ key: UnsafeRawPointer, _ keyBytes: Int32, _ keyTag: Int32,
    _ val: UnsafeRawPointer, _ valBytes: Int32, _ valTag: Int32
) -> UnsafeMutableRawPointer? {
    guard let dict else { pini_panic("Pini runtime error: dict handle is null") }
    let target = _piniEnsureUnique(dict)
    let box = Unmanaged<_PiniDictBox>.fromOpaque(target).takeUnretainedValue()
    let kn = Int(keyBytes)
    guard kn > 0 else {
        _piniReleaseIfHandle(val, valTag)
        return target
    }
    let vn = Int(valBytes)
    guard vn > 0 else {
        _piniReleaseIfHandle(key, keyTag)
        return target
    }
    let newVal = _piniAllocBox(val, vn)
    if let idx = _piniDictFind(box, key, kn, keyTag) {
        // 键已存在：新键不落槽，调用方为它带来的那一份在这里归还。
        _piniReleaseIfHandle(key, keyTag)
        _piniReleaseIfHandle(box.entries[idx].val, box.entries[idx].valTag)
        pini_fast_free(box.entries[idx].val)
        box.entries[idx].val = newVal
        box.entries[idx].valTag = valTag
        box.entries[idx].valBytes = vn
    } else {
        box.entries.append(
            .init(
                key: _piniAllocBox(key, kn), keyTag: keyTag, keyBytes: kn,
                val: newVal, valTag: valTag, valBytes: vn))
        let slot = _piniDictHash(key, kn, keyTag)
        box.buckets[slot, default: []].append(box.entries.count - 1)
    }
    return target
}

/// 读取键对应的值 box（命中返回运行时拥有的稳定 `ptr`，调用方据此 `load T`）。
/// 缺失即 panic：字典缺键与数组越界同义，安全断言通道 panic，与 `pini_array_get` 及解释器同口径。
@_cdecl("pini_dict_get")
public func pini_dict_get(
    _ dict: UnsafeMutableRawPointer?,
    _ key: UnsafeRawPointer, _ keyBytes: Int32, _ keyTag: Int32
) -> UnsafeMutableRawPointer? {
    guard let dict else { pini_panic("Pini runtime error: dict handle is null") }
    let box = Unmanaged<_PiniDictBox>.fromOpaque(dict).takeUnretainedValue()
    let kn = Int(keyBytes);
    guard kn > 0 else {
        pini_panic("Pini runtime error: dict key not found (empty key)")
    }
    guard let idx = _piniDictFind(box, key, kn, keyTag) else {
        pini_panic("Pini runtime error: dict key not found (missing key is out-of-bounds-equivalent, safe-assert channel)")
    }
    return box.entries[idx].val
}

/// 嵌套写路径的中间层独占化（字典版）：确保 `parent[key]` 处的嵌套句柄独占，并就地更新条目值 box。
/// 与 `pini_array_ensure_unique_at` 同契约：`_piniEnsureUnique` 已把本槽的 share 转移给副本，故只改写字节、
/// 不再 release 旧句柄（否则二次递减 → use-after-free）；`parent` 已独占、键存在是前置条件。
@_cdecl("pini_dict_ensure_unique_at")
public func pini_dict_ensure_unique_at(
    _ dict: UnsafeMutableRawPointer?,
    _ key: UnsafeRawPointer, _ keyBytes: Int32, _ keyTag: Int32
) -> UnsafeMutableRawPointer? {
    guard let dict else { return nil }
    let box = Unmanaged<_PiniDictBox>.fromOpaque(dict).takeUnretainedValue()
    guard box.shares <= 1 else {
        pini_panic("Pini runtime error: pini_dict_ensure_unique_at requires a unique parent handle (shares=\(box.shares))")
    }
    guard Int(keyBytes) > 0 else { pini_panic("Pini runtime error: dict key box has zero width") }
    guard let idx = _piniDictFind(box, key, Int(keyBytes), keyTag) else {
        pini_panic("Pini runtime error: dict key not found for nested write")
    }
    guard _PiniTag(rawValue: box.entries[idx].valTag) == .handle else {
        pini_panic("Pini runtime error: dict value is not a nested container handle")
    }
    let slot = box.entries[idx].val
    let old = slot.load(as: UnsafeMutableRawPointer.self)
    let new = _piniEnsureUnique(old)
    if new != old { slot.storeBytes(of: new, as: UnsafeMutableRawPointer.self) }
    return new
}

/// 释放字典句柄的一份 share；归零才回收，并逐条归还键与值（各按自己的 tag）。
@_cdecl("pini_dict_destroy")
public func pini_dict_destroy(_ dict: UnsafeMutableRawPointer?) {
    _piniReleaseShare(dict)
}

// MARK: 集合（保序去重）

/// 集合真实存储：元素以 (稳定 box 指针, tag) 记录，插入时按 `_piniBoxesEqual` 去重。
/// 稳定指针使 `pini_set_at` 可安全返回元素 box。
internal final class _PiniSetBox: _PiniBox {
    var elems: [(ptr: UnsafeMutableRawPointer, tag: Int32, bytes: Int)] = []

    override func cowCopy() -> _PiniBox {
        let copy = _PiniSetBox()
        copy.elems = elems.map { e in
            _piniRetainIfHandle(e.ptr, e.tag)
            return (ptr: _piniAllocBox(e.ptr, e.bytes), tag: e.tag, bytes: e.bytes)
        }
        return copy
    }

    deinit {
        for e in elems {
            _piniReleaseIfHandle(e.ptr, e.tag)
            pini_fast_free(e.ptr)
        }
    }
}

/// 创建空集合，返回不透明句柄。
@_cdecl("pini_set_create")
public func pini_set_create() -> UnsafeMutableRawPointer {
    return _piniRegister(_PiniSetBox())
}

/// 集合元素数。
@_cdecl("pini_set_len")
public func pini_set_len(_ set: UnsafeMutableRawPointer?) -> Int32 {
    guard let set else { return 0 }
    return Int32(Unmanaged<_PiniSetBox>.fromOpaque(set).takeUnretainedValue().elems.count)
}

/// 插入元素（去重）：`elem` 的 `elemBytes` 字节按 (bytes, tag) 经 `_piniBoxesEqual` 判定是否已存在。
/// COW：写前 `_piniEnsureUnique` 分裂，返回实际被写入的句柄（调用方须写回槽）。
/// 份额：元素入集合时接管一份；重复元素不落槽，那一份由本入口就地归还（调用方仍须自带一份）。
@_cdecl("pini_set_add")
public func pini_set_add_unsafe(
    _ set: UnsafeMutableRawPointer?, _ elem: UnsafeRawPointer,
    _ elemBytes: Int32, _ elemTag: Int32
) -> UnsafeMutableRawPointer? {
    guard let set else { pini_panic("Pini runtime error: set handle is null") }
    let target = _piniEnsureUnique(set)
    let box = Unmanaged<_PiniSetBox>.fromOpaque(target).takeUnretainedValue()
    let n = Int(elemBytes); guard n > 0 else { return target }
    if box.elems.contains(where: { stored in
        _piniBoxesEqual(elem, elemTag, stored.ptr, stored.tag)
    }) {
        // 重复元素不落槽：调用方为它带来的那一份在这里归还。
        _piniReleaseIfHandle(elem, elemTag)
    } else {
        box.elems.append((ptr: _piniAllocBox(elem, n), tag: elemTag, bytes: n))
    }
    return target
}

/// 释放集合句柄的一份 share；归零才回收，并逐元素归还（各按自己的 tag）。
@_cdecl("pini_set_destroy")
public func pini_set_destroy(_ set: UnsafeMutableRawPointer?) {
    _piniReleaseShare(set)
}

// MARK: 容器格式化迭代（LLVM `print` 对齐解释器 `stringify`）

/// 字典第 `idx` 个条目的「键 box」指针（运行时拥有，稳定）。越界经 `pini_panic` 终止（与解释器一致）。
@_cdecl("pini_dict_key_at")
public func pini_dict_key_at(_ dict: UnsafeMutableRawPointer?, _ idx: Int32) -> UnsafeMutableRawPointer {
    guard let dict else { pini_panic("Pini runtime error: dict handle is null") }
    let box = Unmanaged<_PiniDictBox>.fromOpaque(dict).takeUnretainedValue()
    let i = Int(idx)
    guard i >= 0, i < box.entries.count else {
        pini_panic("Pini runtime error: dict index \(i) out of bounds (size \(box.entries.count))")
    }
    return box.entries[i].key
}

/// 字典第 `idx` 个条目的「值 box」指针（运行时拥有，稳定）。
@_cdecl("pini_dict_val_at")
public func pini_dict_val_at(_ dict: UnsafeMutableRawPointer?, _ idx: Int32) -> UnsafeMutableRawPointer {
    guard let dict else { pini_panic("Pini runtime error: dict handle is null") }
    let box = Unmanaged<_PiniDictBox>.fromOpaque(dict).takeUnretainedValue()
    let i = Int(idx)
    guard i >= 0, i < box.entries.count else {
        pini_panic("Pini runtime error: dict index \(i) out of bounds (size \(box.entries.count))")
    }
    return box.entries[i].val
}

/// 集合第 `idx` 个元素的 box 指针（运行时拥有，稳定）。
@_cdecl("pini_set_at")
public func pini_set_at(_ set: UnsafeMutableRawPointer?, _ idx: Int32) -> UnsafeMutableRawPointer {
    guard let set else { pini_panic("Pini runtime error: set handle is null") }
    let box = Unmanaged<_PiniSetBox>.fromOpaque(set).takeUnretainedValue()
    let i = Int(idx)
    guard i >= 0, i < box.elems.count else {
        pini_panic("Pini runtime error: set index \(i) out of bounds (size \(box.elems.count))")
    }
    return box.elems[i].ptr
}

/// 字典是否含指定键（与 `pini_dict_get` 同源的 `_piniBoxesEqual` 判定）。
/// 本 shim 目前零调用点：`collection.contains` 已声明为 trait 方法但尚未降载，字典在语言层也没有
/// 构造入口 ⇒ 它是该特性落地时的接线点，不是某个在用实现的重复。
@_cdecl("pini_dict_contains")
public func pini_dict_contains(_ dict: UnsafeMutableRawPointer?, _ key: UnsafeRawPointer, _ keyBytes: Int32, _ keyTag: Int32) -> Int32 {
    guard let dict else { return 0 }
    let box = Unmanaged<_PiniDictBox>.fromOpaque(dict).takeUnretainedValue()
    let kn = Int(keyBytes)
    guard kn > 0 else { return 0 }
    return _piniDictFind(box, key, kn, keyTag) == nil ? 0 : 1
}

