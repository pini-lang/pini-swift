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
// MARK: - 字符内建与宿主环境查询内建的 LLVM 侧运行时段
// 这组名字在解释器侧已有实现、降载侧也已降成 `call` 节点，缺的只有 LLVM 侧符号：缺则 emit 照常产出
// `call`，直到 clang 才以 `use of undefined value` 拒绝。语义一律镜像解释器， 行不通  不另造第二套解释。

/// 把一组 Swift 字符串装成语言层 `Array<String>`：连续缓冲里每槽 8 字节 C 串指针。
internal func _piniStringArray(_ items: [String]) -> UnsafeMutableRawPointer {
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
@inline(__always) func _piniCharIsPointer(_ value: Int64) -> Bool {
    UInt64(bitPattern: value) & 0x8000_0000_0000_0000 != 0
}

@inline(__always) func _piniCharLength(_ value: Int64) -> Int {
    let field = Int((UInt64(bitPattern: value) >> 56) & 0x7F)
    guard field == 127, _piniCharIsPointer(value) else { return field }
    return Int(_piniStrLen(UnsafeRawPointer(_piniCharPointer(value))).pointee)
}

///  注意  地址只保留 48 位（bit 0..47）：当前两个目标的用户态指针满足；
///  Linux arm64 开 52 位虚拟地址时会截断，届时要换掉这套 tag。
@inline(__always) func _piniCharPointer(_ value: Int64) -> UnsafePointer<CChar> {
    UnsafePointer<CChar>(bitPattern: Int(UInt64(bitPattern: value) & 0x00FF_FFFF_FFFF_FFFF))!
}

/// 造一块承载一个长字素的带头串：计数 1、长度按字节写、字素数恒为 1。
///  注意  块与普通串同构（`pini_char_to_heap_string` 的产物也是这一形），故它的份额由串的计数规则管。
internal func _piniCharBlock(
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
internal func _piniCharPack(_ bytes: UnsafePointer<CChar>, _ count: Int) -> Int64 {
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
internal func _piniCharCopyTo(_ value: Int64, _ buffer: UnsafeMutablePointer<CChar>) -> Int {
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
internal enum _PiniIOWriteOutcome {
    case done
    case failure(String)
}

/// 读的共用内核。与写内核分开是因为**成功带载荷** —— 把两者塞进一个枚举会让写侧
/// 多出一个永不出现的 `content` case，而那种 case 迟早会被人当成「写也能返回内容」。
internal enum _PiniIOReadOutcome {
    case content(String)
    case failure(String)
}

internal func _piniWriteFileCore(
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

internal func _piniAppendFileCore(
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

internal func _piniReadFileCore(_ path: UnsafePointer<CChar>?) -> _PiniIOReadOutcome {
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
internal let _piniProgramBaseLock = NSLock()

/// 程序基准的当前值；`nil` = 未注入。
internal func _piniProgramBaseSnapshot() -> String? {
    _piniProgramBaseLock.lock()
    defer { _piniProgramBaseLock.unlock() }
    return _piniProgramBase.map { String(cString: $0) }
}

/// IO 路径的统一解析：`/`、`./`、`../` 开头的路径原样返回，其余拼接程序基准；未注入基准时原样返回
/// ⇒ 相对路径落到进程 CWD。与解释器的 `RuntimeOps.resolveIOPath` 必须同解，故各存一份。
///  注意  `./` / `../` 这一支是豁免：自举仓的相对路径全带 `./`，靠本支在两种基准语义下都落到 CWD。
internal func _piniResolveIOPath(_ path: String) -> String {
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
internal let _piniExeDirLock = NSLock()

/// 可执行文件目录：Darwin 走 `_NSGetExecutablePath`，Linux 读 `/proc/self/exe`，末路取 `argv[0]`。
/// 三路都经一遍软链解析：经 PATH 里的软链调用时，随行资源要落在实体产物旁而不是软链所在目录。
internal func _piniExecutableDirectory() -> String {
    let raw = _piniExecutablePath()
    guard !raw.isEmpty else { return "" }
    let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    return (resolved as NSString).deletingLastPathComponent
}

/// 可执行文件路径的裸取法；拿不到答空串，由调用方转成目录。
internal func _piniExecutablePath() -> String {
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

