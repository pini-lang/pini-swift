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

// MARK: - 并发后端抽象：集合 / COW 运行时 shim（Swift 实现，C ABI 边界）

// MARK: - 显式 share count 与写时复制（COW）基础设施
// 句柄的 share count 住在运行时而非 ARC：LLVM 后端里 `var b = a` 只把不透明句柄（裸 `ptr`）复制到另一个
// alloca 槽，ARC 看不见这次别名 ⇒ `isKnownUniquelyReferenced` 恒真；故按 `shares` 判分裂：别名点 retain、写前 ensure_unique。

// 份额契约（codegen 与运行时的分工）：`pini_*_create` 产出 shares == 1 的 box，归还责任随句柄走 —— 变量槽或
// 被写入的父容器。写入口只搬字节、不 retain，故调用方须自带一份（别名先 retain），入口必消费：落槽则接管、
// 不落槽（重复元素 / 既有键）则归还。box `deinit` 对句柄型元素递减一份 share。

/// 份额格的原子读。独占判定只信它：裸读可能把已被减走的份额读回旧值。
/// 对齐的 8 字节读在 arm64 / x86_64 上是单指令，故 Darwin 侧普通读即为原子读。
@inline(__always) private func _piniShareLoad(_ cell: UnsafeMutablePointer<Int64>) -> Int64 {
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
@inline(__always) private func _piniShareAdd(_ cell: UnsafeMutablePointer<Int64>, _ delta: Int64) -> Int64 {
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
@inline(__always) private func _piniShareCas(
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
private class _PiniBox {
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
    func cowCopy() -> _PiniBox { fatalError("_PiniBox.cowCopy 未实现") }
}

/// 新建 box 的句柄：`passRetained` 交出一份持有，句柄份额归零时归还。
/// 创建与销毁只动本 box 自己的原子计数，不共享任何全局状态。
private func _piniRegister(_ box: _PiniBox) -> UnsafeMutableRawPointer {
    return Unmanaged.passRetained(box).toOpaque()
}

/// 递减句柄的 share count；归零则释放那份持有（release 触发 `deinit`，会递归回到本函数）。
/// 计数走原子，减一与判零是同一次操作；同一句柄释放两次，第二次读的是已回收的盒。
private func _piniReleaseShare(_ h: UnsafeMutableRawPointer?) {
    guard let h else { return }
    let box = Unmanaged<_PiniBox>.fromOpaque(h).takeUnretainedValue()
    guard box.shareAdd(-1) <= 0 else { return }
    Unmanaged<_PiniBox>.fromOpaque(h).release()
}

/// 元素 box 内容若为可计数引用（嵌套句柄或字符串），递增其计数；供 `cowCopy` 用：字节复制会让两个
/// 容器持有同一内层值，必须计入共享。`.str` 与 `.handle` 同走这一条通道，差别只在计数住在哪
/// （容器在 `_PiniBox.shares`，字符串在自己的头格）；常量串的 retain 是无操作，故不必分辨。
private func _piniRetainIfHandle(_ elemBox: UnsafeRawPointer, _ tag: Int32) {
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
private func _piniReleaseIfHandle(_ elemBox: UnsafeRawPointer, _ tag: Int32) {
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
private func _piniAllocBox(_ src: UnsafeRawPointer, _ bytes: Int) -> UnsafeMutableRawPointer {
    guard let buf = pini_fast_alloc(UInt64(bytes)) else {
        pini_panic("Pini runtime error: element box allocation failed")
    }
    buf.copyMemory(from: src, byteCount: bytes)
    return buf
}

/// 写入前确保句柄独占：`shares <= 1` 原样返回；否则分裂出深拷副本并返回**新句柄**。
///
/// 调用方（codegen 或运行时 `set`）**必须**使用返回值替换原句柄槽，否则写入会落在旧 box 上。
private func _piniEnsureUnique(_ h: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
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
private final class _PiniArrayHooks {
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
private final class _PiniArrayStorage {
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
private final class _PiniArrayBox: _PiniBox {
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
private func _piniArraySeparate(_ box: _PiniArrayBox) {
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
private func _piniWriteStderr(_ text: String) {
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
private let _piniPrintLock = NSRecursiveLock()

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
private final class _PiniLazyRefBox: _PiniBox {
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
private final class _PiniWeakEntry {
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
private let _piniWeakTableLock = NSLock()

private final class _PiniWeakRefBox: _PiniBox {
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
private final class _PiniGivenSlotBox {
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
private let _piniGivenSlotLock = NSLock()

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
private func _piniAtExitCleanup() {
    _piniReportYields()
    pini_runtime_cleanup()
}

private let _piniAtExitToken = atexit(_piniAtExitCleanup)

/// 保证进程退出钩子真的被登记。
/// Swift 全局 `let` 惰性初始化：`atexit(_piniAtExitCleanup)` 仅在该声明被求值时发生，没有读者就永不生效。
/// 由首个真实并发入口（`pini_task_spawn`）触发 ⇒ 不用任务的程序不挂退出汇总钩子。
private func _piniEnsureProcessExitHook() {
    _ = _piniAtExitToken
}

// MARK: - 字典 / 集合 运行时

/// box 内容的类型标签：用于跨后端一致地比较键/元素相等性（与指针身份解耦）。
/// 解决了 `generateStringLiteral` 不为相同文本复用全局（每次新建 `@.strN`）导致的
/// 「字符串键指针在两处不一致」问题——运行时按 tag 解释字节，字符串按 C 串内容比较。
private enum _PiniTag: Int32 {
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
private func _piniBoxesEqual(_ a: UnsafeRawPointer, _ aTag: Int32, _ b: UnsafeRawPointer, _ bTag: Int32) -> Bool {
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
private func _piniDictHash(_ key: UnsafeRawPointer, _ keyBytes: Int, _ keyTag: Int32) -> Int {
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
private func _piniDictFind(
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
private final class _PiniDictBox: _PiniBox {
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
private final class _PiniSetBox: _PiniBox {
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

// MARK: - FFI 指针原语（C-ABI 面）

/// `*T` 原始指针的 load/store 原语，供 LLVM 后端接 FFI：在 `p + offsetBytes` 处读写标量，
/// 字节宽度按类型固定（C ABI 纪律，不泄漏 Swift 类型）。语言层的 `load` / `store` 不经过本族
/// （发射器直出指令、解释器直操作 Swift 指针）⇒ 本族零调用点，是 FFI 的接线面（当前显式 unsupported）。
@_cdecl("pini_ptr_load_i8")
public func pini_ptr_load_i8(_ p: UnsafeMutableRawPointer?, _ offsetBytes: Int64) -> Int8 {
    guard let p else { return 0 }
    return p.advanced(by: Int(offsetBytes)).load(as: Int8.self)
}

@_cdecl("pini_ptr_load_i32")
public func pini_ptr_load_i32(_ p: UnsafeMutableRawPointer?, _ offsetBytes: Int64) -> Int32 {
    guard let p else { return 0 }
    return p.advanced(by: Int(offsetBytes)).load(as: Int32.self)
}

@_cdecl("pini_ptr_load_i64")
public func pini_ptr_load_i64(_ p: UnsafeMutableRawPointer?, _ offsetBytes: Int64) -> Int64 {
    guard let p else { return 0 }
    return p.advanced(by: Int(offsetBytes)).load(as: Int64.self)
}

@_cdecl("pini_ptr_load_f32")
public func pini_ptr_load_f32(_ p: UnsafeMutableRawPointer?, _ offsetBytes: Int64) -> Float {
    guard let p else { return 0 }
    return p.advanced(by: Int(offsetBytes)).load(as: Float.self)
}

@_cdecl("pini_ptr_load_f64")
public func pini_ptr_load_f64(_ p: UnsafeMutableRawPointer?, _ offsetBytes: Int64) -> Double {
    guard let p else { return 0 }
    return p.advanced(by: Int(offsetBytes)).load(as: Double.self)
}

@_cdecl("pini_ptr_store")
public func pini_ptr_store(_ p: UnsafeMutableRawPointer?, _ offsetBytes: Int64, _ src: UnsafeRawPointer, _ bytes: Int32) {
    guard let p else { return }
    let n = Int(bytes)
    guard n > 0 else { return }
    memcpy(p.advanced(by: Int(offsetBytes)), src, n)
}

// 字符串表示：一个指针指向载荷首字节，载荷前 16 字节是冻结头 {rc, len, cap, graphemes}，四个 i32。
// 载荷恒 NUL 结尾且 `cap >= len + 1` ⇒ `const char*` 零拷贝借出、`printf("%s")`、`strcmp` 照旧成立。
// 布局随 profile 而定，不是语言属性：嵌入式通道不装这个头，因为它不需要长度与容量。

/// 计数头长度（字节）。发射器以同一常数写常量的头，改这里必须同步 `IREmitter` 与 `registerStringConstant`。
private let _piniStrHeaderBytes = 16

/// 头长对外的读取口：发射器与测试用它自检「IR 里的常量布局」与运行时段一致，防两处各写一份而漂移。
@_cdecl("pini_str_header_bytes")
public func pini_str_header_bytes() -> Int32 { Int32(_piniStrHeaderBytes) }

/// 带索引表槽的最小容量对外的读取口：发射器据此决定字面量要不要留槽，测试据此钉住两边相等。
@_cdecl("pini_str_table_min_cap")
public func pini_str_table_min_cap() -> Int32 { Int32(_piniStrTableMinCap) }

/// 用户指针 → 头基址。
@inline(__always) private func _piniStrHead(_ p: UnsafeRawPointer) -> UnsafeMutableRawPointer {
    UnsafeMutableRawPointer(mutating: p).advanced(by: -_piniStrHeaderBytes)
}

/// 头字段的取址：偏移 0 = rc、4 = len、8 = cap、12 = graphemes。
@inline(__always) private func _piniStrField(_ p: UnsafeRawPointer, _ offset: Int) -> UnsafeMutablePointer<Int32> {
    _piniStrHead(p).advanced(by: offset).assumingMemoryBound(to: Int32.self)
}

/// 引用计数字段的原子读：`Synchronization.Atomic` 要 macOS 15，而部署目标是 12 ⇒ Darwin 走普通读。
///  行不通  这里不能借 `OSAtomicAdd32Barrier(0, p)` 当读：它是读-改-写，会把零增量写回只读段而崩。
/// 对齐的 4 字节读在 arm64 / x86_64 上本身就是单指令，故普通读即为原子读。
@inline(__always) private func _piniStrAtomicLoad(_ p: UnsafeMutablePointer<Int32>) -> Int32 {
    #if canImport(Darwin)
    return p.pointee
    #else
    let cell = UnsafeMutableRawPointer(p).assumingMemoryBound(to: Atomic<Int32>.self)
    return cell.pointee.load(ordering: .acquiring)
    #endif
}

/// 字符串与名义箱的 32 位计数格原子加减，返回**加完之后**的值。归零判断靠它，故不能是三步读写。
///  注意  `OSAtomicAdd32Barrier` 返回的是新值而非旧值（实测；头文件只写 result），别再往上加一次 delta。
///  `Synchronization` 的对应方法叫 `add`，返回 `(oldValue, newValue)`，取后一半才是同一语义。
@inline(__always) private func _piniAtomicAdd32(_ p: UnsafeMutablePointer<Int32>, _ delta: Int32) -> Int32 {
    #if canImport(Darwin)
    return OSAtomicAdd32Barrier(delta, p)
    #else
    let cell = UnsafeMutableRawPointer(p).assumingMemoryBound(to: Atomic<Int32>.self)
    return cell.pointee.add(delta, ordering: .acquiringAndReleasing).newValue
    #endif
}

/// 引用计数格：`0` = 只读段的不可变常量（字面量），`> 0` = 堆上分配、可增容。
@inline(__always) private func _piniStrRC(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 0)
}

/// 当前计数（原子读）。
@inline(__always) private func _piniStrRefCount(_ p: UnsafeRawPointer) -> Int32 {
    _piniStrAtomicLoad(_piniStrRC(p))
}

/// 字节数格（不含 NUL）。
@inline(__always) private func _piniStrLen(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 4)
}

/// 载荷容量格（不含 NUL）：就地追加的边界。
@inline(__always) private func _piniStrCap(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 8)
}

/// 字素数格：`-1` = 未算；与 `len` 相等当且仅当纯 ASCII（非 ASCII 一字素至少两字节）。
@inline(__always) private func _piniStrGraphemes(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 12)
}

/// 分配一条空串：容量 `capacity` 字节（不含 NUL），长度 0，计数 1。载荷不置零，只写首字节 NUL。
/// 容量达到 `_piniStrTableMinCap` 时，块尾多留索引表的槽 —— 表要惰性建，而串一旦交出去就不能搬家。
private func _piniStrAlloc(_ capacity: Int) -> UnsafeMutableRawPointer {
    let cap = max(capacity, 0)
    let extra = cap >= _piniStrTableMinCap ? _piniStrSlotReserve : 0
    guard let base = pini_fast_alloc(UInt64(_piniStrHeaderBytes + cap + 1 + extra)) else {
        pini_panic("Pini runtime error: string allocation failed")
    }
    base.storeBytes(of: Int32(1), toByteOffset: 0, as: Int32.self)
    base.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
    base.storeBytes(of: Int32(cap), toByteOffset: 8, as: Int32.self)
    base.storeBytes(of: Int32(0), toByteOffset: 12, as: Int32.self)
    let user = base.advanced(by: _piniStrHeaderBytes)
    user.storeBytes(of: 0, as: CChar.self)
    _piniStrTableSlot(user)?.pointee = nil
    return user
}

/// 索引表只在「容量足够装下 64 个字素块」的串上才有槽：更短的串连一个块都填不满，
/// 建表比直接走一遍还贵。这条阈值同时决定分配大小与槽的地址，故必须是同一个数。
private let _piniStrTableMinCap = 128

/// 槽区预留：槽地址落在 `p + cap + 1` 到 `p + cap + 8`（向下对齐），占 8 字节 ⇒ 载荷之后最多到 `cap + 15`。
private let _piniStrSlotReserve = 16

/// 索引表的槽：载荷末尾（NUL 之后）的 8 字节，值是 `u32` 偏移表基址或空。
/// 容量不足 `_piniStrTableMinCap` 的串没有槽 ⇒ 返回 nil，调用方按「无表」处理。
///  注意  槽按 8 字节对齐且随 `cap` 定位 —— 扩容是整块重分配，槽跟着换地方；就地追加则让表作废。
@inline(__always) private func _piniStrTableSlot(
    _ p: UnsafeRawPointer
) -> UnsafeMutablePointer<UnsafeMutableRawPointer?>? {
    let cap = Int(_piniStrCap(p).pointee)
    guard cap >= _piniStrTableMinCap else { return nil }
    // 载荷长度任意，`p + cap + 8` 不保证对齐；未对齐的 8 字节写会崩在 arm64 上。
    let address = (UInt(bitPattern: p) + UInt(cap) + 8) & ~UInt(7)
    return UnsafeMutableRawPointer(bitPattern: address)!
        .assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
}

/// 纯 ASCII 判定：8 字节块取高位掩码，块外逐字节补扫。纯 ASCII 串的 `graphemes` 直接等于 `len`。
private func _piniStrUtf8IsASCII(_ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
    var index = 0
    while index + 8 <= count {
        if bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self) & 0x8080_8080_8080_8080 != 0 {
            return false
        }
        index += 8
    }
    while index < count {
        if bytes.load(fromByteOffset: index, as: UInt8.self) >= 0x80 { return false }
        index += 1
    }
    return true
}

/// 保护索引表的建表临界区。建一次、读无数次，故只在首次构建时争锁。
private let _piniStrTableLock = NSLock()

/// 取（必要时建）稀疏字素索引表：每 64 个字素一条 `u32` 字节偏移，尾项是总长。
/// 纯 ASCII 与容量不足一个块的短串不建表，直接走整串物化那条退路。
///  注意  建表前先验「Swift 视角的字节数等于头里的长度」：串里有非法 UTF-8 时 `String(decoding:)` 会折成替换符，偏移就对不上。
private func _piniStrGraphemeTable(_ p: UnsafeMutablePointer<CChar>) -> UnsafePointer<UInt32>? {
    guard let slot = _piniStrTableSlot(p) else { return nil }
    // 快速路径不取锁：槽只在锁内从 nil 写成一块表，之后不再变；对齐 8 字节读在目标平台上不可撕裂。
    //  注意  这是刻意的无锁读，TSan 会报 data race；换 CAS 前不要移除这条注记。
    if let existing = slot.pointee {
        return UnsafePointer(existing.assumingMemoryBound(to: UInt32.self))
    }
    let length = Int(_piniStrLen(p).pointee)
    guard _piniStrUtf8IsASCII(p, length) == false else { return nil }
    var count = Int(_piniStrGraphemes(p).pointee)
    if count < 0 {
        let text = _piniStrSwiftString(p)
        guard text.utf8.count == length else { return nil }
        count = text.count
        _piniStrGraphemes(p).pointee = Int32(count)
    }
    guard count >= 128 else { return nil }
    _piniStrTableLock.lock()
    defer { _piniStrTableLock.unlock() }
    if let raced = slot.pointee {
        return UnsafePointer(raced.assumingMemoryBound(to: UInt32.self))
    }
    let text = _piniStrSwiftString(p)
    guard text.utf8.count == length else { return nil }
    let entries = count / 64 + 2
    let table = UnsafeMutablePointer<UInt32>.allocate(capacity: entries)
    table[0] = 0
    var block = 0
    var index = 0
    var offset = 0
    for character in text {
        if index > 0, index % 64 == 0 {
            block += 1
            table[block] = UInt32(offset)
        }
        offset += String(character).utf8.count
        index += 1
    }
    table[block + 1] = UInt32(offset)
    slot.pointee = UnsafeMutableRawPointer(table)
    return UnsafePointer(table)
}

/// 丢掉索引表：内容变了（就地追加），表里的偏移全部作废。
private func _piniStrDropTable(_ p: UnsafeRawPointer) {
    guard let slot = _piniStrTableSlot(p), let table = slot.pointee else { return }
    UnsafeMutablePointer<UInt32>(table.assumingMemoryBound(to: UInt32.self)).deallocate()
    slot.pointee = nil
}

/// 线程本地的块缓存：记住上一次物化的 64 字素块及其块内字节偏移表，块内任意下标都是两次数组读。
///  注意  缓存**不保留**源串：保留会让 `rc` 从 1 变 2，就地追加随即退化成每次重分配。
/// 换来的风险是「串释放后同地址被新串复用」，故命中判据里必须比对块内字节 —— 字节相同则偏移必然成立。
private final class _PiniStrCursor {
    var owner: UnsafeMutableRawPointer?
    var length = -1
    var block = -1
    /// 块首的整串字节偏移。
    var lo = 0
    /// 块内字素数：块尾可能不满 64。
    var count = 0
    /// 块内容副本，用于和当前载荷比对。
    var span = ""
    /// 块内字节偏移，`count + 1` 条；第 `k` 个字素占 `offsets[k] ..< offsets[k + 1]`。
    let offsets: UnsafeMutablePointer<UInt32>

    init() {
        offsets = UnsafeMutablePointer<UInt32>.allocate(capacity: 65)
    }

    deinit {
        offsets.deallocate()
    }
}

/// 每线程一份游标的键：`pthread_getspecific` 是一条约两纳秒的取址，不经过任何全局锁。
private let _piniStrCursorKey: pthread_key_t = {
    var key = pthread_key_t()
    #if canImport(Glibc)
    let destructor: @convention(c) (UnsafeMutableRawPointer?) -> Void = { raw in
        guard let raw else { return }
        Unmanaged<_PiniStrCursor>.fromOpaque(raw).release()
    }
    #else
    let destructor: @convention(c) (UnsafeMutableRawPointer) -> Void = { raw in
        Unmanaged<_PiniStrCursor>.fromOpaque(raw).release()
    }
    #endif
    pthread_key_create(&key, destructor)
    return key
}()

/// 取当前线程的游标，没有就装一个。
private func _piniStrCursor() -> _PiniStrCursor {
    if let raw = pthread_getspecific(_piniStrCursorKey) {
        return Unmanaged<_PiniStrCursor>.fromOpaque(raw).takeUnretainedValue()
    }
    let cursor = _PiniStrCursor()
    pthread_setspecific(_piniStrCursorKey, Unmanaged.passRetained(cursor).toOpaque())
    return cursor
}

/// 游标换块：记下持有者、长度与块号；不碰引用计数（见 `_PiniStrCursor` 的注记）。
private func _piniStrCursorAdopt(
    _ cursor: _PiniStrCursor, _ s: UnsafeMutablePointer<CChar>, length: Int, block: Int, lo: Int
) {
    cursor.owner = UnsafeMutableRawPointer(s)
    cursor.length = length
    cursor.block = block
    cursor.lo = lo
    cursor.count = 0
}

/// 缓存内容与当前载荷是否逐字节相同：不同就说明这一块已经换了（或被复用的地址），不能拿旧偏移去切。
private func _piniStrCursorMatches(
    _ cursor: _PiniStrCursor, _ s: UnsafeMutablePointer<CChar>, _ count: Int
) -> Bool {
    guard cursor.span.utf8.count == count else { return false }
    return cursor.span.withUTF8 { buffer in
        guard let base = buffer.baseAddress else { return count == 0 }
        return memcmp(base, s + cursor.lo, count) == 0
    }
}

/// 在索引表定位的块里取第 `idx` 个字素：命中缓存时块内任意下标都是两次数组读。
/// 未命中才物化那一块（最多 64 个字素）并把块内偏移一次算好。
///  注意  表的尾项是总长哨兵，故 `block + 1` 恒可读；块内最多 64 个字素。
private func _piniStrCharAtBlocked(
    _ s: UnsafeMutablePointer<CChar>, _ idx: Int, table: UnsafePointer<UInt32>
) -> Int64 {
    let block = idx / 64
    let lo = Int(table[block])
    let length = Int(_piniStrLen(s).pointee)
    let cursor = _piniStrCursor()
    if cursor.owner == UnsafeMutableRawPointer(s), cursor.length == length,
        cursor.block == block, cursor.lo == lo, idx - block * 64 < cursor.count,
        _piniStrCursorMatches(cursor, s, Int(table[block + 1]) - lo)
    {
        let k = idx - block * 64
        let start = Int(cursor.offsets[k])
        let end = Int(cursor.offsets[k + 1])
        return _piniCharPack(s + lo + start, end - start)
    }
    _piniStrCursorAdopt(cursor, s, length: length, block: block, lo: lo)
    let hi = Int(table[block + 1])
    let span = String(
        decoding: UnsafeRawBufferPointer(start: s + lo, count: hi - lo), as: UTF8.self)
    var offset: UInt32 = 0
    var count = 0
    cursor.offsets[0] = 0
    for character in span {
        offset += UInt32(String(character).utf8.count)
        count += 1
        cursor.offsets[count] = offset
    }
    cursor.span = span
    cursor.count = count
    let k = idx - block * 64
    guard k < count else {
        pini_panic("Pini runtime error: string index out of range")
    }
    let start = Int(cursor.offsets[k])
    let end = Int(cursor.offsets[k + 1])
    return _piniCharPack(s + lo + start, end - start)
}

/// 把 Swift `String` 的 UTF-8 字节装成带头串（`strdup` 的替代）：字素数已知，一并写进头。
private func _piniStrDup(_ text: String) -> UnsafeMutablePointer<CChar> {
    let bytes = Array(text.utf8)
    let user = _piniStrAlloc(bytes.count)
    let out = user.assumingMemoryBound(to: CChar.self)
    bytes.withUnsafeBufferPointer { buffer in
        if let base = buffer.baseAddress, buffer.count > 0 { memcpy(out, base, buffer.count) }
    }
    out[bytes.count] = 0
    _piniStrLen(out).pointee = Int32(bytes.count)
    _piniStrGraphemes(out).pointee = Int32(text.count)
    return out
}

/// 把一条既有 C 串复制成带头串（`strdup` 的替代 · 指针形态）；字素惰性 —— 纯 ASCII 直接等于字节数。
private func _piniStrDup(_ source: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar> {
    let length = Int(strlen(source))
    let user = _piniStrAlloc(length)
    let out = user.assumingMemoryBound(to: CChar.self)
    memcpy(out, source, length + 1)
    _piniStrLen(out).pointee = Int32(length)
    _piniStrGraphemes(out).pointee = _piniStrUtf8IsASCII(out, length) ? Int32(length) : -1
    return out
}

/// 从一段**已有字节**造带头串（计数 1）：只复制、不解释内容。`count` 是字节数，不含 NUL。
/// 字素数按 ASCII 快判填 `count` 或 `-1`（惰性），与 `_piniStrDup` 的指针形态同规。
///  注意  切片 / 切分 / 去空白都走这里，省掉「先造 Swift String 再转回来」的那次中间分配。
private func _piniStrFromBytes(
    _ start: UnsafePointer<CChar>, _ count: Int
) -> UnsafeMutablePointer<CChar> {
    let user = _piniStrAlloc(count)
    let out = user.assumingMemoryBound(to: CChar.self)
    if count > 0 { memcpy(out, start, count) }
    out[count] = 0
    _piniStrLen(out).pointee = Int32(count)
    _piniStrGraphemes(out).pointee = _piniStrUtf8IsASCII(out, count) ? Int32(count) : -1
    return out
}

/// 用头里的长度构造 Swift `String`：省掉 `strlen`，非法字节由 `String(decoding:)` 折成替换符。
private func _piniStrSwiftString(_ p: UnsafePointer<CChar>) -> String {
    let length = Int(_piniStrLen(p).pointee)
    return String(decoding: UnsafeRawBufferPointer(start: p, count: length), as: UTF8.self)
}

/// 造一条 `rc == 0` 的带头串：进程期常量，`retain` / `release` 都空转，永不归还。
/// 用途是把「无头的 C 串」换成「带头的只读串」，让值域里每一条串读头都是安全的。
private func _piniStrConstant(_ text: String) -> UnsafeMutablePointer<CChar> {
    let made = _piniStrDup(text)
    _piniStrRC(made).pointee = 0
    return made
}

/// 释放一条**已知带头**的串：计数递减，归零即归还整块。`rc == 0`（只读段常量）空转。
private func _piniStrReleaseRaw(_ p: UnsafeRawPointer) {
    let rc = _piniStrRC(p)
    guard _piniStrAtomicLoad(rc) > 0 else { return }
    guard _piniAtomicAdd32(rc, -1) == 0 else { return }
    _piniStrDropTable(p)
    pini_fast_free(_piniStrHead(p))
}

/// 拼接后的字素数：两半都已知且边界不可能并簇时直接相加，否则置 -1 交给惰性计算。
///  注意  能跨边界并簇的两条规则都取决于左半末字节：CR × LF（GB3）与 Prepend × Any（GB9b）。
private func _piniStrMergedGraphemes(
    _ lhs: UnsafeRawPointer?, _ lhsLength: Int, _ lhsCount: Int32,
    _ rhs: UnsafeRawPointer?, _ rhsLength: Int, _ rhsCount: Int32
) -> Int32 {
    guard lhsCount >= 0, rhsCount >= 0 else { return -1 }
    guard rhsLength > 0, let rhs else { return lhsCount }
    guard rhs.load(as: UInt8.self) < 0x80 else { return -1 }
    guard lhsLength > 0 else { return rhsCount }
    guard let lhs else { return -1 }
    let tail = lhs.load(fromByteOffset: lhsLength - 1, as: UInt8.self)
    guard tail < 0x80, tail != 0x0D else { return -1 }
    let sum = Int64(lhsCount) + Int64(rhsCount)
    return sum <= Int64(Int32.max) ? Int32(sum) : -1
}

/// 拼接的目标容量：至少 16、至少装下结果、按左半倍增；倍增夹在 i32 头的上限内。
///  注意  不夹会让 `Int32(cap)` 在左半超过 1 GiB 时触发 Swift 前置条件崩溃，而不是 2 GiB 的 panic。
@inline(__always) func _piniStrGrowthCapacity(lhsLength: Int, need: Int) -> Int {
    let doubled = lhsLength <= Int(Int32.max) / 2 ? lhsLength * 2 : Int(Int32.max)
    return min(Int(Int32.max), max(16, max(need, doubled)))
}

/// 拼接内核：两半的长度与字素数由调用方读出；`ownsLhs` 为真时消耗左操作数那份引用。
/// 唯一持有且有容量就地追加，否则按倍增新分配 —— 前者是累加式建串做到摊还 O(1) 的全部机制。
private func _piniStrJoin(
    _ lhs: UnsafeRawPointer?, _ lhsLength: Int, _ lhsGraphemes: Int32,
    _ rhs: UnsafeRawPointer?, _ rhsLength: Int, _ rhsGraphemes: Int32,
    ownsLhs: Bool
) -> UnsafeMutableRawPointer {
    let need = lhsLength + rhsLength
    guard need < Int(Int32.max) else {
        pini_panic("Pini runtime error: string exceeds 2 GiB")
    }
    if ownsLhs, let lhs {
        let rc = _piniStrRefCount(lhs)
        if rc == 1, Int(_piniStrCap(lhs).pointee) >= need {
            let base = UnsafeMutableRawPointer(mutating: lhs)
            // 用 `memmove` 而非 `memcpy`：`s = s + s` 时右操作数就是这块载荷本身，两者重叠。
            if rhsLength > 0, let rhs { memmove(base.advanced(by: lhsLength), rhs, rhsLength) }
            base.advanced(by: need).storeBytes(of: 0, as: CChar.self)
            _piniStrLen(lhs).pointee = Int32(need)
            _piniStrGraphemes(lhs).pointee = _piniStrMergedGraphemes(
                lhs, lhsLength, lhsGraphemes, rhs, rhsLength, rhsGraphemes)
            // 内容变了，索引表里的偏移全部作废 —— 不丢就是拿旧块去切新载荷。
            _piniStrDropTable(lhs)
            return base
        }
    }
    // 新分配按倍增：容量至少两倍左半，保证「每次重分配后能容纳若干次追加」，累加总代价 O(n)。
    let capacity = _piniStrGrowthCapacity(lhsLength: lhsLength, need: need)
    let out = _piniStrAlloc(capacity)
    if lhsLength > 0, let lhs { memcpy(out, lhs, lhsLength) }
    if rhsLength > 0, let rhs { memcpy(out.advanced(by: lhsLength), rhs, rhsLength) }
    out.advanced(by: need).storeBytes(of: 0, as: CChar.self)
    _piniStrLen(out).pointee = Int32(need)
    _piniStrGraphemes(out).pointee = _piniStrMergedGraphemes(
        lhs, lhsLength, lhsGraphemes, rhs, rhsLength, rhsGraphemes)
    if ownsLhs, let lhs { _piniStrReleaseRaw(lhs) }
    return out
}

/// 字符串的**别名点 retain**（与 `pini_handle_retain` 同一条归还规则的不同族）。
/// `rc == 0` 的只读段常量空转 —— 这条替代了旧的全局登记表，锁随之消失。
@_cdecl("pini_str_retain")
public func pini_str_retain(_ p: UnsafeMutablePointer<CChar>?) {
    guard let p else { return }
    let rc = _piniStrRC(p)
    guard _piniStrAtomicLoad(rc) > 0 else { return }
    _ = _piniAtomicAdd32(rc, 1)
}

/// 字符串的**释放**：计数递减，归零则归还内存。只读段常量与已归零指针 ⇒ 无操作。
@_cdecl("pini_str_release")
public func pini_str_release(_ p: UnsafeMutablePointer<CChar>?) {
    guard let p else { return }
    _piniStrReleaseRaw(p)
}

/// 分配一条空串（容量 `byteCount` 字节，不含 NUL），供发射层累积拼接用。
/// 旧契约「载荷由调用方写、不置零」已退役：长度与容量必须经本文件维护，绕过它的写入会让头不可信。
@_cdecl("pini_str_alloc")
public func pini_str_alloc(_ byteCount: Int64) -> UnsafeMutablePointer<CChar> {
    return _piniStrAlloc(Int(max(byteCount, 0))).assumingMemoryBound(to: CChar.self)
}

/// `lhs + rhs`：两边都是带头串，读头的长度而非 `strlen`。`ownsLhs` 为真时消耗左操作数那份引用。
@_cdecl("pini_str_concat")
public func pini_str_concat(
    _ lhs: UnsafeMutablePointer<CChar>?, _ rhs: UnsafeMutablePointer<CChar>?, _ ownsLhs: Int32
) -> UnsafeMutablePointer<CChar> {
    let left = lhs.map { UnsafeRawPointer($0) }
    let right = rhs.map { UnsafeRawPointer($0) }
    let leftLength = left.map { Int(_piniStrLen($0).pointee) } ?? 0
    let rightLength = right.map { Int(_piniStrLen($0).pointee) } ?? 0
    let joined = _piniStrJoin(
        left, leftLength, left.map { _piniStrGraphemes($0).pointee } ?? 0,
        right, rightLength, right.map { _piniStrGraphemes($0).pointee } ?? 0,
        ownsLhs: ownsLhs != 0)
    return joined.assumingMemoryBound(to: CChar.self)
}

/// 追加一条裸 C 串（无头的栈缓冲 / 格式化产物）：长度现算，其余同 `pini_str_concat`。
@_cdecl("pini_str_append_cstr")
public func pini_str_append_cstr(
    _ lhs: UnsafeMutablePointer<CChar>?, _ rhs: UnsafePointer<CChar>?, _ ownsLhs: Int32
) -> UnsafeMutablePointer<CChar> {
    let left = lhs.map { UnsafeRawPointer($0) }
    let leftLength = left.map { Int(_piniStrLen($0).pointee) } ?? 0
    let right = rhs.map { UnsafeRawPointer($0) }
    let rightLength = right.map { Int(strlen($0)) } ?? 0
    let rightGraphemes: Int32 = right.map {
        _piniStrUtf8IsASCII($0, rightLength) ? Int32(rightLength) : -1
    } ?? 0
    let joined = _piniStrJoin(
        left, leftLength, left.map { _piniStrGraphemes($0).pointee } ?? 0,
        right, rightLength, rightGraphemes,
        ownsLhs: ownsLhs != 0)
    return joined.assumingMemoryBound(to: CChar.self)
}

/// 把一条既有 C 串（无头的栈缓冲或外部输入）复制成带头串，计数 = 1。
/// 发射器的 `heapCopyOfStackString` 与 FFI 取回都走这里：复制语义不变，结果可被 `pini_str_release` 回收。
@_cdecl("pini_str_dup")
public func pini_str_dup(_ source: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar> {
    guard let source else { return _piniStrDup("") }
    return _piniStrDup(source)
}

/// 当前引用计数（仅供测试 / 诊断，IR 不发射）：`rc == 0` 读成 0，即不可变常量。
@_cdecl("pini_str_refcount")
public func pini_str_refcount(_ p: UnsafeMutablePointer<CChar>?) -> Int32 {
    guard let p else { return 0 }
    return max(_piniStrRefCount(p), 0)
}

// MARK: - F64 最短往返展示（spec「值展示语义」节）

/// `print(F64)` 的文本展示：委托 `String(Double)`，即最短往返表示（往返恒等、定点/指数切换阈值、
/// 定点恒带小数点、`e±NN` 两位指数由标准库保证）。解释器 stringify 同样走它 ⇒ 两后端同一语义。
/// 返回带头串（计数 1），由持有位置按 `pini_str_release` 归还。
@_cdecl("pini_double_to_string")
public func pini_double_to_string(_ v: Double) -> UnsafeMutablePointer<CChar>? {
    return _piniStrDup(String(v))
}

// MARK: - 编译期浮点字面量：取值与位模式

/// `pini_parse_double(text)`：按 C `strtod` 口径把十进制拼写解析成 double。自举降载据此填
/// `irFloatConst.floatValue`；宿主用 `Double(text)`，两者同为正确舍入，故取值逐位相同。
@_cdecl("pini_parse_double")
public func pini_parse_double(_ text: UnsafePointer<CChar>?) -> Double {
    guard let text else { return 0 }
    return strtod(text, nil)
}

/// `pini_double_bits(value)`：取 IEEE-754 位模式。发射侧对指数写法与零写十六进制常量，
/// 与宿主的 `%016llX` 拼法同形；值不经十进制往返，故不受格式化影响。
@_cdecl("pini_double_bits")
public func pini_double_bits(_ value: Double) -> Int64 {
    return Int64(bitPattern: value.bitPattern)
}

// MARK: - 整文件读取（LLVM 腿）

/// `readFile(path)`：把整个文件读成 NUL 结尾、`malloc` 分配的 UTF-8 C 串；缺失、不可读或
/// 非法 UTF-8 时返回 NULL。放在运行时段是因为 LLI 的 JIT 在读之前无从得知大小；契约同 `strdup`，
/// 调用方负责 free；解码走与解释器同一份 Foundation 逻辑。
@_cdecl("pini_read_file")
public func pini_read_file(_ path: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    // 失败仍返 nil（发射侧把它折成陷阱），而陷阱文案是**不带路径**的通用句：
    // 非字面量实参不能折进常量，一条只覆盖部分调用形态的消息比不覆盖更糟。
    // 带路径的详细诊断留给可接住的那条路 —— 它把诊断当值交给调用者。
    guard case .content(let text) = _piniReadFileCore(path) else { return nil }
    return _piniStrDup(text)
}

// MARK: - 行输入（LLVM 腿）

/// `readLine()`：从标准输入读一行，返回值带计数头（+1），调用方按 `pini_str_release` 归还。
/// 保留行终止符，故空行（`"\n"`）与 EOF（`""`）可区分；`limit` 由编译器按 `IOLimits.maxLineBytes`
/// 传入，数值属语言契约。经运行时段而非 `fgets`，是为抹平 `stdin` 与 `__stdinp` 的平台拼写差异。
@_cdecl("pini_stdin_read_line")
public func pini_stdin_read_line(_ limit: Int32) -> UnsafeMutablePointer<CChar> {
    let line = readLine(strippingNewline: false) ?? ""
    let cap = max(0, Int(limit))
    let bytes = line.utf8
    guard bytes.count > cap else { return _piniStrDup(line) }
    return _piniStrDup(String(decoding: bytes.prefix(cap), as: UTF8.self))
}

// MARK: - 标准流字节入口（语言服务）

/// 标准流读取状态：待取字节、输入结束标记与交回缓冲都在锁内读写。
/// 与内建 `readLine` 分属两条入口：那条走逐行文本读，这条走系统字节读，互不混用。
private let _piniStreamLock = NSLock()
nonisolated(unsafe) private var _piniStreamPending: [UInt8] = []
nonisolated(unsafe) private var _piniStreamEOF = false
nonisolated(unsafe) private var _piniStreamOut: UnsafeMutablePointer<CChar>? = nil
nonisolated(unsafe) private var _piniStreamOutCapacity = 0

/// 单帧正文上限：超过即拒绝，防止畸形头部诱发的无界分配。
private let _piniStreamMaxBody = 16 * 1024 * 1024

/// 等标准输入可读：返回真表示有数据或对端已关闭，返回假表示等待超时。
private func _piniStreamWait(_ timeoutMs: Int32) -> Bool {
    var descriptor = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
    let limit = timeoutMs < 0 ? -1 : timeoutMs
    while true {
        let ready = poll(&descriptor, 1, limit)
        if ready > 0 { return true }
        if ready == 0 { return false }
        if errno == EINTR { continue }
        return false
    }
}

/// 读一块原始字节追加进待取缓冲：返回正数读到的字节数，零表示输入结束，负表示读失败。
private func _piniStreamReadChunk() -> Int32 {
    var scratch = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = scratch.withUnsafeMutableBytes { buffer in
            read(0, buffer.baseAddress, buffer.count)
        }
        if count > 0 {
            _piniStreamPending.append(contentsOf: scratch[0..<count])
            return Int32(count)
        }
        if count == 0 {
            _piniStreamEOF = true
            return 0
        }
        if errno == EINTR { continue }
        _piniStreamEOF = true
        return -1
    }
}

/// 把交回的字节放进稳定缓冲并补 NUL；指针有效到下一次标准流读取调用为止。
private func _piniStreamPush(_ bytes: [UInt8]) -> UnsafeMutablePointer<CChar>? {
    let needed = bytes.count + 1
    if _piniStreamOutCapacity < needed {
        if let old = _piniStreamOut { old.deallocate() }
        let capacity = max(needed, 4096)
        _piniStreamOut = UnsafeMutablePointer<CChar>.allocate(capacity: capacity)
        _piniStreamOutCapacity = capacity
    }
    guard let out = _piniStreamOut else { return nil }
    for index in 0..<bytes.count {
        out[index] = CChar(bitPattern: bytes[index])
    }
    out[bytes.count] = 0
    return out
}

/// `stdinReadLine(limit, timeoutMs)` 的运行时段入口：取一行含换行符的字节。
/// 空串表示超时或输入结束，由 `pini_stdin_eof` 分辨；超长无换行时交回已收字节供调用方判头错。
@_cdecl("pini_stdin_read_line_wait")
public func pini_stdin_read_line_wait(_ limit: Int32, _ timeoutMs: Int32) -> UnsafeMutablePointer<CChar>? {
    let cap = max(1, Int(limit))
    _piniStreamLock.lock()
    defer { _piniStreamLock.unlock() }
    while true {
        if let newline = _piniStreamPending.firstIndex(of: 10) {
            let line = Array(_piniStreamPending.prefix(min(newline + 1, cap)))
            _piniStreamPending.removeFirst(newline + 1)
            return _piniStreamPush(line)
        }
        if _piniStreamPending.count >= cap {
            let line = Array(_piniStreamPending.prefix(cap))
            _piniStreamPending.removeFirst(cap)
            return _piniStreamPush(line)
        }
        if _piniStreamEOF {
            let line = Array(_piniStreamPending)
            _piniStreamPending.removeAll()
            return _piniStreamPush(line)
        }
        if timeoutMs >= 0 && !_piniStreamWait(timeoutMs) {
            return _piniStreamPush([])
        }
        _ = _piniStreamReadChunk()
    }
}

/// `stdinReadBytes(count, timeoutMs)` 的运行时段入口：取满 count 字节交回。
/// 不足 count 即超时或输入结束，返回空指针；已收字节留在缓冲，同参重试可续取。
@_cdecl("pini_stdin_read_bytes_wait")
public func pini_stdin_read_bytes_wait(_ count: Int32, _ timeoutMs: Int32) -> UnsafeMutablePointer<CChar>? {
    guard count > 0, Int(count) <= _piniStreamMaxBody else { return nil }
    let want = Int(count)
    _piniStreamLock.lock()
    defer { _piniStreamLock.unlock() }
    while _piniStreamPending.count < want {
        if _piniStreamEOF { return nil }
        if timeoutMs >= 0 && !_piniStreamWait(timeoutMs) { return nil }
        _ = _piniStreamReadChunk()
    }
    let body = Array(_piniStreamPending.prefix(want))
    _piniStreamPending.removeFirst(want)
    return _piniStreamPush(body)
}

/// 输入是否已结束：读到零字节且缓冲已取空才答一，超时答零。
@_cdecl("pini_stdin_eof")
public func pini_stdin_eof() -> Int32 {
    _piniStreamLock.lock()
    defer { _piniStreamLock.unlock() }
    return _piniStreamEOF && _piniStreamPending.isEmpty ? 1 : 0
}

/// `stdoutWrite(text)` 的运行时段入口：把整串 UTF-8 字节写入标准输出，成功答零。
/// 与 `print` 共用同一把打印锁保段完整；不追加换行、不做转义，供协议帧原样写出。
@_cdecl("pini_stdout_write")
public func pini_stdout_write(_ text: UnsafePointer<CChar>?) -> Int32 {
    guard let text else { return -1 }
    let length = Int(strlen(text))
    guard length > 0 else { return 0 }
    _piniPrintLock.lock()
    defer { _piniPrintLock.unlock() }
    var offset = 0
    while offset < length {
        let count = write(1, text + offset, length - offset)
        if count < 0 {
            if errno == EINTR { continue }
            return -1
        }
        if count == 0 { return -1 }
        offset += count
    }
    return 0
}

// MARK: - FFI：Pini String → C 串

/// 把 Swift String 落成 NUL 结尾、`malloc` 分配的 UTF-8 C 串：调用方负责 free，与解释器的
/// `toCString` 桥同契约。不能返回 `_piniStrAlloc` 块的内部指针 —— libc 的 `free` 拒绝非基址。
@_cdecl("pini_cstr")
public func pini_cstr(_ s: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return nil }
    let length = Int(_piniStrLen(s).pointee)
    guard let raw = malloc(length + 1) else { return nil }
    memcpy(raw, s, length + 1)
    return raw.assumingMemoryBound(to: CChar.self)
}

/// 取回：外部 C 串复制成计数串（调用方持有 +1，返回后按 `pini_str_release` 归还）。
/// 空指针与 `pini_str_dup` 同一约定 —— 读成空串，不让 NUL 读取落到空地址上。
@_cdecl("pini_str_from_cstr")
public func pini_str_from_cstr(_ source: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar> {
    return pini_str_dup(source)
}

// MARK: - 字符串句柄（C 侧可持有的串）
// 句柄 = 一份自有拷贝 + 一个计数。C 侧只拿不透明指针：字节与长度各一个入口，计数靠 retain / release
// 成对加减，归零时释放拷贝。Pini 侧不参与计数 —— IR 的 `stringHandle` 归 inert，谁创建谁交给 C。

/// 句柄箱。`storage` 是 NUL 结尾的字节缓冲，`length` 不含 NUL：字节视图按长度读，不以 NUL 定界。
private final class _PiniStringHandle {
    let storage: UnsafeMutablePointer<CChar>
    let length: Int

    init(_ source: UnsafePointer<CChar>?) {
        guard let source else {
            let empty = UnsafeMutablePointer<CChar>.allocate(capacity: 1)
            empty[0] = 0
            storage = empty
            length = 0
            return
        }
        let count = Int(strlen(source))
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: count + 1)
        memcpy(buffer, source, count + 1)
        storage = buffer
        length = count
    }

    deinit { storage.deallocate() }
}

/// 创建：复制一条 C 串，计数 = 1。空指针按空串处理（与 `pini_str_dup` 同一约定）。
@_cdecl("pini_str_handle_new")
public func pini_str_handle_new(_ source: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    return Unmanaged.passRetained(_PiniStringHandle(source)).toOpaque()
}

/// 字节视图（UTF-8，不以 NUL 为界读；字节数见 `pini_str_handle_len`）。句柄释放后即失效。
@_cdecl("pini_str_handle_bytes")
public func pini_str_handle_bytes(_ handle: UnsafeRawPointer?) -> UnsafePointer<UInt8>? {
    guard let handle else { return nil }
    let box = Unmanaged<_PiniStringHandle>.fromOpaque(handle).takeUnretainedValue()
    return UnsafeRawPointer(box.storage).assumingMemoryBound(to: UInt8.self)
}

/// 字节数（不是字素数）。空句柄读成 0。
@_cdecl("pini_str_handle_len")
public func pini_str_handle_len(_ handle: UnsafeRawPointer?) -> Int64 {
    guard let handle else { return 0 }
    return Int64(Unmanaged<_PiniStringHandle>.fromOpaque(handle).takeUnretainedValue().length)
}

/// 保留一份：计数 +1，返回同一个指针，便于链式写法。空句柄原样返回。
@_cdecl("pini_str_handle_retain")
public func pini_str_handle_retain(_ handle: UnsafeRawPointer?) -> UnsafeMutableRawPointer? {
    guard let handle else { return nil }
    return Unmanaged<_PiniStringHandle>.fromOpaque(handle).retain().toOpaque()
}

/// 释放一份：计数归零时释放拷贝。空句柄是无操作。
@_cdecl("pini_str_handle_release")
public func pini_str_handle_release(_ handle: UnsafeRawPointer?) {
    guard let handle else { return }
    Unmanaged<_PiniStringHandle>.fromOpaque(handle).release()
}

// MARK: - 字符内建与宿主环境查询内建的 LLVM 侧运行时段
// 这组名字在解释器侧已有实现、降载侧也已降成 `call` 节点，缺的只有 LLVM 侧符号：缺则 emit 照常产出
// `call`，直到 clang 才以 `use of undefined value` 拒绝。语义一律镜像解释器， 行不通  不另造第二套解释。

/// 把一组 Swift 字符串装成语言层 `Array<String>`：连续缓冲里每槽 8 字节 C 串指针。
private func _piniStringArray(_ items: [String]) -> UnsafeMutableRawPointer {
    var handle = pini_array_create(Int32(items.count))
    for (index, item) in items.enumerated() {
        var pointer: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(_piniStrDup(item))
        handle = withUnsafeBytes(of: &pointer) { raw in
            pini_array_set_unsafe(
                handle, Int32(index), raw.baseAddress!, Int32(MemoryLayout<UnsafeMutableRawPointer?>.size),
                _PiniTag.str.rawValue) ?? handle
        }
    }
    return handle
}

// MARK: - Char：八字节按值

/// `Char` 的机器表示。最高位为 1 ⇒ 低 55 位是指向**带头串载荷**的指针、bit 56..62 是字节数；
/// 为 0 ⇒ 长度在 bit 56..58、字节在 bit 0..55。七字节以内内联：ASCII 一、CJK 三、emoji 四都在内。
///  注意  更长的在打包时就复制到堆上，长度格写 127 表示真长在头里 —— 字节数因此没有上限。
@inline(__always) private func _piniCharIsPointer(_ value: Int64) -> Bool {
    UInt64(bitPattern: value) & 0x8000_0000_0000_0000 != 0
}

@inline(__always) private func _piniCharLength(_ value: Int64) -> Int {
    let field = Int((UInt64(bitPattern: value) >> 56) & 0x7F)
    guard field == 127, _piniCharIsPointer(value) else { return field }
    return Int(_piniStrLen(UnsafeRawPointer(_piniCharPointer(value))).pointee)
}

///  注意  地址只保留 48 位（bit 0..47）：当前两个目标的用户态指针满足；
///  Linux arm64 开 52 位虚拟地址时会截断，届时要换掉这套 tag。
@inline(__always) private func _piniCharPointer(_ value: Int64) -> UnsafePointer<CChar> {
    UnsafePointer<CChar>(bitPattern: Int(UInt64(bitPattern: value) & 0x00FF_FFFF_FFFF_FFFF))!
}

/// 造一块承载一个长字素的带头串：计数 1、长度按字节写、字素数恒为 1。
///  注意  块与普通串同构（`pini_char_to_heap_string` 的产物也是这一形），故它的份额由串的计数规则管。
private func _piniCharBlock(
    _ bytes: UnsafePointer<CChar>, _ count: Int
) -> UnsafeMutablePointer<CChar> {
    let user = _piniStrAlloc(count)
    let out = user.assumingMemoryBound(to: CChar.self)
    if count > 0 { memcpy(out, bytes, count) }
    out[count] = 0
    _piniStrLen(out).pointee = Int32(count)
    _piniStrGraphemes(out).pointee = 1
    return out
}

/// 打包一个字节序列成 `Char`。七字节以内内联；更长的复制成一块计数为 1 的带头串。
///  注意  复制这一步实现「值即自持」：`Char` 离开产生它的表达式后，源串随时可以归还；
/// 长度格写 `127` 表示真长在头里 —— 与内联形态的七字节上限分开，任意长的字素簇都装得下。
private func _piniCharPack(_ bytes: UnsafePointer<CChar>, _ count: Int) -> Int64 {
    if count >= 1, count <= 7 {
        var packed: UInt64 = 0
        for index in 0..<count {
            packed |= UInt64(UInt8(bitPattern: bytes[index])) << (8 * index)
        }
        return Int64(bitPattern: packed | (UInt64(count) << 56))
    }
    let made = _piniCharBlock(bytes, Swift.max(count, 0))
    let address = UInt64(UInt(bitPattern: UnsafeRawPointer(made)))
    let field = UInt64(Swift.min(count, 127))
    return Int64(bitPattern: address | (field << 56) | 0x8000_0000_0000_0000)
}

/// 把 `Char` 的字节复制到调用方缓冲，返回字节数（不含 NUL）。
///  注意  缓冲须容得下真长（`_piniCharLength`）：内联形态最多七字节，指针形态可到任意长。
@discardableResult
private func _piniCharCopyTo(_ value: Int64, _ buffer: UnsafeMutablePointer<CChar>) -> Int {
    let count = _piniCharLength(value)
    if _piniCharIsPointer(value) {
        if count > 0 { memcpy(buffer, _piniCharPointer(value), count) }
        return count
    }
    let packed = UInt64(bitPattern: value)
    for index in 0..<count {
        buffer[index] = CChar(bitPattern: UInt8((packed >> (8 * index)) & 0xFF))
    }
    return count
}

/// `Char` 落成**带头串**（计数 1）：消费点按串的规矩归还。
///  注意  不能返回到栈缓冲 —— `pini_str_concat` 与 `pini_str_release` 都要读载荷前的头，
/// 栈上那块没有头，读到的会是相邻变量。
@_cdecl("pini_char_to_heap_string")
public func pini_char_to_heap_string(_ value: Int64) -> UnsafeMutablePointer<CChar> {
    if _piniCharIsPointer(value) {
        return _piniStrFromBytes(_piniCharPointer(value), _piniCharLength(value))
    }
    return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 8) { buffer in
        let count = _piniCharCopyTo(value, buffer.baseAddress!)
        return _piniStrFromBytes(buffer.baseAddress!, count)
    }
}

/// `Char` 的保留：只有指针形态进堆，内联形态是纯值 ⇒ 原样返回。
///  注意  指针形态指向一条带头串（与 `pini_char_to_heap_string` 的产物同构），故计数就是那条串的计数。
@_cdecl("pini_char_retain")
public func pini_char_retain(_ value: Int64) -> Int64 {
    guard _piniCharIsPointer(value) else { return value }
    pini_str_retain(UnsafeMutablePointer(mutating: _piniCharPointer(value)))
    return value
}

/// `Char` 的归还：内联形态零动作；指针形态减那份串的计数，归零即归还整块。
@_cdecl("pini_char_release")
public func pini_char_release(_ value: Int64) {
    guard _piniCharIsPointer(value) else { return }
    pini_str_release(UnsafeMutablePointer(mutating: _piniCharPointer(value)))
}

/// 两个 `Char` 判等：内联值先比整字，只有一侧是指针形态时才落回字节比较。
@_cdecl("pini_char_equal")
public func pini_char_equal(_ lhs: Int64, _ rhs: Int64) -> Int32 {
    if lhs == rhs { return 1 }
    let count = _piniCharLength(lhs)
    guard count == _piniCharLength(rhs), count > 0 else { return 0 }
    let leftIsPointer = _piniCharIsPointer(lhs)
    let rightIsPointer = _piniCharIsPointer(rhs)
    if !leftIsPointer, !rightIsPointer { return 0 }
    if leftIsPointer, rightIsPointer {
        return memcmp(_piniCharPointer(lhs), _piniCharPointer(rhs), count) == 0 ? 1 : 0
    }
    return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Swift.max(count, 8)) { buffer in
        let base = buffer.baseAddress!
        if rightIsPointer {
            _piniCharCopyTo(lhs, base)
            return memcmp(base, _piniCharPointer(rhs), count) == 0 ? 1 : 0
        }
        _piniCharCopyTo(rhs, base)
        return memcmp(_piniCharPointer(lhs), base, count) == 0 ? 1 : 0
    }
}

/// `Char` 与 `String` 判等：长度先比，再比字节。判据与 `pini_string_contains` 同一条。
@_cdecl("pini_char_equal_string")
public func pini_char_equal_string(_ value: Int64, _ text: UnsafePointer<CChar>?) -> Int32 {
    guard let text else { return 0 }
    let count = _piniCharLength(value)
    guard count == Int(_piniStrLen(text).pointee), count > 0 else { return 0 }
    if _piniCharIsPointer(value) {
        return memcmp(_piniCharPointer(value), text, count) == 0 ? 1 : 0
    }
    return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Swift.max(count, 8)) { buffer in
        _piniCharCopyTo(value, buffer.baseAddress!)
        return memcmp(buffer.baseAddress!, text, count) == 0 ? 1 : 0
    }
}

/// `chars(String) -> Array<Char>` —— 按**字素簇**切分。元素是八字节按值槽（不计数、不释放）。
///  注意  元素在取出时已复制到堆上，故结果不依赖源串的寿命；七字节以内直接内联，零分配。
@_cdecl("pini_chars")
public func pini_chars(_ s: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer {
    guard let s else { return pini_array_create(0) }
    let text = _piniStrSwiftString(s)
    var handle = pini_array_create(Int32(text.count))
    var index: Int32 = 0
    var cursor = text.startIndex
    while cursor < text.endIndex {
        let next = text.index(after: cursor)
        let lo = text.utf8.distance(from: text.utf8.startIndex, to: cursor)
        let hi = text.utf8.distance(from: text.utf8.startIndex, to: next)
        let start = UnsafeRawPointer(s).advanced(by: lo).assumingMemoryBound(to: CChar.self)
        var word = _piniCharPack(start, hi - lo)
        // `Char` 元素按 tag 7 落槽，与发射层 `arrayElementABI` 的 Char 口径一致。
        handle = pini_array_set_unsafe(handle, index, &word, 8, 7) ?? handle
        index += 1
        cursor = next
    }
    return handle
}

/// `tempUtf8Bytes(String) -> Array<U8>` —— UTF-8 字节副本；元素宽度 1、tag 0（纯标量）。
/// 临时桥：字节文本模型直接持有缓冲区后，这个名字随之移除。
@_cdecl("pini_temp_utf8_bytes")
public func pini_temp_utf8_bytes(_ s: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer {
    guard let s else { return pini_array_create(0) }
    let length = Int(_piniStrLen(s).pointee)
    let box = _PiniArrayBox(count: length)
    if length > 0 {
        let storage = box.storage
        storage.stride = 1
        storage.tag = _PiniTag.i32.rawValue
        guard let raw = pini_fast_alloc(UInt64(length)) else {
            pini_panic("Pini runtime error: utf8 byte buffer allocation failed")
        }
        memcpy(raw, s, length)
        storage.buffer = raw
        storage.markFirstInitialized(length)
    }
    return _piniRegister(box)
}

/// `tempByteToInt(U8) -> I32` —— 零扩展取 0..255；临时数值桥的一半。
@_cdecl("pini_temp_byte_to_int")
public func pini_temp_byte_to_int(_ b: Int8) -> Int32 {
    return Int32(UInt8(bitPattern: b))
}

/// `tempIntToByte(I32) -> U8` —— 取低 8 位，负值按补码截断；临时数值桥的另一半。
@_cdecl("pini_temp_int_to_byte")
public func pini_temp_int_to_byte(_ value: Int32) -> Int8 {
    return Int8(truncatingIfNeeded: value)
}

/// `chr(I32) -> Char` —— 码点到单字符。越界（负数 / 超上界 / 代理区）**panic**，不回哨兵值，
/// 与解释器 `builtinChr` 同口径。单标量最多四字节，故必定内联。
@_cdecl("pini_chr")
public func pini_chr(_ code: Int32) -> Int64 {
    guard code >= 0, let scalar = Unicode.Scalar(UInt32(code)) else {
        pini_panic("Pini runtime error: chr 的参数超出 Unicode 标量范围（\(code)）")
    }
    var piece = String(Character(scalar))
    var word: Int64 = 0
    piece.withUTF8 { buffer in
        guard let base = buffer.baseAddress else { return }
        base.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
            word = _piniCharPack($0, buffer.count)
        }
    }
    return word
}

/// `ord(Char) -> I32` —— **首个 Unicode 标量**的值；空字素回 -1（同解释器）。
@_cdecl("pini_ord")
public func pini_ord(_ c: Int64) -> Int32 {
    return withUnsafeTemporaryAllocation(
        of: CChar.self, capacity: Swift.max(_piniCharLength(c), 8)
    ) { buffer in
        let count = _piniCharCopyTo(c, buffer.baseAddress!)
        guard count > 0 else { return -1 }
        let text = String(
            decoding: UnsafeRawBufferPointer(start: buffer.baseAddress!, count: count), as: UTF8.self)
        guard let first = text.unicodeScalars.first else { return -1 }
        return Int32(first.value)
    }
}

/// `is_letter(Char) -> Bool` —— 首字符的 Unicode 字母属性（同解释器 `first.isLetter`）。
///  行不通  返回值是 `i32` 而非 C 的 `_Bool`：后者在 C ABI 里是零扩展的 i8，而语言的 Bool 是 i1。
@_cdecl("pini_is_letter")
public func pini_is_letter(_ c: Int64) -> Int32 {
    return withUnsafeTemporaryAllocation(
        of: CChar.self, capacity: Swift.max(_piniCharLength(c), 8)
    ) { buffer in
        let count = _piniCharCopyTo(c, buffer.baseAddress!)
        guard count > 0 else { return 0 }
        let text = String(
            decoding: UnsafeRawBufferPointer(start: buffer.baseAddress!, count: count), as: UTF8.self)
        return text.first?.isLetter == true ? 1 : 0
    }
}

/// `is_number(Char) -> Bool` —— 同解释器 `first.isNumber`。
@_cdecl("pini_is_number")
public func pini_is_number(_ c: Int64) -> Int32 {
    return withUnsafeTemporaryAllocation(
        of: CChar.self, capacity: Swift.max(_piniCharLength(c), 8)
    ) { buffer in
        let count = _piniCharCopyTo(c, buffer.baseAddress!)
        guard count > 0 else { return 0 }
        let text = String(
            decoding: UnsafeRawBufferPointer(start: buffer.baseAddress!, count: count), as: UTF8.self)
        return text.first?.isNumber == true ? 1 : 0
    }
}

/// `argv() -> Array<String>` —— 进程参数里去掉可执行文件自己之后的裸参数数组。
/// 两边对称的判据是「第一个元素是层名」：解释器的 `argv` 是脚本路径之后的裸参数，而原生二进制
/// 没有脚本路径 ⇒ 同样去掉第一个；自举 `main.pini` 的分派依赖这一条。
@_cdecl("pini_argv")
public func pini_argv() -> UnsafeMutableRawPointer {
    return _piniStringArray(Array(CommandLine.arguments.dropFirst()))
}

/// `listDir(String) -> Array<String>` —— 目录条目名（不含目录部分）+ UTF-8 字节序升序，与解释器
/// `IRExecutor` 的 `listDir` 同义（排序要紧：文件系统返回顺序不稳定，不排序则顺序相关判据会假绿）。
/// 路径按 `pini_read_file` 的口径解析；列不全时 panic， 行不通  不返回半个目录。
@_cdecl("pini_list_dir")
public func pini_list_dir(_ path: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer {
    guard let path else { pini_panic("Pini runtime error: listDir: 路径为空") }
    let dirPath = _piniResolveIOPath(String(cString: path))
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dirPath, isDirectory: &isDirectory),
        isDirectory.boolValue
    else {
        pini_panic("Pini runtime error: listDir: 不是目录或不存在 \(dirPath)")
    }
    let entries: [String]
    do {
        entries = try FileManager.default.contentsOfDirectory(atPath: dirPath)
    } catch {
        pini_panic("Pini runtime error: listDir: 无法列出目录 \(dirPath): \(error.localizedDescription)")
    }
    let ordered = entries.sorted {
        Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8))
    }
    return _piniStringArray(ordered)
}

/// `exists(String) -> Bool` —— 路径存在（文件或目录皆可）； 行不通  不 panic。
/// 与 `listDir` / `readFile` 的操作类语义相反：路径不存在是**正常答案**。
///  注意  父目录不可读时底层查询同样答「不存在」，本符号不区分这两者。
@_cdecl("pini_exists")
public func pini_exists(_ path: UnsafePointer<CChar>?) -> Int32 {
    guard let path else { return 0 }
    return FileManager.default.fileExists(atPath: _piniResolveIOPath(String(cString: path))) ? 1 : 0
}

/// `isDir(String) -> Bool` —— 存在**且**是目录；「不存在」与「是文件」同答 false。
/// 返 `i32` 而非 C 的 `_Bool`：后者在 C ABI 里是零扩展 i8，与本层 Bool 的 i1 对不上。
@_cdecl("pini_is_dir")
public func pini_is_dir(_ path: UnsafePointer<CChar>?) -> Int32 {
    guard let path else { return 0 }
    var isDirectory: ObjCBool = false
    let present = FileManager.default.fileExists(
        atPath: _piniResolveIOPath(String(cString: path)), isDirectory: &isDirectory)
    return present && isDirectory.boolValue ? 1 : 0
}

/// `ensureDir(String)` —— 幂等建目录，中间层一并创建。没有返回值：建不出来即陷阱，
/// 调用方没有「可以继续」的分支可走，故不返布尔。
@_cdecl("pini_ensure_dir")
public func pini_ensure_dir(_ path: UnsafePointer<CChar>?) {
    guard let path else {
        pini_panic("Pini runtime error: ensureDir: 路径为空")
        return
    }
    let target = _piniResolveIOPath(String(cString: path))
    do {
        try FileManager.default.createDirectory(
            atPath: target, withIntermediateDirectories: true)
    } catch {
        pini_panic("Pini runtime error: IO 错误: 无法创建目录 \(target): \(error.localizedDescription)")
    }
}

// MARK: - IO 内核（陷阱版与可接住版共用）

/// 写 / 追加的共用内核：结局只有「成了」与「没成」，没成的那条带诊断文案。
/// 陷阱版与 `try*` 版是同一操作的两种失败形态（一个当终止理由、一个当值），各写一套就会在写入方式、
/// 路径解析与文案上分叉，而分叉的两侧在成功路径上都看起来对，只有失败时才露馅。
private enum _PiniIOWriteOutcome {
    case done
    case failure(String)
}

/// 读的共用内核。与写内核分开是因为**成功带载荷** —— 把两者塞进一个枚举会让写侧
/// 多出一个永不出现的 `content` case，而那种 case 迟早会被人当成「写也能返回内容」。
private enum _PiniIOReadOutcome {
    case content(String)
    case failure(String)
}

private func _piniWriteFileCore(
    _ path: UnsafePointer<CChar>?, _ content: UnsafePointer<CChar>?
) -> _PiniIOWriteOutcome {
    guard let path else { return .failure("writeFile: 路径为空") }
    let target = _piniResolveIOPath(String(cString: path))
    let text = content.map { String(cString: $0) } ?? ""
    do {
        try text.write(toFile: target, atomically: false, encoding: .utf8)
        return .done
    } catch {
        return .failure(
            "IO 错误: 无法写入文件 \(target): \(error.localizedDescription)")
    }
}

private func _piniAppendFileCore(
    _ path: UnsafePointer<CChar>?, _ content: UnsafePointer<CChar>?
) -> _PiniIOWriteOutcome {
    guard let path else { return .failure("appendFile: 路径为空") }
    let target = _piniResolveIOPath(String(cString: path))
    let text = content.map { String(cString: $0) } ?? ""
    guard let handle = fopen(target, "a") else {
        return .failure(
            "IO 错误: 无法打开文件以追加 \(target): \(String(cString: strerror(errno)))"
        )
    }
    defer { fclose(handle) }
    let bytes = Array(text.utf8)
    if !bytes.isEmpty {
        let written = bytes.withUnsafeBufferPointer {
            fwrite($0.baseAddress, 1, bytes.count, handle)
        }
        if written != bytes.count {
            return .failure(
                "IO 错误: 无法追加到文件 \(target): \(String(cString: strerror(errno)))"
            )
        }
    }
    return .done
}

private func _piniReadFileCore(_ path: UnsafePointer<CChar>?) -> _PiniIOReadOutcome {
    guard let path else { return .failure("readFile: 路径为空") }
    let target = _piniResolveIOPath(String(cString: path))
    do {
        return .content(try String(contentsOfFile: target, encoding: .utf8))
    } catch {
        return .failure("IO 错误: 无法读取文件 \(target): \(error.localizedDescription)")
    }
}

/// `writeFile(path, content)` —— 整份内容写入 `path`，就地截断（ 行不通  非原子替换）、跟随符号链接。
/// 写入用与解释器写分支**同一个** Foundation 调用 ⇒ 两侧是同一份实现，失败原因串也相同。
/// 不返回值：写失败即 `pini_panic`，成功没有可回传的结果。
@_cdecl("pini_write_file")
public func pini_write_file(_ path: UnsafePointer<CChar>?, _ content: UnsafePointer<CChar>?) {
    if case .failure(let message) = _piniWriteFileCore(path, content) {
        pini_panic("Pini runtime error: " + message)
    }
}

/// `renameFile(path, newPath)` —— 同一文件系统内原子改名：目标已存在则被替换，可跨目录；失败即陷阱。
/// 临时文件与目标放同目录是调用方责任 —— 跨卷改名在 POSIX 下会以 EXDEV 失败而回来。
@_cdecl("pini_rename_file")
public func pini_rename_file(_ path: UnsafePointer<CChar>?, _ newPath: UnsafePointer<CChar>?) {
    guard let path else {
        pini_panic("Pini runtime error: renameFile: 路径为空")
        return
    }
    guard let newPath else {
        pini_panic("Pini runtime error: renameFile: 新路径为空")
        return
    }
    let source = _piniResolveIOPath(String(cString: path))
    let target = _piniResolveIOPath(String(cString: newPath))
    let result: Int32
    #if canImport(Darwin)
    result = Darwin.rename(source, target)
    #else
    result = Glibc.rename(source, target)
    #endif
    if result != 0 {
        pini_panic(
            "Pini runtime error: IO 错误: 无法重命名文件 \(source) -> \(target): \(String(cString: strerror(errno)))")
    }
}

/// `appendFile(path, content)` —— 追加到目标末尾；目标不存在则创建（POSIX `"a"`）。
/// 与 `pini_write_file` 共用同一段打开/写入形状（解释器侧的 `.fileAppend` 臂逐句同构），否则第一次改动
/// 就会分叉。 行不通  本函数不截断，`pini_write_file` 也永不追加。
@_cdecl("pini_append_file")
public func pini_append_file(_ path: UnsafePointer<CChar>?, _ content: UnsafePointer<CChar>?) {
    if case .failure(let message) = _piniAppendFileCore(path, content) {
        pini_panic("Pini runtime error: " + message)
    }
}

// MARK: - 可接住的 IO（`try*` 三兄弟）

/// 与上面三个陷阱版并存：同一个操作、两种失败形态，选哪个是源码写的名字。载荷：读是内容，写与追加是
/// 空元组。 注意  ABI 不对称是刻意的：读的成功值占住返回值，错误只能走 out 参数；写与追加没有成功值，
/// 错误就是返回值（`0` = 成功）。两边都不引线程局部「上次错误」——嵌套调用下会互相覆盖。

/// `tryReadFile(path)` —— 读全文；失败写错误对象字到 `outErr` 并返回 null。
@_cdecl("pini_try_read_file")
public func pini_try_read_file(
    _ path: UnsafePointer<CChar>?, _ outErr: UnsafeMutablePointer<Int64>?
) -> UnsafeMutablePointer<CChar>? {
    switch _piniReadFileCore(path) {
    case .content(let text):
        outErr?.pointee = 0
        return _piniStrDup(text)
    case .failure(let message):
        outErr?.pointee = _piniErrorWord(message, isCancel: false)
        return nil
    }
}

/// `tryWriteFile(path, content)` —— 就地截断写；返回 `0` 或错误对象字。
@_cdecl("pini_try_write_file")
public func pini_try_write_file(
    _ path: UnsafePointer<CChar>?, _ content: UnsafePointer<CChar>?
) -> Int64 {
    switch _piniWriteFileCore(path, content) {
    case .done: return 0
    case .failure(let message): return _piniErrorWord(message, isCancel: false)
    }
}

/// `tryAppendFile(path, content)` —— 追加写；返回 `0` 或错误对象字。
@_cdecl("pini_try_append_file")
public func pini_try_append_file(
    _ path: UnsafePointer<CChar>?, _ content: UnsafePointer<CChar>?
) -> Int64 {
    switch _piniAppendFileCore(path, content) {
    case .done: return 0
    case .failure(let message): return _piniErrorWord(message, isCancel: false)
    }
}

/// 程序基准（`moduleRoot` 的答案来源）；`nil` = 未注入，取值回落到进程 CWD。
/// 写入点只有进程入口的第一句，读取可能来自任务族线程 ⇒ 读写两侧都由 `_piniProgramBaseLock` 配对。
nonisolated(unsafe) private var _piniProgramBase: UnsafeMutablePointer<CChar>? = nil
private let _piniProgramBaseLock = NSLock()

/// 程序基准的当前值；`nil` = 未注入。
private func _piniProgramBaseSnapshot() -> String? {
    _piniProgramBaseLock.lock()
    defer { _piniProgramBaseLock.unlock() }
    return _piniProgramBase.map { String(cString: $0) }
}

/// IO 路径的统一解析：`/`、`./`、`../` 开头的路径原样返回，其余拼接程序基准；未注入基准时原样返回
/// ⇒ 相对路径落到进程 CWD。与解释器的 `RuntimeOps.resolveIOPath` 必须同解，故各存一份。
///  注意  `./` / `../` 这一支是豁免：自举仓的相对路径全带 `./`，靠本支在两种基准语义下都落到 CWD。
private func _piniResolveIOPath(_ path: String) -> String {
    if path.hasPrefix("/") { return path }
    if path.hasPrefix("./") || path.hasPrefix("../") { return path }
    guard let base = _piniProgramBaseSnapshot() else { return path }
    return base + "/" + path
}

/// 注入程序基准（绝对路径），入口函数体最前调用一次。
/// 入参可以是常量串：本函数 `strdup` 一份自持，调用方不必保留。`nil` 清除注入态。
@_cdecl("pini_set_program_base")
public func pini_set_program_base(_ base: UnsafePointer<CChar>?) {
    var copy: UnsafeMutablePointer<CChar>? = nil
    if let base { copy = strdup(base) }
    _piniProgramBaseLock.lock()
    _piniProgramBase = copy
    _piniProgramBaseLock.unlock()
}

/// `moduleRoot() -> String` —— 程序基准的绝对路径；未注入时答**进程 CWD**。
/// 取值式与解释器同一条（`programBase ?? 当前工作目录`）⇒ 两通道同一串。
/// 分配契约同 `pini_cstr`：`strdup`、**调用方释放**。
@_cdecl("pini_module_root")
public func pini_module_root() -> UnsafeMutablePointer<CChar>? {
    _piniProgramBaseLock.lock()
    let base = _piniProgramBase.map { String(cString: $0) }
    _piniProgramBaseLock.unlock()
    return _piniStrDup(base ?? FileManager.default.currentDirectoryPath)
}

/// `pini_exe_dir` —— 可执行文件所在目录的绝对路径，工具链按它定位随行的标准库与运行时库。
/// 与进程工作目录、程序基准都无关；软链先解到实体文件，随行资源才落在真实安装处。
/// 返回值是**借用**指针、活到进程结束，调用方不释放；取不到答空串。
@_cdecl("pini_exe_dir")
public func pini_exe_dir() -> UnsafeMutablePointer<CChar>? {
    _piniExeDirLock.lock()
    defer { _piniExeDirLock.unlock() }
    if let cached = _piniExeDirCached { return cached }
    let buffer = strdup(_piniExecutableDirectory())
    _piniExeDirCached = buffer
    return buffer
}

/// 目录只解析一次：结果是进程级常量，重复查询不该重复分配。
nonisolated(unsafe) private var _piniExeDirCached: UnsafeMutablePointer<CChar>? = nil
private let _piniExeDirLock = NSLock()

/// 可执行文件目录：Darwin 走 `_NSGetExecutablePath`，Linux 读 `/proc/self/exe`，末路取 `argv[0]`。
/// 三路都经一遍软链解析：经 PATH 里的软链调用时，随行资源要落在实体产物旁而不是软链所在目录。
private func _piniExecutableDirectory() -> String {
    let raw = _piniExecutablePath()
    guard !raw.isEmpty else { return "" }
    let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    return (resolved as NSString).deletingLastPathComponent
}

/// 可执行文件路径的裸取法；拿不到答空串，由调用方转成目录。
private func _piniExecutablePath() -> String {
    #if canImport(Darwin)
        var size = UInt32(4096)
        var buffer = [CChar](repeating: 0, count: Int(size))
        var ok = _NSGetExecutablePath(&buffer, &size) == 0
        if !ok {
            buffer = [CChar](repeating: 0, count: max(Int(size), 1))
            ok = _NSGetExecutablePath(&buffer, &size) == 0
        }
        if ok, !buffer.isEmpty {
            return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
    #elseif canImport(Glibc)
        var buffer = [CChar](repeating: 0, count: 4096)
        let written = readlink("/proc/self/exe", &buffer, buffer.count - 1)
        if written > 0 {
            buffer[Int(written)] = 0
            return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
    #endif
    guard let first = CommandLine.arguments.first, !first.isEmpty else { return "" }
    return URL(
        fileURLWithPath: first,
        relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ).standardized.path
}

/// `substring(start, end) -> String`：第 2 参数是 end（绝对下标）而非长度，按字素簇切、负值尾计数、
/// 双端夹取到 `[0, len]`、`hi <= lo` 得空串——逐字节 memcpy 表达不了字素语义。分配也必须在此发生：
/// 调用点 `alloca` 在循环里不到函数返回不回收。语义镜像 `IRExecutor.stringSubstring`；结果 strdup、调用方释放。
@_cdecl("pini_substring")
public func pini_substring(
    _ s: UnsafePointer<CChar>?, _ start: Int32, _ end: Int32
) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return _piniStrDup("") }
    let byteLength = Int(_piniStrLen(s).pointee)
    let n = Int(pini_string_count(s))
    var lo = Int(start)
    var hi = Int(end)
    if lo < 0 { lo = n + lo }
    if hi < 0 { hi = n + hi }
    if lo < 0 { lo = 0 }
    if lo > n { lo = n }
    if hi < 0 { hi = 0 }
    if hi > n { hi = n }
    guard hi > lo else { return _piniStrDup("") }
    if n == byteLength {
        return _piniStrFromBytes(s + lo, hi - lo)
    }
    let text = _piniStrSwiftString(s)
    var a = text.startIndex
    var k = 0
    while k < lo {
        a = text.index(after: a)
        k += 1
    }
    var b = a
    while k < hi {
        b = text.index(after: b)
        k += 1
    }
    return _piniStrDup(String(text[a..<b]))
}

// MARK: - 名义箱（结构体 / 对象 / 枚举）的堆分配

// 名义值（`%struct` / `%object` / `%enum`）一律上堆：栈形状下返回值与闭包捕获会外逃成垃圾值。
// 头四格固定为 {强计数, 弱计数, 类型标识, 弱引用旁表}，且留在聚合体内部 ⇒ 字段可被 GEP 直接寻址、
// 无常驻注册表、无动态转型；分配在此，retain/release 与逐类型释放胶水在发射层，计数归零后 `free`。

/// 名义箱的分配：`malloc(size)`，写头四格。布局与发射层的聚合体定义逐字节对应：
/// 强计数 @0、弱计数 @4、类型标识 @8、旁表指针 @16（12–15 是指针 8 字节对齐的填充）。
/// `size` 由发射层用「过尾指针的整数形式」算好；字段不在这里初始化 —— 构造点逐格覆盖。
@_cdecl("pini_nominal_alloc")
public func pini_nominal_alloc(_ size: Int64, _ typeID: Int32) -> UnsafeMutableRawPointer? {
    guard size > 0 else { pini_panic("Pini runtime error: nominal box size must be positive") }
    guard let raw = malloc(Int(size)) else {
        pini_panic("Pini runtime error: nominal box allocation failed")
    }
    raw.storeBytes(of: Int32(1), toByteOffset: 0, as: Int32.self)
    raw.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
    raw.storeBytes(of: typeID, toByteOffset: 8, as: Int32.self)
    raw.storeBytes(of: UInt(0), toByteOffset: 16, as: UInt.self)
    return raw
}

/// 被闭包捕获的变量槽：闭包与帧共享同一个盒。
/// 与 `pini_nominal_alloc` 刻意不同：没有引用计数头，槽是裸的零初始化数据块，读写由发射层直接
/// `load`/`store`（盒子本体不参与计数）。寿命归闭包，与闭包 env 同阶，不随帧交还。
@_cdecl("pini_slot_alloc")
public func pini_slot_alloc(_ size: Int64) -> UnsafeMutableRawPointer? {
    guard size > 0 else { pini_panic("Pini runtime error: captured slot size must be positive") }
    // 任务体内必须可重放：体每次进入都重跑序言，续跑靠「第 n 次进入的第 k 次取槽得同一地址」。
    //  行不通  裸 malloc 每次给新块 ⇒ 续跑的写落进新块，而闭包 env 仍指旧块，捕获量读回旧值。
    if _piniTaskCurrent != nil {
        return pini_task_slot(size)
    }
    guard let raw = malloc(Int(size)) else {
        pini_panic("Pini runtime error: captured slot allocation failed")
    }
    // 零初始化：栈 `alloca` 是未初始化的，而捕获槽可能在被写之前就被闭包读到
    // （`capture` 声明只要求变量存在，不要求已赋值）⇒ 零比垃圾更能暴露问题（0 比随机数好认）。
    memset(raw, 0, Int(size))
    return raw
}

/// 名义箱的别名点 retain：头格 +1。
/// 只需要箱指针——三族名义箱的头都在同一偏移（第 0 格），故不需要类型分派；按类型递归的是释放胶水
/// （发射层合成的 `__release_*`）。头格走原子：同一箱可被多条任务各持一份。
@_cdecl("pini_nominal_retain")
public func pini_nominal_retain(_ box: UnsafeMutableRawPointer?) {
    guard let box else { return }
    _ = _piniAtomicAdd32(box.assumingMemoryBound(to: Int32.self), 1)
}

/// 名义箱的引用计数递减：返回 1 表示归零（调用方负责释放字段并 `free`），0 表示还有其他持有者。
/// 归零后的动作不在这里：字段要按静态类型递归释放，那是发射层逐类型合成 `__release_*` 的事，
/// 运行时只碰头格、保持类型无关。 注意  减一与判零同属一次原子操作；`null` 入参答 0，胶水可递归。
@_cdecl("pini_nominal_release")
public func pini_nominal_release(_ box: UnsafeMutableRawPointer?) -> Int32 {
    guard let box else { return 0 }
    let rc = box.assumingMemoryBound(to: Int32.self)
    guard _piniAtomicAdd32(rc, -1) == 0 else { return 0 }
    // 归零即把旁表标死：此后 weak 读答空，不再看已释放的对象内存。
    let raw = box.advanced(by: 16).assumingMemoryBound(to: UInt.self).pointee
    if raw != 0, let pointer = UnsafeMutableRawPointer(bitPattern: raw) {
        Unmanaged<_PiniWeakEntry>.fromOpaque(pointer).takeUnretainedValue().markDead()
    }
    return 1
}

// MARK: - 字符串的**字素簇**通道（IR 契约 §2.9 第 22/23/36/37 条的 LLVM 侧落地）

/// 契约 `字符模型 = Grapheme Cluster`，而 C 字符串只能按字节碰；字素簇边界是 Unicode 分段算法
/// （组合序列、ZWJ 表情、区域旗标…），字节循环复现不了——切点会落进多字节序列内部。
/// ⇒ 这一族一律下沉到运行时段，用 `String` / `Character`，与解释器同一模型。分配同 `pini_substring`。

/// `len(s)`：数的是字素簇。读头的 `graphemes`；为 `-1` 时算一次并回填。
/// 权威 = `RuntimeOps.containerLength` 的 `.string` 分支（`text.count`）。纯 ASCII 串 `graphemes == len`。
///  注意  值域里的每条串都带头且存储可写（字面量放可写全局），故回填不设条件。
@_cdecl("pini_string_count")
public func pini_string_count(_ s: UnsafePointer<CChar>?) -> Int32 {
    guard let s else { return 0 }
    let cached = _piniStrGraphemes(s).pointee
    if cached >= 0 { return cached }
    let count = Int32(_piniStrSwiftString(s).count)
    _piniStrGraphemes(s).pointee = count
    return count
}

/// `s[i]` 读一个字符：负值尾计数，越界走安全断言通道 ⇒ `pini_panic`（与数组下标同规）。
/// 纯 ASCII 串按字节直取 O(1)；非 ASCII 走稀疏索引表，只物化目标所在的那一块（≤64 字素）。
///  注意  七字节以内的字素装在整字里、不进分配器；更长的复制成自持块，故返回值不欠源串任何东西。
@_cdecl("pini_string_char_at")
public func pini_string_char_at(
    _ s: UnsafePointer<CChar>?, _ index: Int32
) -> Int64 {
    guard let s else { return 0 }
    let count = Int(pini_string_count(s))
    var idx = Int(index)
    if idx < 0 { idx += count }
    guard idx >= 0, idx < count else {
        pini_panic("Pini runtime error: string index out of range")
    }
    if Int(_piniStrLen(s).pointee) == count {
        return _piniCharPack(s + idx, 1)
    }
    // 有索引表时只在目标所在的那一块里走：顺序访问命中游标，每步前进一个字素。
    if let table = _piniStrGraphemeTable(UnsafeMutablePointer(mutating: s)) {
        return _piniStrCharAtBlocked(UnsafeMutablePointer(mutating: s), idx, table: table)
    }
    let text = _piniStrSwiftString(s)
    var p = text.startIndex
    var k = 0
    while k < idx {
        p = text.index(after: p)
        k += 1
    }
    let next = text.index(after: p)
    let lo = text.utf8.distance(from: text.utf8.startIndex, to: p)
    let hi = text.utf8.distance(from: text.utf8.startIndex, to: next)
    return _piniCharPack(s + lo, hi - lo)
}

/// 字符串切片：开界取默认（`hasStart == 0` ⇒ 0，`hasEnd == 0` ⇒ 字数）、负值尾计数、两端夹到
/// `[0, count]`、`hi <= lo` 得空串——逐条镜像 `IRExecutor.sliceValue` 的 `.string` 分支（权威）。
///  注意  两个 `has*` 是开界标志而非 `Int32` 哨兵（哨兵会与真实下标撞车）；实现走到边界即停，阶不变。
@_cdecl("pini_string_slice")
public func pini_string_slice(
    _ s: UnsafePointer<CChar>?, _ hasStart: Int32, _ start: Int32,
    _ hasEnd: Int32, _ end: Int32
) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return _piniStrDup("") }
    let byteLength = Int(_piniStrLen(s).pointee)
    let count = Int(pini_string_count(s))
    var lo = hasStart != 0 ? Int(start) : 0
    var hi = hasEnd != 0 ? Int(end) : count
    if lo < 0 { lo = count + lo }
    if hi < 0 { hi = count + hi }
    lo = Swift.max(0, Swift.min(lo, count))
    hi = Swift.max(0, Swift.min(hi, count))
    guard hi > lo else { return _piniStrDup("") }
    if count == byteLength {
        return _piniStrFromBytes(s + lo, hi - lo)
    }
    let text = _piniStrSwiftString(s)
    var a = text.startIndex
    var k = 0
    while k < lo {
        a = text.index(after: a)
        k += 1
    }
    var b = a
    while k < hi {
        b = text.index(after: b)
        k += 1
    }
    return _piniStrDup(String(text[a..<b]))
}

/// `s.upper()` / `s.lower()`：Unicode 感知，接收者不变。权威 = `IRExecutor` 的 `.stringCase` 分支
/// （`String.uppercased()` / `.lowercased()`）。
///  注意  长度以头为准（`String(cString:)` 会在载荷内 NUL 处截断）；逐字节 `toupper` 又是 ASCII-only。
@_cdecl("pini_string_upper")
public func pini_string_upper(_ s: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return _piniStrDup("") }
    return _piniStrDup(_piniStrSwiftString(s).uppercased())
}

@_cdecl("pini_string_lower")
public func pini_string_lower(_ s: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return _piniStrDup("") }
    return _piniStrDup(_piniStrSwiftString(s).lowercased())
}

/// `s.contains(needle)`：按**字节**子串查找。判据是「比较一律按码点序列，不做规范等价」，
/// 故 NFD 的 `é`（`65 CC 81`）不含预组合的 `é`（`C3 A9`）。空 needle 为真，返回 `i32`。
///  注意  两侧只读头取长度，命中交给 `memmem` —— 不再逐字素建数组，也没有 O(n·m) 的双层循环。
@_cdecl("pini_string_contains")
public func pini_string_contains(
    _ haystack: UnsafePointer<CChar>?, _ needle: UnsafePointer<CChar>?
) -> Int32 {
    guard let haystack, let needle else { return 0 }
    let hayLength = Int(_piniStrLen(haystack).pointee)
    let needleLength = Int(_piniStrLen(needle).pointee)
    if needleLength == 0 { return 1 }
    if needleLength > hayLength { return 0 }
    return memmem(haystack, hayLength, needle, needleLength) == nil ? 0 : 1
}

/// `s.trimLeft()`：剥离前导空格。权威 = `IRExecutor` 的 `.stringTrimLeft` 分支：只剥 ASCII 空格 U+0020
/// （ 行不通  不含 tab 及其他空白，与树渲染约定一致）；空串 / 全空格 ⇒ 空串。
/// 被剥的是单字节空格 ⇒ 字节走查即字素走查。分配契约 = 调用方持有 +1。
@_cdecl("pini_string_trim_left")
public func pini_string_trim_left(_ s: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return _piniStrDup("") }
    let length = Int(_piniStrLen(s).pointee)
    var start = 0
    while start < length, s[start] == 0x20 { start += 1 }
    return _piniStrFromBytes(s + start, length - start)
}

/// `s.trimRight()` —— 剥离**尾随**空格。口径同 `pini_string_trim_left`（只剥 U+0020）；
/// 从尾部回走连续空格，前缀原样拷一份。
@_cdecl("pini_string_trim_right")
public func pini_string_trim_right(_ s: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let s else { return _piniStrDup("") }
    let length = Int(_piniStrLen(s).pointee)
    var end = length
    while end > 0, s[end - 1] == 0x20 { end -= 1 }
    return _piniStrFromBytes(s, end)
}

/// `s.indexOf(needle)`：`needle` 首现的**字素位置**；空 needle ⇒ 0；未找到 ⇒ −1。
/// 单位必须与 `s[i]` 一致（字素），否则结果不能直接喂给下标。
///  注意  查找按字节做，命中后只数**一次**前缀字素 —— 整体仍是 O(n)，不随长度平方增长。
@_cdecl("pini_string_index_of")
public func pini_string_index_of(
    _ haystack: UnsafePointer<CChar>?, _ needle: UnsafePointer<CChar>?
) -> Int32 {
    guard let haystack, let needle else { return -1 }
    let hayLength = Int(_piniStrLen(haystack).pointee)
    let needleLength = Int(_piniStrLen(needle).pointee)
    if needleLength == 0 { return 0 }
    if needleLength > hayLength { return -1 }
    guard let hit = memmem(haystack, hayLength, needle, needleLength) else { return -1 }
    let byteOffset = UnsafeRawPointer(hit) - UnsafeRawPointer(haystack)
    // 纯 ASCII 串的字节偏移即字素位置（graphemes == len），不必物化整串。
    if _piniStrGraphemes(haystack).pointee == _piniStrLen(haystack).pointee {
        return Int32(byteOffset)
    }
    let prefix = String(
        decoding: UnsafeRawBufferPointer(start: haystack, count: byteOffset), as: UTF8.self)
    return Int32(prefix.count)
}

/// `s.split(sep)`：空定界符 ⇒ 逐字素（自举 `textAtoms` 靠它建原子数组）；非空按**字节序列**匹配
/// （ 行不通  不是字符集）；省略空子序列（`"".split(",")` ⇒ 0 个元素）。元素形态 = 8 字节 `.str` 槽。
///  注意  非空分支只切字节，每个元素一次分配，中间不造 Swift `String` 也不再逐字符累加。
@_cdecl("pini_string_split")
public func pini_string_split(
    _ s: UnsafePointer<CChar>?, _ delim: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer {
    guard let s else { return _piniStringArray([]) }
    let length = Int(_piniStrLen(s).pointee)
    let delimLength = delim.map { Int(_piniStrLen($0).pointee) } ?? 0
    var parts: [UnsafeMutablePointer<CChar>] = []
    if delimLength == 0 {
        for character in _piniStrSwiftString(s) {
            parts.append(_piniStrDup(String(character)))
        }
    } else if let delim {
        var start = 0
        var i = 0
        while i + delimLength <= length {
            if memcmp(s + i, delim, delimLength) == 0 {
                if i > start { parts.append(_piniStrFromBytes(s + start, i - start)) }
                i += delimLength
                start = i
            } else {
                i += 1
            }
        }
        if start < length { parts.append(_piniStrFromBytes(s + start, length - start)) }
    }
    var handle = pini_array_create(Int32(parts.count))
    for (index, part) in parts.enumerated() {
        // 每个元素是刚造的新串（计数 1），`pini_array_set` 消费那一份，故这里不再 retain。
        var box: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(part)
        handle = pini_array_set_unsafe(handle, Int32(index), &box, 8, 3) ?? handle
    }
    return handle
}

// MARK: - 并发原语的 C ABI 面
// 语义对齐解释器后端（`joinFuture` 三态归一化、`makeJoinAllFuture` fail-fast、`closeScope` 有界
// override、`checkCancellation`）。`status`：0 = `out` 已写；1 = 未取得 `Result`（取消/超时）；空句柄/越界一律 panic。

/// 类型化任务结果布局描述：整块 Result 的字节数、ok / err 载荷偏移与成员钩子。
/// 运行时只按字节搬运并回调钩子，不解释具体类型；描述由发射层在派发点给出。
private struct _PiniResultLayout {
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
private func _piniHook(_ raw: UnsafeMutableRawPointer?) -> (@convention(c) (UnsafeMutableRawPointer) -> Void)? {
    guard let raw else { return nil }
    return unsafeBitCast(raw, to: (@convention(c) (UnsafeMutableRawPointer) -> Void).self)
}

/// 任务盒 —— 解释器后端 `FutureValue` 在 C ABI 面的对应物。
/// 继承 `_PiniBox` 是刻意复用：`_piniRegister` / `_piniReleaseShare` 那套份额计数与释放
/// 对任务句柄同样成立，故不另造第二套生命周期。 注意  不参与 COW，谁也不该对它发 ensure_unique。
private final class _PiniTaskBox: _PiniBox {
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

    /// 载荷类型描述（`elemBytes` / `elemTag`）—— 本层**不解释**它们，
    /// 与三槽同理：只搬运，解释权在发射层。
    var elemBytes: Int32 = 0
    var elemTag: Int32 = 0

    /// 类型化结果布局；nil 表示旧三槽协议（`pini_task_spawn` 派出）。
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

    /// 帧里局部槽的块表 —— `pini_task_slot` 每次取槽追加一块，体真跑完（或让出态被取消）时一次性交还。
    ///  行不通  不一次性算好整块：发射层没有「类型 → 字节数」的通用能力，在 Swift 侧另算一套布局就会两处各算
    /// 一次，一旦不一致就是静默错位的帧。⇒ 尺寸由 IR 侧常量表达式算，本层只管搬运。
    var frameChunks: [UnsafeMutableRawPointer] = []

    /// `pini_task_slot` 的重放游标：每次进入体都归零（见 `_piniTaskRunBody`）。
    /// 这不是优化，是续跑正确性的前提：让出时体从栈返回、槽指针全部丢失，续跑靠重新执行同一段取槽代码
    /// 拿回来 ⇒ 只有「第 n 次进入的第 k 次取槽必得同一地址」，续跑才拿得到上次那些槽。
    var frameCursor = 0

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
private func _piniTaskBox(_ h: UnsafeMutableRawPointer?) -> _PiniTaskBox? {
    guard let h else { return nil }
    return Unmanaged<_PiniTaskBox>.fromOpaque(h).takeUnretainedValue()
}

/// 写 `Result` 三槽（**唯一**写入点，避免三处各写各的）。
/// `out` 由调用方提供、至少 24 字节。
private func _piniWriteResult(_ out: UnsafeMutableRawPointer?, tag: Int64, ok: Int64, err: Int64) {
    guard let out else { return }
    out.storeBytes(of: tag, toByteOffset: 0, as: Int64.self)
    out.storeBytes(of: ok, toByteOffset: 8, as: Int64.self)
    out.storeBytes(of: err, toByteOffset: 16, as: Int64.self)
}

/// 按标签与钩子给一段内联载荷加一份份额：聚合走成员钩子，其余走标签表。
private func _piniRetainPayload(
    _ bytes: UnsafeRawPointer, tag: Int32, hooks: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
) {
    if _PiniTag(rawValue: tag) == .aggregate {
        hooks?(UnsafeMutableRawPointer(mutating: bytes))
        return
    }
    _piniRetainIfHandle(bytes, tag)
}

/// 把合成错误 `err(ErrorValue)` 写进类型化结果缓冲：整块清零、标签置一、错误箱指针落错误槽。
private func _piniWriteTypedError(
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
private func _piniTypedResultTag(_ buffer: UnsafeMutableRawPointer) -> Int64 {
    buffer.load(fromByteOffset: 0, as: Int64.self)
}

/// 指针 → 不透明 i64 字（三槽的载荷宽度是 i64，句柄要按位型搬进去）。
private func _piniWord(_ p: UnsafeMutableRawPointer) -> Int64 {
    Int64(bitPattern: UInt64(UInt(bitPattern: p)))
}

// MARK: - Result 的 err 载荷

/// 造一个 `ErrorValue` 枚举箱：头四格 + 标签 + 消息载荷，标签 0 普通、1 取消。
/// 消息存成只读带头串（rc == 0），随箱归还时空转；箱由名义箱分配器给出，份额走同一套计数。
private func _piniMakeErrorValue(_ text: String, isCancel: Bool) -> UnsafeMutableRawPointer {
    guard let box = pini_nominal_alloc(40, 0) else {
        pini_panic("Pini runtime error: error box allocation failed")
    }
    box.storeBytes(of: Int32(isCancel ? 1 : 0), toByteOffset: 24, as: Int32.self)
    box.storeBytes(
        of: _piniStrConstant(text), toByteOffset: 32, as: UnsafeMutablePointer<CChar>.self)
    return box
}

/// 错误箱按三槽的字宽交出去：任务与 IO 的槽仍是 8 字节，指针按位型搬。
private func _piniErrorWord(_ text: String, isCancel: Bool) -> Int64 {
    _piniWord(_piniMakeErrorValue(text, isCancel: isCancel))
}

/// 超时归约的消息文案；`nil` 的时限（`pini_task_join` 不设限）不会走到这里。
private func _piniTimeoutText(_ timeoutMs: Int32?) -> String {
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
private func _piniTaskWait(_ box: _PiniTaskBox, timeoutMs: Int32?) -> Bool {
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
private func _piniTaskCancelBox(_ box: _PiniTaskBox) {
    box.cond.lock()
    if box.cancelled { box.cond.unlock(); return }
    box.cancelled = true
    let kids = box.children
    let wasSuspended = box.suspended
    let typed = box.resultLayout != nil
    if typed && !wasSuspended { box.resumePending = true }
    box.cond.broadcast()   // 唤醒阻塞中的 join —— 它读到标志后归一为 err(CancelError)
    box.cond.unlock()
    // 阻塞在通道上的体收不到 `cond` 广播（等的是通道自己的条件变量），经令牌单独唤醒。
    box.cancelToken.trigger()
    // **让出态被取消 ⇒ 体不会再被进入** ⇒ 帧必须由运行时交还；但类型化任务走取消离场，
    // 帧留给续跑入口的离场块清理。 行不通  置位与交还的次序不能反：已经在续跑路上的线程
    // 会带着已释放的帧进入体，那是静默内存错；所以先锁内置位，再决定交还或入队。
    if wasSuspended && !typed { _piniTaskReleaseFrame(box) }
    // 等我的那些任务：我已经被取消 ⇒ 它们的等待应当**现在**归约为 `err(CancelError)`，
    // 而不是等我（永不）决出。它们醒来后走的是 `pini_task_await` 的「已决 ⇒ 直线取值」那条路。
    _piniTaskResumeAwaiters(box)
    // 类型化任务走取消离场：唤醒等待者之后再把挂起的任务交回队列续跑，由体在续跑入口查取消位并清理后退场。
    if wasSuspended && typed && !box.frameReleased {
        if _piniTaskOffer(box) { _piniTaskScheduleDrain() }
    }
    for k in kids { _piniTaskCancelBox(k) }
}

/// 取消是协作式的：调用点返回时，任务体可能还在自己的一步里。等它停下再走，
/// 免得进程退出时线程仍在运行时代码里；上限 200ms，等不到也不把 join 卡死。
private func _piniTaskWaitQuiescent(_ box: _PiniTaskBox) {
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
private func _piniTaskDetachFromParent(_ box: _PiniTaskBox) {
    box.cond.lock()
    let p = box.parent
    box.parent = nil
    box.cond.unlock()
    guard let p else { return }
    p.cond.lock()
    p.children.removeAll { $0 === box }
    p.cond.unlock()
}

/// 单任务 join（`pini_task_join` 与 `pini_task_join_within` 的唯一实现体），归一化照 `RuntimeOps.joinFuture`：
/// 已决 → 直通三槽；超时 → 取消该任务并归约为 `err(CancelError)`；被取消 → 同样归约为 `err(CancelError)`
/// （取消优先于结果）。 注意  无论成败都剪枝：生命周期已被显式消费，父返回时不该再取消它。
private func _piniTaskJoinOne(
    _ box: _PiniTaskBox, timeoutMs: Int32?, out: UnsafeMutableRawPointer?
) -> Int32 {
    let completed = _piniTaskWait(box, timeoutMs: timeoutMs)
    defer { _piniTaskDetachFromParent(box) }
    if !completed {
        _piniTaskCancelBox(box)
        _piniTaskWaitQuiescent(box)
        _piniWriteResult(out, tag: 1, ok: 0, err: _piniErrorWord(_piniTimeoutText(timeoutMs), isCancel: true))
        return 1
    }
    box.cond.lock()
    let cancelled = box.cancelled
    let resolved = box.resolved
    let tag = box.resultTag
    let ok = box.okPayload
    let err = box.errPayload
    box.cond.unlock()
    if cancelled {
        _piniTaskWaitQuiescent(box)
        _piniWriteResult(out, tag: 1, ok: 0, err: _piniErrorWord("任务已取消", isCancel: true))
        return 1
    }
    guard resolved else {
        pini_panic("Pini runtime error: task join returned with neither an outcome nor a cancelling")
    }
    _piniWriteResult(out, tag: tag, ok: ok, err: err)
    return 0
}

// MARK: 进程级能力自述

/// 后端能力位图：启动时解析一次、此后固化（文件级 `let` 天然满足「不逐调用点判」与「进程内不变」）。
/// 位 0 = L0 调度 `1` · 位 1 = L1 让出 `2` · 位 2 = L2 抢占 `4`； 行不通  L2 一律不许宣称（登记不实现）。
/// 本后端宣称 L0 + L1（`pini_task_yield` 能真让出）；本 target 不依赖 `PiniCore`，故位值在此重述并由判据钉住一致。
private enum ConcurrencyTierBits {
    static let dispatch: UInt32 = 1  // L0 调度
    static let yield: UInt32 = 2     // L1 让出
}

private let _piniCapabilities: UInt32 =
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
private typealias _PiniTaskBody = @convention(c) (
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
) -> Int32

/// `Result` 三槽的字节数（tag + ok + err，载荷一律擦除为 i64 宽度）。
private let _piniResultSlotsBytes = 24

/// 派发任务体：调用即派发，实参就是该次异步调用的实参，故它自己没有待定的形状。
/// 三件事按序做完再返回，调用方立刻拿到句柄（急切派发）：建盒 · 认父（父已取消 ⇒ 新子立即取消）· 起线程跑体。
///  注意  线程归原语层；策略层（队列/优先级/归约阈值/选下一个）不住在这里，本函数只回答「体在哪条线程上开始跑」。
@_cdecl("pini_task_spawn")
public func pini_task_spawn(
    _ wrapper: UnsafeMutableRawPointer?, _ code: UnsafeMutableRawPointer?,
    _ env: UnsafeMutableRawPointer?, _ elemBytes: Int32, _ elemTag: Int32
) -> UnsafeMutableRawPointer {
    guard let wrapper else {
        pini_panic("Pini runtime error: task spawn got a null body wrapper")
    }
    // 并发的首个真实入口 —— 进程退出钩子在此登记（见 `_piniEnsureProcessExitHook`：惰性全局，
    // 没有读者就等于没登记）。
    _piniEnsureProcessExitHook()
    let box = _PiniTaskBox()
    box.wrapper = wrapper
    box.code = code
    box.env = env
    box.elemBytes = elemBytes
    box.elemTag = elemTag
    let h = _piniRegister(box)
    box.selfHandle = h
    if let parent = _piniTaskCurrent {
        _piniTaskAdopt(Unmanaged.passUnretained(parent).toOpaque(), h)
    }
    _piniSpawnTaskThread(h)
    return h
}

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
private func _piniTaskJoinOneTyped(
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
private func _piniSpawnTaskThread(_ h: UnsafeMutableRawPointer) {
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
private func _piniTaskRunBody(_ h: UnsafeMutableRawPointer) {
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
    //  重要  取槽游标归零 ⇒ 帧槽地址可重放（见 `frameCursor` 的注释）。
    box.frameCursor = 0
    box.awaiting = nil
    box.cond.unlock()
    guard admitted, !concurrent else { return }

    let typedLayout = box.resultLayout
    var stackOut: UnsafeMutableRawPointer? = nil
    let out: UnsafeMutableRawPointer
    if typedLayout != nil, let buffer = box.resultBuffer {
        out = buffer
    } else {
        let temp = UnsafeMutableRawPointer.allocate(byteCount: _piniResultSlotsBytes, alignment: 8)
        stackOut = temp
        out = temp
    }
    defer { stackOut?.deallocate() }
    let body = unsafeBitCast(wrapper, to: _PiniTaskBody.self)
    let status = body(box.code, box.env, out)

    box.cond.lock()
    box.running = false
    box.cond.unlock()

    if status == 0 {
        if typedLayout != nil {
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
        let tag = out.load(fromByteOffset: 0, as: Int64.self)
        let ok = out.load(fromByteOffset: 8, as: Int64.self)
        let err = out.load(fromByteOffset: 16, as: Int64.self)
        // 真跑完才交还帧；先读三槽再交还，免得交还后又去读它。
        _piniTaskReleaseFrame(box)
        if tag == 0 {
            _piniTaskResolveOk(h, ok)
        } else {
            _piniTaskResolveErr(h, err)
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

/// 帧内取一个局部槽：可重放是全部要点。
/// 让出时槽指针全丢，续跑靠重执行同一段取槽代码 ⇒ 必须保证「同一体第 n 次进入的第 k 次调用得到同一
/// 地址」（游标每次进入体时归零，命中已发的块原样返回）。尺寸由发射层给；对齐按 8 字节，超 8 无通道。
@_cdecl("pini_task_slot")
public func pini_task_slot(_ bytes: Int64) -> UnsafeMutableRawPointer {
    let size = max(1, Int(bytes))
    guard let box = _piniTaskCurrent else {
        pini_panic("Pini runtime error: pini_task_slot called outside a task body")
    }
    box.cond.lock()
    let index = box.frameCursor
    if index < box.frameChunks.count {
        box.frameCursor = index + 1
        let reused = box.frameChunks[index]
        box.cond.unlock()
        return reused
    }
    let fresh = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
    box.frameChunks.append(fresh)
    box.frameCursor = index + 1
    box.cond.unlock()
    return fresh
}

/// 可让出的等待：与 `pini_task_join` 的区别是它可以拒绝阻塞。`0` / `1` 的归一化与 join 同一套；
/// `2` = 本次会让出：`out` 一个字节都不许写，控制流交还驱动器，调用方据此返回非 `0` 且不得交还帧。
///  行不通  「这次会让出」是编译期事实（运行时刻判不出调用方是不是异步体）；登记在 `target.awaiters`，与已决判定同锁。
@_cdecl("pini_task_await")
public func pini_task_await(
    _ handle: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let target = _piniTaskBox(handle) else {
        pini_panic("Pini runtime error: task await got a null handle")
    }
    //  行不通  两处**合规降级**（都不是错误）：不在任何任务里 ⇒ 没有「当前任务」可让出；
    // L1 位缺席 ⇒ 后端不能真让出（降级，不失败）。
    guard let current = _piniTaskCurrent,
        (_piniCapabilities & ConcurrencyTierBits.yield) != 0
    else {
        return _piniTaskJoinOne(target, timeoutMs: nil, out: out)
    }
    target.cond.lock()
    let settled = target.resolved || target.cancelled
    if !settled {
        current.awaiting = target
        target.awaiters.append(current)
    }
    target.cond.unlock()
    // 已决的对象不值得交出控制流：直接取值（解释器后端同一条规则 —— 「已决的 future 不是
    // 放弃任务的理由」，那里也走直线）。
    if settled { return _piniTaskJoinOne(target, timeoutMs: nil, out: out) }
    return 2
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

// MARK: 等待任务（join）

/// 阻塞 join（现行唯一形态）。`out` 收 `Result`（三槽，见 `_piniWriteResult`）。
/// - Returns: 见段首 `status` 取值表。
@_cdecl("pini_task_join")
public func pini_task_join(
    _ h: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniTaskBox(h) else {
        pini_panic("Pini runtime error: task join got a null task handle")
    }
    return _piniTaskJoinOne(box, timeoutMs: nil, out: out)
}

/// 带超时的阻塞 join。超时**归约为取消**（与解释器后端 `joinFuture(timeoutMs:)`
/// 同构：取消该任务 + `err(CancelError)`）⇒ 超时时返回 `status = 1`。
@_cdecl("pini_task_join_within")
public func pini_task_join_within(
    _ h: UnsafeMutableRawPointer?, _ ms: Int32, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let box = _piniTaskBox(h) else {
        pini_panic("Pini runtime error: task joinWithin got a null task handle")
    }
    return _piniTaskJoinOne(box, timeoutMs: ms, out: out)
}

/// 聚合 join，fail-fast：任一成员的 `err` 即决定聚合，其余成员被取消（没人在等它们，就不该继续占线程）。
///  注意  成员的父链不动：只对成员调取消，不 `adopt` —— 改写父链会让调用方的返回取消掉它从未拥有过的任务。
///  注意  全 `ok` 时聚合载荷是数组句柄，元素是各成员 ok 载荷（8 字节不透明字、tag = `.i64`），类型身份不在本层。
private func _piniJoinAll(
    _ handles: [UnsafeMutableRawPointer?], _ out: UnsafeMutableRawPointer?
) -> Int32 {
    let n = handles.count
    guard n > 0 else {
        // 空集合的聚合是**空数组**，不是错误：`joinAll([])` 在解释器后端返回 ok([])。
        let arr = pini_array_create(0)
        _piniWriteResult(out, tag: 0, ok: _piniWord(arr), err: 0)
        return 0
    }
    // 先把**全部**句柄解出来再动手：fail-fast 会在中途返回，若那时才发现某个成员句柄是空的，
    // 报错点就落在「已经取消了一半」之后，调用方拿到的是半成品世界的解释。
    var boxes: [_PiniTaskBox] = []
    boxes.reserveCapacity(n)
    for i in 0..<n {
        guard let b = _piniTaskBox(handles[i]) else {
            pini_panic("Pini runtime error: task joinAll got a null member handle at \(i)")
        }
        boxes.append(b)
    }

    var okWords: [Int64] = []
    for (i, box) in boxes.enumerated() {
        // 复用单任务 join：它已含「取消 → err(CancelError)」的归一化，这里不重写一遍。
        if _piniTaskJoinOne(box, timeoutMs: nil, out: out) != 0 {
            for rest in boxes.dropFirst(i + 1) { _piniTaskCancelBox(rest) }
            _piniWriteResult(out, tag: 1, ok: 0, err: _piniErrorWord("任务已取消", isCancel: true))
            return 1
        }
        let tag = out?.load(fromByteOffset: 0, as: Int64.self) ?? 0
        if tag == 1 {
            // fail-fast：首个 err 决定聚合，其余取消。`out` 已是该成员的 err 三槽。
            for rest in boxes.dropFirst(i + 1) { _piniTaskCancelBox(rest) }
            return 0
        }
        okWords.append(out?.load(fromByteOffset: 8, as: Int64.self) ?? 0)
    }

    let arr = pini_array_create(Int32(okWords.count))
    for (i, w) in okWords.enumerated() {
        var word = w
        _ = withUnsafePointer(to: &word) { pini_array_set_unsafe(arr, Int32(i), $0, 8, _PiniTag.i64.rawValue) }
    }
    _piniWriteResult(out, tag: 0, ok: _piniWord(arr), err: 0)
    return 0
}

/// 字面量形态的入口：codegen 已把各成员的句柄排进一块连续区，这里只管解地址。
@_cdecl("pini_task_join_all")
public func pini_task_join_all(
    _ handles: UnsafeMutableRawPointer?, _ count: Int32, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    let n = Int(count)
    guard n > 0 else { return _piniJoinAll([], out) }
    guard let handles else {
        pini_panic("Pini runtime error: task joinAll got null handles")
    }
    let base = handles.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    return _piniJoinAll(Array(UnsafeBufferPointer(start: base, count: n)), out)
}

/// 变量数组的入口：句柄还在数组盒里，逐槽取出再走同一段聚合。
///  注意  元素槽直接存 8 字节句柄字，读出前先验初始化位。
@_cdecl("pini_task_join_all_box")
public func pini_task_join_all_box(
    _ array: UnsafeMutableRawPointer?, _ out: UnsafeMutableRawPointer?
) -> Int32 {
    guard let array else { return _piniJoinAll([], out) }
    let box = Unmanaged<_PiniArrayBox>.fromOpaque(array).takeUnretainedValue()
    var handles: [UnsafeMutableRawPointer?] = []
    handles.reserveCapacity(box.count)
    for index in 0..<box.count {
        let slot = box.offset + index
        guard box.storage.isInitialized(slot) else {
            pini_panic("Pini runtime error: task joinAll got an uninitialized member at \(index)")
        }
        let cell = box.storage.slotPointer(slot)
        handles.append(cell.load(as: UnsafeMutableRawPointer?.self))
    }
    return _piniJoinAll(handles, out)
}

/// 往调用方结果缓冲写一个合成错误：整块清零、标签置一、错误箱指针落错误槽（错误槽须八字）。
private func _piniWriteRawTypedError(
    _ out: UnsafeMutableRawPointer, bytes: Int, errOffset: Int, message: String, isCancel: Bool
) {
    memset(out, 0, bytes)
    out.storeBytes(of: Int64(1), toByteOffset: 0, as: Int64.self)
    out.storeBytes(
        of: _piniMakeErrorValue(message, isCancel: isCancel),
        toByteOffset: errOffset, as: UnsafeMutableRawPointer.self)
}

/// 类型化聚合 join：fail-fast 与旧聚合同规；成员 ok 载荷按各自布局取出、保留份额后装进新数组。
private func _piniJoinAllTyped(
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
private let _piniCurrentTaskKey: pthread_key_t = {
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

private var _piniTaskCurrent: _PiniTaskBox? {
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

/// 把任务标记为已决（`ok`）。写入方是任务体。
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
    // 放在锁外：续跑会起线程，不该持锁做。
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
private let _piniAllocatedFramesLock = NSLock()

private func _piniAdoptFrame(_ p: UnsafeMutableRawPointer) {
    _piniAllocatedFramesLock.lock()
    _piniAllocatedFrames.insert(UInt(bitPattern: p))
    _piniAllocatedFramesLock.unlock()
}

/// 交还一个任务的全部帧内存（`env` 那一块 + `pini_task_slot` 发出的各块），幂等。
///  重要  两条路径都来这里：真跑完（`status == 0` 分支）与让出态被取消（`_piniTaskCancelBox`）。
private func _piniTaskReleaseFrame(_ box: _PiniTaskBox) {
    box.cond.lock()
    guard !box.frameReleased else {
        box.cond.unlock()
        return
    }
    box.frameReleased = true
    let chunks = box.frameChunks
    box.frameChunks.removeAll()
    box.frameCursor = 0
    let env = box.env
    box.env = nil
    box.cond.unlock()
    for chunk in chunks { chunk.deallocate() }
    guard let env else { return }
    _piniAllocatedFramesLock.lock()
    let allocated = _piniAllocatedFrames.remove(UInt(bitPattern: env)) != nil
    _piniAllocatedFramesLock.unlock()
    if allocated { env.deallocate() }
}

/// 取走等待者快照并逐个交给队列（先快照、解锁、再动作 —— 与取消传播同一条定式，持锁递归会死锁）。
/// 这个函数是一次决出的全部后果，它做的是「把这一批交给策略层」， 行不通  不是「把这一批跑掉」。
///  重要  顺序是「先全部入队、再请挑选」，两步分开：否则第一个醒来的被挑走，顺序即退回决出顺序，策略无选择。
private func _piniTaskResumeAwaiters(_ box: _PiniTaskBox) {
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
private func _piniTaskResume(_ box: _PiniTaskBox) -> Bool {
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
private struct _PiniSchedBinding {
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
private enum _PiniReadyTake {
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
private let _piniReadyLock = NSLock()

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
private func _piniReadBinding(_ p: UnsafeMutableRawPointer?) -> _PiniSchedBinding? {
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
private func _piniTaskOffer(_ box: _PiniTaskBox) -> Bool {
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
private func _piniTaskScheduleDrain() {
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
private func _piniTaskPick() -> _PiniReadyTake {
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
private func _piniTaskDrain() {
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
private func _piniReportSchedulerDefect(_ detail: String) {
    FileHandle.standardError.write(
        Data("[scheduler]  行不通  策略层给出的答案不可用，就绪队列停止驱动：\(detail)\n".utf8))
}

// MARK: 让出的可观测通道

/// 闸门：仅在环境变量置位时输出，未置位 ⇒ 零输出。
///  行不通  它是测试器械专用的观测面——不是 ABI、不是诊断通道、不是给用户的功能；本仓另有已登记的
/// 「诊断通道」缺口，二者不是一件事，这条声明正是防止有人把它当成那个缺口的补丁。
private let _piniYieldReportEnabled: Bool = {
    guard let raw = ProcessInfo.processInfo.environment["PINI_YIELD_REPORT"] else { return false }
    return !(raw.isEmpty || raw == "0")
}()

nonisolated(unsafe) private var _piniYieldCount = 0
private let _piniYieldCountLock = NSLock()

/// 体**真让出**一次（wrapper 返回非 `0`，且运行时已接受）。计数在闸门之外也累加 ——
/// 闸门只决定**打不打印**，不影响运行时行为。
private func _piniTaskNoteYield() {
    guard _piniYieldReportEnabled else { return }
    _piniYieldCountLock.lock()
    _piniYieldCount += 1
    _piniYieldCountLock.unlock()
}

/// 进程退出时打一行汇总（经既有的退出钩子那条路径， 行不通  不新起退出路径）。
///  注意  汇总而非逐次：逐次打点会与程序自身输出交错 ⇒ 读数非确定；汇总一行逐字节可断言。
/// 代价如实说：只有置位的运行可见 ⇒「不置位时也让出」这一半测不到（跳过必须可见）。
private func _piniReportYields() {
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

// MARK: - 进程族（LLVM 腿的外部工具调用）

/// 子进程句柄。归 `_PiniBox` 族是为了共用 share count 与登记表：`pini_process_release` 与容器句柄
/// 走同一条归还路径，不必为它单设一张活动表。不可分裂 —— 进程已经跑起来，复制句柄没有语义。
private final class _PiniProcessBox: _PiniBox {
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

    override func cowCopy() -> _PiniBox { fatalError("进程句柄不可分裂") }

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
private func _piniProcessTempPath(_ tag: String) -> String {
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
private func _piniProcessReadText(_ path: String?) -> UnsafeMutablePointer<CChar>? {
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
@inline(__always) private func _piniPtrToHandle(_ p: UnsafeMutableRawPointer) -> Int64 {
    Int64(Int(bitPattern: p))
}

@inline(__always) private func _piniHandleToPtr(_ h: Int64) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer(bitPattern: Int(truncatingIfNeeded: h))
}

/// 线程入口的 C 形状：收一个 i64、无返回值。语言面不暴露线程，这条只给解释器用。
private typealias _PiniThreadEntry = @convention(c) (Int64) -> Void

/// 一条已起线程的登记：入口与实参在跑完之前一直有效，`done` 供 join 等待。
/// 入口是裸指针而非函数类型，故本类跨线程传递不必再证 Sendable。
private final class _PiniThreadRun: @unchecked Sendable {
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
private final class _PiniWorkerPool: @unchecked Sendable {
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
private final class _PiniMutex: @unchecked Sendable {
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
private final class _PiniCond: @unchecked Sendable {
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
private func _piniCondInit(_ raw: UnsafeMutablePointer<pthread_cond_t>) {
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
private func _piniCondTimedWait(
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
@inline(__always) private func _piniAtomicCell(_ p: UnsafeMutableRawPointer) -> UnsafeMutablePointer<Int64> {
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
private final class _PiniCancelToken: @unchecked Sendable {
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
private let _piniBoundCancelKey: pthread_key_t = {
    var k = pthread_key_t()
    #if canImport(Glibc)
        let destructor: @convention(c) (UnsafeMutableRawPointer?) -> Void = { _ in }
    #else
        let destructor: @convention(c) (UnsafeMutableRawPointer) -> Void = { _ in }
    #endif
    pthread_key_create(&k, destructor)
    return k
}()

private var _piniBoundCancelToken: _PiniCancelToken? {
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
private var _piniActiveCancelToken: _PiniCancelToken? {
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
private final class _PiniChanBox: @unchecked Sendable {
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
private func _piniChanReleaseElement(
    _ slot: UnsafeMutableRawPointer, tag: Int32, hooks: _PiniArrayHooks?
) {
    if _PiniTag(rawValue: tag) == .aggregate {
        hooks?.release?(slot)
    } else {
        _piniReleaseIfHandle(slot, tag)
    }
}

/// 把通道句柄从不透明指针还原；空指针答 nil。
@inline(__always) private func _piniChanBox(_ p: UnsafeMutableRawPointer?) -> _PiniChanBox? {
    guard let p else { return nil }
    return Unmanaged<_PiniChanBox>.fromOpaque(p).takeUnretainedValue()
}

/// 写一条错误箱到调用方槽：取消类与否由 `isCancel` 定，槽是 8 字节字。
private func _piniChanWriteError(
    _ outErr: UnsafeMutableRawPointer?, text: String, isCancel: Bool
) {
    guard let outErr else { return }
    let box = _piniMakeErrorValue(text, isCancel: isCancel)
    outErr.storeBytes(of: _piniWord(box), as: Int64.self)
}

/// 阻塞等待至多 `timeoutMs`（负值不限时）：调用方持锁进入，返回时仍持锁。
/// 持锁时先登记取消唤醒，醒来与返回都注销；超时答真。
private func _piniChanWaitLocked(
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
private func _piniChanSendCore(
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
private func _piniChanWriteErrorIf(
    _ write: Bool, _ outErr: UnsafeMutableRawPointer?, text: String, isCancel: Bool
) {
    if write { _piniChanWriteError(outErr, text: text, isCancel: isCancel) }
}

/// 接收的公共主体：`status` 0 成功交出份额、1 已关闭且排空、2 取消或超时、3 无数据（非阻塞）。
private func _piniChanRecvCore(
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
private final class _PiniSelectPoint: @unchecked Sendable {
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
