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
internal let _piniStrHeaderBytes = 16

/// 头长对外的读取口：发射器与测试用它自检「IR 里的常量布局」与运行时段一致，防两处各写一份而漂移。
@_cdecl("pini_str_header_bytes")
public func pini_str_header_bytes() -> Int32 { Int32(_piniStrHeaderBytes) }

/// 带索引表槽的最小容量对外的读取口：发射器据此决定字面量要不要留槽，测试据此钉住两边相等。
@_cdecl("pini_str_table_min_cap")
public func pini_str_table_min_cap() -> Int32 { Int32(_piniStrTableMinCap) }

/// 用户指针 → 头基址。
@inline(__always) func _piniStrHead(_ p: UnsafeRawPointer) -> UnsafeMutableRawPointer {
    UnsafeMutableRawPointer(mutating: p).advanced(by: -_piniStrHeaderBytes)
}

/// 头字段的取址：偏移 0 = rc、4 = len、8 = cap、12 = graphemes。
@inline(__always) func _piniStrField(_ p: UnsafeRawPointer, _ offset: Int) -> UnsafeMutablePointer<Int32> {
    _piniStrHead(p).advanced(by: offset).assumingMemoryBound(to: Int32.self)
}

/// 引用计数字段的原子读：`Synchronization.Atomic` 要 macOS 15，而部署目标是 12 ⇒ Darwin 走普通读。
///  行不通  这里不能借 `OSAtomicAdd32Barrier(0, p)` 当读：它是读-改-写，会把零增量写回只读段而崩。
/// 对齐的 4 字节读在 arm64 / x86_64 上本身就是单指令，故普通读即为原子读。
@inline(__always) func _piniStrAtomicLoad(_ p: UnsafeMutablePointer<Int32>) -> Int32 {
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
@inline(__always) func _piniAtomicAdd32(_ p: UnsafeMutablePointer<Int32>, _ delta: Int32) -> Int32 {
    #if canImport(Darwin)
    return OSAtomicAdd32Barrier(delta, p)
    #else
    let cell = UnsafeMutableRawPointer(p).assumingMemoryBound(to: Atomic<Int32>.self)
    return cell.pointee.add(delta, ordering: .acquiringAndReleasing).newValue
    #endif
}

/// 引用计数格：`0` = 只读段的不可变常量（字面量），`> 0` = 堆上分配、可增容。
@inline(__always) func _piniStrRC(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 0)
}

/// 当前计数（原子读）。
@inline(__always) func _piniStrRefCount(_ p: UnsafeRawPointer) -> Int32 {
    _piniStrAtomicLoad(_piniStrRC(p))
}

/// 字节数格（不含 NUL）。
@inline(__always) func _piniStrLen(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 4)
}

/// 载荷容量格（不含 NUL）：就地追加的边界。
@inline(__always) func _piniStrCap(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 8)
}

/// 字素数格：`-1` = 未算；与 `len` 相等当且仅当纯 ASCII（非 ASCII 一字素至少两字节）。
@inline(__always) func _piniStrGraphemes(_ p: UnsafeRawPointer) -> UnsafeMutablePointer<Int32> {
    _piniStrField(p, 12)
}

/// 分配一条空串：容量 `capacity` 字节（不含 NUL），长度 0，计数 1。载荷不置零，只写首字节 NUL。
/// 容量达到 `_piniStrTableMinCap` 时，块尾多留索引表的槽 —— 表要惰性建，而串一旦交出去就不能搬家。
internal func _piniStrAlloc(_ capacity: Int) -> UnsafeMutableRawPointer {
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
internal let _piniStrTableMinCap = 128

/// 槽区预留：槽地址落在 `p + cap + 1` 到 `p + cap + 8`（向下对齐），占 8 字节 ⇒ 载荷之后最多到 `cap + 15`。
internal let _piniStrSlotReserve = 16

/// 索引表的槽：载荷末尾（NUL 之后）的 8 字节，值是 `u32` 偏移表基址或空。
/// 容量不足 `_piniStrTableMinCap` 的串没有槽 ⇒ 返回 nil，调用方按「无表」处理。
///  注意  槽按 8 字节对齐且随 `cap` 定位 —— 扩容是整块重分配，槽跟着换地方；就地追加则让表作废。
@inline(__always) func _piniStrTableSlot(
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
internal func _piniStrUtf8IsASCII(_ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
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
internal let _piniStrTableLock = NSLock()

/// 取（必要时建）稀疏字素索引表：每 64 个字素一条 `u32` 字节偏移，尾项是总长。
/// 纯 ASCII 与容量不足一个块的短串不建表，直接走整串物化那条退路。
///  注意  建表前先验「Swift 视角的字节数等于头里的长度」：串里有非法 UTF-8 时 `String(decoding:)` 会折成替换符，偏移就对不上。
internal func _piniStrGraphemeTable(_ p: UnsafeMutablePointer<CChar>) -> UnsafePointer<UInt32>? {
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
internal func _piniStrDropTable(_ p: UnsafeRawPointer) {
    guard let slot = _piniStrTableSlot(p), let table = slot.pointee else { return }
    UnsafeMutablePointer<UInt32>(table.assumingMemoryBound(to: UInt32.self)).deallocate()
    slot.pointee = nil
}

/// 线程本地的块缓存：记住上一次物化的 64 字素块及其块内字节偏移表，块内任意下标都是两次数组读。
///  注意  缓存**不保留**源串：保留会让 `rc` 从 1 变 2，就地追加随即退化成每次重分配。
/// 换来的风险是「串释放后同地址被新串复用」，故命中判据里必须比对块内字节 —— 字节相同则偏移必然成立。
internal final class _PiniStrCursor {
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
internal let _piniStrCursorKey: pthread_key_t = {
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
internal func _piniStrCursor() -> _PiniStrCursor {
    if let raw = pthread_getspecific(_piniStrCursorKey) {
        return Unmanaged<_PiniStrCursor>.fromOpaque(raw).takeUnretainedValue()
    }
    let cursor = _PiniStrCursor()
    pthread_setspecific(_piniStrCursorKey, Unmanaged.passRetained(cursor).toOpaque())
    return cursor
}

/// 游标换块：记下持有者、长度与块号；不碰引用计数（见 `_PiniStrCursor` 的注记）。
internal func _piniStrCursorAdopt(
    _ cursor: _PiniStrCursor, _ s: UnsafeMutablePointer<CChar>, length: Int, block: Int, lo: Int
) {
    cursor.owner = UnsafeMutableRawPointer(s)
    cursor.length = length
    cursor.block = block
    cursor.lo = lo
    cursor.count = 0
}

/// 缓存内容与当前载荷是否逐字节相同：不同就说明这一块已经换了（或被复用的地址），不能拿旧偏移去切。
internal func _piniStrCursorMatches(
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
internal func _piniStrCharAtBlocked(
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
internal func _piniStrDup(_ text: String) -> UnsafeMutablePointer<CChar> {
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
internal func _piniStrDup(_ source: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar> {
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
internal func _piniStrFromBytes(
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
internal func _piniStrSwiftString(_ p: UnsafePointer<CChar>) -> String {
    let length = Int(_piniStrLen(p).pointee)
    return String(decoding: UnsafeRawBufferPointer(start: p, count: length), as: UTF8.self)
}

/// 造一条 `rc == 0` 的带头串：进程期常量，`retain` / `release` 都空转，永不归还。
/// 用途是把「无头的 C 串」换成「带头的只读串」，让值域里每一条串读头都是安全的。
internal func _piniStrConstant(_ text: String) -> UnsafeMutablePointer<CChar> {
    let made = _piniStrDup(text)
    _piniStrRC(made).pointee = 0
    return made
}

/// 释放一条**已知带头**的串：计数递减，归零即归还整块。`rc == 0`（只读段常量）空转。
internal func _piniStrReleaseRaw(_ p: UnsafeRawPointer) {
    let rc = _piniStrRC(p)
    guard _piniStrAtomicLoad(rc) > 0 else { return }
    guard _piniAtomicAdd32(rc, -1) == 0 else { return }
    _piniStrDropTable(p)
    pini_fast_free(_piniStrHead(p))
}

/// 拼接后的字素数：两半都已知且边界不可能并簇时直接相加，否则置 -1 交给惰性计算。
///  注意  能跨边界并簇的两条规则都取决于左半末字节：CR × LF（GB3）与 Prepend × Any（GB9b）。
internal func _piniStrMergedGraphemes(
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
internal func _piniStrJoin(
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
internal let _piniStreamLock = NSLock()
nonisolated(unsafe) private var _piniStreamPending: [UInt8] = []
nonisolated(unsafe) private var _piniStreamEOF = false
nonisolated(unsafe) private var _piniStreamOut: UnsafeMutablePointer<CChar>? = nil
nonisolated(unsafe) private var _piniStreamOutCapacity = 0

/// 单帧正文上限：超过即拒绝，防止畸形头部诱发的无界分配。
internal let _piniStreamMaxBody = 16 * 1024 * 1024

/// 等标准输入可读：返回真表示有数据或对端已关闭，返回假表示等待超时。
internal func _piniStreamWait(_ timeoutMs: Int32) -> Bool {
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
internal func _piniStreamReadChunk() -> Int32 {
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
internal func _piniStreamPush(_ bytes: [UInt8]) -> UnsafeMutablePointer<CChar>? {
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
internal final class _PiniStringHandle {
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

