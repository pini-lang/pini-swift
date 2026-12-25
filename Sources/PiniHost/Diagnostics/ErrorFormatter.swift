import Foundation
import PiniSyntax
import PiniSemantics
import PiniIR

/// 错误格式化器：诊断驱动渲染——错误码 + 严重级别 + 源码行 + 跨度下划线（多字符 `~~~`）+
/// 修复建议 + 可选 ANSI 颜色。消息统一中文，与 `RuntimeError.description` 同一种语言。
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

    // MARK: - 诊断驱动入口（协议元数据 + 中文消息）

    /// 任意符合 `DiagnosticProviding` 的错误 → 完整诊断渲染（CLI 主入口）。
    /// `language` 缺省用全局当前语言（CLI --lang）；LSP 等按自身上下文显式传入（与全局解耦）。
    public static func formatDiagnostic(_ error: Error, source: String, colorize: Bool = false, language: DiagnosticLanguage? = nil) -> String {
        if let d = error as? any DiagnosticProviding {
            var args = diagnosticArgs(of: error)
            var suggestion = d.suggestion
            // B1（did-you-mean）：undefined 变量/函数/类型（E3-001/002/003）且无显式建议时，
            // 从源码词法标识符计算最近候选，填充 {closest}（资源模板驱动，占位未满足自动隐藏）。
            if suggestion == nil, ["E3-001", "E3-002", "E3-003"].contains(d.diagnosticCode),
                let target = args["name"], !source.isEmpty,
                let closest = SuggestionEngine.suggest(target: target, candidates: SuggestionEngine.identifiers(in: source))
            {
                args["closest"] = closest
                suggestion = DiagnosticResources.shared.suggestion(code: d.diagnosticCode, args: args, language: language)
            }
            return format(
                errorType: typeLabel(of: error, language: language),
                message: message(of: error, language: language),
                location: location(of: error),
                source: source,
                code: d.diagnosticCode,
                severity: d.diagnosticSeverity,
                suggestion: suggestion,
                span: d.span,
                colorize: colorize
            )
        }
        return "Error: \(error.localizedDescription)"
    }

    /// 错误类型标签（`language` 缺省用全局当前语言；经 TOML 资源切换，兜底中文）。
    public static func typeLabel(of error: Error, language: DiagnosticLanguage? = nil) -> String {
        let key: String
        let fallback: String
        switch error {
        case is LexerError: key = "lexer"; fallback = "词法错误"
        // 词法警告与词法错误分属两个类型：前者不阻断编译，标签也随之分开。
        case is LexerWarning: key = "lexerWarning"; fallback = "词法警告"
        case is ParserError: key = "parser"; fallback = "语法错误"
        // 展开诊断借语义域报出（检查点在类型检查之前，归属同一次静态检查）。
        case is UnrollError: key = "semantic"; fallback = "语义错误"
        // 展开诊断借语义域报出（检查点在类型检查之前，归属同一次静态检查）。
        case is UnrollError: key = "semantic"; fallback = "语义错误"
        case is SemanticError: key = "semantic"; fallback = "语义错误"
        case is WorkspaceInterfaceDriftError: key = "semantic"; fallback = "语义错误"
        case is SemanticWarning: key = "semanticWarning"; fallback = "语义警告"
        case let e as TypeError:
            // await/wait 的检查期诊断沿用 E6 码，标签随码域走。
            if e.diagnosticCode.hasPrefix("E6-") {
                key = "irgen"; fallback = "IR 生成错误"
            } else {
                key = "type"; fallback = "类型错误"
            }
        case is RuntimeError: key = "runtime"; fallback = "运行时错误"
        // 能力门禁复用 irgen 域的 `E6` 错误码面，因此显示该域的标签，
        // 而不是通用兜底标签。
        case is IRLowerer.IRLoweringError: key = "irgen"; fallback = "IR 生成错误"
        case is IRValidator.Failure: key = "validator"; fallback = "IR 结构错误"
        case is LoaderError: key = "loader"; fallback = "清单错误"
        case let e as PiniError:
            switch e {
            case .lexer: key = "lexer"; fallback = "词法错误"
            case .parser: key = "parser"; fallback = "语法错误"
            case .typeCheck: key = "type"; fallback = "类型错误"
            case .semantic: key = "semantic"; fallback = "语义错误"
            case .runtime: key = "runtime"; fallback = "运行时错误"
            case .io: key = "io"; fallback = "IO 错误"
            }
        default: key = "general"; fallback = "错误"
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

    /// 错误消息：TOML 语言资源优先（code → 模板 + 参数填充），资源未覆盖时硬编码兜底。
    public static func message(of error: Error, language: DiagnosticLanguage? = nil) -> String {
        // 清单错误自带路径/原因文本，不走解析码模板（模板占位无对应载荷）。
        if let loader = error as? LoaderError { return hardcodedMessage(of: loader) }
        if let d = error as? any DiagnosticProviding {
            let args = diagnosticArgs(of: error)
            return DiagnosticResources.shared.message(
                code: d.diagnosticCode, args: args, language: language, fallback: hardcodedMessage(of: error))
        }
        return error.localizedDescription
    }

    /// 从错误 case 关联值提取模板参数（label → String）。位置参数不入参。
    static func diagnosticArgs(of error: Error) -> [String: String] {
        // 非法转义按转义文本取槽：模板槽名与载荷无 label 的元组分量对不上。
        if let e = error as? LexerError, case .invalidEscape(let escape, _) = e {
            return ["escape": escape]
        }
        // 接口漂移是包级诊断：模板槽是 {name} 与 {detail}，与字段名不同，故显式取槽。
        if let e = error as? WorkspaceInterfaceDriftError {
            return ["name": e.packageName, "detail": e.detailText]
        }
        // IR 门控错误按字段显式取槽 —— 模板槽名与字段名不同（{feature} ← message），反射猜不出来。
        if let e = error as? IRLowerer.IRLoweringError {
            // E6-005 的模板要 {expected} / {got} 两槽。未填的占位符不会被隐藏（fill 只替换传入的
            // key），故两值缺一就退回 {feature}，免得把 '{expected}' 字面量印给用户。
            if let expected = e.expected, let got = e.got {
                return ["expected": expected, "got": got]
            }
            return ["feature": e.message]
        }
        // 验证器的违约同理：整份报告进 {feature}，一处不落地带在消息里。
        if let e = error as? IRValidator.Failure { return ["feature": e.report] }
        // 环路径是名字列表，Mirror 会印成 `["甲块", "乙块"]` ⇒ 按展示形填 {path}。
        if let w = error as? SemanticWarning, let path = w.cyclePathText { return ["path": path] }
        guard let child = Mirror(reflecting: error).children.first else { return [:] }
        var args: [String: String] = [:]
        for case let (label?, value) in Mirror(reflecting: child.value).children where label != "location" {
            args[label] = String(describing: value)
        }
        return args
    }

    /// 硬编码兜底消息（资源未覆盖该码时使用；与 zh 资源文案一致）。
    public static func hardcodedMessage(of error: Error) -> String {
        switch error {
        case let e as LexerError:
            switch e {
            case .invalidCharacter(let ch, _): return "invalid character '\(ch)'"
            case .unterminatedString: return "unterminated string literal"
            case .indentationError: return "indentation error"
            case .invalidEscape(let escape, _): return "非法转义 '\(escape)'"
            case .invisibleCharacter(let label, _): return "源码含不可见字符 '\(label)'"
            case .misplacedCombiningMark(let label, _):
                return "组合附加符号 '\(label)' 不能作标识符首字符"
            case .mixedScriptIdentifier(let name, _):
                return "标识符 '\(name)' 混用多个高风险脚本"
            }
        case let e as ParserError:
            return parserMessage(e)
        case let e as UnrollError:
            return unrollMessage(e)
        case let e as UnrollError:
            return unrollMessage(e)
        case let e as SemanticError:
            return semanticMessage(e)
        case let e as TypeError:
            return typeMessage(e)
        case let e as RuntimeError:
            return runtimeMessage(e)
        case let e as LexerWarning:
            switch e {
            case .bidirectionalControl(let label, _, _):
                return "注释或字符串里出现双向控制字符 '\(label)'"
            }
        case let e as SemanticWarning:
            switch e {
            case .givenCycle(let path, _):
                return "given block materialization cycle: " + path.joined(separator: " → ")
            case .unusedVariable(let name, _): return "unused variable '\(name)'"
            case .implicitAliasNameMismatch(let alias, let target, _):
                return "implicit alias '\(alias)' does not match the target module name '\(target)'"
            case .automaticErrorCode(let typeName, let code, _):
                return "type '\(typeName)' declares no error code; \(code) was assigned automatically"
            case .duplicateErrorCode(let code, let first, let others, _):
                return "error code \(code) belongs to both '\(first)' and \(others)"
            case .variadicForeignSymbol(let name, _):
                return "foreign function '\(name)' is variadic: only the LLVM channel can call it"
            case .stringHandleForeignSymbol(let name, _):
                return "foreign function '\(name)' uses a string handle: only the LLVM channel and `build --shared` provide those symbols"
            case .confusableIdentifier(let name, let existing, _):
                return "identifier '\(name)' looks the same as '\(existing)'"
            case .unusedInjectedAlias(let alias, let target, _):
                return "injected alias '\(alias)' is unused: none of the '\(target)' public names are referenced here"
            case .usingParameterWrite(let name, _):
                return "write through `using` parameter '\(name)': the given default instance is shared across call sites, so writes from multiple places (especially concurrent tasks) risk data races"
            case .sameTypeCast(let typeName, _):
                return "both sides of `as` have the same type (\(typeName)): the cast changes nothing"
            }
        case let e as IRValidator.Failure:
            return e.report
        case let e as LoaderError:
            return e.errorDescription ?? "清单错误"
        case let e as PiniError:
            switch e {
            case .lexer(let d, _): return d
            case .parser(let d, _): return d
            case .typeCheck(let d, _): return d
            case .semantic(let d, _): return d
            case .runtime(let d, _): return d
            case .io(let d): return d
            }
        default:
            return error.localizedDescription
        }
    }

    /// 展开错误的兜底文案（资源未覆盖该码时使用）。
    private static func unrollMessage(_ error: UnrollError) -> String {
        switch error {
        case .tableNotLiteral:
            return "unroll 的表必须是写在原地的字面量集合：数组字面量，元素是标量字面量或元组字面量"
        case .rowMismatch(let row, let expected, let actual, _):
            return "unroll 第 \(row) 行有 \(actual) 个分量，模式要 \(expected) 个"
        case .bodyNameConflict(let name, let reason, _):
            return "展开体里不能用 '\(name)'：\(reason)"
        case .emptyTable:
            return "unroll 的表是空的，展开零轮"
        case .tooManyRows(let count, let limit, _):
            return "unroll 展开 \(count) 轮，超过上限 \(limit)"
        }
    }

    // MARK: - 各错误类型消息（中文）

    private static func parserMessage(_ error: ParserError) -> String {
        switch error {
        case .unexpectedToken(let expected, let actual, _): return "expected \(expected), got \(actual)"
        case .expectedToken(let token, _): return "expected token \(token)"
        case .missingIndent: return "缺少缩进"
        case .missingDedent: return "缺少反缩进"
        case .invalidDeclaration(let reason, _): return "无效声明：\(reason)"
        case .invalidExpression(let reason, _): return "无效表达式：\(reason)"
        case .invalidStatement(let reason, _): return "无效语句：\(reason)"
        case .invalidType(let reason, _): return "无效类型：\(reason)"
        case .missingBlockBody: return "缺少块体"
        case .missingBlockEnd: return "缺少块结束"
        case .invalidModifier(let reason, _): return "无效修饰符：\(reason)"
        case .missingParameterName: return "缺少参数名"
        case .missingFieldName: return "缺少字段名"
        case .missingCaseName: return "缺少 case 名"
        case .missingMethodName: return "缺少方法名"
        case .missingTraitName: return "缺少 trait 名"
        case .missingStructName: return "缺少结构名"
        case .missingObjectName: return "缺少对象名"
        case .missingEnumName: return "缺少枚举名"
        case .missingGenericParam: return "缺少泛型参数"
        case .missingLabel: return "缺少标签"
        case .unexpectedEOF: return "意外到达文件末尾"
        case .methodDefaultAssumptionTerminated: return "块内函数必须显式声明 self 修饰符（如 `方法名|self()` 或 `方法名|Self()`）"
        case .usingParameterNotAllowed(let reason, _): return "`using` 形参不可用在此位置：\(reason)"
        }
    }

    private static func semanticMessage(_ error: SemanticError) -> String {
        switch error {
        case .undefinedVariable(let name, _): return "未定义变量 '\(name)'"
        case .undefinedFunction(let name, _): return "未定义函数 '\(name)'"
        case .undefinedType(let name, _): return "未定义类型 '\(name)'"
        case .redeclaredSymbol(let name, _): return "符号重复声明 '\(name)'"
        case .inaccessibleSymbol(let name, let definedIn, let level, _): return "符号 '\(name)'（\(level.label)）定义于 '\(definedIn)'，从当前文件不可见"
        case .unknownMatchCase(let caseName, _): return "未知 match case '\(caseName)'"
        case .nonExhaustiveMatch(let missingCases, _): return "match 未穷尽覆盖枚举：缺少 case \(missingCases.joined(separator: ", "))（需覆盖全部 case，或用 `case _:` 兜底）"
        case .captureWithoutDeclaration(let name, _): return "外层变量 '\(name)' 须经 capture 声明后使用（capture 行须先于首次使用）"
        case .invalidCaptureTarget(let name, let reason, _): return "capture 目标无效：'\(name)' —— \(reason)"
        case .moduleDependencyCycle(let chain): return "模块依赖环（R2 禁环）：\(chain.joined(separator: " → "))"
        case .moduleRootMissing(let path): return "模块根 '\(path)' 缺少 pini.toml 或 .pini 源文件（R1 物理边界）"
        case .crossModuleAccessDenied(let symbol, _): return "符号 '\(symbol)' 非 public，不可跨模块引入（G52 D8：门槛 = 仅 public）"
        case .injectedSymbolConflict(let symbol, let holder, _): return "注入符号 '\(symbol)' 与 \(holder) 冲突（D-4：裸名必须无歧义）；请改用显式别名并以 `别名.符号` 限定调用"
        case .foreignSignatureConflict(let name, let firstFile, _): return "外部符号 '\(name)' 的声明与 '\(firstFile)' 中的那份不一致（签名或标志不同）"
        case .foreignSymbolNotCIdentifier(let name, _): return "外部符号名 '\(name)' 不是合法 C 标识符"
        case .untranslatedForeignMacro(let name, let reason, _):
            return "'\(name)' 是 C 头文件里的宏，`pini bind` 没有翻译它：\(reason)"
        case .deferBodyExit(let reason, _):
            return "无效语句：\(reason)"
        }
    }

    private static func typeMessage(_ error: TypeError) -> String {
        switch error {
        case .mismatch(let expected, let got, _): return "类型不匹配：期望 \(expected)，实际得到 \(got)"
        case .undefined(let name, _): return "未定义类型 '\(name)'"
        case .cannotInfer: return "无法推断类型"
        case .invalidOperation(let op, let type, _): return "对类型 '\(type)' 执行 '\(op)' 无效"
        case .argumentCountMismatch(let expected, let got, _): return "参数数量不匹配：期望 \(expected) 个，实际 \(got) 个"
        case .genericArgumentCountMismatch(let typeName, let expected, let got, _): return "泛型 '\(typeName)' 类型实参数量不匹配：期望 \(expected)，实际 \(got)"
        case .traitRequirementNotSatisfied(let typeName, let traitName, let methodName, _): return "类型 '\(typeName)' 声明实现 trait '\(traitName)' 但未提供抽象方法 '\(methodName)'"
        case .traitMethodSignatureMismatch(let typeName, let traitName, let methodName, let detail, _): return "类型 '\(typeName)' 实现 trait '\(traitName)' 的方法 '\(methodName)' 签名不符：\(detail)"
        case .rawConformanceViolation(let typeName, let detail, _):
            return "类型 '\(typeName)' 声明实现 Raw，但\(detail)"
        case .invalidConstantEnum(let typeName, let detail, _):
            return "常量枚举 '\(typeName)' 声明不合法：\(detail)"
        case .unknownMember(let typeName, let memberName, _): return "类型 '\(typeName)' 没有成员 '\(memberName)'"
        case .reassignmentToImmutable(let variableName, _): return "不能对 'let' 不可变变量 '\(variableName)' 重新赋值"
        case .inaccessibleSymbol(let name, let definedIn, let level, _): return "符号 '\(name)'（\(level.label)）定义于 '\(definedIn)'，从当前文件不可见"
        case .inaccessibleField(let typeName, let fieldName, _): return "字段 '\(typeName).\(fieldName)' 为 type-private（仅 \(typeName) 类型自身的方法可访问）"
        case .sharedReferenceAcrossTasks(let typeName, let paramName, let functionName, _): return "不能把引用类型 '\(typeName)' 传给并发进程 '\(functionName)' 的形参 '\(paramName)'：跨任务共享可变引用不安全。改传值类型（struct），或让 '\(functionName)' 返回结果后用 `joinAll` 汇合"
        case .givenBlockTypeInValuePosition(let typeName, _): return "给定块类型名 '\(typeName)' 不能直接当值 —— 默认实例须经**取用参数**取得：在签名里写 `using 名: \(typeName)`，体内用 `名.字段`（ADR-001）"
        case .exportCInvalid(let reason, _): return "对外发布：\(reason)"
        case .errorCodeInvalid(let reason, _): return "错误码无效：\(reason)"
        case .foreignTypeNotRepresentable(let type, let reason, _): return "外部符号的类型 '\(type)' 不可用：\(reason)"
        case .foreignTypeWidthNotInIR(let type, _): return "外部符号的类型 '\(type)' 在 IR 里没有对应宽度"
        case .foreignStringInReturnPosition: return "外部函数的返回类型不能是 String：C 返回的指针归属不明"
        case .foreignCallbackNotFreeFunction(let reason, _): return "回调实参不合格：\(reason)"
        case .foreignCallbackBoolean: return "回调签名里不能出现 Bool：Pini 的 i1 与 C 的 _Bool 寄存器约定不同，改用 I32"
        case .foreignVarargsOnNonFunction(let symbol, _): return "`|varargs` 只对函数条目成立：`\(symbol)` 是数据符号"
        case .foreignVariadicArgument(let position, let type, let reason, _):
            return "变参的第 \(position) 个实参类型 `\(type)` 不能传给 C：\(reason)"
        case .foreignMacroUnavailable(let name, let reason, _):
            return "宏常量 '\(name)' 在这里取不到值：\(reason)"
        case .foreignMacroTypeNotScalar(let name, let type, _):
            return "`|macro` 的类型必须是标量：'\(name)' 声明为 '\(type)'"
        case .stringHandleOutsideCFace(let type, _):
            return "`\(type)` 只在 C 面上成立：写在外部函数声明里，或写在带 `|c` 条目的函数签名上"
        case .missingArgumentLabel(let callee, let param, _, _, _, _):
            return "调用 '\(callee)' 缺少实参标签：形参 '\(param)' 要求写 '\(param) = ...'"
        case .unexpectedArgumentLabel(let callee, let param, _):
            return "调用 '\(callee)' 的形参 '\(param)' 已退出标签面（声明为 '_\(param)'），实参不要写标签"
        case .duplicateArgumentLabel(let callee, let param, _):
            return "调用 '\(callee)' 重复写了形参 '\(param)' 的标签"
        case .lifecycleShapeInvalid(let reason, _): return "析构声明无效：\(reason)"
        case .missingReturn(let function, _): return "值返回体缺少返回：`\(function)` 有路径既没有 return，末句也不是交出值的表达式"
        case .weakOperandNotObject(let type, _): return "`weak` 的操作数必须是对象：`\(type)` 没有弱引用旁表"
        case .unownedOperandNotObject(let type, _): return "`UnownedRef` 的操作数必须是对象：`\(type)` 没有可借的对象箱"
        case .implFormRejectsTarget(let block, _):
            return "实现块 `\(block)` 只收本形目标：结构实现块收结构、对象实现块收对象、特征实现块收特征，其余目标写 `[[名称]]`"
        case .abstractMemberOutsideTrait(let targetType, let methodName, _):
            return "实现块目标 `\(targetType)` 不是特征：成员 `\(methodName)` 没有方法体，抽象签名只在特征目标上成立"
        case .tryPositionInvalid:
            return "try 只许语句位、变量初值位与返回位三处；先取到变量里再展开"
        case .readonlyParameterReassignment(let name, _):
            return "不能对只读形参 '\(name)' 重新赋值"
        case .readonlyParameterWrite(let name, _):
            return "不能修改只读形参 '\(name)'：值类型形参只读，先绑定到局部 var 或改为返回新值"
        case .readonlyReceiverMethodCall(let typeName, let methodName, let variableName, _):
            return "不能在只读值类型 '\(variableName): \(typeName)' 上调用修改自身的方法 '\(methodName)'"
        case .chanElementNotShareable(let type, let element, _):
            return "通道元素类型 '\(element)' 含引用类型 '\(type)'：通道可跨任务传递，元素不得携带 object（含嵌套）"
        case .joinContextMismatch:
            return "`await`/`wait` 与所在函数体不匹配：`await` 只能用于异步体（`=>`），`wait` 只能用于同步体（`->`）"
        case .joinPositionInvalid:
            return "`await` 落在没有可恢复续跑点的位置：它会让出当前任务，而这里回不到精确的续跑点"
        }
    }

    /// 运行时错误的正文（不带位置、不带诊断码）：测试报告只取这一格，
    /// 位置由失败行单独给出 —— 两引擎那个格必须逐字节相同。
    public static func runtimeMessage(_ error: RuntimeError) -> String {
        switch error {
        case .undefinedVariable(let name, _): return "未定义变量 '\(name)'"
        case .immutableVariable(let name, _): return "不可修改的变量 '\(name)'"
        case .typeMismatch(let expected, let got, _): return "类型不匹配：期望 \(expected)，实际得到 \(got)"
        case .divisionByZero: return "除以零"
        case .indexOutOfRange: return "索引越界"
        case .invalidOperation(let reason, _): return "无效操作：\(reason)"
        case .mainNotFound: return "未找到 main 函数"
        case .notCallable: return "值不可调用"
        case .arityMismatch(let expected, let got, _): return "参数数量不匹配：期望 \(expected) 个，实际 \(got) 个"
        case .inaccessibleField(let typeName, let fieldName, _): return "无法访问私有字段 '\(typeName).\(fieldName)'：该字段为 type-private，仅 \(typeName) 类型自身的方法可访问"
        case .taskCancelled(let reason, _): return reason
        case .matchNotExhaustive(let value, _): return "match 未穷尽：值 '\(value)' 未匹配任何 case 且无 `case _:` 兜底"
        case .assertionFailed(let message, _): return "断言失败：\(message)"
        case .panic(let message, _): return "panic：\(message)"
        case .argumentCountMismatch(let name, let expected, let got, _): return "原生函数 \(name) 参数数量不匹配：期望 \(expected) 个，实际 \(got) 个"
        case .undefinedNativeFunction(let name, let available, _): return "未注册的原生函数 '\(name)'（`[名称|foreign]` 声明的 C 函数须在原生函数表内）；可用：\(available.isEmpty ? "（无）" : available.joined(separator: ", "))"
        case .libraryNotFound(let library, let searched, _): return "FFI 库 '\(library)' 未找到（已搜索：\(searched.isEmpty ? "（无搜索路径）" : searched.joined(separator: ", "))）"
        case .symbolNotFound(let symbol, let searched, _): return "未找到外部符号 '\(symbol)'（已查：\(searched.isEmpty ? "（无）" : searched.joined(separator: ", "))）"
        case .entryMainMismatch(let entries, let declaredIn, _): return "入口配置与代码不一致：清单声明入口为 \(entries.joined(separator: " / "))，但 main 定义在 \(declaredIn)"
        case .variadicCallUnsupported(let name, _):
            return "变参调用 '\(name)' 需要 C 变参 ABI，解释器只能按固定签名转发 —— 这条只在 `run-llvm` 上成立"
        case .stringHandleCallUnsupported(let name, _):
            return "调用 '\(name)' 要用字符串句柄：句柄由运行时段持有，`pini` 进程里没有这些符号 —— 这条只在 `run-llvm` 与 `build --shared` 上成立"
        }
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
