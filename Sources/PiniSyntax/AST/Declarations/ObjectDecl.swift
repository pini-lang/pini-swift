import Foundation

/// 对象块声明（引用类型）
public struct ObjectDecl: Equatable, ASTNode, Sendable {
    public let name: String
    public let genericParams: [GenericParam]
    public let fields: [FieldDecl]
    public let methods: [FuncDecl]
    public let traits: [String]
    /// 是否写通用块形 `[名称::object]`：`{名称}` 为糖形。
    public let generalForm: Bool
    public let location: SourceLocation

    public init(name: String, genericParams: [GenericParam], fields: [FieldDecl], methods: [FuncDecl], traits: [String] = [], generalForm: Bool = false, location: SourceLocation) {
        self.name = name
        self.genericParams = genericParams
        self.fields = fields
        self.methods = methods
        self.traits = traits
        self.generalForm = generalForm
        self.location = location
    }
}
