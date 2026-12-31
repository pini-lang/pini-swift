import Foundation

/// 通用实现块头部的泛型形参约束：`T: 特征`。
public struct ImplConstraint: Equatable, Sendable {
    public let name: String
    public let type: TypeAnnotation

    public init(name: String, type: TypeAnnotation) {
        self.name = name
        self.type = type
    }
}

/// 实现块声明：通用块形 `[[名|关键字]]` 统一四种实现块，`((名))` / `{{名}}` / `<<名>>` / `[[名]]` 是糖。
/// `::impl` 可接特征遵循列表与泛型形参约束，如 `[[名<T>::impl Hashable+Equatable, T: Hashable]]`；
/// 其余三形只做受限的方法实现（或特征签名约束或默认方法）。`header` 记录块头关键字，nil 为糖形。
public struct ImplDecl: Equatable, ASTNode, Sendable {
    /// 实现块种类。`universalImpl`（通用实现块）是唯一可带特征遵循列表的形；
    /// `((` / `{{` / `<<` 是对应 `[[名::struct]]` / `[[名::object]]` / `[[名::trait]]` 的糖。
    public enum Kind: Equatable, Sendable {
        case structImpl
        case objectImpl
        case universalImpl
        case traitImpl
    }

    /// 通用块头关键字；nil 表示源里写的是糖形定界符。
    public enum Header: String, Equatable, Sendable {
        case `struct` = "struct"
        case object = "object"
        case impl = "impl"
        case `trait` = "trait"
    }

    public let kind: Kind
    public let header: Header?
    public let targetType: String
    /// `((盒<T>))` / `[[盒<T>::struct]]` 的形参。合并按 `targetType` 名称匹配，不按形参分派；打印器要靠它保住 `<T>`。
    public let genericParams: [GenericParam]
    /// 仅通用实现块可带：`[[名::impl 特征+特征 ...]]` 声明的特征遵循（按源序）。
    public let conformsTraits: [String]
    /// 仅通用实现块可带：`::impl ..., T: 特征` 声明的泛型形参约束（按源序）。
    public let genericConstraints: [ImplConstraint]
    public let methods: [FuncDecl]
    public let location: SourceLocation

    public init(
        kind: Kind,
        header: Header? = nil,
        targetType: String,
        genericParams: [GenericParam] = [],
        conformsTraits: [String] = [],
        genericConstraints: [ImplConstraint] = [],
        methods: [FuncDecl],
        location: SourceLocation
    ) {
        self.kind = kind
        self.header = header
        self.targetType = targetType
        self.genericParams = genericParams
        self.conformsTraits = conformsTraits
        self.genericConstraints = genericConstraints
        self.methods = methods
        self.location = location
    }
}
