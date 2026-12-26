#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif
import Foundation
import PiniSyntax
import PiniSemantics
/// 两个引擎共用的值级操作：标量与文本的运算、内建谓词与展示。
/// 聚合与名义族的操作随各自批次按值表重建，这里不做半套实现。
public enum RuntimeOps {

    /// 可接住 IO 的失败面：只带一句原因，不抛 —— 语言面把它收成 `err` 值，进程继续。
    struct IOFailure: Error {
        let message: String
    }

    static func applyReturnLabels(_ labels: [String?], to value: Value) -> Value {
        guard !labels.isEmpty else { return value }
        guard case .tuple(_, let elements) = value, elements.count == labels.count else { return value }
        return RuntimeOps.relabelled(value, with: labels)
    }

    static func relabelled(_ value: Value, with labels: [String?]) -> Value {
        guard case .tuple(_, let elements) = value else { return value }
        return .tuple(labels: labels, elements: elements)
    }

    /// 字符串判等按 UTF-8 字节序列：与编译通道的「先比长度再 `memcmp`」同一条判据，不做规范等价。
    /// NFD 的 `é`（`65 CC 81`）与预组合的 `é`（`C3 A9`）因此不等 —— 这是规定行为，不是缺陷。
    @inline(__always)
    private static func byteEqual(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    /// 文本面：Char 与 String 共用 UTF-8 字节序列的判据。
    private static func textFace(_ value: Value) -> String? {
        switch value {
        case .string(let text): return text
        case .char(let text): return text
        default: return nil
        }
    }

    /// 字节序：按 UTF-8 字节无符号比较；相等答 0，左短答负，否则答正。
    private static func byteOrdering(_ a: String, _ b: String) -> Int {
        let left = Array(a.utf8), right = Array(b.utf8)
        let shared = min(left.count, right.count)
        for index in 0..<shared {
            if left[index] != right[index] { return left[index] < right[index] ? -1 : 1 }
        }
        if left.count == right.count { return 0 }
        return left.count < right.count ? -1 : 1
    }

    private static func comparisonBool(_ value: Value) throws -> Bool {
        guard case .bool(let flag) = value else {
            throw RuntimeError.typeMismatch(
                expected: "Bool", got: .raw("\(value)"),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        return flag
    }

    /// 元组比较：逐分量递归；相等要求逐分量全等，大小按首个不等分量定，空元组全等。
    private static func tupleBinary(_ l: Value, _ op: BinaryOperator, _ r: Value) throws -> Value? {
        guard case .tuple(_, let left) = l else { return nil }
        guard case .tuple(_, let right) = r else { return nil }
        let isEquality = op == .equal || op == .notEqual
        let isOrdering = op == .lessThan || op == .lessThanOrEqual
            || op == .greaterThan || op == .greaterThanOrEqual
        guard isEquality || isOrdering else { return nil }
        guard left.count == right.count else {
            throw RuntimeError.typeMismatch(
                expected: DiagnosticText.key("E5-003_t04"), got: DiagnosticText("E5-003_t05", ["a0": String(describing: left.count), "a1": String(describing: right.count)]),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        if isEquality {
            var same = true
            for index in left.indices {
                if !(try comparisonBool(binaryValue(left[index], .equal, right[index]))) {
                    same = false
                    break
                }
            }
            return .bool(op == .equal ? same : !same)
        }
        var less = false
        var greater = false
        var allEqual = true
        for index in left.indices {
            let same = try comparisonBool(binaryValue(left[index], .equal, right[index]))
            if same { continue }
            allEqual = false
            less = try comparisonBool(binaryValue(left[index], .lessThan, right[index]))
            greater = try comparisonBool(binaryValue(left[index], .greaterThan, right[index]))
            break
        }
        switch op {
        case .lessThan: return .bool(less)
        case .lessThanOrEqual: return .bool(less || allEqual)
        case .greaterThan: return .bool(greater)
        case .greaterThanOrEqual: return .bool(greater || allEqual)
        default: return .bool(false)
        }
    }

    static func binaryValue(_ l: Value, _ op: BinaryOperator, _ r: Value) throws -> Value {
        if let tupleResult = try tupleBinary(l, op, r) { return tupleResult }
        if let leftText = textFace(l), let rightText = textFace(r) {
            let ordering = byteOrdering(leftText, rightText)
            switch op {
            case .lessThan: return .bool(ordering < 0)
            case .lessThanOrEqual: return .bool(ordering <= 0)
            case .greaterThan: return .bool(ordering > 0)
            case .greaterThanOrEqual: return .bool(ordering >= 0)
            default: break
            }
        }
        switch (l, r, op) {
        case (.int(let a), .int(let b), .plus): return .int(a + b)
        case (.int(let a), .int(let b), .minus): return .int(a - b)
        case (.int(let a), .int(let b), .multiply): return .int(a * b)
        case (.int(let a), .int(let b), .divide):
            if b == 0 { throw RuntimeError.divisionByZero(location: SourceLocation(line: 0, column: 0, fileName: "")) }
            return .int(a / b)
        case (.int(let a), .int(let b), .modulo):
            if b == 0 { throw RuntimeError.divisionByZero(location: SourceLocation(line: 0, column: 0, fileName: "")) }
            return .int(a % b)
        case (.int(let a), .int(let b), .equal): return .bool(a == b)
        case (.int(let a), .int(let b), .notEqual): return .bool(a != b)
        case (.int(let a), .int(let b), .lessThan): return .bool(a < b)
        case (.int(let a), .int(let b), .lessThanOrEqual): return .bool(a <= b)
        case (.int(let a), .int(let b), .greaterThan): return .bool(a > b)
        case (.int(let a), .int(let b), .greaterThanOrEqual): return .bool(a >= b)
        case (.float(let a), .float(let b), .plus): return .float(a + b)
        case (.float(let a), .float(let b), .minus): return .float(a - b)
        case (.float(let a), .float(let b), .multiply): return .float(a * b)
        case (.float(let a), .float(let b), .divide): return .float(a / b)
        // F64 同型比较六算符，与 int 分派形态一致：`==` / `!=` / `<` / `<=` / `>` / `>=`。
        // 缺一条就会落到 `default` 抛 `typeMismatch`，F64 于是只能算不能比。
        case (.float(let a), .float(let b), .equal): return .bool(a == b)
        case (.float(let a), .float(let b), .notEqual): return .bool(a != b)
        case (.float(let a), .float(let b), .lessThan): return .bool(a < b)
        case (.float(let a), .float(let b), .lessThanOrEqual): return .bool(a <= b)
        case (.float(let a), .float(let b), .greaterThan): return .bool(a > b)
        case (.float(let a), .float(let b), .greaterThanOrEqual): return .bool(a >= b)
        case (.string(let a), .string(let b), .plus): return .string(a + b)
        // `Char` 搭 `String` 的车：凡 `String` 支持的算符，`Char` 参与时行为一致（拼接出 `String`、比较按字素内容）。
        // 分派按值 case 的元组形状做，`Char` 与 `String` 是两个 case ⇒ 3 算符 × 3 组合写全。
        // 漏写会落到 `default: throw`，编译器同样不报 —— 只能按清单逐处勾。
        case (.char(let a), .char(let b), .plus): return .string(a + b)
        case (.char(let a), .string(let b), .plus): return .string(a + b)
        case (.string(let a), .char(let b), .plus): return .string(a + b)
        case (.string(let a), .string(let b), .equal): return .bool(byteEqual(a, b))
        case (.char(let a), .char(let b), .equal): return .bool(byteEqual(a, b))
        case (.char(let a), .string(let b), .equal): return .bool(byteEqual(a, b))
        case (.string(let a), .char(let b), .equal): return .bool(byteEqual(a, b))
        case (.string(let a), .string(let b), .notEqual): return .bool(!byteEqual(a, b))
        case (.char(let a), .char(let b), .notEqual): return .bool(!byteEqual(a, b))
        case (.char(let a), .string(let b), .notEqual): return .bool(!byteEqual(a, b))
        case (.string(let a), .char(let b), .notEqual): return .bool(!byteEqual(a, b))
        case (.bool(let a), .bool(let b), .equal): return .bool(a == b)
        case (.bool(let a), .bool(let b), .notEqual): return .bool(a != b)
        case (.bool(let a), .bool(let b), .and): return .bool(a && b)
        case (.bool(let a), .bool(let b), .or): return .bool(a || b)
        // 带标签值按标签与载荷逐项比，与宿主的结构比较同向；标签的语义由静态类型定。
        case (.tagged(let at, let ap, _), .tagged(let bt, let bp, _), .equal):
            return .bool(at == bt && ap == bp)
        case (.tagged(let at, let ap, _), .tagged(let bt, let bp, _), .notEqual):
            return .bool(at != bt || ap != bp)
        case (.enumValue(let an, let at, let ap), .enumValue(let bn, let bt, let bp), .equal):
            return .bool(an == bn && at == bt && ap == bp)
        case (.enumValue(let an, let at, let ap), .enumValue(let bn, let bt, let bp), .notEqual):
            return .bool(an != bn || at != bt || ap != bp)
        case (.int(let a), .int(let b), .bitwiseAnd): return .int(a & b)
        case (.int(let a), .int(let b), .bitwiseOr): return .int(a | b)
        case (.int(let a), .int(let b), .bitwiseXor): return .int(a ^ b)
        case (.int(let a), .int(let b), .leftShift): return .int(a << b)
        case (.int(let a), .int(let b), .rightShift): return .int(a >> b)
        default:
            throw RuntimeError.typeMismatch(
                expected: "compatible", got: .raw("\(l), \(r)"),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
    }

    static func builtinAbs(_ value: Value) throws -> Value {
        switch value {
        case .int(let v):
            // `Int.min` 没有可表示的绝对值：不先挡住，`abs(Int.min)` 会因整数溢出触发陷阱。
            if v == .min {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r79", ["a0": String(describing: v)]),
                    location: SourceLocation(line: 0, column: 0, fileName: "")
                )
            }
            return .int(abs(v))
        case .float(let v): return .float(abs(v))
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r80"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
    }

    /// `F64(value)` —— 数值构造函数（`BuiltinRegistry` 的 `F64`，`value` 组）。
    /// 浮点原样返回，整数拓宽；IR 执行器与 AST 走查同守这条规则。
    static func builtinF64(_ value: Value) throws -> Value {
        switch value {
        case .float(let f): return .float(f)
        case .int(let i): return .float(Double(i))
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r81"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
    }

    static func builtinCos(_ value: Value) throws -> Value {
        return .float(cos(try trigArgument(value, name: "cos")))
    }

    static func builtinMax(_ a: Value, _ b: Value) throws -> Value {
        switch (a, b) {
        case (.int(let x), .int(let y)): return .int(Swift.max(x, y))
        case (.float(let x), .float(let y)): return .float(Swift.max(x, y))
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r82"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
    }

    static func builtinMin(_ a: Value, _ b: Value) throws -> Value {
        switch (a, b) {
        case (.int(let x), .int(let y)): return .int(Swift.min(x, y))
        case (.float(let x), .float(let y)): return .float(Swift.min(x, y))
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r82"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
    }

    static func builtinSin(_ value: Value) throws -> Value {
        return .float(sin(try trigArgument(value, name: "sin")))
    }

    static func builtinSqrt(_ value: Value) throws -> Value {
        switch value {
        case .int(let v): return .float(sqrt(Double(v)))
        case .float(let v): return .float(sqrt(v))
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r83"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
    }

    /// 取回：C 串复制成 Pini 串。空指针按空串处理，与运行时段 `pini_str_dup` 同一约定。
    /// 非法 UTF-8 在解释器侧换成 U+FFFD（Swift 串只能持合法 Unicode），LLVM 侧原样搬字节。
    static func stringFromCString(_ value: Value) throws -> Value {
        if case .null = value { return .string("") }
        guard case .rawPointer(let rp) = value else {
            throw RuntimeError.typeMismatch(
                expected: DiagnosticText.key("E5-003_t06"), got: .raw(String(describing: value)),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        let length = strlen(rp.pointer.assumingMemoryBound(to: CChar.self))
        let bytes = UnsafeBufferPointer(
            start: rp.pointer.assumingMemoryBound(to: UInt8.self), count: length)
        return .string(String(decoding: bytes, as: UTF8.self))
    }

    static func decodePointer(_ rp: RawPointerValue) throws -> Value {
        let loc = SourceLocation(line: 0, column: 0, fileName: "<builtin>")
        guard let elem = rp.elemType else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r84"), location: loc)
        }
        switch elem {
        case .simple(let name, _):
            // 元素类型只能来自 `CPointerTarget` 的标量表：检查期已挡住表外名字，
            // 这里再挡一次，让「表里有、解码没写」在运行时立刻显形，而不是按错宽度读。
            guard CPointerTarget.width(of: name) != nil else {
                throw RuntimeError.invalidOperation(reason: DiagnosticText("E5-006_r85", ["a0": String(describing: name)]), location: loc)
            }
            switch name {
            case "I8", "U8": return .int(Int(rp.pointer.load(as: Int8.self)))
            case "I32": return .int(Int(rp.pointer.load(as: Int32.self)))
            case "I64", "U64": return .int(rp.pointer.load(as: Int.self))
            case "F64": return .float(rp.pointer.load(as: Double.self))
            case "Bool": return .bool(rp.pointer.load(as: Bool.self))
            default:
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r86", ["a0": String(describing: name)]), location: loc)
            }
        case .pointer:
            let p = rp.pointer.load(as: UnsafeMutableRawPointer.self)
            return .rawPointer(RawPointerValue(pointer: p, elemType: elem, freesMemory: false))
        default:
            throw RuntimeError.invalidOperation(reason: DiagnosticText("E5-006_r85", ["a0": String(describing: elem.describe())]), location: loc)
        }
    }

    /// 经指针读：槽指针读绑定当前值，裸指针按元素类型解码。
    static func loadThrough(_ rp: RawPointerValue) throws -> Value {
        if let slot = rp.slot { return try slot.read() }
        return try decodePointer(rp)
    }

    /// 经指针写：槽指针写回绑定，裸指针按元素类型编码。
    /// 槽形态按值直接落槽 —— 结构体的值拷贝由存储点的 `adopt` 承担，不在这里再拷一次。
    static func storeThrough(_ rp: RawPointerValue, value: Value) throws {
        if let slot = rp.slot {
            try slot.write(value)
            return
        }
        try encode(value, to: rp.pointer, type: rp.elemType)
    }

    static func encode(_ value: Value, to ptr: UnsafeMutableRawPointer, type: TypeAnnotation?) throws {
        let loc = SourceLocation(line: 0, column: 0, fileName: "<builtin>")
        guard let elem = type else {
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r87"), location: loc)
        }
        switch elem {
        case .simple(let name, _):
            // 与 `decodePointer` 同一道表检查：写入宽度必须是表里登记的那个，
            // 表外名字在检查期就该被拒，走到这里说明判据有漏。
            guard CPointerTarget.width(of: name) != nil else {
                throw RuntimeError.invalidOperation(reason: DiagnosticText("E5-006_r88", ["a0": String(describing: name)]), location: loc)
            }
            switch name {
            case "I8", "U8":
                guard case .int(let i) = value else { throw Self.typeMismatch(name: name, value: value, loc: loc) }
                ptr.storeBytes(of: Int8(truncatingIfNeeded: i), as: Int8.self)
            case "I32":
                guard case .int(let i) = value else { throw Self.typeMismatch(name: name, value: value, loc: loc) }
                ptr.storeBytes(of: Int32(truncatingIfNeeded: i), as: Int32.self)
            case "I64", "U64":
                guard case .int(let i) = value else { throw Self.typeMismatch(name: name, value: value, loc: loc) }
                ptr.storeBytes(of: i, as: Int.self)
            case "F64":
                guard case .float(let f) = value else { throw Self.typeMismatch(name: name, value: value, loc: loc) }
                ptr.storeBytes(of: f, as: Double.self)
            case "Bool":
                guard case .bool(let b) = value else { throw Self.typeMismatch(name: name, value: value, loc: loc) }
                ptr.storeBytes(of: b, as: Bool.self)
            default:
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r89", ["a0": String(describing: name)]), location: loc)
            }
        case .pointer:
            guard case .rawPointer(let rp) = value else { throw Self.typeMismatch(name: "*\(elem.describe())", value: value, loc: loc) }
            ptr.storeBytes(of: rp.pointer, as: UnsafeMutableRawPointer.self)
        default:
            throw RuntimeError.invalidOperation(reason: DiagnosticText("E5-006_r88", ["a0": String(describing: elem.describe())]), location: loc)
        }
    }

    static func intArg(_ args: [Value], name: String, offset: Int = 0) throws -> Int {
        guard args.count > offset else {
            throw RuntimeError.argumentCountMismatch(
                name: name, expected: offset + 1, got: args.count,
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        guard case .int(let v) = args[offset] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r90", ["a0": String(describing: name), "a1": String(describing: offset + 1)]),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        return v
    }

    /// shim 认的形参形状。声明逐位相容才走 shim：借出的 `String` 与 `*T` 不是一个形状，
    /// 按名字硬套会把合法声明拒掉。
    enum ShimShape {
        case pointer, string, integer, boolean, floating

        func matches(_ type: FFIType) -> Bool {
            switch (self, type) {
            case (.pointer, .pointer), (.string, .cString), (.boolean, .boolean), (.floating, .f64):
                return true
            case (.integer, .i8), (.integer, .u8), (.integer, .i32), (.integer, .i64), (.integer, .u64):
                return true
            default:
                return false
            }
        }
    }

    /// 一条 shim：形状与实现捆在一起，命中判据因此只有一处，不会名字对上了形状没对上。
    struct LibcShim {
        let shape: [ShimShape]
        let body: ([Value]) throws -> Value

        func serves(_ params: [FFIType]) -> Bool {
            shape.count == params.count && zip(shape, params).allSatisfy { $0.matches($1) }
        }
    }

    /// 名字与声明形状都对上才给实现；否则调用方落到通用 thunk。
    static func libcShim(named name: String, params: [FFIType]) -> (([Value]) throws -> Value)? {
        guard let shim = libcShims[name], shim.serves(params) else { return nil }
        return shim.body
    }

    nonisolated(unsafe) static let libcShims: [String: LibcShim] = {
        var shims: [String: LibcShim] = [:]
        #if canImport(Darwin) || canImport(Glibc)
            let loc = SourceLocation(line: 0, column: 0, fileName: "<builtin>")

            // malloc(size: U64) -> *U8：C 语义——内存归用户，free 释放。
            shims["malloc"] = LibcShim(shape: [.integer]) { args in
                let n = try RuntimeOps.intArg(args, name: "malloc")
                guard let p = malloc(n) else {
                    throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r91"), location: loc)
                }
                return .rawPointer(
                    RawPointerValue(
                        pointer: p,
                        elemType: .simple(name: "U8", location: loc),
                        freesMemory: false
                    ))
            }

            // free(p: *U8) -> ()：C 语义。
            shims["free"] = LibcShim(shape: [.pointer]) { args in
                let p = try RuntimeOps.ptrArg(args, name: "free", self: nil)
                free(p.pointer)
                return .null
            }

            // pini_parse_double(text: String) -> F64：编译期浮点字面量取值，与宿主 `Double(text)` 同舍入。
            shims["pini_parse_double"] = LibcShim(shape: [.string]) { args in
                guard case .string(let text) = args[0] else {
                    throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r92"), location: loc)
                }
                guard let value = Double(text) else {
                    throw RuntimeError.invalidOperation(reason: DiagnosticText("E5-006_r93", ["a0": String(describing: text)]), location: loc)
                }
                return .float(value)
            }

            // pini_double_bits(value: F64) -> I64：位模式，发射侧据此写十六进制常量。
            shims["pini_double_bits"] = LibcShim(shape: [.floating]) { args in
                guard case .float(let value) = args[0] else {
                    throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r94"), location: loc)
                }
                return .int(Int(bitPattern: UInt(value.bitPattern)))
            }

            // memcpy(dst: *U8, src: *U8, n: U64) -> *U8：复制 n 个字节，返回 dst。
            shims["memcpy"] = LibcShim(shape: [.pointer, .pointer, .integer]) { args in
                guard args.count >= 3 else { throw RuntimeError.argumentCountMismatch(name: "memcpy", expected: 3, got: args.count, location: loc) }
                guard case .rawPointer(let dst) = args[0] else { throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r95"), location: loc) }
                guard case .rawPointer(let src) = args[1] else { throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r96"), location: loc) }
                let n = try RuntimeOps.intArg(args, name: "memcpy", offset: 2)
                memcpy(dst.pointer, src.pointer, n)
                return args[0]
            }

            // memset(p: *U8, v: I32, n: U64) -> *U8：把 n 个字节置为 v 的低 8 位，返回 p。
            shims["memset"] = LibcShim(shape: [.pointer, .integer, .integer]) { args in
                guard args.count >= 3 else { throw RuntimeError.argumentCountMismatch(name: "memset", expected: 3, got: args.count, location: loc) }
                guard case .rawPointer(let p) = args[0] else { throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r97"), location: loc) }
                let v = try RuntimeOps.intArg(args, name: "memset", offset: 1)
                let n = try RuntimeOps.intArg(args, name: "memset", offset: 2)
                memset(p.pointer, Int32(truncatingIfNeeded: v), n)
                return args[0]
            }

            // strlen(s: *U8) -> U64：数到第一个 NUL，长度不含结尾符。
            shims["strlen"] = LibcShim(shape: [.pointer]) { args in
                let p = try RuntimeOps.ptrArg(args, name: "strlen", self: nil)
                let s = p.pointer.assumingMemoryBound(to: CChar.self)
                return .int(strlen(s))
            }

            // puts(s: *U8) -> I32：向 stdout 写一行 C 字符串。
            shims["puts"] = LibcShim(shape: [.pointer]) { args in
                let p = try RuntimeOps.ptrArg(args, name: "puts", self: nil)
                let s = p.pointer.assumingMemoryBound(to: CChar.self)
                let r = puts(s)
                return .int(Int(r))
            }

            // strcmp(a: *U8, b: *U8) -> I32：按字节序比较，返回负、零或正。
            shims["strcmp"] = LibcShim(shape: [.pointer, .pointer]) { args in
                guard args.count >= 2 else { throw RuntimeError.argumentCountMismatch(name: "strcmp", expected: 2, got: args.count, location: loc) }
                guard case .rawPointer(let a) = args[0] else { throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r98"), location: loc) }
                guard case .rawPointer(let b) = args[1] else { throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r99"), location: loc) }
                let r = strcmp(
                    a.pointer.assumingMemoryBound(to: CChar.self),
                    b.pointer.assumingMemoryBound(to: CChar.self))
                return .int(Int(r))
            }

            // toCString(s: String) -> *U8：把 Pini 字符串转成 null 结尾的 C 字符串（malloc 分配，用户 free）。
            shims["toCString"] = LibcShim(shape: [.string]) { args in
                guard args.count >= 1 else { throw RuntimeError.argumentCountMismatch(name: "toCString", expected: 1, got: args.count, location: loc) }
                guard case .string(let s) = args[0] else {
                    throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r100"), location: loc)
                }
                let bytes = Array(s.utf8)
                guard let ptr = malloc(bytes.count + 1) else {
                    throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r101"), location: loc)
                }
                if bytes.count > 0 { memcpy(ptr, bytes, bytes.count) }
                ptr.advanced(by: bytes.count).storeBytes(of: 0, as: UInt8.self)  // null terminator
                return .rawPointer(
                    RawPointerValue(
                        pointer: ptr,
                        elemType: .simple(name: "U8", location: loc),
                        freesMemory: false
                    ))
            }
        #endif
        return shims
    }()

    static func ptrArg(_ args: [Value], name: String, self: AnyObject?) throws -> RawPointerValue {
        guard !args.isEmpty else {
            throw RuntimeError.argumentCountMismatch(
                name: name, expected: 1, got: args.count,
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        guard case .rawPointer(let rp) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r102", ["a0": String(describing: name)]),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        // 槽指针的地址只是占位：交给 C 会让外部读到垃圾，宁可在这里拒绝。
        if rp.slot != nil {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r103", ["a0": String(describing: name)]),
                location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
        return rp
    }

    /// 值的类型名，报错措辞用：只答本层读得出的，聚合答种类。
    static func describeValueKind(_ value: Value) -> String {
        switch value {
        case .int: return "I32"
        case .float: return "F64"
        case .string: return "String"
        case .char: return "Char"
        case .bool: return "Bool"
        case .tuple: return "Tuple"
        case .tagged(_, _, let name): return name ?? "Tagged"
        case .enumValue(let caseName, _, _): return caseName
        case .collection: return "Collection"
        case .record: return "Record"
        case .closure: return "Closure"
        case .cell: return "Cell"
        case .weakRef: return "WeakRef"
        case .lazyRef: return "LazyRef"
        case .rawPointer: return "Pointer"
        case .mutex: return "Mutex"
        case .atomic: return "Atomic"
        case .chan: return "Chan"
        case .condvar: return "Condvar"
        case .future: return "Future"
        case .null: return "Null"
        }
    }

    // 运行时段有一份同规则实现（`_piniResolveIOPath`），两侧必须同解：同一份源码在两通道上要落到同一个文件。
    // `./` / `../` 这一支是**豁免**：自举仓的相对路径全带 `./` 前缀，拼上基准会全线失守。
    static func resolveIOPath(_ path: String, programBase: String?) -> String {
        if path.hasPrefix("/") { return path }
        if path.hasPrefix("./") || path.hasPrefix("../") { return path }
        guard let base = programBase else { return path }
        return base + "/" + path
    }

    /// `writeFile(path, content)`：整份写入、就地截断。失败即陷阱，文案与运行时段同一句。
    /// 与 `appendFile` 分成两条：目标已存在时两者语义相反，合成一个开关迟早写错一侧。
    static func writeFile(
        _ path: String, content: String, programBase: String?, location: SourceLocation
    ) throws {
        let target = resolveIOPath(path, programBase: programBase)
        do {
            try content.write(toFile: target, atomically: false, encoding: .utf8)
        } catch {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r104", ["a0": String(describing: target), "a1": String(describing: error.localizedDescription)]),
                location: location)
        }
    }

    /// `appendFile(path, content)`：POSIX `"a"` —— 不截断，目标不存在即创建。
    /// 打开与写出分两段报错，措辞照运行时段，两通道的失败串因此相同。
    static func appendFile(
        _ path: String, content: String, programBase: String?, location: SourceLocation
    ) throws {
        let target = resolveIOPath(path, programBase: programBase)
        guard let handle = fopen(target, "a") else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r105", ["a0": String(describing: target), "a1": String(describing: String(cString: strerror(errno)))]),
                location: location)
        }
        defer { fclose(handle) }
        let bytes = Array(content.utf8)
        if !bytes.isEmpty {
            let written = bytes.withUnsafeBufferPointer {
                fwrite($0.baseAddress, 1, bytes.count, handle)
            }
            if written != bytes.count {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r106", ["a0": String(describing: target), "a1": String(describing: String(cString: strerror(errno)))]),
                    location: location)
            }
        }
    }

    /// `renameFile(path, newPath)`：同盘原子改名，目标已存在由改名替换；失败即陷阱。
    /// 两路径各按同一套基准解析，与 `writeFile` 同规。
    static func renameFile(
        _ path: String, newPath: String, programBase: String?, location: SourceLocation
    ) throws {
        let source = resolveIOPath(path, programBase: programBase)
        let target = resolveIOPath(newPath, programBase: programBase)
        let result: Int32
        #if canImport(Darwin)
        result = Darwin.rename(source, target)
        #else
        result = Glibc.rename(source, target)
        #endif
        if result != 0 {
            throw RuntimeError.invalidOperation(
                reason:
                    DiagnosticText("E5-006_r107", ["a0": String(describing: source), "a1": String(describing: target), "a2": String(describing: String(cString: strerror(errno)))]),
                location: location)
        }
    }

    /// `readFile(path)`：整份读成文本；读不到即陷阱。
    /// 发射通道的陷阱文案是通用句（路径不进常量），这里带路径 —— 判据只看退出码与是否报错，不比逐字。
    static func readFile(
        _ path: String, programBase: String?, location: SourceLocation
    ) throws -> String {
        let target = resolveIOPath(path, programBase: programBase)
        do {
            return try String(contentsOfFile: target, encoding: .utf8)
        } catch {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r108", ["a0": String(describing: target), "a1": String(describing: error.localizedDescription)]),
                location: location)
        }
    }

    /// `readLine()`：从标准输入读一行，保留行终止符；输入耗尽给空串。
    /// 上限二百五十五字节，按字节截断 —— 与运行时段的 `pini_read_line` 同口径。
    static func readLine() -> String {
        var bytes: [UInt8] = []
        while bytes.count < 255 {
            let next = getchar()
            if next == EOF { break }
            bytes.append(UInt8(truncatingIfNeeded: next))
            if next == 0x0A { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 可接住的读：失败把原因交回调用方，不抛 —— 语言面收 `err` 值，进程继续。
    /// 与 `readFile` 同一条路径解析，两条路落到同一个文件。
    static func tryReadFile(
        _ path: String, programBase: String?
    ) -> Result<String, IOFailure> {
        let target = resolveIOPath(path, programBase: programBase)
        do {
            return .success(try String(contentsOfFile: target, encoding: .utf8))
        } catch {
            return .failure(
                IOFailure(message: "IO 错误: 无法读取文件 \(target): \(error.localizedDescription)"))
        }
    }

    /// 可接住的写：整份截断写，失败只回原因。与 `writeFile` 同一个调用，差别只在失败去向。
    static func tryWriteFile(
        _ path: String, content: String, programBase: String?
    ) -> Result<Void, IOFailure> {
        let target = resolveIOPath(path, programBase: programBase)
        do {
            try content.write(toFile: target, atomically: false, encoding: .utf8)
            return .success(())
        } catch {
            return .failure(
                IOFailure(message: "IO 错误: 无法写入文件 \(target): \(error.localizedDescription)"))
        }
    }

    /// 可接住的追加：POSIX `"a"`，打开与写出分两段报错；措辞与 `appendFile` 同源。
    static func tryAppendFile(
        _ path: String, content: String, programBase: String?
    ) -> Result<Void, IOFailure> {
        let target = resolveIOPath(path, programBase: programBase)
        guard let handle = fopen(target, "a") else {
            return .failure(
                IOFailure(
                    message:
                        "IO 错误: 无法打开文件以追加 \(target): \(String(cString: strerror(errno)))"))
        }
        defer { fclose(handle) }
        let bytes = Array(content.utf8)
        if !bytes.isEmpty {
            let written = bytes.withUnsafeBufferPointer {
                fwrite($0.baseAddress, 1, bytes.count, handle)
            }
            if written != bytes.count {
                return .failure(
                    IOFailure(
                        message:
                            "IO 错误: 无法追加到文件 \(target): \(String(cString: strerror(errno)))"))
            }
        }
        return .success(())
    }

    /// 展示：标量与文本直接拼，聚合读表展开。
    /// 带标签值只给出标签与载荷 —— 用例名在静态类型里，值本身不带。
    static func stringifyValue(_ value: Value, tables: ValueTables) -> String {
        switch value {
        case .int(let v): return String(v)
        case .float(let v): return String(v)
        case .string(let v): return v
        // `Char` 直接打印字符本身，不加引号也不加括号；值层对 `s[i]` 一直如此。
        case .char(let v): return v
        case .bool(let v): return String(v)
        case .null: return "null"
        case .tuple(let labels, let vs):
            // 命名元组显示为 `[商: 2, 余: 1]`，位置元组保持 `[2, 1]`。
            return "["
                + vs.enumerated().map { i, v in
                    let prefix = (labels.indices.contains(i) && labels[i] != nil) ? "\(labels[i]!): " : ""
                    return (i > 0 ? ", " : "") + prefix + stringifyValue(v, tables: tables)
                }.joined() + "]"
        case .tagged(let tag, let payloads, let name):
            let shown = name ?? "\(tag)"
            guard !payloads.isEmpty else { return shown }
            let inner = payloads.map { stringifyValue($0, tables: tables) }.joined(separator: ", ")
            return "\(shown)(\(inner))"
        case .enumValue(let caseName, _, let payloads):
            guard !payloads.isEmpty else { return caseName }
            let inner = payloads.map { stringifyValue($0, tables: tables) }.joined(separator: ", ")
            return "\(caseName)(\(inner))"
        case .collection(let index):
            guard let items = tables.items(of: .collection(index)) else { return "[]" }
            return renderContainer(items, kind: tables.containerKind(index), tables: tables)
        case .record(let index):
            guard let fields = tables.fields(of: .record(index)) else { return "{}" }
            let names = tables.fieldNames(of: .record(index))
            return renderRecord(
                fields, names: names, name: tables.typeName(of: .record(index)) ?? "", tables: tables)
        case .closure: return "<closure>"
        case .cell(let index):
            guard let inner = tables.cellValue(index) else { return "null" }
            return stringifyValue(inner, tables: tables)
        case .weakRef:
            return "WeakRef"
        case .lazyRef:
            return "LazyRef"
        case .future(let fv):
            if fv.isResolved, let result = fv.result {
                return "Future(\(stringifyValue(result, tables: tables)))"
            }
            return "<pending Future>"
        case .rawPointer(let rp):
            // 指针打印为 `*T@0x...`：元素类型加地址。
            let t = rp.elemType.map { $0.describe() } ?? "?"
            return "*\(t)@\(rp.pointer)"
        // 同步原语句柄只暴露种类名，不泄露地址 —— 与发射通道的固定文本同口径。
        case .mutex: return "Mutex"
        case .atomic: return "Atomic"
        case .chan: return "Chan"
        case .condvar: return "Condvar"
        }
    }

    /// 容器展示：数组方括号、字典花括号带冒号、集合花括号；字典元素表按键值成对平铺。
    private static func renderContainer(_ items: [Value], kind: Int, tables: ValueTables) -> String {
        if kind == ValueTables.kindDict {
            var parts: [String] = []
            var i = 0
            while i + 1 < items.count {
                let key = stringifyValue(items[i], tables: tables)
                let value = stringifyValue(items[i + 1], tables: tables)
                parts.append("\(key): \(value)")
                i += 2
            }
            return "{" + parts.joined(separator: ", ") + "}"
        }
        let body = items.map { stringifyValue($0, tables: tables) }.joined(separator: ", ")
        return kind == ValueTables.kindSet ? "{" + body + "}" : "[" + body + "]"
    }

    /// 记录展示：字段按名排序，保证两条通道逐字节一致（字典迭代序不确定）。
    private static func renderRecord(
        _ fields: [String: Value], names: [String], name: String, tables: ValueTables
    ) -> String {
        // 声明序优先；没有声明序（测试手搭）才退回按名排序，两条通道的展示顺序才稳定。
        let ordered: [(String, Value)]
        if names.isEmpty {
            ordered = fields.sorted { $0.key < $1.key }
        } else {
            ordered = names.compactMap { key in fields[key].map { (key, $0) } }
        }
        let body = ordered.map { "\($0.0): " + stringifyValue($0.1, tables: tables) }
            .joined(separator: ", ")
        return "\(name){\(body)}"
    }

    static func trigArgument(_ value: Value, name: String) throws -> Double {
        switch value {
        case .int(let i): return Double(i)
        case .float(let f): return f
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r109", ["a0": String(describing: name)]),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
    }

    static func tupleElement(_ value: Value, index: Int, location: SourceLocation) throws -> Value {
        guard case .tuple(_, let elements) = value else {
            throw RuntimeError.typeMismatch(
                expected: "tuple", got: .raw(RuntimeOps.describeValueKind(value)), location: location)
        }
        guard index >= 0 && index < elements.count else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r110", ["a0": String(describing: index), "a1": String(describing: elements.count)]),
                location: location
            )
        }
        return elements[index]
    }

    static func typeMismatch(name: String, value: Value, loc: SourceLocation) -> RuntimeError {
        RuntimeError.invalidOperation(
            reason: DiagnosticText("E5-006_r111", ["a0": String(describing: name)], nested: ["a1": Self.valueKindName(value)]), location: loc)
    }

    static func unaryValue(_ op: UnaryOperator, _ v: Value) throws -> Value {
        switch (op, v) {
        case (.minus, .int(let a)): return .int(-a)
        case (.plus, .int(let a)): return .int(a)
        case (.not, .bool(let a)): return .bool(!a)
        case (.increment, .int(let a)): return .int(a + 1)
        case (.decrement, .int(let a)): return .int(a - 1)
        case (.bitwiseNot, .int(let a)): return .int(~a)
        case (.minus, .float(let a)): return .float(-a)
        case (.plus, .float(let a)): return .float(a)
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r112"), location: SourceLocation(line: 0, column: 0, fileName: ""))
        }
    }

    static func valueKindName(_ v: Value) -> DiagnosticText {
        switch v {
        case .int: return .raw("int")
        case .float: return .raw("float")
        case .bool: return .raw("bool")
        case .string: return .raw("string")
        case .char: return .raw("char")
        case .rawPointer: return DiagnosticText.key("E5-003_t02")
        default: return DiagnosticText.key("E5-006_t01")
        }
    }

    /// `tempByteToInt` — U8 的数值（0..255）转 I32；不做符号扩展。
    static func builtinTempByteToInt(_ args: [Value]) throws -> Value {
        guard case .int(let value) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r113"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        return .int(value & 0xFF)
    }

    /// `tempIntToByte` — 取低 8 位；负值同样按补码截断。
    static func builtinTempIntToByte(_ args: [Value]) throws -> Value {
        guard case .int(let value) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r114"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        return .int(value & 0xFF)
    }

    /// `chr` —— 码点转 `Char`。
    /// 越界（负数、超过标量上限或落在代理区）按越界 `s[i]` 那样报错。
    /// `Char` 恒持一个字素，没有表示「空」的哨兵值。
    static func builtinChr(_ args: [Value]) throws -> Value {
        guard case .int(let code) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r115"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        guard code >= 0, code <= 0x10FFFF, !(0xD800...0xDFFF).contains(code),
            let scalar = UnicodeScalar(UInt32(code))
        else {
            throw RuntimeError.indexOutOfRange(
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        return .char(String(scalar))
    }

    /// `ord` —— 首个 Unicode 标量的码点；多标量字素取首个。
    /// 这个签名拿不到「空」值，所以守卫只是兜底而不是断言。
    /// 对良类型的 `Char` 不可达；测试塞进来的 `null` 应读成错误，而不是崩掉。
    static func builtinOrd(_ args: [Value]) throws -> Value {
        guard case .char(let c) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r116"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        guard let first = c.unicodeScalars.first else { return .int(-1) }
        return .int(Int(first.value))
    }

    /// `is_letter` —— 首字符是否为 Unicode 字母。
    /// `Char` 不存在空值情形，守卫只兜 `null` 零值，返回 false。
    static func builtinIsLetter(_ args: [Value]) throws -> Value {
        guard case .char(let c) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r117"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        guard let first = c.first else { return .bool(false) }
        return .bool(first.isLetter)
    }

    /// `is_number` —— 首字符的 Unicode 数字属性，是 `\p{N}` 的严格超集，
    /// 与宿主 `Character.isNumber` 一致。
    static func builtinIsNumber(_ args: [Value]) throws -> Value {
        guard case .char(let c) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r118"),
                location: SourceLocation(line: 0, column: 0, fileName: "")
            )
        }
        guard let first = c.first else { return .bool(false) }
        return .bool(first.isNumber)
    }

    /// 按名调用的内建：降载没有把它们收成节点，执行器按名字查这张表。
    /// 名字与签名只有一份清单，发射通道的 `pini_<名字>` 与这里逐项对齐。
    /// 原子格：8 字节格由 `AtomicCellValue` 持有，读改写一律 `seq_cst`；窄类型由调用点收放。
    private static func cellOf(_ args: [Value], at index: Int, name: String) throws -> AtomicCellValue {
        guard index < args.count, case .atomic(let box) = args[index] else {
            throw typeMismatch(
                name: name, value: index < args.count ? args[index] : .null,
                loc: IRExecutor.noLocation)
        }
        return box
    }

    private static func wordOf(_ args: [Value], at index: Int, name: String) throws -> Int64 {
        guard index < args.count else {
            throw typeMismatch(name: name, value: .null, loc: IRExecutor.noLocation)
        }
        switch args[index] {
        case .int(let v): return Int64(v)
        case .bool(let flag): return flag ? 1 : 0
        default:
            throw typeMismatch(name: name, value: args[index], loc: IRExecutor.noLocation)
        }
    }

    /// 原子四法与构造：与运行时段同口径，收发一律 8 字节，窄类型由调用点收放。
    /// `add` 答加完之后的值、`cas` 答布尔；读写都走 `AtomicCellValue` 的 `seq_cst` 原语。
    nonisolated(unsafe) static let atomicBuiltins: [String: ([Value]) throws -> Value] = [
        "AtomicI32": { args in .atomic(AtomicCellValue(try wordOf(args, at: 0, name: "AtomicI32"))) },
        "AtomicI64": { args in .atomic(AtomicCellValue(try wordOf(args, at: 0, name: "AtomicI64"))) },
        "AtomicBool": { args in .atomic(AtomicCellValue(try wordOf(args, at: 0, name: "AtomicBool"))) },
        "load": { args in
            let cell = try cellOf(args, at: 0, name: "load")
            return .int(Int(cell.load()))
        },
        /// 布尔原子的读：格上存的是 0 / 1，值层却要答 `true` / `false` —— 故与 `load` 分名。
        "loadBool": { args in
            let cell = try cellOf(args, at: 0, name: "loadBool")
            return .bool(cell.load() != 0)
        },
        "store": { args in
            let cell = try cellOf(args, at: 0, name: "store")
            cell.store(try wordOf(args, at: 1, name: "store"))
            return .null
        },
        "add": { args in
            let cell = try cellOf(args, at: 0, name: "add")
            let delta = try wordOf(args, at: 1, name: "add")
            return .int(Int(cell.add(delta)))
        },
        "cas": { args in
            let cell = try cellOf(args, at: 0, name: "cas")
            let want = try wordOf(args, at: 1, name: "cas")
            let next = try wordOf(args, at: 2, name: "cas")
            return .bool(cell.compareExchange(expected: want, desired: next))
        },
    ]

    /// 互斥锁构造：语言面 `Mutex()` 零参直构，句柄由本层持有。
    nonisolated(unsafe) static let syncBuiltins: [String: ([Value]) throws -> Value] = [
        "Mutex": { args in
            guard args.isEmpty else {
                throw typeMismatch(
                    name: "Mutex", value: args[0], loc: IRExecutor.noLocation)
            }
            return .mutex(MutexValue())
        }
    ]

    nonisolated(unsafe) static let namedBuiltins: [String: ([Value]) throws -> Value] = [
        "sqrt": { args in try builtinSqrt(args[0]) },
        "cos": { args in try builtinCos(args[0]) },
        "sin": { args in try builtinSin(args[0]) },
        // 降载把 `sin` / `cos` 收成 LLVM intrinsic 名，执行器按同一张表应答这两条。
        "llvm.sin.f64": { args in try builtinSin(args[0]) },
        "llvm.cos.f64": { args in try builtinCos(args[0]) },
        "F64": { args in try builtinF64(args[0]) },
        "abs": { args in try builtinAbs(args[0]) },
        "min": { args in try builtinMin(args[0], args[1]) },
        "max": { args in try builtinMax(args[0], args[1]) },
        "chr": builtinChr,
        "ord": builtinOrd,
        // 行读是语言内建，源码直接写 `readLine()`；与 `.readLine` 指令共用一条实现。
        "readLine": { _ in .string(readLine()) },
    ]

    /// 字符内建，按名字索引。
    /// 一张表服务两个引擎：降载器的白名单读它，执行器经它分派。
    /// 因此一个名字不会被半支持 —— 一侧有降载规则，另一侧却没有实现。
    nonisolated(unsafe) static let characterBuiltins: [String: ([Value]) throws -> Value] = [
        "tempByteToInt": builtinTempByteToInt,
        "tempIntToByte": builtinTempIntToByte,
        "chr": builtinChr,
        "ord": builtinOrd,
        "is_letter": builtinIsLetter,
        "is_number": builtinIsNumber,
    ]

    // MARK: - 任务族

    /// 内建报错的位置：并发内建没有源码位置，码与措辞才是判据。
    static let taskLocation = SourceLocation(line: 0, column: 0, fileName: "<builtin>")

    /// 协作式取消检查点：任务在入口与等待前后各查一次，拦截发生在确定的点上。
    static func checkCancellation(_ owner: FutureValue?) throws {
        if let owner = owner, owner.isCancelled { throw FutureValue.cancelError() }
    }

    /// 值是不是 `Result`：`ok` / `err` 两个标签名只服务展示，判定按它。
    static func isResultValue(_ value: Value) -> Bool {
        guard case .tagged(_, _, let name) = value, let name else { return false }
        return name == "ok" || name == "err"
    }

    /// 把异步等待的已决结局归一成 `Result` 值：成功且已是 Result 原样透传，否则包 `ok`；取消归 `CancelError`，其余归 `ErrorValue`。
    static func joinOutcome(_ outcome: Result<Value, RuntimeError>, tables: ValueTables) -> Value {
        switch outcome {
        case .success(let value):
            if isResultValue(value) { return value }
            return .tagged(tag: 0, payloads: [value], name: "ok")
        case .failure(let error):
            if case RuntimeError.taskCancelled(let reason, _) = error {
                return errValue(
                    typeName: "CancelError",
                    message: DiagnosticResources.shared.render(reason, language: .zh), tables: tables)
            }
            return errValue(typeName: "ErrorValue", message: error.message, tables: tables)
        }
    }

    /// 阻塞到任务落定，把结果归一成 `Result` —— 错误变成数据，不穿过 join 抛出。
    /// 已是 `Result` 的原样透传，普通值装箱成 `ok(v)`，取消交 `CancelError`，其余交 `Error`。
    static func joinFuture(_ fut: FutureValue, tables: ValueTables) -> Value {
        defer { fut.detachFromParent() }
        do {
            let value = try fut.wait()
            if isResultValue(value) { return value }
            return .tagged(tag: 0, payloads: [value], name: "ok")
        } catch RuntimeError.taskCancelled(let reason, _) {
            return errValue(
                typeName: "CancelError",
                message: DiagnosticResources.shared.render(reason, language: .zh), tables: tables)
        } catch let error as RuntimeError {
            return errValue(typeName: "ErrorValue", message: error.message, tables: tables)
        } catch {
            return errValue(typeName: "ErrorValue", message: "\(error)", tables: tables)
        }
    }

    /// 错误值：`err(记录)` 形态，记录只有 `message` 一个字段。
    /// `isCancel` 与 `pini.err.message` 都读类型名与这个字段，不读位置。
    static func errValue(typeName: String, message: String, tables: ValueTables) -> Value {
        // 错误值是 `ErrorValue` 枚举：普通 / 取消两用例只差标签，消息在载荷里。
        let isCancel = typeName == "CancelError"
        let box: Value = .tagged(
            tag: isCancel ? 1 : 0, payloads: [.string(message)],
            name: isCancel ? "cancelled" : "normal")
        return .tagged(tag: 1, payloads: [box], name: "err")
    }

    /// `sleep(毫秒)`：阻塞当前任务线程，分片睡，让取消在一段之内生效。
    static func builtinSleep(_ args: [Value]) throws -> Value {
        guard args.count == 1, case .int(let ms) = args[0] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r119"), location: taskLocation)
        }
        var remaining = max(0, Double(ms)) / 1000.0
        while remaining > 0 {
            let step = min(0.02, remaining)
            Thread.sleep(forTimeInterval: step)
            remaining -= step
        }
        return .null
    }

    /// 并发内建：不持有任务句柄的同步调用。
    /// 任务句柄相关的名字走指令，不进这张表 —— 那里要读 `FutureValue`，按名查不到它。
    nonisolated(unsafe) static let concurrencyBuiltins: [String: ([Value]) throws -> Value] = [
        "sleep": { args in try builtinSleep(args) }
    ]

    /// 任务族按名应答的名字：要读 `FutureValue`、值表或调度器，进不了纯值表。
    /// 翻译期据它决定发内建调用而不是报缺口；执行器据它分流到对应实现。
    static let taskCallNames: Set<String> = [
        "MessageError", "CancelError", "isCancel", "cancel", "joinWithin", "joinAll",
    ]

    /// 通道与条件变量内建的应答名：构造、成员与多路等待自由函数。
    /// 它们的实现要读当前任务（取消联动）与值表（错误箱），故走执行器的专属分支。
    static let chanCallNames: Set<String> = [
        "Chan", "Condvar", "select",
        "Chan.send", "Chan.recv", "Chan.trySend", "Chan.tryRecv",
        "Chan.sendWithin", "Chan.recvWithin", "Chan.close", "Chan.isClosed", "Chan.len",
        "Condvar.wait", "Condvar.waitWithin", "Condvar.notify", "Condvar.notifyAll",
    ]
}
