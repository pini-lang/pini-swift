import Foundation
import PiniSyntax
import PiniSemantics
import PiniIR

/// IR 的即时执行入口：翻译一次、按指令取指执行。
/// 语句树不直接递归求值 —— 控制流在翻译期落成基本块与跳转，帧显式存在数组里，
/// 因此深递归不消耗宿主栈。公开面只保留三条：装配、跑入口、按键调用。
public final class IRExecutor: DebugHookHost {
    /// 接收程序自己的行输出。
    public var outputSink: (String) -> Void = { line in print(line) }

    /// 语句边界上的调试回调。骨架只在语句边界留位，回调本身按指令触发要等调试段。
    public var debugHook: ((DebugContext) throws -> DebugAction)? = nil

    /// 程序看到的 `argv()`。
    public var processArguments: [String] = []

    /// 没有源码位置时统一用它：调用方按类型匹配错误，措辞不参与判据。
    static let noLocation = SourceLocation(line: 0, column: 0, fileName: "<ir>")

    let programBase: String?
    let ffiConfig: FFIConfig

    private var module: IRModule?
    private var program: [FunctionCode] = []
    /// 外来面：装配期解析一次，执行期只查表。
    private var foreign = ForeignRuntime()

    public init(programBase: String? = nil, ffiConfig: FFIConfig = .default) {
        self.programBase = programBase
        self.ffiConfig = ffiConfig
    }

    // MARK: - 装配与执行

    /// 只翻译不执行：测试收集要靠它拿到函数表，跑单条用例时再复用同一份翻译产物。
    /// 外来符号也在这里解析 —— 装配期失败胜过首次调用点失败。
    public func prepare(module: IRModule) throws {
        self.module = module
        self.program = Translator(module: module).translateAll()
        let runtime = ForeignRuntime()
        try runtime.prepare(module: module, config: ffiConfig, location: IRExecutor.noLocation)
        self.foreign = runtime
    }

    /// 跑模块入口。找不到 `main` 是配置错误，不是运行期陷阱。
    public func run(module: IRModule) throws {
        try prepare(module: module)
        guard let index = module.functions.firstIndex(where: { $0.name == "main" }) else {
            throw RuntimeError.mainNotFound(location: IRExecutor.noLocation)
        }
        _ = try invoke(index: index, args: [])
    }

    public func callFunction(named name: String, args: [Value]) throws -> Value {
        guard let module else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r60", ["a0": String(describing: name)]),
                location: IRExecutor.noLocation)
        }
        guard let index = module.functions.firstIndex(where: { $0.name == name }) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r61", ["a0": String(describing: name)]), location: IRExecutor.noLocation)
        }
        return try invoke(index: index, args: args)
    }

    private func invoke(index: Int, args: [Value]) throws -> Value {
        guard let module else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r62"), location: IRExecutor.noLocation)
        }
        let machine = Dispatch(
            module: module, program: program, foreign: foreign,
            tables: ValueTables(), outputSink: outputSink, programBase: programBase)
        machine.deinitFunctions = Translator(module: module).deinitFunctions
        machine.debugHook = debugHook
        return try machine.runCall(index: index, args: args)
    }

    // MARK: - 运算符与转换

    /// 显式转换：解释器把整数建模为单一 `Int`，窄化按目标宽度截断、加宽恒等。
    static func castValue(_ value: Value, to target: IRType) -> Value {
        switch target {
        case .i8:
            if case .int(let i) = value { return .int(Int(Int8(truncatingIfNeeded: i))) }
            return value
        case .u8:
            if case .int(let i) = value { return .int(Int(UInt8(truncatingIfNeeded: i))) }
            return value
        case .i32:
            if case .int(let i) = value { return .int(Int(Int32(truncatingIfNeeded: i))) }
            if case .float(let d) = value { return IRExecutor.integer(from: d) }
            return value
        case .i64, .u64:
            if case .float(let d) = value { return IRExecutor.integer(from: d) }
            return value
        case .f64:
            if case .int(let i) = value { return .float(Double(i)) }
            return value
        default:
            return value
        }
    }

    /// 浮点列整数：向零截断；越界与 NaN 不在规范定义域内，统一落 0 而不 trap。
    private static func integer(from d: Double) -> Value {
        let truncated = d.rounded(.towardZero)
        if let exact = Int(exactly: truncated) { return .int(exact) }
        return .int(0)
    }

    /// `IRBinaryOp` → `BinaryOperator`；AST 通道用内建调用承担该运算时返回 nil。
    /// 映射是 IR 的词汇；每个运算符的含义在 `RuntimeOps.binaryValue` 里，两个通道因此不会分歧。
    static func operatorFor(_ op: IRBinaryOp) -> BinaryOperator? {
        switch op {
        case .add: return .plus
        case .subtract: return .minus
        case .multiply: return .multiply
        case .divide: return .divide
        case .modulo: return .modulo
        case .equal: return .equal
        case .notEqual: return .notEqual
        case .lessThan: return .lessThan
        case .lessThanOrEqual: return .lessThanOrEqual
        case .greaterThan: return .greaterThan
        case .greaterThanOrEqual: return .greaterThanOrEqual
        case .bitwiseAnd: return .bitwiseAnd
        case .bitwiseOr: return .bitwiseOr
        case .bitwiseXor: return .bitwiseXor
        case .leftShift: return .leftShift
        case .rightShift: return .rightShift
        // LLVM 里 min/max 降为 select；解释器以内建调用到达它们，因此没有可映射的运算符。
        case .minOf, .maxOf: return nil
        }
    }

    /// `IRUnaryOp` → `UnaryOperator`；见 `operatorFor(_ op: IRBinaryOp)`。
    static func operatorFor(_ op: IRUnaryOp) -> UnaryOperator? {
        switch op {
        case .negate: return .minus
        case .logicalNot: return .not
        case .bitwiseNot: return .bitwiseNot
        // `abs` 在 AST 通道上是内建调用，不是一元运算符。
        case .abs: return nil
        // 转换要目标类型，由 `castValue` 单独承担。
        case .cast: return nil
        }
    }
}
