import Foundation

/// 枚举块声明
public struct EnumDecl: Equatable, ASTNode, Sendable {
    public let name: String
    public let genericParams: [GenericParam]
    public let cases: [EnumCase]
    public let methods: [FuncDecl]
    /// `实现:` 声明的特征名。枚举体只收用例，故这一项由解析器在体内单独摘出。
    public let traits: [String]
    /// 是否写通用块形 `[名称::enum]`：`[名称]` 是缺省枚举形。
    public let generalForm: Bool
    public let location: SourceLocation

    public init(
        name: String, genericParams: [GenericParam], cases: [EnumCase], methods: [FuncDecl],
        traits: [String] = [], generalForm: Bool = false, location: SourceLocation
    ) {
        self.name = name
        self.genericParams = genericParams
        self.cases = cases
        self.methods = methods
        self.traits = traits
        self.generalForm = generalForm
        self.location = location
    }
}

/// 枚举用例：无载荷用例可带 `: 类型 = 常量表达式` 成为常量枚举用例。
public struct EnumCase: Equatable, ASTNode, Sendable {
    public let name: String
    public let associatedParams: [AssociatedParam]
    /// 常量枚举用例标注的底层标量类型（`红: U8 = 1` 的 `U8`）。
    public let constantType: TypeAnnotation?
    /// 常量枚举用例的常量表达式（`红: U8 = 1` 的 `1`）。
    public let constantValue: Expression?
    public let location: SourceLocation

    public init(
        name: String, associatedParams: [AssociatedParam], location: SourceLocation,
        constantType: TypeAnnotation? = nil, constantValue: Expression? = nil
    ) {
        self.name = name
        self.associatedParams = associatedParams
        self.constantType = constantType
        self.constantValue = constantValue
        self.location = location
    }
}

/// 枚举关联参数：只写类型，不写载荷名。
public struct AssociatedParam: Equatable, Sendable {
    public let type: TypeAnnotation

    public init(type: TypeAnnotation) {
        self.type = type
    }
}
