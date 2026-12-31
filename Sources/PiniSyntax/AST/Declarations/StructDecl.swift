import Foundation

/// 结构块声明（值类型）
public struct StructDecl: Equatable, ASTNode, Sendable {
    public let name: String
    public let genericParams: [GenericParam]
    public let fields: [FieldDecl]
    public let methods: [FuncDecl]
    public let composedType: String?
    public let traits: [String]
    /// 是否写通用块形 `[名称::struct]`：打印按它保真还原；`(名称)` 为糖形。
    public let generalForm: Bool
    public let location: SourceLocation

    public init(name: String, genericParams: [GenericParam], fields: [FieldDecl], methods: [FuncDecl], composedType: String? = nil, traits: [String] = [], generalForm: Bool = false, location: SourceLocation) {
        self.name = name
        self.genericParams = genericParams
        self.fields = fields
        self.methods = methods
        self.composedType = composedType
        self.traits = traits
        self.generalForm = generalForm
        self.location = location
    }
}
