import Foundation

/// 顶级声明枚举
public enum TopLevelDecl: Equatable, Sendable {
    case structDecl(StructDecl)
    case objectDecl(ObjectDecl)
    /// `[名称::given]` 块——带字段初值的具名复合类型，其默认实例可被 `using` 参数隐式取用。
    case givenDecl(GivenDecl)
    case enumDecl(EnumDecl)
    case funcDecl(FuncDecl)
    case traitDecl(TraitDecl)
    /// 实现块 `((T))` / `{{T}}` / `[[T]]` / `<<T>>`，
    /// 承载类型的 `::self` / `|Self` 方法（数据与逻辑分离）。
    case implDecl(ImplDecl)
    /// 外部 C 函数声明块 `[名称::foreign]`。
    case foreignDecl(ForeignDecl)
    case varDecl(Statement)
    case statement(Statement)
    case importDecl(ImportDecl)
    case exportDecl(ExportDecl)
}

/// 模块
public struct Module: Equatable, ASTNode, Sendable {
    public let declarations: [TopLevelDecl]
    /// 原始 `import` 声明（仅暂存，不解析 / 不强制）。
    public let imports: [ImportDecl]
    /// 导入块块头位置：打印器据此锚定块头，块内注释不被提到块头之前。
    public let importBlockLocation: SourceLocation?
    /// export 块：`::pini` 条目沿用可见性语义，`::c` 条目由类型检查与降载消费。
    public let exports: [ExportDecl]
    public let location: SourceLocation

    public init(
        declarations: [TopLevelDecl],
        imports: [ImportDecl] = [],
        importBlockLocation: SourceLocation? = nil,
        exports: [ExportDecl] = [],
        location: SourceLocation
    ) {
        self.declarations = declarations
        self.imports = imports
        self.importBlockLocation = importBlockLocation
        self.exports = exports
        self.location = location
    }
}
