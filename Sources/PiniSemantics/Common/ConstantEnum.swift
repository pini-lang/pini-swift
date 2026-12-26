import Foundation
import PiniSyntax

/// 常量枚举的底层标量值。
public enum ConstantScalarValue: Equatable, Sendable {
    case signed(Int64)
    case unsigned(UInt64)
    case float(Double)
    case bool(Bool)

    /// 展示成源码样式的字面量文本；四条通道的打印与诊断共用这一种拼写。
    public var text: String {
        switch self {
        case .signed(let v): return String(v)
        case .unsigned(let v): return String(v)
        case .float(let v): return String(v)
        case .bool(let v): return v ? "true" : "false"
        }
    }
}

/// 一个常量枚举用例：名字与已求值的常量。
public struct ConstantEnumCase: Equatable, Sendable {
    public let name: String
    public let value: ConstantScalarValue

    public init(name: String, value: ConstantScalarValue) {
        self.name = name
        self.value = value
    }
}

/// 常量枚举的完整元信息：底层标量名与按声明次序的用例。
public struct ConstantEnumInfo: Equatable, Sendable {
    public let name: String
    public let underlying: String
    public let cases: [ConstantEnumCase]

    public init(name: String, underlying: String, cases: [ConstantEnumCase]) {
        self.name = name
        self.underlying = underlying
        self.cases = cases
    }

    /// 按用例名取常量值；未知名字返回 nil。
    public func value(of caseName: String) -> ConstantScalarValue? {
        return cases.first(where: { $0.name == caseName })?.value
    }

    /// 按常量值反查用例名；未知值返回 nil。
    public func caseName(for value: ConstantScalarValue) -> String? {
        return cases.first(where: { $0.value == value })?.name
    }
}

/// 常量枚举的声明校验与常量表达式求值：只认七个 Raw 标量与可折叠的字面量运算。
public enum ConstantEnumEvaluator {

    /// 七个可作底层类型的 Raw 标量名，与 `CPointerTarget.scalarNames` 同源。
    public static var scalarNames: Set<String> { CPointerTarget.scalarNames }

    /// 是否整型底层类型。
    public static func isIntegerScalar(_ name: String) -> Bool {
        switch name {
        case "I8", "U8", "I32", "I64", "U64": return true
        default: return false
        }
    }

    /// 求值失败原因：调用方把它塞进常量枚举声明诊断的 `detail`。
    public struct Failure: Error, Equatable, Sendable {
        public let detail: DiagnosticText
        public init(detail: DiagnosticText) { self.detail = detail }
    }

    /// 把一条常量表达式按标注类型求值并要求结果落在该类型值域内。
    public static func evaluate(_ expression: Expression, as typeName: String) throws -> ConstantScalarValue {
        let raw = try eval(expression, target: typeName)
        return try normalize(raw, to: typeName, at: expression.location)
    }

    private enum Raw: Equatable {
        case int(Int64)
        case float(Double)
        case bool(Bool)
    }

    private static func eval(_ expression: Expression, target: String) throws -> Raw {
        switch expression {
        case .integerLiteral(let value, _):
            guard target != "Bool" else {
                throw Failure(detail: DiagnosticText.key("E4-056_d01"))
            }
            if target == "F64" { return .float(Double(value)) }
            return .int(Int64(value))
        case .floatLiteral(let value, _):
            guard target == "F64" else {
                throw Failure(detail: DiagnosticText.key("E4-056_d02"))
            }
            return .float(value)
        case .boolLiteral(let value, _):
            guard target == "Bool" else {
                throw Failure(detail: DiagnosticText.key("E4-056_d03"))
            }
            return .bool(value)
        case .unary(let op, let operand, let location):
            let inner = try eval(operand, target: target)
            return try applyUnary(op, inner, target: target, at: location)
        case .binary(let left, let op, let right, let location):
            let l = try eval(left, target: target)
            let r = try eval(right, target: target)
            return try applyBinary(op, l, r, target: target, at: location)
        case .cast(let operand, let type, let location):
            guard case .simple(let castName, _) = type, scalarNames.contains(castName) else {
                throw Failure(detail: DiagnosticText.key("E4-056_d04"))
            }
            let inner = try eval(operand, target: castName)
            let casted = try normalize(inner, to: castName, at: location)
            switch casted {
            case .signed(let v): return .int(v)
            case .unsigned(let v): return .int(Int64(clamping: v))
            case .float(let v): return .float(v)
            case .bool(let v): return .bool(v)
            }
        default:
            throw Failure(detail: DiagnosticText.key("E4-056_d05"))
        }
    }

    private static func applyUnary(
        _ op: UnaryOperator, _ value: Raw, target: String, at location: SourceLocation
    ) throws -> Raw {
        switch op {
        case .plus:
            return value
        case .minus:
            switch value {
            case .int(let v):
                guard v != Int64.min else { throw Failure(detail: DiagnosticText.key("E4-056_d06")) }
                return .int(-v)
            case .float(let v):
                return .float(-v)
            case .bool:
                throw Failure(detail: DiagnosticText.key("E4-056_d07"))
            }
        case .bitwiseNot:
            guard case .int(let v) = value, isIntegerScalar(target) else {
                throw Failure(detail: DiagnosticText.key("E4-056_d08"))
            }
            return .int(~v)
        case .logicalNot, .not:
            guard case .bool(let v) = value else {
                throw Failure(detail: DiagnosticText.key("E4-056_d09"))
            }
            return .bool(!v)
        default:
            throw Failure(detail: DiagnosticText.key("E4-056_d10"))
        }
    }

    private static func applyBinary(
        _ op: BinaryOperator, _ left: Raw, _ right: Raw, target: String, at location: SourceLocation
    ) throws -> Raw {
        switch op {
        case .and, .or:
            guard case .bool(let l) = left, case .bool(let r) = right else {
                throw Failure(detail: DiagnosticText.key("E4-056_d11"))
            }
            return .bool(op == .and ? (l && r) : (l || r))
        case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            guard target == "Bool" else {
                throw Failure(detail: DiagnosticText("E4-056_d12", ["a0": String(describing: target)]))
            }
            let ordered = try compare(op, left, right)
            return .bool(ordered)
        default:
            break
        }
        if case .float(let l) = left, case .float(let r) = right {
            switch op {
            case .plus: return .float(l + r)
            case .minus: return .float(l - r)
            case .multiply: return .float(l * r)
            case .divide:
                guard r != 0 else { throw Failure(detail: DiagnosticText.key("E4-056_d13")) }
                return .float(l / r)
            default:
                throw Failure(detail: DiagnosticText.key("E4-056_d14"))
            }
        }
        guard case .int(let l) = left, case .int(let r) = right else {
            throw Failure(detail: DiagnosticText.key("E4-056_d15"))
        }
        func checked(_ result: (Int64, Bool), _ name: DiagnosticText) throws -> Raw {
            guard !result.1 else { throw Failure(detail: DiagnosticText("E4-056_d16", nested: ["a0": name])) }
            return .int(result.0)
        }
        switch op {
        case .plus:
            return try checked(l.addingReportingOverflow(r), DiagnosticText.key("E4-056_d31"))
        case .minus:
            return try checked(l.subtractingReportingOverflow(r), DiagnosticText.key("E4-056_d32"))
        case .multiply:
            return try checked(l.multipliedReportingOverflow(by: r), DiagnosticText.key("E4-056_d33"))
        case .divide:
            guard r != 0 else { throw Failure(detail: DiagnosticText.key("E4-056_d13")) }
            guard !(l == Int64.min && r == -1) else { throw Failure(detail: DiagnosticText.key("E4-056_d17")) }
            return .int(l / r)
        case .modulo:
            guard r != 0 else { throw Failure(detail: DiagnosticText.key("E4-056_d18")) }
            guard !(l == Int64.min && r == -1) else { throw Failure(detail: DiagnosticText.key("E4-056_d19")) }
            return .int(l % r)
        case .bitwiseAnd:
            return .int(l & r)
        case .bitwiseOr:
            return .int(l | r)
        case .bitwiseXor:
            return .int(l ^ r)
        case .leftShift:
            guard r >= 0, r < 64 else { throw Failure(detail: DiagnosticText.key("E4-056_d20")) }
            let shifted = l << r
            guard (shifted >> r) == l else { throw Failure(detail: DiagnosticText.key("E4-056_d21")) }
            return .int(shifted)
        case .rightShift:
            guard r >= 0, r < 64 else { throw Failure(detail: DiagnosticText.key("E4-056_d20")) }
            return .int(l >> r)
        default:
            throw Failure(detail: DiagnosticText.key("E4-056_d22"))
        }
    }

    private static func compare(_ op: BinaryOperator, _ left: Raw, _ right: Raw) throws -> Bool {
        if case .float(let l) = left, case .float(let r) = right {
            return try orderedResult(op, l < r, l == r)
        }
        guard case .int(let l) = left, case .int(let r) = right else {
            throw Failure(detail: DiagnosticText.key("E4-056_d23"))
        }
        return try orderedResult(op, l < r, l == r)
    }

    private static func orderedResult(_ op: BinaryOperator, _ less: Bool, _ equal: Bool) throws -> Bool {
        switch op {
        case .equal: return equal
        case .notEqual: return !equal
        case .lessThan: return less
        case .lessThanOrEqual: return less || equal
        case .greaterThan: return !less && !equal
        case .greaterThanOrEqual: return !less
        default: throw Failure(detail: DiagnosticText.key("E4-056_d24"))
        }
    }

    /// 把已求值的数归一到底层标量类型，越界即报错。
    private static func normalize(
        _ raw: Raw, to typeName: String, at location: SourceLocation
    ) throws -> ConstantScalarValue {
        switch typeName {
        case "Bool":
            guard case .bool(let v) = raw else { throw Failure(detail: DiagnosticText.key("E4-056_d25")) }
            return .bool(v)
        case "F64":
            switch raw {
            case .float(let v):
                guard v.isFinite else { throw Failure(detail: DiagnosticText.key("E4-056_d26")) }
                return .float(v)
            case .int(let v):
                return .float(Double(v))
            case .bool:
                throw Failure(detail: DiagnosticText.key("E4-056_d27"))
            }
        case "I8", "U8", "I32", "I64", "U64":
            guard case .int(let v) = raw else { throw Failure(detail: DiagnosticText("E4-056_d28", ["a0": String(describing: typeName)])) }
            let (low, high): (Int64, Int64)
            switch typeName {
            case "I8": (low, high) = (Int64(Int8.min), Int64(Int8.max))
            case "U8": (low, high) = (0, Int64(UInt8.max))
            case "I32": (low, high) = (Int64(Int32.min), Int64(Int32.max))
            case "I64": (low, high) = (Int64.min, Int64.max)
            default: (low, high) = (0, Int64.max)
            }
            guard v >= low, v <= high else {
                throw Failure(detail: DiagnosticText("E4-056_d29", ["a0": String(describing: v), "a1": String(describing: typeName)]))
            }
            if typeName == "U64" { return .unsigned(UInt64(v)) }
            return .signed(v)
        default:
            throw Failure(detail: DiagnosticText("E4-056_d30", ["a0": String(describing: typeName)]))
        }
    }
}
