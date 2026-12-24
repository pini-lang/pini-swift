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
        public let detail: String
        public init(detail: String) { self.detail = detail }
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
                throw Failure(detail: "整数字面量不能作 `Bool` 常量")
            }
            if target == "F64" { return .float(Double(value)) }
            return .int(Int64(value))
        case .floatLiteral(let value, _):
            guard target == "F64" else {
                throw Failure(detail: "浮点字面量只属于 `F64` 常量")
            }
            return .float(value)
        case .boolLiteral(let value, _):
            guard target == "Bool" else {
                throw Failure(detail: "布尔字面量只属于 `Bool` 常量")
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
                throw Failure(detail: "`as` 的目标须是七个 Raw 标量之一")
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
            throw Failure(detail: "常量表达式只收标量字面量、括号、标量运算与 `as` 转换，不含变量、调用或用例引用")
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
                guard v != Int64.min else { throw Failure(detail: "常量表达式溢出") }
                return .int(-v)
            case .float(let v):
                return .float(-v)
            case .bool:
                throw Failure(detail: "`Bool` 常量不支持一元 `-`")
            }
        case .bitwiseNot:
            guard case .int(let v) = value, isIntegerScalar(target) else {
                throw Failure(detail: "按位取反只作用于整数标量")
            }
            return .int(~v)
        case .logicalNot, .not:
            guard case .bool(let v) = value else {
                throw Failure(detail: "逻辑取反只作用于 `Bool`")
            }
            return .bool(!v)
        default:
            throw Failure(detail: "常量表达式不支持该一元运算")
        }
    }

    private static func applyBinary(
        _ op: BinaryOperator, _ left: Raw, _ right: Raw, target: String, at location: SourceLocation
    ) throws -> Raw {
        switch op {
        case .and, .or:
            guard case .bool(let l) = left, case .bool(let r) = right else {
                throw Failure(detail: "逻辑运算两侧须是 `Bool`")
            }
            return .bool(op == .and ? (l && r) : (l || r))
        case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            guard target == "Bool" else {
                throw Failure(detail: "比较运算的结果是 `Bool`，不能作 `\(target)` 常量")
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
                guard r != 0 else { throw Failure(detail: "常量表达式除以零") }
                return .float(l / r)
            default:
                throw Failure(detail: "`F64` 常量不支持该二元运算")
            }
        }
        guard case .int(let l) = left, case .int(let r) = right else {
            throw Failure(detail: "二元运算两侧类型须一致")
        }
        func checked(_ result: (Int64, Bool), _ name: String) throws -> Raw {
            guard !result.1 else { throw Failure(detail: "常量表达式\(name)溢出") }
            return .int(result.0)
        }
        switch op {
        case .plus:
            return try checked(l.addingReportingOverflow(r), "加法")
        case .minus:
            return try checked(l.subtractingReportingOverflow(r), "减法")
        case .multiply:
            return try checked(l.multipliedReportingOverflow(by: r), "乘法")
        case .divide:
            guard r != 0 else { throw Failure(detail: "常量表达式除以零") }
            guard !(l == Int64.min && r == -1) else { throw Failure(detail: "常量表达式除法溢出") }
            return .int(l / r)
        case .modulo:
            guard r != 0 else { throw Failure(detail: "常量表达式取模除零") }
            guard !(l == Int64.min && r == -1) else { throw Failure(detail: "常量表达式取模溢出") }
            return .int(l % r)
        case .bitwiseAnd:
            return .int(l & r)
        case .bitwiseOr:
            return .int(l | r)
        case .bitwiseXor:
            return .int(l ^ r)
        case .leftShift:
            guard r >= 0, r < 64 else { throw Failure(detail: "常量表达式移位位数越界") }
            let shifted = l << r
            guard (shifted >> r) == l else { throw Failure(detail: "常量表达式移位溢出") }
            return .int(shifted)
        case .rightShift:
            guard r >= 0, r < 64 else { throw Failure(detail: "常量表达式移位位数越界") }
            return .int(l >> r)
        default:
            throw Failure(detail: "常量表达式不支持该二元运算")
        }
    }

    private static func compare(_ op: BinaryOperator, _ left: Raw, _ right: Raw) throws -> Bool {
        if case .float(let l) = left, case .float(let r) = right {
            return try orderedResult(op, l < r, l == r)
        }
        guard case .int(let l) = left, case .int(let r) = right else {
            throw Failure(detail: "比较两侧须是数值标量")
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
        default: throw Failure(detail: "常量表达式不支持该比较")
        }
    }

    /// 把已求值的数归一到底层标量类型，越界即报错。
    private static func normalize(
        _ raw: Raw, to typeName: String, at location: SourceLocation
    ) throws -> ConstantScalarValue {
        switch typeName {
        case "Bool":
            guard case .bool(let v) = raw else { throw Failure(detail: "`Bool` 常量的值须是布尔字面量或比较结果") }
            return .bool(v)
        case "F64":
            switch raw {
            case .float(let v):
                guard v.isFinite else { throw Failure(detail: "`F64` 常量不是有限值") }
                return .float(v)
            case .int(let v):
                return .float(Double(v))
            case .bool:
                throw Failure(detail: "`F64` 常量不能是布尔值")
            }
        case "I8", "U8", "I32", "I64", "U64":
            guard case .int(let v) = raw else { throw Failure(detail: "`\(typeName)` 常量的值须是整数") }
            let (low, high): (Int64, Int64)
            switch typeName {
            case "I8": (low, high) = (Int64(Int8.min), Int64(Int8.max))
            case "U8": (low, high) = (0, Int64(UInt8.max))
            case "I32": (low, high) = (Int64(Int32.min), Int64(Int32.max))
            case "I64": (low, high) = (Int64.min, Int64.max)
            default: (low, high) = (0, Int64.max)
            }
            guard v >= low, v <= high else {
                throw Failure(detail: "常量值 \(v) 超出 `\(typeName)` 可表示范围")
            }
            if typeName == "U64" { return .unsigned(UInt64(v)) }
            return .signed(v)
        default:
            throw Failure(detail: "底层类型 `\(typeName)` 不是七个 Raw 标量之一")
        }
    }
}
