import Foundation

/// 特征体声明
public struct TraitDecl: Equatable, ASTNode, Sendable {
    public let name: String
    public let genericParams: [GenericParam]
    public let signatures: [FuncDecl]
    /// 是否写通用块形 `[名称::trait]`：`<名称>` 为糖形。
    public let generalForm: Bool
    public let location: SourceLocation

    public init(name: String, genericParams: [GenericParam], signatures: [FuncDecl], generalForm: Bool = false, location: SourceLocation) {
        self.name = name
        self.genericParams = genericParams
        self.signatures = signatures
        self.generalForm = generalForm
        self.location = location
    }
}
