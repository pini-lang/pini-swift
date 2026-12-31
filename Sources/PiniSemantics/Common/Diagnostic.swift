import Foundation
import PiniSyntax

/// 诊断体系：为全部错误类型附加 code / severity / span / suggestion。最小侵入——错误枚举结构不变
/// （payload + location），元数据经 `DiagnosticProviding` 协议扩展，`ErrorFormatter` 消费协议渲染。
/// 错误码域：E0 通用 / E1 词法 / E2 语法 / E3 语义 / E4 类型 / E5 运行时 / E6 IR 生成。

/// 诊断码域前缀（枚举级段号）。
public enum DiagnosticDomain: String {
    case general = "E0"
    case lexer = "E1"
    case parser = "E2"
    case semantic = "E3"
    case type = "E4"
    case runtime = "E5"
    case irgen = "E6"
    case warning = "E7"
}

/// 诊断严重级别。语言服务的 `Diagnostic` 与语言内诊断共用一套取值，故定义在此而不是协议层：
/// 协议报文只是它的一个消费者，级别本身属于诊断，不属于传输。
public enum DiagnosticSeverity: Int, Codable, Sendable {
    case error = 1
    case warning = 2
    case information = 3
    case hint = 4
}

/// 源码跨度（T1：跨度下划线渲染的最小信息；由 `SourceLocation` 可推导）。
public struct SourceSpan: Equatable {
    public let startLine: Int
    public let startColumn: Int
    public let endLine: Int
    public let endColumn: Int

    public init(startLine: Int, startColumn: Int, endLine: Int, endColumn: Int) {
        self.startLine = startLine
        self.startColumn = startColumn
        self.endLine = endLine
        self.endColumn = endColumn
    }

    /// 由单点位置构造单字符跨度。
    public init(location: SourceLocation) {
        self.startLine = location.line
        self.startColumn = location.column
        self.endLine = location.endLine
        self.endColumn = location.endColumn
    }
}

/// 诊断提供协议：错误/警告类型附加诊断元数据（错误码、严重级别、可选修复建议）。
/// 不要求错误类型携带字段——经协议扩展按 case 映射（错误枚举自身零改动）。
public protocol DiagnosticProviding {
    var diagnosticCode: String { get }
    var diagnosticSeverity: DiagnosticSeverity { get }
    var suggestion: String? { get }
    /// 错误位置（含文件名；渲染 header「at file:line:col」用）。
    var diagnosticLocation: SourceLocation { get }
    /// 渲染跨度（默认 = 单点位置；多字符跨度由诊断源提供 end）。
    var span: SourceSpan { get }
}

extension DiagnosticProviding {
    public var span: SourceSpan {
        SourceSpan(location: diagnosticLocation)
    }
}

// MARK: - 9 类错误枚举的 DiagnosticProviding 扩展（A1）

extension PiniError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .lexer: return "\(DiagnosticDomain.general.rawValue)-101"
        case .parser: return "\(DiagnosticDomain.general.rawValue)-102"
        case .typeCheck: return "\(DiagnosticDomain.general.rawValue)-103"
        case .semantic: return "\(DiagnosticDomain.general.rawValue)-104"
        case .runtime: return "\(DiagnosticDomain.general.rawValue)-105"
        case .io: return "\(DiagnosticDomain.general.rawValue)-106"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        switch self {
        case .lexer(_, let loc), .parser(_, let loc), .typeCheck(_, let loc),
            .semantic(_, let loc), .runtime(_, let loc):
            return loc
        case .io:
            return SourceLocation(line: 0, column: 0, fileName: "")
        }
    }
}

extension LexerError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .invalidCharacter: return "\(DiagnosticDomain.lexer.rawValue)-001"
        case .unterminatedString: return "\(DiagnosticDomain.lexer.rawValue)-002"
        case .indentationError: return "\(DiagnosticDomain.lexer.rawValue)-003"
        case .invisibleCharacter: return "\(DiagnosticDomain.lexer.rawValue)-004"
        case .misplacedCombiningMark: return "\(DiagnosticDomain.lexer.rawValue)-005"
        case .mixedScriptIdentifier: return "\(DiagnosticDomain.lexer.rawValue)-006"
        case .invalidEscape: return "\(DiagnosticDomain.lexer.rawValue)-007"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    /// 建议由资源表给出，代码内不写第二份文案。
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        switch self {
        case .invalidCharacter(_, let loc), .unterminatedString(let loc), .indentationError(let loc),
            .invisibleCharacter(_, let loc), .invalidEscape(_, let loc),
            .misplacedCombiningMark(_, let loc), .mixedScriptIdentifier(_, let loc):
            return loc
        }
    }
}

/// 词法警告借 E7 段报出：E1 段登记的是「拒绝编译」的词法错误，警告不阻断，归警告域。
/// 消息与建议由资源表给出，代码内不写第二份文案。
extension LexerWarning: DiagnosticProviding {
    public var diagnosticCode: String { "\(DiagnosticDomain.warning.rawValue)-009" }
    public var diagnosticSeverity: DiagnosticSeverity { .warning }
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        switch self {
        case .bidirectionalControl(_, _, let loc):
            return loc
        }
    }
}

extension ParserError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .unexpectedToken: return "\(DiagnosticDomain.parser.rawValue)-001"
        case .expectedToken: return "\(DiagnosticDomain.parser.rawValue)-002"
        case .missingIndent: return "\(DiagnosticDomain.parser.rawValue)-003"
        case .missingDedent: return "\(DiagnosticDomain.parser.rawValue)-004"
        case .invalidDeclaration: return "\(DiagnosticDomain.parser.rawValue)-005"
        case .invalidExpression: return "\(DiagnosticDomain.parser.rawValue)-006"
        case .invalidStatement: return "\(DiagnosticDomain.parser.rawValue)-007"
        case .invalidType: return "\(DiagnosticDomain.parser.rawValue)-008"
        case .missingBlockBody: return "\(DiagnosticDomain.parser.rawValue)-009"
        case .missingBlockEnd: return "\(DiagnosticDomain.parser.rawValue)-010"
        case .invalidModifier: return "\(DiagnosticDomain.parser.rawValue)-011"
        case .missingParameterName: return "\(DiagnosticDomain.parser.rawValue)-012"
        case .missingFieldName: return "\(DiagnosticDomain.parser.rawValue)-014"
        case .missingCaseName: return "\(DiagnosticDomain.parser.rawValue)-015"
        case .missingMethodName: return "\(DiagnosticDomain.parser.rawValue)-016"
        case .missingTraitName: return "\(DiagnosticDomain.parser.rawValue)-017"
        case .missingStructName: return "\(DiagnosticDomain.parser.rawValue)-018"
        case .missingObjectName: return "\(DiagnosticDomain.parser.rawValue)-019"
        case .missingEnumName: return "\(DiagnosticDomain.parser.rawValue)-020"
        case .missingGenericParam: return "\(DiagnosticDomain.parser.rawValue)-021"
        case .missingLabel: return "\(DiagnosticDomain.parser.rawValue)-022"
        case .unexpectedEOF: return "\(DiagnosticDomain.parser.rawValue)-023"
        case .methodDefaultAssumptionTerminated: return "\(DiagnosticDomain.parser.rawValue)-024"
        case .usingParameterNotAllowed: return "\(DiagnosticDomain.parser.rawValue)-025"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        self.location
    }
    private var location: SourceLocation {
        switch self {
        case .unexpectedToken(_, _, let loc), .expectedToken(_, let loc),
            .missingIndent(let loc), .missingDedent(let loc),
            .invalidDeclaration(_, let loc), .invalidExpression(_, let loc),
            .invalidStatement(_, let loc), .invalidType(_, let loc),
            .missingBlockBody(let loc), .missingBlockEnd(let loc),
            .invalidModifier(_, let loc), .missingParameterName(let loc),
            .missingFieldName(let loc),
            .missingCaseName(let loc), .missingMethodName(let loc),
            .missingTraitName(let loc), .missingStructName(let loc),
            .missingObjectName(let loc), .missingEnumName(let loc),
            .missingGenericParam(let loc), .missingLabel(let loc),
            .unexpectedEOF(let loc), .methodDefaultAssumptionTerminated(let loc),
            .usingParameterNotAllowed(_, let loc):
            return loc
        }
    }
}

/// 展开错误的码落在语义域：它们与「声明了什么」「表是不是字面量」同属一次静态检查，
/// 只是检查点提前到类型检查之前。E7 是警告域，装不下这些致命诊断。
extension UnrollError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .tableNotLiteral: return "\(DiagnosticDomain.semantic.rawValue)-014"
        case .rowMismatch: return "\(DiagnosticDomain.semantic.rawValue)-015"
        case .bodyNameConflict: return "\(DiagnosticDomain.semantic.rawValue)-016"
        case .emptyTable: return "\(DiagnosticDomain.semantic.rawValue)-017"
        case .tooManyRows: return "\(DiagnosticDomain.semantic.rawValue)-018"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        switch self {
        case .tableNotLiteral(let loc), .rowMismatch(_, _, _, let loc),
            .bodyNameConflict(_, _, let loc), .emptyTable(let loc), .tooManyRows(_, _, let loc):
            return loc
        }
    }
}

extension SemanticError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .undefinedVariable: return "\(DiagnosticDomain.semantic.rawValue)-001"
        case .undefinedFunction: return "\(DiagnosticDomain.semantic.rawValue)-002"
        case .undefinedType: return "\(DiagnosticDomain.semantic.rawValue)-003"
        case .redeclaredSymbol: return "\(DiagnosticDomain.semantic.rawValue)-004"
        case .inaccessibleSymbol: return "\(DiagnosticDomain.semantic.rawValue)-005"
        case .unknownMatchCase: return "\(DiagnosticDomain.semantic.rawValue)-006"
        case .nonExhaustiveMatch: return "\(DiagnosticDomain.semantic.rawValue)-007"
        case .captureWithoutDeclaration: return "\(DiagnosticDomain.semantic.rawValue)-008"
        case .invalidCaptureTarget: return "\(DiagnosticDomain.semantic.rawValue)-009"
        case .moduleDependencyCycle: return "\(DiagnosticDomain.semantic.rawValue)-010"
        case .moduleRootMissing: return "\(DiagnosticDomain.semantic.rawValue)-011"
        case .crossModuleAccessDenied: return "\(DiagnosticDomain.semantic.rawValue)-012"
        case .injectedSymbolConflict: return "\(DiagnosticDomain.semantic.rawValue)-013"
        case .foreignSignatureConflict: return "\(DiagnosticDomain.semantic.rawValue)-019"
        case .foreignSymbolNotCIdentifier: return "\(DiagnosticDomain.semantic.rawValue)-020"
        /// 码落在类型域：它与 E4-044 / E4-045 同属 C 面，读者按 FFI 一族读；发码点在名字解析。
        case .untranslatedForeignMacro: return "\(DiagnosticDomain.type.rawValue)-046"
        /// 码落在语法域：这是语句形状限制，理由直接进「无效语句」的理由槽。
        case .deferBodyExit: return "\(DiagnosticDomain.parser.rawValue)-007"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    public var suggestion: String? {
        switch self {
        // B1（did-you-mean）接入点：suggestion 由建议引擎动态填充，静态占位 nil。
        case .undefinedVariable, .undefinedFunction, .undefinedType:
            return nil
        default:
            return nil
        }
    }
    public var diagnosticLocation: SourceLocation {
        switch self {
        case .undefinedVariable(_, let loc), .undefinedFunction(_, let loc),
            .undefinedType(_, let loc), .redeclaredSymbol(_, let loc),
            .inaccessibleSymbol(_, _, _, let loc), .unknownMatchCase(_, let loc),
            .nonExhaustiveMatch(_, let loc), .captureWithoutDeclaration(_, let loc),
            .invalidCaptureTarget(_, _, let loc), .captureWithoutDeclaration(_, let loc),
            .crossModuleAccessDenied(_, let loc),
            .injectedSymbolConflict(_, _, let loc),
            .foreignSignatureConflict(_, _, let loc),
            .foreignSymbolNotCIdentifier(_, let loc),
            .deferBodyExit(_, let loc):
            return loc
        case .untranslatedForeignMacro(_, _, let loc):
            return loc
        case .moduleDependencyCycle, .moduleRootMissing:
            return SourceLocation(line: 0, column: 0, endLine: 0, endColumn: 0, fileName: "未知文件")
        }
    }
}

extension TypeError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .mismatch: return "\(DiagnosticDomain.type.rawValue)-001"
        case .undefined: return "\(DiagnosticDomain.type.rawValue)-002"
        case .cannotInfer: return "\(DiagnosticDomain.type.rawValue)-003"
        case .invalidOperation: return "\(DiagnosticDomain.type.rawValue)-004"
        case .argumentCountMismatch: return "\(DiagnosticDomain.type.rawValue)-005"
        case .genericArgumentCountMismatch: return "\(DiagnosticDomain.type.rawValue)-006"
        case .traitRequirementNotSatisfied: return "\(DiagnosticDomain.type.rawValue)-007"
        case .traitMethodSignatureMismatch: return "\(DiagnosticDomain.type.rawValue)-008"
        case .rawConformanceViolation: return "\(DiagnosticDomain.type.rawValue)-055"
        case .invalidConstantEnum: return "\(DiagnosticDomain.type.rawValue)-056"
        case .unknownMember: return "\(DiagnosticDomain.type.rawValue)-009"
        case .reassignmentToImmutable: return "\(DiagnosticDomain.type.rawValue)-010"
        case .inaccessibleSymbol: return "\(DiagnosticDomain.type.rawValue)-011"
        case .inaccessibleField: return "\(DiagnosticDomain.type.rawValue)-012"
        case .sharedReferenceAcrossTasks: return "\(DiagnosticDomain.type.rawValue)-013"
        case .givenBlockTypeInValuePosition: return "\(DiagnosticDomain.type.rawValue)-015"
        case .exportCInvalid: return "\(DiagnosticDomain.type.rawValue)-026"
        case .errorCodeInvalid: return "\(DiagnosticDomain.type.rawValue)-027"
        case .foreignTypeNotRepresentable: return "\(DiagnosticDomain.type.rawValue)-028"
        case .foreignTypeWidthNotInIR: return "\(DiagnosticDomain.type.rawValue)-029"
        case .foreignStringInReturnPosition: return "\(DiagnosticDomain.type.rawValue)-030"
        case .foreignCallbackNotFreeFunction: return "\(DiagnosticDomain.type.rawValue)-031"
        case .foreignCallbackBoolean: return "\(DiagnosticDomain.type.rawValue)-032"
        case .foreignVarargsOnNonFunction: return "\(DiagnosticDomain.type.rawValue)-033"
        case .foreignVariadicArgument: return "\(DiagnosticDomain.type.rawValue)-034"
        case .foreignMacroUnavailable: return "\(DiagnosticDomain.type.rawValue)-044"
        case .foreignMacroTypeNotScalar: return "\(DiagnosticDomain.type.rawValue)-045"
        case .stringHandleOutsideCFace: return "\(DiagnosticDomain.type.rawValue)-035"
        case .missingArgumentLabel: return "\(DiagnosticDomain.type.rawValue)-036"
        case .unexpectedArgumentLabel: return "\(DiagnosticDomain.type.rawValue)-037"
        case .duplicateArgumentLabel: return "\(DiagnosticDomain.type.rawValue)-038"
        case .lifecycleShapeInvalid: return "\(DiagnosticDomain.type.rawValue)-040"
        case .missingReturn: return "\(DiagnosticDomain.type.rawValue)-041"
        case .weakOperandNotObject: return "\(DiagnosticDomain.type.rawValue)-042"
        case .unownedOperandNotObject: return "\(DiagnosticDomain.type.rawValue)-043"
        case .implFormRejectsTarget: return "\(DiagnosticDomain.type.rawValue)-048"
        case .abstractMemberOutsideTrait: return "\(DiagnosticDomain.type.rawValue)-049"
        case .tryPositionInvalid: return "\(DiagnosticDomain.type.rawValue)-050"
        case .readonlyParameterReassignment: return "\(DiagnosticDomain.type.rawValue)-051"
        case .readonlyParameterWrite: return "\(DiagnosticDomain.type.rawValue)-052"
        case .readonlyReceiverMethodCall: return "\(DiagnosticDomain.type.rawValue)-053"
        case .chanElementNotShareable: return "\(DiagnosticDomain.type.rawValue)-054"
        // await/wait 的位置与上下文诊断沿用规范 §8.2 的 E6 码，避免 check 与降载两层各给一种说法。
        case .joinContextMismatch: return "\(DiagnosticDomain.irgen.rawValue)-009"
        case .typeValueInRuntimePosition: return "\(DiagnosticDomain.type.rawValue)-057"
        case .typeValueArgumentNotTypeValue: return "\(DiagnosticDomain.type.rawValue)-058"
        case .atMembersOutsideUnrollTable: return "\(DiagnosticDomain.type.rawValue)-059"
        case .atMembersArgumentNotTypeValue: return "\(DiagnosticDomain.type.rawValue)-060"
        case .typeHasNoMemberTable: return "\(DiagnosticDomain.type.rawValue)-061"
        case .atFieldNameNotCompileTime: return "\(DiagnosticDomain.type.rawValue)-062"
        case .typeHasNoField: return "\(DiagnosticDomain.type.rawValue)-063"
        case .atFieldReceiverNotStructOrObject: return "\(DiagnosticDomain.type.rawValue)-064"
        case .unknownAtBuiltin: return "\(DiagnosticDomain.type.rawValue)-065"
        case .atBuiltinArgumentCountMismatch: return "\(DiagnosticDomain.type.rawValue)-066"
        case .unrollTableNotLiteral: return "\(DiagnosticDomain.semantic.rawValue)-014"
        case .unrollRowMismatch: return "\(DiagnosticDomain.semantic.rawValue)-015"
        case .unrollBodyNameConflict: return "\(DiagnosticDomain.semantic.rawValue)-016"
        case .unrollEmptyTable: return "\(DiagnosticDomain.semantic.rawValue)-017"
        case .unrollTooManyRows: return "\(DiagnosticDomain.semantic.rawValue)-018"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        self.location
    }
    private var location: SourceLocation {
        switch self {
        case .mismatch(_, _, let loc), .undefined(_, let loc), .cannotInfer(let loc),
            .invalidOperation(_, _, let loc), .argumentCountMismatch(_, _, let loc),
            .genericArgumentCountMismatch(_, _, _, let loc),
            .traitRequirementNotSatisfied(_, _, _, let loc),
            .traitMethodSignatureMismatch(_, _, _, _, let loc),
            .rawConformanceViolation(_, _, let loc),
            .invalidConstantEnum(_, _, let loc),
            .unknownMember(_, _, let loc), .reassignmentToImmutable(_, let loc),
            .inaccessibleSymbol(_, _, _, let loc), .inaccessibleField(_, _, let loc),
            .sharedReferenceAcrossTasks(_, _, _, let loc),
            .givenBlockTypeInValuePosition(_, let loc):
            return loc
        case .exportCInvalid(_, let loc), .errorCodeInvalid(_, let loc),
            .lifecycleShapeInvalid(_, let loc), .missingReturn(_, let loc),
            .weakOperandNotObject(_, let loc), .unownedOperandNotObject(_, let loc),
            .implFormRejectsTarget(_, let loc), .abstractMemberOutsideTrait(_, _, let loc),
            .tryPositionInvalid(let loc):
            return loc
        case .foreignTypeNotRepresentable(_, _, let loc), .foreignTypeWidthNotInIR(_, let loc),
            .foreignStringInReturnPosition(let loc), .foreignCallbackNotFreeFunction(_, let loc),
            .foreignCallbackBoolean(let loc), .foreignVarargsOnNonFunction(_, let loc),
            .foreignVariadicArgument(_, _, _, let loc), .stringHandleOutsideCFace(_, let loc),
            .foreignMacroUnavailable(_, _, let loc), .foreignMacroTypeNotScalar(_, _, let loc):
            return loc
        case .missingArgumentLabel(_, _, _, _, _, let loc), .unexpectedArgumentLabel(_, _, let loc),
            .duplicateArgumentLabel(_, _, let loc):
            return loc
        case .readonlyParameterReassignment(_, let loc), .readonlyParameterWrite(_, let loc),
            .readonlyReceiverMethodCall(_, _, _, let loc), .chanElementNotShareable(_, _, let loc):
            return loc
        case .typeValueInRuntimePosition(let loc), .typeValueArgumentNotTypeValue(_, let loc),
            .atMembersOutsideUnrollTable(let loc), .atMembersArgumentNotTypeValue(let loc),
            .typeHasNoMemberTable(_, let loc), .atFieldNameNotCompileTime(let loc),
            .typeHasNoField(_, _, let loc), .atFieldReceiverNotStructOrObject(_, let loc),
            .unknownAtBuiltin(_, let loc), .atBuiltinArgumentCountMismatch(_, _, _, let loc),
            .unrollTableNotLiteral(let loc), .unrollRowMismatch(_, _, _, let loc),
            .unrollBodyNameConflict(_, _, let loc), .unrollEmptyTable(let loc),
            .unrollTooManyRows(_, _, let loc), .joinContextMismatch(let loc):
            return loc
        }
    }
}

/// 加载器的解析错误聚合：结构化行取首条，与单条直接抛出时同码同位。
/// 其余 case 没有语法位置，位置留空；码落 E0 通用域，聚合 case 取首条解析码。
extension LoaderError: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .cannotReadDirectory: return "\(DiagnosticDomain.general.rawValue)-001"
        case .invalidManifest: return "\(DiagnosticDomain.general.rawValue)-002"
        case .legacyManifestName: return "\(DiagnosticDomain.general.rawValue)-003"
        case .unsupportedDependenciesSection: return "\(DiagnosticDomain.general.rawValue)-004"
        case .invalidWorkspace: return "\(DiagnosticDomain.general.rawValue)-005"
        case .parseErrors(_, let errors):
            return errors.first?.diagnosticCode ?? "\(DiagnosticDomain.parser.rawValue)-001"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .error }
    public var suggestion: String? { nil }
    public var diagnosticLocation: SourceLocation {
        if case .parseErrors(_, let errors) = self, let first = errors.first {
            return first.diagnosticLocation
        }
        return SourceLocation(line: 0, column: 0, fileName: "")
    }
}
