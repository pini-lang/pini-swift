import Foundation

/// 类型系统基础定义
public enum MethodType: Equatable, Sendable {
    case instance
    case `static`
    case unspecified
}

public struct GenericParam: Equatable, Sendable {
    public let name: String
    public let constraint: TypeAnnotation?

    public init(name: String, constraint: TypeAnnotation? = nil) {
        self.name = name
        self.constraint = constraint
    }
}

public struct Parameter: Equatable, Sendable {
    public let name: String
    public let typeAnnotation: TypeAnnotation?
    /// 参数写成 `using 名: 类型`（取用位）时为真。
    /// 只记「这个参数由取用位引入」这一事实；谁来提供实参（默认实例物化）与值位的强制规则都不在此层。
    /// 缺省 `false`，故非取用参数的构造点与结构不受影响。
    public let isUsing: Bool
    /// 调用点是否必须写标签。`_` 是名字的首字符而不是标记：`_名` 这个名字同时退出标签面。
    /// 由名字推出而非另存字段，故「名字」与「标签面」不会各记一份而彼此不符。
    public var takesLabel: Bool { !name.hasPrefix("_") }

    public init(name: String, typeAnnotation: TypeAnnotation? = nil, isUsing: Bool = false) {
        self.name = name
        self.typeAnnotation = typeAnnotation
        self.isUsing = isUsing
    }
}

/// 类型注解。`indirect`：`.pointer(element:)` 递归引用自身（FFI 的 `*T`）。
public indirect enum TypeAnnotation: Equatable, Sendable {
    case simple(name: String, location: SourceLocation)
    /// 限定类型名 `别名.类型`：别名由导入块绑定，类型恒等与可见性都只看末段名。
    /// 只支持非泛型头；`别名.类型<T>` 在解析期报错，泛型实参本身仍可带限定名。
    case qualified(owner: String, name: String, location: SourceLocation)
    /// 元组类型。labels[i] 对应 elements[i] 的可选标签（nil = 位置元素）；
    /// 命名元组 `(a: I32, b: String,)` 的 labels = ["a", "b"]。
    case tuple(labels: [String?], elements: [TypeAnnotation], location: SourceLocation)
    case generic(name: String, params: [TypeAnnotation], location: SourceLocation)
    case function(params: [TypeAnnotation], returns: [TypeAnnotation], captured: [TypeAnnotation], usingIndices: Set<Int>, location: SourceLocation)
    /// 原始指针类型 `*T`。element 须为 C 兼容类型
    /// （标量、纯值结构体、或另一指针），禁 object 及含 object 字段的复合类型。
    case pointer(element: TypeAnnotation, location: SourceLocation)
}

extension TypeAnnotation {
    /// 名字末段：`别名.类型` 取 `类型`，裸名与泛型头取自身，其余形状为 nil。
    /// 查符号表与比内建名一律用它——别名前缀不进查找键。
    public var typeName: String? {
        switch self {
        case .simple(let name, _): return name
        case .qualified(_, let name, _): return name
        case .generic(let name, _, _): return name
        case .tuple, .function, .pointer: return nil
        }
    }

    /// 去掉限定前缀后的名义形：`别名.类型` → `.simple(类型)`，其余按结构递归降一层。
    /// 类型恒等只看末段名，故凡按 `.simple` 分派的查表与比对都应先过这一层；
    /// 别名本身的有效性由导入表在语义层判，不靠这个形状承载。
    public var unqualified: TypeAnnotation {
        switch self {
        case .qualified(_, let name, let location):
            return .simple(name: name, location: location)
        case .tuple(let labels, let elements, let location):
            return .tuple(labels: labels, elements: elements.map { $0.unqualified }, location: location)
        case .generic(let name, let params, let location):
            return .generic(name: name, params: params.map { $0.unqualified }, location: location)
        case .function(let params, let returns, let captured, let usingIndices, let location):
            return .function(
                params: params.map { $0.unqualified }, returns: returns.map { $0.unqualified },
                captured: captured.map { $0.unqualified }, usingIndices: usingIndices, location: location)
        case .pointer(let element, let location):
            return .pointer(element: element.unqualified, location: location)
        case .simple:
            return self
        }
    }

    /// 结构等价（忽略 SourceLocation），用于类型比对。
    /// 元组逐分量、泛型同名同元数、函数签名（参数 + 返回）逐位比较。
    public func isStructurallyEquivalent(to other: TypeAnnotation) -> Bool {
        switch (self, other) {
        case (.simple(let a, _), .simple(let b, _)):
            return a == b
        // 限定名与裸名按末段名比：同一类型在定义处写裸名、在引用处写 `别名.名`，仍是一种类型。
        case (.qualified(_, let a, _), .simple(let b, _)), (.simple(let a, _), .qualified(_, let b, _)),
            (.qualified(_, let a, _), .qualified(_, let b, _)):
            return a == b
        case (.tuple(_, let a, _), .tuple(_, let b, _)):
            // 标签不参与结构等价：位置元组与命名元组按元素类型序列比对即可互赋
            // （标签仅用于 `.名称` 访问解析）。
            return a.count == b.count
                && zip(a, b).allSatisfy { $0.isStructurallyEquivalent(to: $1) }
        case (.generic(let a, let pa, _), .generic(let b, let pb, _)):
            return a == b
                && pa.count == pb.count
                && zip(pa, pb).allSatisfy { $0.isStructurallyEquivalent(to: $1) }
        case (.function(let ap, let ar, _, _, _), .function(let bp, let br, _, _, _)):
            // 第 4 个关联值（取用下标集合）刻意用 `_` 接住、不参与比较：它标的是「哪个参数位由给定块
            // 填」，属于函数的调用约定而非类型恒等。IR 面按同一口径比（isLabelInsensitivelyEqual）。
            return ap.count == bp.count
                && zip(ap, bp).allSatisfy { $0.isStructurallyEquivalent(to: $1) }
                && ar.count == br.count
                && zip(ar, br).allSatisfy { $0.isStructurallyEquivalent(to: $1) }
        case (.pointer(let a, _), .pointer(let b, _)):
            return a.isStructurallyEquivalent(to: b)
        default:
            return false
        }
    }

    /// 人类可读描述，用于诊断信息（忽略 SourceLocation）。
    public func describe() -> String {
        switch self {
        case .simple(let name, _):
            return name
        case .qualified(let owner, let name, _):
            return owner + "." + name
        case .tuple(let labels, let elements, _):
            let parts = elements.enumerated().map { i, t in
                if let l = labels.indices.contains(i) ? labels[i] : nil {
                    return "\(l): \(t.describe())"
                }
                return t.describe()
            }
            return "(" + parts.joined(separator: ", ") + ")"
        case .generic(let name, let params, _):
            return name + "<" + params.map { $0.describe() }.joined(separator: ", ") + ">"
        case .function(let params, let returns, _, _, _):
            return "(" + params.map { $0.describe() }.joined(separator: ", ")
                + ") -> (" + returns.map { $0.describe() }.joined(separator: ", ") + ")"
        case .pointer(let element, _):
            return "*" + element.describe()
        }
    }
}
