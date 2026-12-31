import Foundation

public enum ParserError: Error, Equatable {
    case unexpectedToken(expected: String, actual: String, location: SourceLocation)
    case expectedToken(token: String, location: SourceLocation)
    case missingIndent(location: SourceLocation)
    case missingDedent(location: SourceLocation)
    case invalidDeclaration(reason: DiagnosticText, location: SourceLocation)
    case invalidExpression(reason: DiagnosticText, location: SourceLocation)
    case invalidStatement(reason: DiagnosticText, location: SourceLocation)
    case invalidType(reason: DiagnosticText, location: SourceLocation)
    case missingBlockBody(location: SourceLocation)
    case missingBlockEnd(location: SourceLocation)
    case invalidModifier(reason: DiagnosticText, location: SourceLocation)
    case missingParameterName(location: SourceLocation)
    case missingFieldName(location: SourceLocation)
    case missingCaseName(location: SourceLocation)
    case missingMethodName(location: SourceLocation)
    case missingTraitName(location: SourceLocation)
    case missingStructName(location: SourceLocation)
    case missingObjectName(location: SourceLocation)
    case missingEnumName(location: SourceLocation)
    case missingGenericParam(location: SourceLocation)
    case missingLabel(location: SourceLocation)
    case unexpectedEOF(location: SourceLocation)
    case methodDefaultAssumptionTerminated(location: SourceLocation)
    /// `using` 形参出现在**没有 Pini 调用方**的位置
    /// （`main` / `::test` / `::foreign` / trait 抽象签名）⇒ 编译器无处插入默认实例。
    case usingParameterNotAllowed(reason: DiagnosticText, location: SourceLocation)
    /// 定向迁移错误：旧竖线声明或标签分隔符给出替换片段与位置。
    case legacySeparator(old: String, new: String, location: SourceLocation)
}
