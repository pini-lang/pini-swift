import Foundation
import PiniIR
import PiniSemantics
import PiniSyntax

/// thunk 工厂：声明期为每个外来函数按精确 C 签名生成 `([Value]) throws -> Value`，
/// 经 `@convention(c)` 函数指针调用 `dlsym` 拿到的裸地址。
/// 签名来自 `FFIType`，这里只决定走哪条寄存器路径：整数与指针走 GPR，`F64`/`F32` 走向量寄存器。
enum ForeignThunk {
    /// 按签名生成调用闭包；同一名字只生成一次，由调用方缓存。
    /// 参数顺序即 C 原型顺序；`returnType` 为 nil 表示 void。
    /// `invokeCallback` 把回调值（闭包下标）变回一次 Pini 调用 —— 由执行机提供，桥只负责编解码。
    static func make(
        symbol sym: UnsafeMutableRawPointer, name: String,
        params: [FFIType], returnType: FFIType?,
        location: SourceLocation,
        invokeCallback: @escaping (Int, [Value]) throws -> Value
    ) throws -> ([Value]) throws -> Value {
        let paramKinds = try params.enumerated().map { index, type -> Kind in
            // 回调桩只有两套约定：全整数与指针，或全浮点。混编的签名没有对应的桩。
            if case .callback(let callbackParams, let callbackReturn) = type {
                if callbackConvention(params: callbackParams, returnType: callbackReturn) == nil {
                    throw RuntimeError.invalidOperation(
                        reason: DiagnosticText("E5-006_r63", ["a0": String(describing: index + 1), "a1": String(describing: name)]),
                        location: location)
                }
            }
            guard let kind = kind(of: type) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r64", ["a0": String(describing: index + 1), "a1": String(describing: name)]),
                    location: location)
            }
            return kind
        }
        let retKind = returnType.flatMap { kind(of: $0) }
        // 声明了返回却说不出宽度 ⇒ 报错，不退化成「无返回」：静默降级会让调用点读到垃圾。
        if returnType != nil, retKind == nil, let declared = returnType {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r65", ["a0": String(describing: declared.describe()), "a1": String(describing: name)]),
                location: location)
        }
        // 指针返回：把 `*T` 的元素类型回填到运行时指针值，store/load 才有读写宽度。
        let retElemType: TypeAnnotation? = {
            guard retKind == .ptr, let declared = returnType else { return nil }
            if case .pointer(let target) = declared { return elemAnnotation(for: target) }
            return nil
        }()

        let hasFloat = paramKinds.contains { $0 == .f32 || $0 == .f64 } || retKind == .f32 || retKind == .f64
        if hasFloat {
            if retKind == .f64, paramKinds.allSatisfy({ $0 == .f64 }) {
                return makeFloatThunk(
                    symbol: sym, asFloat: false, name: name, paramKinds: paramKinds, location: location)
            }
            if retKind == .f32, paramKinds.allSatisfy({ $0 == .f32 }) {
                return makeFloatThunk(
                    symbol: sym, asFloat: true, name: name, paramKinds: paramKinds, location: location)
            }
            return makeMixedThunk(
                symbol: sym, name: name, params: params, paramKinds: paramKinds, retKind: retKind,
                retElemType: retElemType, location: location, invokeCallback: invokeCallback)
        }

        // GPR 路径（整数 / 指针 / void）
        typealias GPRFn = @convention(c) (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) -> UInt64
        let fn = unsafeBitCast(sym, to: GPRFn.self)
        return { (args: [Value]) throws -> Value in
            guard args.count == paramKinds.count else {
                throw RuntimeError.argumentCountMismatch(
                    name: name, expected: paramKinds.count, got: args.count, location: location)
            }
            var cargs: [UInt64] = []
            var owned: [UnsafeMutableRawPointer] = []
            var boundSlots: [(slot: Int, convention: CallbackBridge.Convention)] = []
            defer {
                for buffer in owned { free(buffer) }
                for entry in boundSlots {
                    CallbackBridge.unbind(slot: entry.slot, convention: entry.convention)
                }
            }
            for (index, arg) in args.enumerated() {
                let type = params[index]
                if case .callback(let callbackParams, let callbackReturn) = type {
                    // 回调：占一个桩位，把 C 要的地址放进去。绑定只活到本次调用结束 ——
                    // C 把地址存下来在别的调用里用，属于不支持的情形。
                    let address = try callbackArgument(
                        arg, declared: type, params: callbackParams, returnType: callbackReturn,
                        name: name, location: location, invokeCallback: invokeCallback,
                        bound: &boundSlots)
                    cargs.append(address)
                    continue
                }
                if case .cString = type {
                    cargs.append(try cStringPointer(arg, owned: &owned, location: location))
                } else {
                    cargs.append(try toUInt64(arg, kind: paramKinds[index], location: location))
                }
            }
            while cargs.count < 8 { cargs.append(0) }
            let result = fn(cargs[0], cargs[1], cargs[2], cargs[3], cargs[4], cargs[5], cargs[6], cargs[7])
            // 回调里抛出的错误在 C 返回之后浮出来：C 没有错误通道，桥只能先记下来。
            if let error = CallbackBridge.takePendingError() { throw error }
            if let rk = retKind {
                return try fromUInt64(result, kind: rk, location: location, elemType: retElemType)
            }
            return .null
        }
    }

    // MARK: - 浮点路径

    /// 浮点路径：八个位置都按 `Float` 或 `Double` 传，返回同宽。
    /// 混宽签名（F32 与 F64 同列）在上游被拒，这里不重复判定。
    private static func makeFloatThunk(
        symbol sym: UnsafeMutableRawPointer, asFloat: Bool, name: String,
        paramKinds: [Kind], location: SourceLocation
    ) -> ([Value]) throws -> Value {
        if asFloat {
            typealias Fn = @convention(c) (Float, Float, Float, Float, Float, Float, Float, Float) -> Float
            let fn = unsafeBitCast(sym, to: Fn.self)
            return { (args: [Value]) throws -> Value in
                guard args.count == paramKinds.count else {
                    throw RuntimeError.argumentCountMismatch(
                        name: name, expected: paramKinds.count, got: args.count, location: location)
                }
                var dargs: [Float] = []
                for arg in args {
                    guard case .float(let d) = arg else {
                        throw RuntimeError.typeMismatch(
                            expected: "F32", got: .raw(String(describing: arg)), location: location)
                    }
                    dargs.append(Float(d))
                }
                while dargs.count < 8 { dargs.append(0) }
                let r = fn(dargs[0], dargs[1], dargs[2], dargs[3], dargs[4], dargs[5], dargs[6], dargs[7])
                return .float(Double(r))
            }
        } else {
            typealias Fn = @convention(c) (Double, Double, Double, Double, Double, Double, Double, Double) -> Double
            let fn = unsafeBitCast(sym, to: Fn.self)
            return { (args: [Value]) throws -> Value in
                guard args.count == paramKinds.count else {
                    throw RuntimeError.argumentCountMismatch(
                        name: name, expected: paramKinds.count, got: args.count, location: location)
                }
                var dargs: [Double] = []
                for arg in args {
                    guard case .float(let d) = arg else {
                        throw RuntimeError.typeMismatch(
                            expected: "F64", got: .raw(String(describing: arg)), location: location)
                    }
                    dargs.append(d)
                }
                while dargs.count < 8 { dargs.append(0) }
                let r = fn(dargs[0], dargs[1], dargs[2], dargs[3], dargs[4], dargs[5], dargs[6], dargs[7])
                return .float(r)
            }
        }
    }

    // MARK: - 混合签名

    /// 混合签名：整数与指针、浮点各占一类寄存器，两类在各自类别内按序分配。
    /// 故把两类实参分开摆即可覆盖全部混合签名，只有返回类别要分两份入口。
    /// 八参以上走栈，与本通道的上限同口径，不在此处扩。
    private static func makeMixedThunk(
        symbol sym: UnsafeMutableRawPointer, name: String, params: [FFIType], paramKinds: [Kind],
        retKind: Kind?, retElemType: TypeAnnotation?, location: SourceLocation,
        invokeCallback: @escaping (Int, [Value]) throws -> Value
    ) -> ([Value]) throws -> Value {
        typealias MixedInt =
            @convention(c) (
                UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                Double, Double, Double, Double, Double, Double, Double, Double
            ) -> UInt64
        typealias MixedFloat =
            @convention(c) (
                UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                Double, Double, Double, Double, Double, Double, Double, Double
            ) -> Double
        let intFn = unsafeBitCast(sym, to: MixedInt.self)
        let floatFn = unsafeBitCast(sym, to: MixedFloat.self)
        return { (args: [Value]) throws -> Value in
            guard args.count == paramKinds.count else {
                throw RuntimeError.argumentCountMismatch(
                    name: name, expected: paramKinds.count, got: args.count, location: location)
            }
            var ints: [UInt64] = []
            var floats: [Double] = []
            var owned: [UnsafeMutableRawPointer] = []
            var boundSlots: [(slot: Int, convention: CallbackBridge.Convention)] = []
            defer {
                for buffer in owned { free(buffer) }
                for entry in boundSlots {
                    CallbackBridge.unbind(slot: entry.slot, convention: entry.convention)
                }
            }
            for (index, arg) in args.enumerated() {
                let type = params[index]
                if case .callback(let callbackParams, let callbackReturn) = type {
                    let address = try callbackArgument(
                        arg, declared: type, params: callbackParams, returnType: callbackReturn,
                        name: name, location: location, invokeCallback: invokeCallback,
                        bound: &boundSlots)
                    ints.append(address)
                    continue
                }
                if case .cString = type {
                    ints.append(try cStringPointer(arg, owned: &owned, location: location))
                    continue
                }
                if paramKinds[index] == .f64 {
                    floats.append(try doubleValue(arg, location: location))
                } else {
                    ints.append(try toUInt64(arg, kind: paramKinds[index], location: location))
                }
            }
            while ints.count < 8 { ints.append(0) }
            while floats.count < 8 { floats.append(0) }
            if retKind == .f64 {
                let result = floatFn(
                    ints[0], ints[1], ints[2], ints[3], ints[4], ints[5], ints[6], ints[7],
                    floats[0], floats[1], floats[2], floats[3],
                    floats[4], floats[5], floats[6], floats[7])
                if let error = CallbackBridge.takePendingError() { throw error }
                return .float(result)
            }
            let bits = intFn(
                ints[0], ints[1], ints[2], ints[3], ints[4], ints[5], ints[6], ints[7],
                floats[0], floats[1], floats[2], floats[3],
                floats[4], floats[5], floats[6], floats[7])
            // 回调里抛出的错误在 C 返回之后浮出来：C 没有错误通道，桥只能先记下来。
            if let error = CallbackBridge.takePendingError() { throw error }
            if let rk = retKind {
                return try fromUInt64(bits, kind: rk, location: location, elemType: retElemType)
            }
            return .null
        }
    }

    /// 回调签名属哪套桩：交给桥那一处判，这里只把 `FFIType` 换成 `IRType`。
    private static func callbackConvention(
        params: [FFIType], returnType: FFIType?
    ) -> CallbackBridge.Convention? {
        CallbackBridge.convention(params: params.map { $0.irType }, returnType: returnType?.irType)
    }

    /// 一个回调实参：占一个桩位、交出地址，槽位由调用方的 `defer` 归还。
    /// 只收闭包形态的值 —— 顶层函数在 IR 里就是一个无捕获闭包。
    private static func callbackArgument(
        _ argument: Value, declared: FFIType, params: [FFIType], returnType: FFIType?,
        name: String, location: SourceLocation,
        invokeCallback: @escaping (Int, [Value]) throws -> Value,
        bound: inout [(slot: Int, convention: CallbackBridge.Convention)]
    ) throws -> UInt64 {
        // 已经是 C 地址：直接交出去，不再占槽 —— 常驻绑定归取地址那一侧管，C 留着也成立。
        if case .rawPointer(let raw) = argument {
            return UInt64(UInt(bitPattern: raw.pointer))
        }
        guard case .closure(let closureIndex) = argument else {
            throw RuntimeError.typeMismatch(
                expected: .raw(declared.describe()), got: .raw(String(describing: argument)), location: location)
        }
        guard let convention = callbackConvention(params: params, returnType: returnType) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r66", ["a0": String(describing: name)]), location: location)
        }
        guard
            let boundSlot = CallbackBridge.bind(
                params: params.map { $0.irType }, returnType: returnType?.irType,
                convention: convention,
                body: { values in try invokeCallback(closureIndex, values) })
        else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r67", ["a0": String(describing: CallbackBridge.slotCount), "a1": String(describing: name)]),
                location: location)
        }
        bound.append((slot: boundSlot.slot, convention: convention))
        return UInt64(UInt(bitPattern: boundSlot.address))
    }

    /// 浮点实参：钉住 `F64`，不按别的数值宽度收。
    private static func doubleValue(_ value: Value, location: SourceLocation) throws -> Double {
        guard case .float(let number) = value else {
            throw RuntimeError.typeMismatch(
                expected: "F64", got: .raw(String(describing: value)), location: location)
        }
        return number
    }

    // MARK: - 类型编解码

    /// `IRType` → 类型标注的桥：给外部数据符号用，读写宽度来自声明。
    /// 调用签名的 ABI 路径由 `FFIType` 决定，不经过这里。
    static func annotation(for type: IRType) -> TypeAnnotation? {
        let location = SourceLocation(line: 0, column: 0, fileName: "<ir>")
        switch type {
        case .i8: return .simple(name: "I8", location: location)
        case .u8: return .simple(name: "U8", location: location)
        case .i32: return .simple(name: "I32", location: location)
        case .i64: return .simple(name: "I64", location: location)
        case .u64: return .simple(name: "U64", location: location)
        case .f64: return .simple(name: "F64", location: location)
        case .boolean: return .simple(name: "Bool", location: location)
        case .pointer(let element):
            guard let inner = annotation(for: element) else { return nil }
            return .pointer(element: inner, location: location)
        default: return nil
        }
    }

    /// FFI 类型 → 指针元素标注：只服务运行时指针值的 load/store 宽度，不参与 ABI 判定。
    private static func elemAnnotation(for type: FFIType) -> TypeAnnotation? {
        let location = SourceLocation(line: 0, column: 0, fileName: "<ffi>")
        switch type {
        case .i8: return .simple(name: "I8", location: location)
        case .u8: return .simple(name: "U8", location: location)
        case .i32: return .simple(name: "I32", location: location)
        case .i64: return .simple(name: "I64", location: location)
        case .u64: return .simple(name: "U64", location: location)
        case .f64: return .simple(name: "F64", location: location)
        case .boolean: return .simple(name: "Bool", location: location)
        case .pointer(let target):
            guard let inner = elemAnnotation(for: target) else { return nil }
            return .pointer(element: inner, location: location)
        case .cString: return nil
        case .callback: return nil
        // 句柄不是可解引用的字节地址，没有元素宽度可言。
        case .stringHandle: return nil
        }
    }

    /// 借出的 `String` 形参：按 UTF-8 编码成临时 C 缓冲，指针交给 `owned`，调用结束后统一释放。
    /// 分配早于调用 ⇒ 抛错路径也必须归还，故由调用方的 `defer` 统一兜底。
    private static func cStringPointer(
        _ v: Value, owned: inout [UnsafeMutableRawPointer], location: SourceLocation
    ) throws -> UInt64 {
        guard case .string(let s) = v else {
            throw RuntimeError.typeMismatch(
                expected: "String", got: .raw(String(describing: v)), location: location)
        }
        let bytes = Array(s.utf8)
        guard let buffer = malloc(bytes.count + 1) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r68"), location: location)
        }
        if !bytes.isEmpty { memcpy(buffer, bytes, bytes.count) }
        buffer.advanced(by: bytes.count).storeBytes(of: 0, as: UInt8.self)
        owned.append(buffer)
        return UInt64(UInt(bitPattern: buffer))
    }

    private enum Kind { case ptr, i8, u8, i32, i64, u64, f32, f64, bool, cString, callback }

    /// C 标量与指针 → Kind；借出的 `String` 走 `cString`，在 GPR 路径里换成临时缓冲。
    /// 句柄在解释器上没有实现路径：它的符号只活在运行时段，这里挡在 thunk 之外。
    private static func kind(of type: FFIType) -> Kind? {
        switch type {
        case .i8: return .i8
        case .u8: return .u8
        case .i32: return .i32
        case .i64: return .i64
        case .u64: return .u64
        case .f64: return .f64
        case .boolean: return .bool
        case .pointer: return .ptr
        case .cString: return .cString
        case .callback: return .callback
        case .stringHandle: return nil
        }
    }

    /// 把 Pini `Value` 按目标 C 标量/指针宽度转为 `UInt64` 位模式（GPR 传递）。
    private static func toUInt64(_ v: Value, kind: Kind, location: SourceLocation) throws -> UInt64 {
        switch kind {
        case .ptr:
            guard case .rawPointer(let rp) = v else {
                throw RuntimeError.typeMismatch(expected: DiagnosticText.key("E5-003_t02"), got: .raw(String(describing: v)), location: location)
            }
            return UInt64(UInt(bitPattern: rp.pointer))
        case .bool:
            guard case .bool(let b) = v else {
                throw RuntimeError.typeMismatch(expected: "Bool", got: .raw(String(describing: v)), location: location)
            }
            return b ? 1 : 0
        case .i8: return UInt64(UInt8(truncatingIfNeeded: try intVal(v, location: location)))
        case .u8: return UInt64(UInt8(truncatingIfNeeded: try intVal(v, location: location)))
        case .i32: return UInt64(UInt32(truncatingIfNeeded: try intVal(v, location: location)))
        case .i64: return UInt64(bitPattern: Int64(try intVal(v, location: location)))
        case .u64: return UInt64(bitPattern: Int64(try intVal(v, location: location)))
        case .f32, .f64:
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r69"), location: location)
        case .cString:
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r70"), location: location)
        case .callback:
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r71"), location: location)
        }
    }

    private static func intVal(_ v: Value, location: SourceLocation) throws -> Int {
        guard case .int(let i) = v else {
            throw RuntimeError.typeMismatch(expected: DiagnosticText.key("E5-003_t03"), got: .raw(String(describing: v)), location: location)
        }
        return i
    }

    /// 把 GPR 返回的位模式按目标 C 类型回填为 `Value`。
    /// `elemType` 是指针返回携带的 `*T` 元素类型，nil 表示未知。
    private static func fromUInt64(
        _ bits: UInt64, kind: Kind, location: SourceLocation, elemType: TypeAnnotation? = nil
    ) throws -> Value {
        switch kind {
        case .ptr:
            if bits == 0 { return .null }
            var b = bits
            let ptr = withUnsafeBytes(of: &b) { $0.load(as: UnsafeMutableRawPointer.self) }
            return .rawPointer(RawPointerValue(pointer: ptr, elemType: elemType, freesMemory: false))
        case .bool: return .bool(bits != 0)
        case .i8: return .int(Int(Int8(bitPattern: UInt8(bits & 0xFF))))
        case .u8: return .int(Int(bits & 0xFF))
        case .i32: return .int(Int(Int32(bitPattern: UInt32(bits & 0xFFFFFFFF))))
        case .i64: return .int(Int(Int64(bitPattern: bits)))
        case .u64: return .int(Int(Int64(bitPattern: bits)))
        case .f32, .f64:
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r72"), location: location)
        case .cString:
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r73"), location: location)
        case .callback:
            throw RuntimeError.invalidOperation(reason: DiagnosticText.key("E5-006_r74"), location: location)
        }
    }
}
