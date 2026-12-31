import Foundation
import PiniSyntax
import PiniSemantics
import PiniIR

/// 错误格式化器：诊断驱动渲染——错误码 + 严重级别 + 源码行 + 跨度下划线（多字符 `~~~`）+
/// 修复建议 + 可选 ANSI 颜色。消息、建议与类型标签由 TOML 资源按诊断语言给出（默认 en），
/// 所选语言缺条目时退回诊断码，不跨语言回退。
public enum ErrorFormatter {

    // MARK: - 核心渲染

    /// 渲染一段诊断（含错误码 / 严重级别 / 源码行 / 跨度下划线 / 建议 / 可选颜色）。
    public static func format(
        errorType: String,
        message: String,
        location: SourceLocation,
        source: String,
        code: String? = nil,
        severity: DiagnosticSeverity = .error,
        suggestion: String? = nil,
        span: SourceSpan? = nil,
        colorize: Bool = false
    ) -> String {
        let s = span ?? SourceSpan(location: location)
        let severityLabel = severity == .warning ? "Warning" : "Error"
        let codeSuffix = code.map { " [\($0)]" } ?? ""
        let sevColor = severity == .warning ? "\u{1B}[33m" : "\u{1B}[31m"
        let reset = "\u{1B}[0m"
        var result: String
        if colorize {
            result = "\(sevColor)\(severityLabel)\(reset): \(errorType)\(codeSuffix)\n"
        } else {
            result = "\(severityLabel): \(errorType)\(codeSuffix)\n"
        }
        if location.line > 0 {
            result += "  at \(location.fileName):\(location.line):\(location.column)\n"
        }
        result += "\n"

        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        let lineIndex = s.startLine - 1
        if lineIndex >= 0 && lineIndex < lines.count {
            let sourceLine = String(lines[lineIndex])
            result += "  \(sourceLine)\n"

            let caretColumn = max(0, s.startColumn - 1)
            let padding = String(repeating: " ", count: caretColumn)
            let underlineLen: Int
            if s.endLine == s.startLine && s.endColumn > s.startColumn {
                underlineLen = max(1, s.endColumn - s.startColumn)
            } else {
                underlineLen = 1
            }
            let underline = String(repeating: "~", count: underlineLen)
            if colorize {
                result += "  \(padding)\(sevColor)\(underline)\(reset)\n"
            } else {
                result += "  \(padding)\(underline)\n"
            }
        }

        if let sug = suggestion, !sug.isEmpty {
            result += " help: \(sug)\n"
        }
        result += "\n"
        result += message
        return result
    }

    // MARK: - 诊断驱动入口（协议元数据 + 资源表）

    /// 任意符合 `DiagnosticProviding` 的错误 → 完整诊断渲染（CLI 主入口）。
    /// `language` 缺省用全局当前语言（CLI --lang）；LSP 等按自身上下文显式传入（与全局解耦）。
    public static func formatDiagnostic(_ error: Error, source: String, colorize: Bool = false, language: DiagnosticLanguage? = nil) -> String {
        if let d = error as? any DiagnosticProviding {
            var args = diagnosticArgs(of: error)
            var suggestion = DiagnosticResources.shared.suggestion(
                code: d.diagnosticCode, args: args, language: language)
            // 拼写纠错（E3-001/002/003）：未定义名字按源码词法标识符算最近候选，填充 `{closest}`。
            if suggestion == nil, ["E3-001", "E3-002", "E3-003"].contains(d.diagnosticCode),
                let target = args["name"], !source.isEmpty,
                let closest = SuggestionEngine.suggest(target: target, candidates: SuggestionEngine.identifiers(in: source))
            {
                args["closest"] = closest
                suggestion = DiagnosticResources.shared.suggestion(
                    code: d.diagnosticCode, args: args, language: language)
            }
            return format(
                errorType: typeLabel(of: error, language: language),
                message: message(of: error, language: language),
                location: location(of: error),
                source: source,
                code: d.diagnosticCode,
                severity: d.diagnosticSeverity,
                suggestion: suggestion ?? d.suggestion,
                span: d.span,
                colorize: colorize
            )
        }
        return "Error: \(error.localizedDescription)"
    }

    /// 错误类型标签（`language` 缺省用全局当前语言；缺条目退回英文兜底标签）。
    public static func typeLabel(of error: Error, language: DiagnosticLanguage? = nil) -> String {
        let key: String
        let fallback: String
        switch error {
        case is LexerError: key = "lexer"; fallback = "Lexer Error"
        // 词法警告与词法错误分属两个类型：前者不阻断编译，标签也随之分开。
        case is LexerWarning: key = "lexerWarning"; fallback = "Lexer Warning"
        case is ParserWarning: key = "parserWarning"; fallback = "Parse Warning"
        case is ParserError: key = "parser"; fallback = "Parse Error"
        // 展开诊断借语义域报出（检查点在类型检查之前，归属同一次静态检查）。
        case is UnrollError: key = "semantic"; fallback = "Semantic Error"
        case is SemanticError: key = "semantic"; fallback = "Semantic Error"
        case is WorkspaceInterfaceDriftError: key = "semantic"; fallback = "Semantic Error"
        case is SemanticWarning: key = "semanticWarning"; fallback = "Semantic Warning"
        case let e as TypeError:
            // await/wait 的检查期诊断沿用 E6 码，标签随码域走。
            if e.diagnosticCode.hasPrefix("E6-") {
                key = "irgen"; fallback = "IRGen Error"
            } else {
                key = "type"; fallback = "Type Error"
            }
        case is RuntimeError: key = "runtime"; fallback = "Runtime Error"
        // 能力门禁复用 irgen 域的 `E6` 错误码面，因此显示该域的标签，而不是通用兜底标签。
        case is IRLowerer.IRLoweringError: key = "irgen"; fallback = "IRGen Error"
        case is IRValidator.Failure: key = "validator"; fallback = "IR Structure Error"
        case is LoaderError: key = "loader"; fallback = "Manifest Error"
        case let e as PiniError:
            switch e {
            case .lexer: key = "lexer"; fallback = "Lexer Error"
            case .parser: key = "parser"; fallback = "Parse Error"
            case .typeCheck: key = "type"; fallback = "Type Error"
            case .semantic: key = "semantic"; fallback = "Semantic Error"
            case .runtime: key = "runtime"; fallback = "Runtime Error"
            case .io: key = "io"; fallback = "IO Error"
            }
        default: key = "general"; fallback = "Error"
        }
        return DiagnosticResources.shared.label(key: key, language: language, fallback: fallback)
    }

    /// 从错误提取位置（协议诊断位置，含文件名）。
    public static func location(of error: Error) -> SourceLocation {
        if let d = error as? any DiagnosticProviding {
            return d.diagnosticLocation
        }
        return SourceLocation(line: 0, column: 0, fileName: "未知文件")
    }

    /// 错误消息：所选语言资源表查模板并填参；缺条目时退回诊断码，不跨语言回退。
    public static func message(of error: Error, language: DiagnosticLanguage? = nil) -> String {
        // 多解析错误聚合：按首条解析错误取词，与 `diagnosticCode` / `diagnosticLocation` 同源。
        if let loader = error as? LoaderError,
            case .parseErrors(_, let errors) = loader, let first = errors.first
        {
            return message(of: first, language: language)
        }
        if let d = error as? any DiagnosticProviding {
            let args = diagnosticArgs(of: error, language: language)
            return DiagnosticResources.shared.message(
                code: d.diagnosticCode, args: args, language: language, fallback: d.diagnosticCode)
        }
        return error.localizedDescription
    }

    /// 把内嵌句按键取词并填参；嵌套内嵌句先按同一语言解析，再进外层模板。
    private static func resolveText(_ text: DiagnosticText, language: DiagnosticLanguage?) -> String {
        DiagnosticResources.shared.render(text, language: language)
    }

    /// 从错误 case 关联值提取模板参数（label → String）。位置参数不入参。
    static func diagnosticArgs(of error: Error, language: DiagnosticLanguage? = nil) -> [String: String] {
        // 词法错误均为无标签关联值，Mirror 取不到名字，逐 case 显式映射到模板槽。
        if let e = error as? LexerError {
            switch e {
            case .invalidCharacter(let ch, _): return ["ch": ch]
            case .unterminatedString, .indentationError: return [:]
            case .invalidEscape(let escape, _): return ["escape": escape]
            case .invisibleCharacter(let label, _), .misplacedCombiningMark(let label, _):
                return ["label": label]
            case .mixedScriptIdentifier(let name, _): return ["name": name]
            }
        }
        // 运行时列表字段按展示形拼串：Mirror 会把数组印成括号字面量。
        if let e = error as? RuntimeError {
            let none = DiagnosticResources.shared.message(
                code: "E5-016_t01", args: [:], language: language, fallback: "none")
            switch e {
            case .libraryNotFound(let library, let searched, _):
                return ["library": library,
                        "searched": searched.isEmpty ? none : searched.map { resolveText($0, language: language) }.joined(separator: ", ")]
            case .symbolNotFound(let symbol, let searched, _):
                return ["symbol": symbol,
                        "searched": searched.isEmpty ? none : searched.map { resolveText($0, language: language) }.joined(separator: ", ")]
            case .undefinedNativeFunction(let name, let available, _):
                return ["name": name, "available": available.isEmpty ? none : available.joined(separator: ", ")]
            case .entryMainMismatch(let entries, let declaredIn, _):
                return ["entries": entries.joined(separator: " / "), "declaredIn": declaredIn]
            default:
                break
            }
        }
        // 过渡期解析警告是结构体，字段名即模板槽 {old} / {new}。
        if let w = error as? ParserWarning { return ["old": w.old, "new": w.new] }
        // 接口漂移是包级诊断：模板槽是 {name} 与 {detail}，与字段名不同，故显式取槽。
        if let e = error as? WorkspaceInterfaceDriftError {
            return ["name": e.packageName, "detail": resolveText(e.detailText, language: language)]
        }
        // IR 门控错误按字段显式取槽 —— 模板槽名与字段名不同（{feature} ← message），反射猜不出来。
        if let e = error as? IRLowerer.IRLoweringError {
            // E6-005 的模板要 {expected} / {got} 两槽。未填的占位符不会被隐藏（fill 只替换传入的
            // key），故两值缺一就退回 {feature}，免得把 '{expected}' 字面量印给用户。
            if let expected = e.expected, let got = e.got {
                return ["expected": expected, "got": got]
            }
            return ["feature": resolveText(e.message, language: language)]
        }
        // 验证器的违约逐条按键取词后拼成整份报告，进 {feature}。
        if let e = error as? IRValidator.Failure {
            let sep = DiagnosticResources.shared.message(code: "E6-011_t08", args: [:], language: language, fallback: "; ")
            let lines = e.issues.map { issue -> String in
                let detail = resolveText(issue.detail, language: language)
                return DiagnosticResources.shared.message(
                    code: "E6-011_t07", args: ["a0": issue.rule.rawValue, "a1": issue.function, "a2": detail],
                    language: language, fallback: detail)
            }
            return ["feature": lines.joined(separator: sep)]
        }
        // 环路径是名字列表，Mirror 会印成 `["甲块", "乙块"]` ⇒ 按展示形填 {path}。
        if let w = error as? SemanticWarning, let path = w.cyclePathText { return ["path": path] }
        guard let child = Mirror(reflecting: error).children.first else { return [:] }
        var args: [String: String] = [:]
        for case let (label?, value) in Mirror(reflecting: child.value).children where label != "location" {
            if let text = value as? DiagnosticText {
                args[label] = resolveText(text, language: language)
            } else {
                args[label] = String(describing: value)
            }
        }
        return args
    }

    // MARK: - 旧入口（向后兼容；统一转发到 formatDiagnostic；language 缺省用全局）

    public static func formatPiniError(_ error: PiniError, source: String, language: DiagnosticLanguage? = nil) -> String {
        formatDiagnostic(error, source: source, language: language)
    }
    public static func formatParserError(_ error: ParserError, source: String, language: DiagnosticLanguage? = nil) -> String {
        formatDiagnostic(error, source: source, language: language)
    }
    public static func formatSemanticError(_ error: SemanticError, source: String, language: DiagnosticLanguage? = nil) -> String {
        formatDiagnostic(error, source: source, language: language)
    }
    public static func formatTypeError(_ error: TypeError, source: String, language: DiagnosticLanguage? = nil) -> String {
        formatDiagnostic(error, source: source, language: language)
    }
    public static func formatRuntimeError(_ error: RuntimeError, source: String, language: DiagnosticLanguage? = nil) -> String {
        formatDiagnostic(error, source: source, language: language)
    }
}
