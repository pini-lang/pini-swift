import Foundation
import PiniSyntax
import PiniIR
import PiniSemantics

/// 解释器侧的回调桥：C 拿到的地址必须真的能执行，这里备一组固定签名的桩。
/// 四个槽位按线程局部登记「槽位 → Pini 可调用体」；调用前压入、返回即弹出，嵌套自然成栈。
/// 桩签名固定为八个 GPR —— 含 `F64` 的回调走向量寄存器，与整数桩不是一个约定。
enum CallbackBridge {
    /// 槽位数。C 侧没有上下文区分两个同类指针，故同一次调用里同类回调最多这么多路。
    static let slotCount = 4

    /// 桩的寄存器约定：整数与指针走通用寄存器，浮点走向量寄存器，两套桩不能互换。
    /// 一个签名只属其中一套；混合签名的回调在编组处就拒，不在这里分流。
    enum Convention {
        case gpr
        case float
    }

    /// 签名属哪套桩：参数与返回全是 `F64` 走浮点，其余走整数与指针。
    /// 两类混编答 nil —— 没有一套桩能同时接两种寄存器类别，调用方据此报缺口。
    static func convention(params: [IRType], returnType: IRType?) -> Convention? {
        guard params.contains(.f64) || returnType == .f64 else { return .gpr }
        let allFloat = params.allSatisfy { $0 == .f64 } && (returnType == nil || returnType == .f64)
        return allFloat ? .float : nil
    }

    /// 回调的 Pini 可调用体：参数已解码成 `Value`，返回值由桥再编码回去。
    typealias Body = ([Value]) throws -> Value

    /// 一次绑定：签名决定解码宽度，体负责真正执行。
    final class Binding {
        let params: [IRType]
        let returnType: IRType?
        let body: Body

        init(params: [IRType], returnType: IRType?, body: @escaping Body) {
            self.params = params
            self.returnType = returnType
            self.body = body
        }
    }

    /// 每次调用一份的槽位表。线程局部：桩在 C 的线程上执行，读不到调用方的全局变量。
    /// 两套约定各占一份槽位，同类回调的额度互不挤占。
    private final class SlotTable {
        var slots: [Binding?] = Array(repeating: nil, count: CallbackBridge.slotCount)
        var floats: [Binding?] = Array(repeating: nil, count: CallbackBridge.slotCount)
    }

    /// 回调体抛出的错误。C 没有错误通道，先记在这里，等外层调用返回后由 thunk 抛出 ——
    /// 这样 Pini 的程序错误仍是一条正常诊断，不把进程杀掉。
    private final class PendingError {
        var error: Error?
    }

    private static let tableKey = "pini.callback.slots"
    private static let errorKey = "pini.callback.error"

    private static var table: SlotTable {
        let dictionary = Thread.current.threadDictionary
        if let existing = dictionary[tableKey] as? SlotTable { return existing }
        let created = SlotTable()
        dictionary[tableKey] = created
        return created
    }

    private static var pendingError: PendingError {
        let dictionary = Thread.current.threadDictionary
        if let existing = dictionary[errorKey] as? PendingError { return existing }
        let created = PendingError()
        dictionary[errorKey] = created
        return created
    }

    // MARK: - 绑定

    /// 占一个槽位并返回桩地址。没有空槽时答 nil —— 调用方据此报错，不静默复用别人的槽。
    /// 槽位从约定对应的那一份里取，两套额度各算各的。
    static func bind(
        params: [IRType], returnType: IRType?, convention: Convention, body: @escaping Body
    ) -> (slot: Int, address: UnsafeMutableRawPointer)? {
        let table = self.table
        let free: Int?
        switch convention {
        case .gpr: free = table.slots.firstIndex(where: { $0 == nil })
        case .float: free = table.floats.firstIndex(where: { $0 == nil })
        }
        guard let slot = free else { return nil }
        let binding = Binding(params: params, returnType: returnType, body: body)
        switch convention {
        case .gpr: table.slots[slot] = binding
        case .float: table.floats[slot] = binding
        }
        return (slot, trampoline(slot, convention))
    }

    static func unbind(slot: Int, convention: Convention) {
        let table = self.table
        guard table.slots.indices.contains(slot) else { return }
        switch convention {
        case .gpr: table.slots[slot] = nil
        case .float: table.floats[slot] = nil
        }
    }

    /// 取出并清空待抛的错误：外层 thunk 在 C 调用返回后立刻查它。
    static func takePendingError() -> Error? {
        let pending = pendingError
        defer { pending.error = nil }
        return pending.error
    }

    private static func trampoline(_ slot: Int, _ convention: Convention) -> UnsafeMutableRawPointer {
        switch convention {
        case .gpr:
            // 显式标出 C 约定：函数值按 Swift 约定是厚指针，直接位转会因尺寸不同而陷阱。
            let function: Trampoline
            switch slot {
            case 0: function = piniCallback0
            case 1: function = piniCallback1
            case 2: function = piniCallback2
            default: function = piniCallback3
            }
            return unsafeBitCast(function, to: UnsafeMutableRawPointer.self)
        case .float:
            let function: FloatTrampoline
            switch slot {
            case 0: function = piniFloatCallback0
            case 1: function = piniFloatCallback1
            case 2: function = piniFloatCallback2
            default: function = piniFloatCallback3
            }
            return unsafeBitCast(function, to: UnsafeMutableRawPointer.self)
        }
    }

    // MARK: - 桩

    typealias Trampoline = @convention(c) (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) -> UInt64

    /// 浮点桩的同形声明：八 `Double` 进、`Double` 出，与整数桩一样不按实参个数裁剪。
    typealias FloatTrampoline =
        @convention(c) (Double, Double, Double, Double, Double, Double, Double, Double) -> Double

    /// 桩体：查槽位、解码参数、调 Pini、编码返回。
    /// 错误记进 `pendingError` 并返回 0 —— 让 C 走完自己的流程，外层调用返回后 Pini 侧照常抛错。
    fileprivate static func invoke(
        slot: Int, _ bits: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    ) -> UInt64 {
        guard let binding = table.slots[slot] else { fail(missing(slot)) }
        let all = [bits.0, bits.1, bits.2, bits.3, bits.4, bits.5, bits.6, bits.7]
        do {
            let args = try decode(all, types: binding.params)
            let result = try binding.body(args)
            return try encode(result, type: binding.returnType)
        } catch {
            record(error)
            return 0
        }
    }

    /// 浮点桩体：参数与返回都走向量寄存器，故按 `Double` 收发；槽位取自浮点那一份表。
    fileprivate static func invokeFloat(
        slot: Int, _ bits: (Double, Double, Double, Double, Double, Double, Double, Double)
    ) -> Double {
        guard let binding = table.floats[slot] else { fail(missing(slot)) }
        let all = [bits.0, bits.1, bits.2, bits.3, bits.4, bits.5, bits.6, bits.7]
        do {
            let args = try decodeFloat(all, types: binding.params)
            let result = try binding.body(args)
            return try encodeFloat(result, type: binding.returnType)
        } catch {
            record(error)
            return 0
        }
    }

    private static func missing(_ slot: Int) -> DiagnosticText {
        DiagnosticText("E5-006_r120", ["a0": String(describing: slot)])
    }

    /// 错误先记下：C 没有错误通道，等外层调用返回后由 thunk 抛出，只留第一条。
    private static func record(_ error: Error) {
        let pending = pendingError
        if pending.error == nil { pending.error = error }
    }

    /// 桥接层无法继续时只能终止：C 的栈帧没法 unwind 回解释器，静默返回会让 C 把失败当结果。
    private static func fail(_ message: DiagnosticText) -> Never {
        let line = DiagnosticResources.shared.render(message) + "\n"
        FileHandle.standardError.write(Data(line.utf8))
        exit(70)
    }

    private static func decode(_ bits: [UInt64], types: [IRType]) throws -> [Value] {
        var values: [Value] = []
        for (index, type) in types.enumerated() {
            let word = bits[index]
            switch type {
            case .i8:
                values.append(.int(Int(Int8(bitPattern: UInt8(truncatingIfNeeded: word)))))
            case .u8:
                values.append(.int(Int(UInt8(truncatingIfNeeded: word))))
            case .i32:
                values.append(.int(Int(Int32(bitPattern: UInt32(truncatingIfNeeded: word)))))
            case .i64, .u64:
                values.append(.int(Int(Int64(bitPattern: word))))
            case .pointer(let element):
                let pointer = withUnsafeBytes(of: word) { $0.load(as: UnsafeMutableRawPointer.self) }
                values.append(
                    .rawPointer(
                        RawPointerValue(
                            pointer: pointer, elemType: ForeignThunk.annotation(for: element),
                            freesMemory: false)))
            default:
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r75", ["a0": String(describing: index + 1), "a1": String(describing: type.describe())]),
                    location: IRExecutor.noLocation)
            }
        }
        return values
    }

    private static func encode(_ value: Value, type: IRType?) throws -> UInt64 {
        guard let type else { return 0 }
        switch type {
        case .i8, .u8:
            guard case .int(let number) = value else { throw mismatch(value, type) }
            return UInt64(UInt8(truncatingIfNeeded: number))
        case .i32:
            guard case .int(let number) = value else { throw mismatch(value, type) }
            return UInt64(UInt32(truncatingIfNeeded: number))
        case .i64, .u64:
            guard case .int(let number) = value else { throw mismatch(value, type) }
            return UInt64(bitPattern: Int64(number))
        case .pointer:
            guard case .rawPointer(let pointer) = value else { throw mismatch(value, type) }
            return UInt64(UInt(bitPattern: pointer.pointer))
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r76", ["a0": String(describing: type.describe())]),
                location: IRExecutor.noLocation)
        }
    }

    /// 浮点桩的解码：向量寄存器整路是 `Double`，声明里只允许 `F64`。
    /// 整数与浮点混编的签名在编组处已拒，故此路径不需要处理别的宽度。
    private static func decodeFloat(_ bits: [Double], types: [IRType]) throws -> [Value] {
        var values: [Value] = []
        for (index, type) in types.enumerated() {
            guard type == .f64 else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r77", ["a0": String(describing: index + 1), "a1": String(describing: type.describe())]),
                    location: IRExecutor.noLocation)
            }
            values.append(.float(bits[index]))
        }
        return values
    }

    /// 浮点桩的返回编码：`F64` 原样交回；无返回交 0。
    private static func encodeFloat(_ value: Value, type: IRType?) throws -> Double {
        guard let type else { return 0 }
        guard type == .f64, case .float(let number) = value else { throw mismatch(value, type) }
        return number
    }

    private static func mismatch(_ value: Value, _ type: IRType) -> RuntimeError {
        RuntimeError.invalidOperation(
            reason: DiagnosticText("E5-006_r78", ["a0": String(describing: type.describe()), "a1": String(describing: value)]),
            location: IRExecutor.noLocation)
    }
}

// 整数约定四个槽位的桩。`@_cdecl` 让它按 C 约定导出，`unsafeBitCast` 取到的就是 C 要的地址。
@_cdecl("pini_cb_0")
public func piniCallback0(
    _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64,
    _ e: UInt64, _ f: UInt64, _ g: UInt64, _ h: UInt64
) -> UInt64 {
    CallbackBridge.invoke(slot: 0, (a, b, c, d, e, f, g, h))
}

@_cdecl("pini_cb_1")
public func piniCallback1(
    _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64,
    _ e: UInt64, _ f: UInt64, _ g: UInt64, _ h: UInt64
) -> UInt64 {
    CallbackBridge.invoke(slot: 1, (a, b, c, d, e, f, g, h))
}

@_cdecl("pini_cb_2")
public func piniCallback2(
    _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64,
    _ e: UInt64, _ f: UInt64, _ g: UInt64, _ h: UInt64
) -> UInt64 {
    CallbackBridge.invoke(slot: 2, (a, b, c, d, e, f, g, h))
}

@_cdecl("pini_cb_3")
public func piniCallback3(
    _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64,
    _ e: UInt64, _ f: UInt64, _ g: UInt64, _ h: UInt64
) -> UInt64 {
    CallbackBridge.invoke(slot: 3, (a, b, c, d, e, f, g, h))
}

// 浮点槽位的桩：形参全 `Double`，与整数桩分属两个寄存器类别，故地址不能互换使用。
@_cdecl("pini_fcb_0")
public func piniFloatCallback0(
    _ a: Double, _ b: Double, _ c: Double, _ d: Double,
    _ e: Double, _ f: Double, _ g: Double, _ h: Double
) -> Double {
    CallbackBridge.invokeFloat(slot: 0, (a, b, c, d, e, f, g, h))
}

@_cdecl("pini_fcb_1")
public func piniFloatCallback1(
    _ a: Double, _ b: Double, _ c: Double, _ d: Double,
    _ e: Double, _ f: Double, _ g: Double, _ h: Double
) -> Double {
    CallbackBridge.invokeFloat(slot: 1, (a, b, c, d, e, f, g, h))
}

@_cdecl("pini_fcb_2")
public func piniFloatCallback2(
    _ a: Double, _ b: Double, _ c: Double, _ d: Double,
    _ e: Double, _ f: Double, _ g: Double, _ h: Double
) -> Double {
    CallbackBridge.invokeFloat(slot: 2, (a, b, c, d, e, f, g, h))
}

@_cdecl("pini_fcb_3")
public func piniFloatCallback3(
    _ a: Double, _ b: Double, _ c: Double, _ d: Double,
    _ e: Double, _ f: Double, _ g: Double, _ h: Double
) -> Double {
    CallbackBridge.invokeFloat(slot: 3, (a, b, c, d, e, f, g, h))
}
