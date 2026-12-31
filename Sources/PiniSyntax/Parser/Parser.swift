import Foundation

/// 解析结果：成功产出的 AST 模块 + 收集到的全部解析错误。
/// 用于「多错误同报」场景，配合 `Parser.parseModuleCollectingErrors()`。
public struct ParseResult {
    public let module: Module
    public let errors: [ParserError]
    /// 过渡期解析警告：旧 `|` 声明/标签写法仍被接受，但每处记一条迁移提示。
    public let warnings: [ParserWarning]

    public init(module: Module, errors: [ParserError], warnings: [ParserWarning] = []) {
        self.module = module
        self.errors = errors
        self.warnings = warnings
    }
}

public class Parser {
    private var tokens: [Token]
    private let fileName: String
    private var position: Int = 0
    /// 类型位闭合拆开 `>>` 的位置记录：前瞻失败时据此合回，避免回退路径看丢移位记号。
    private var splitPoints: [Int] = []

    // 错误收集模式状态（panic-mode 恢复）：收集模式下语句级错误就地记录并跳过恢复，
    // 而非向上冒泡导致整个声明体丢失并生成伪顶级声明。
    private var collectMode: Bool = false
    /// 多项 import 块里首项之后的余项缓冲，由 parseModuleImpl 逐位排干。
    private var pendingImportDecls: [ImportDecl] = []
    private var diagnostics: [ParserError] = []
    private var transitionWarnings: [ParserWarning] = []

    public init(tokens: [Token], fileName: String) {
        self.tokens = tokens
        self.fileName = fileName
    }

    // MARK: - 辅助方法

    private var currentToken: Token {
        guard position < tokens.count else {
            return .eof(SourceLocation(line: 0, column: 0, fileName: fileName))
        }
        return tokens[position]
    }

    private var currentLocation: SourceLocation {
        return currentToken.location
    }

    @discardableResult
    private func advance() -> Token {
        let token = currentToken
        position += 1
        return token
    }

    private func peek(offset: Int = 1) -> Token {
        let idx = position + offset
        guard idx < tokens.count else {
            return .eof(SourceLocation(line: 0, column: 0, fileName: fileName))
        }
        return tokens[idx]
    }

    // MARK: - 右尖号闭合

    /// 类型位与块头的闭合记号：词法层把 `>>` 并成一条右移记号，类型位须按两颗 `>` 供给。
    /// 拆分在游标处插入后一颗，幂等；拆分点记入 `splitPoints`，供前瞻失败时合回。
    private func splitCurrentRightShift() {
        guard position < tokens.count, case .rightShift(let location) = tokens[position] else { return }
        tokens[position] = .greaterThan(location)
        let tail = SourceLocation(line: location.line, column: location.column + 1, fileName: location.fileName)
        tokens.insert(.greaterThan(tail), at: position + 1)
        splitPoints.append(position)
    }

    /// 当前记号能否充当类型位闭合的 `>`：单记号，或并写 `>>` 的前一颗。
    private var isAtTypeCloseAngle: Bool {
        if case .greaterThan = currentToken { return true }
        if case .rightShift = currentToken { return true }
        return false
    }

    /// 消费一颗闭合 `>`；并写 `>>` 只吃前一颗，后一颗留在原位给外层闭合。
    @discardableResult
    private func consumeTypeCloseAngle() -> Bool {
        if case .greaterThan = currentToken {
            advance()
            return true
        }
        guard case .rightShift = currentToken else { return false }
        splitCurrentRightShift()
        advance()
        return true
    }

    /// 前瞻回滚：把本次前瞻新增的拆分合回右移记号，再把游标放回起点。
    /// 只合 `keepingSplits` 之后新增的拆分；已定稿的拆分保持不动。
    private func rollbackLookahead(to savedPosition: Int, keepingSplits splitCount: Int) {
        while splitPoints.count > splitCount {
            let index = splitPoints.removeLast()
            guard index + 1 < tokens.count,
                case .greaterThan(let head) = tokens[index],
                case .greaterThan = tokens[index + 1]
            else { continue }
            tokens[index] = .rightShift(head)
            tokens.remove(at: index + 1)
        }
        position = savedPosition
    }

    private func check(_ expected: Token) -> Bool {
        switch (currentToken, expected) {
        case (.keyword(let k1, _), .keyword(let k2, _)): return k1 == k2
        case (.identifier(_, _), .identifier(_, _)): return true
        case (.integerLiteral(_, _), .integerLiteral(_, _)): return true
        case (.floatLiteral(_, _), .floatLiteral(_, _)): return true
        case (.stringLiteral(_, _), .stringLiteral(_, _)): return true
        case (.boolLiteral(_, _), .boolLiteral(_, _)): return true
        case (.plus(_), .plus(_)): return true
        case (.minus(_), .minus(_)): return true
        case (.star(_), .star(_)): return true
        case (.slash(_), .slash(_)): return true
        case (.percent(_), .percent(_)): return true
        case (.increment(_), .increment(_)): return true
        case (.decrement(_), .decrement(_)): return true
        case (.logicalAnd(_), .logicalAnd(_)): return true
        case (.logicalOr(_), .logicalOr(_)): return true
        case (.logicalNot(_), .logicalNot(_)): return true
        case (.equal(_), .equal(_)): return true
        case (.notEqual(_), .notEqual(_)): return true
        case (.lessThanOrEqual(_), .lessThanOrEqual(_)): return true
        case (.greaterThanOrEqual(_), .greaterThanOrEqual(_)): return true
        case (.lessThan(_), .lessThan(_)): return true
        case (.greaterThan(_), .greaterThan(_)): return true
        case (.bitwiseAnd(_), .bitwiseAnd(_)): return true
        case (.bitwiseXor(_), .bitwiseXor(_)): return true
        case (.bitwiseNot(_), .bitwiseNot(_)): return true
        case (.leftShift(_), .leftShift(_)): return true
        case (.rightShift(_), .rightShift(_)): return true
        case (.assign(_), .assign(_)): return true
        case (.plusAssign(_), .plusAssign(_)): return true
        case (.minusAssign(_), .minusAssign(_)): return true
        case (.multiplyAssign(_), .multiplyAssign(_)): return true
        case (.divideAssign(_), .divideAssign(_)): return true
        case (.moduloAssign(_), .moduloAssign(_)): return true
        case (.andAssign(_), .andAssign(_)): return true
        case (.orAssign(_), .orAssign(_)): return true
        case (.xorAssign(_), .xorAssign(_)): return true
        case (.leftShiftAssign(_), .leftShiftAssign(_)): return true
        case (.rightShiftAssign(_), .rightShiftAssign(_)): return true
        case (.leftParen(_), .leftParen(_)): return true
        case (.rightParen(_), .rightParen(_)): return true
        case (.leftBracket(_), .leftBracket(_)): return true
        case (.rightBracket(_), .rightBracket(_)): return true
        case (.leftBrace(_), .leftBrace(_)): return true
        case (.rightBrace(_), .rightBrace(_)): return true
        case (.colon(_), .colon(_)): return true
        case (.doubleColon(_), .doubleColon(_)): return true
        case (.comma(_), .comma(_)): return true
        case (.arrow(_), .arrow(_)): return true
        case (.doubleArrow(_), .doubleArrow(_)): return true
        case (.pipe(_), .pipe(_)): return true
        case (.dot(_), .dot(_)): return true
        case (.indent(_), .indent(_)): return true
        case (.dedent(_), .dedent(_)): return true
        case (.newline(_), .newline(_)): return true
        case (.eof(_), .eof(_)): return true
        default: return false
        }
    }

    // MARK: - 声明/标签分隔符与过渡警告

    /// 分隔符判定：新写法 `::` 与旧写法 `|` 在过渡期都算分隔符。
    private func isSeparator(_ token: Token) -> Bool {
        switch token {
        case .doubleColon(_), .pipe(_): return true
        default: return false
        }
    }

    private func isSeparatorToken() -> Bool { isSeparator(currentToken) }

    /// 取紧邻当前分隔符前后的文本拼成迁移片段；`名<T>::impl` 跳过泛型形参取块名。
    private func legacySeparatorSnippet() -> (old: String, new: String) {
        let nextLexeme = position + 1 < tokens.count ? tokens[position + 1].lexeme : ""
        var ownerIndex = position - 1
        if ownerIndex >= 0, case .greaterThan(_) = tokens[ownerIndex] {
            var depth = 0
            while ownerIndex >= 0 {
                let tok = tokens[ownerIndex]
                if case .greaterThan(_) = tok { depth += 1 }
                if case .rightShift(_) = tok { depth += 2 }
                if case .lessThan(_) = tok {
                    depth -= 1
                    if depth <= 0 { ownerIndex -= 1; break }
                }
                ownerIndex -= 1
            }
        }
        let ownerLexeme = ownerIndex >= 0 ? tokens[ownerIndex].lexeme : ""
        return ("\(ownerLexeme)|\(nextLexeme)", "\(ownerLexeme)::\(nextLexeme)")
    }

    /// 消费当前分隔符：旧 `|` 直接报定向迁移错误，位置指向该记号。
    private func consumeSeparator() throws {
        if case .pipe(let loc) = currentToken {
            let snippet = legacySeparatorSnippet()
            throw ParserError.legacySeparator(old: snippet.old, new: snippet.new, location: loc)
        }
        advance()
    }

    private func checkKeyword(_ keyword: Keyword) -> Bool {
        if case .keyword(keyword, _) = currentToken {
            return true
        }
        return false
    }

    private func expect(_ expected: Token) throws -> Token {
        if check(expected) {
            return advance()
        }
        // 文件在期待位之前结束：单列「意外到达文件末尾」，与「记号不符」分开报。
        if isEOF() {
            throw ParserError.unexpectedEOF(location: currentLocation)
        }
        let expectedDesc = tokenDescription(expected)
        let actualDesc = tokenDescription(currentToken)
        throw ParserError.unexpectedToken(expected: expectedDesc, actual: actualDesc, location: currentLocation)
    }

    /// 块头定界符收尾：`(`/`{`/`[`/`<` 的闭合位缺记号即「缺少块结束」，
    /// 与块体内部缺记号区分开——后者是普通记号不符，不是块没闭合。
    private func expectBlockEnd(_ expected: Token) throws -> Token {
        if check(expected) {
            return advance()
        }
        throw ParserError.missingBlockEnd(location: currentLocation)
    }

    private func expectKeyword(_ keyword: Keyword) throws {
        if case .keyword(keyword, _) = currentToken {
            advance()
            return
        }
        let actualDesc = tokenDescription(currentToken)
        throw ParserError.unexpectedToken(expected: keyword.rawValue, actual: actualDesc, location: currentLocation)
    }

    private func match(_ expected: Token) -> Bool {
        if check(expected) {
            advance()
            return true
        }
        return false
    }

    private func matchKeyword(_ keyword: Keyword) -> Bool {
        if case .keyword(keyword, _) = currentToken {
            advance()
            return true
        }
        return false
    }

    private func isNewline() -> Bool {
        if case .newline(_) = currentToken {
            return true
        }
        return false
    }

    private func skipNewlines() {
        while isNewline() {
            advance()
        }
    }

    private func peekPastNewlines(offset: Int = 1) -> Token {
        var idx = position + offset
        while idx < tokens.count {
            let t = tokens[idx]
            if case .newline = t {
                idx += 1
                continue
            }
            return t
        }
        return .eof(SourceLocation(line: 0, column: 0, fileName: fileName))
    }

    private func isEOF() -> Bool {
        if case .eof(_) = currentToken {
            return true
        }
        return false
    }

    /// 当前位置之后只剩换行、缩进变动与文件末尾：句子写到一半就断了。
    /// 与 isEOF 的差别在于它跨过行尾换行，故 `= ` 后直接换行的截断也能判出。
    private func isAtFileEnd() -> Bool {
        var idx = position
        while idx < tokens.count {
            switch tokens[idx] {
            case .newline, .indent, .dedent:
                idx += 1
            case .eof(_):
                return true
            default:
                return false
            }
        }
        return true
    }

    private func tokenDescription(_ token: Token) -> String {
        switch token {
        case .indent: return "INDENT"
        case .dedent: return "DEDENT"
        case .newline: return "NEWLINE"
        case .eof: return "EOF"
        default: return token.lexeme
        }
    }

    // MARK: - 顶级解析

    // MARK: - 模块解析入口

    public func parseModule() throws -> Module {
        let result = parseModuleImpl(collectErrors: false)
        if let first = result.errors.first {
            throw first
        }
        return Desugar.desugar(result.module)
    }

    /// 收集模式入口：不抛出，返回 `(module, errors)`，单文件可一次性报多错。
    public func parseModuleCollectingErrors() -> ParseResult {
        let result = parseModuleImpl(collectErrors: true)
        return ParseResult(module: Desugar.desugar(result.module), errors: result.errors, warnings: result.warnings)
    }

    private func parseModuleImpl(collectErrors: Bool) -> ParseResult {
        var declarations: [TopLevelDecl] = []
        var imports: [ImportDecl] = []
        var exports: [ExportDecl] = []
        let startLocation = currentLocation
        self.collectMode = collectErrors
        self.transitionWarnings = []
        if collectErrors { self.diagnostics = [] }

        skipNewlines()

        while !isEOF() {
            do {
                let decl = try parseTopLevelDecl()
                switch decl {
                case .importDecl(let imp):
                    imports.append(imp)
                case .exportDecl(let exp):
                    // 每个文件一张发布表：第二块并进去，不另起一套条目。
                    guard exports.isEmpty else {
                        throw ParserError.invalidDeclaration(
                            reason: DiagnosticText.key("E2-005_r18"),
                            location: exp.location)
                    }
                    exports.append(exp)
                default:
                    declarations.append(decl)
                }
                // 排干多项 import 块的余项，保持书写顺序进 imports。
                if !pendingImportDecls.isEmpty {
                    imports.append(contentsOf: pendingImportDecls)
                    pendingImportDecls = []
                }
            } catch let error as ParserError {
                if !collectErrors {
                    // 非收集模式：遇首个错即抛，把已解析的声明连同这条错误一起返回
                    return ParseResult(
                        module: Module(declarations: declarations, location: startLocation),
                        errors: [error], warnings: self.transitionWarnings)
                }
                // 收集模式：记录错误并 resync 到下一顶级声明继续解析
                self.diagnostics.append(error)
                resyncToNextTopLevelDecl()
            } catch {
                let wrapped = ParserError.unexpectedToken(
                    expected: "—", actual: String(describing: error), location: currentLocation)
                if !collectErrors {
                    return ParseResult(
                        module: Module(declarations: declarations, location: startLocation),
                        errors: [wrapped], warnings: self.transitionWarnings)
                }
                self.diagnostics.append(wrapped)
                resyncToNextTopLevelDecl()
            }
            skipNewlines()
        }

        return ParseResult(
            module: Module(
                declarations: declarations,
                imports: imports,
                exports: exports,
                location: startLocation),
            errors: collectErrors ? self.diagnostics : [],
            warnings: self.transitionWarnings)
    }

    /// 跳到下一源码行的起点，使顶级循环能尝试解析后续声明。
    /// 保证至少前进一次，避免在同一失败 token 上重试导致死循环。
    private func resyncToNextTopLevelDecl() {
        var advanced = false
        var iterations = 0
        let maxIterations = tokens.count + 4
        while !isEOF() && iterations < maxIterations {
            iterations += 1
            let previousWasNewline =
                position > 0
                && (position - 1 < tokens.count)
                && isNewlineToken(tokens[position - 1])
            if advanced && previousWasNewline {
                return
            }
            advance()
            advanced = true
        }
    }

    private func isNewlineToken(_ token: Token) -> Bool {
        if case .newline = token { return true }
        return false
    }

    /// 在收集模式下尝试解析一条语句；失败时记录错误并跳到下一行边界恢复，
    /// 使单个声明体内也能一次性收集多个语句级错误。
    /// 非收集模式下任一错误直接向上冒泡，保持「遇错即抛」，调用方无需改动。
    private func parseStatementWithRecovery(into statements: inout [Statement]) throws {
        do {
            let stmt = try parseStatement()
            statements.append(stmt)
        } catch let error as ParserError {
            if !collectMode {
                throw error
            }
            diagnostics.append(error)
            resyncToNextLineOrBlockEnd()
        } catch {
            if !collectMode {
                throw error
            }
            diagnostics.append(
                ParserError.unexpectedToken(
                    expected: "—", actual: String(describing: error), location: currentLocation))
            resyncToNextLineOrBlockEnd()
        }
    }

    /// 跳过当前损坏语句，定位到下一行起点（停在 NEWLINE 之前）或块结束（DEDENT / EOF），
    /// 保证至少前进一次以免在同一失败 token 上空转。不吞 DEDENT：由外层 `while !check(.dedent)`
    /// 自然结束块；停在 NEWLINE 之前则由外层 `skipNewlines()` 跨过，从而同一声明体内可报多错。
    private func resyncToNextLineOrBlockEnd() {
        if check(.dedent(currentLocation)) || isEOF() {
            return
        }
        var advanced = false
        var iterations = 0
        let maxIterations = tokens.count + 4
        while !isEOF() && !check(.dedent(currentLocation)) && iterations < maxIterations {
            iterations += 1
            if advanced && isNewline() {
                // 当前 token 是 NEWLINE：停在它之前，下一轮 skipNewlines 后即新行起点
                return
            }
            advance()
            advanced = true
        }
    }

    // MARK: - 顶级声明解析

    private func parseTopLevelDecl() throws -> TopLevelDecl {
        // 顶级导入导出只有块形式：`[当前文件名::import]` / `[当前文件名::export]`。

        // 按括号类型分派：行首 `((`/`{{`/`[[`/`<<` 双定界符 → 实现块
        switch currentToken {
        case .leftParen(_):
            if case .leftParen(_) = peek(offset: 1) {
                return .implDecl(try parseImplDecl())
            }
            return .structDecl(try parseStructDecl())
        case .leftBracket(_):
            if case .leftBracket(_) = peek(offset: 1) {
                return .implDecl(try parseImplDecl())
            }
            return try parseBracketDecl()
        case .leftBrace(_):
            if case .leftBrace(_) = peek(offset: 1) {
                return .implDecl(try parseImplDecl())
            }
            // 行首 `{名}` 恒为对象声明糖。
            return .objectDecl(try parseObjectDecl())
        case .lessThan(_):
            // 行首 `<<` → 特征实现块；`<名称>` → 特征声明
            if case .lessThan(_) = peek(offset: 1) {
                return .implDecl(try parseImplDecl())
            }
            // 特征体声明头：<名称>
            if isTopLevelDeclStart() {
                return .traitDecl(try parseTraitDecl())
            }
            // `< >`：名字位空缺，仍按特征头解析，由取名处报缺名。
            if case .greaterThan(_) = peek(offset: 1) {
                return .traitDecl(try parseTraitDecl())
            }
            // 否则作为表达式语句处理（< 用作比较运算符）
            return .statement(try parseStatement())
        default:
            // 检查是否是裸函数声明 `name(params,) -> (ret,)`
            if isBareFunctionDeclStart() {
                return .funcDecl(try parseBareFuncDecl(position: .freeFunction, allowUnsafeModifier: true))
            }
            // 否则可能是变量声明、表达式语句等
            return .statement(try parseStatement())
        }
    }

    // MARK: - import / export 声明解析

    /// 当前文件名（去 `.pini` 后缀）——import/export 块头名的校验基准。
    private var currentFileBaseName: String {
        let base = (fileName as NSString).lastPathComponent
        return base.hasSuffix(".pini") ? String(base.dropLast(5)) : base
    }

    /// 解析 `[当前文件名::import]` 块：`别名 = "包路径"` 项集（顶格块，下一顶级形态行闭合）。
    private func parseImportBlock(headerName: String, location: SourceLocation) throws -> ImportDecl {
        guard headerName == currentFileBaseName else {
            throw ParserError.invalidDeclaration(
                reason: DiagnosticText("E2-005_r17", ["a0": String(describing: currentFileBaseName), "a1": String(describing: headerName)]),
                location: location
            )
        }
        var items: [(alias: String, path: String, location: SourceLocation)] = []
        skipNewlines()
        while !isEOF() {
            // 项行形态：IDENT = STRING
            guard case .identifier(let alias, let itemLocation) = currentToken else { break }
            guard case .assign(_) = peek() else { break }
            advance()  // 别名
            advance()  // =
            guard case .stringLiteral(let path, _) = currentToken else {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText.key("E2-005_r16"), location: currentLocation)
            }
            advance()
            items.append((alias: alias, path: path, location: itemLocation))
            skipNewlines()
        }
        guard let first = items.first else {
            throw ParserError.invalidDeclaration(reason: DiagnosticText.key("E2-005_r15"), location: location)
        }
        // 多项 `别名 = "包路径"` 各自成一条 ImportDecl：首项直接返回，余项入 pending
        // 缓冲，由 parseModuleImpl 在本声明位排干（保持声明顺序）。
        pendingImportDecls.append(
            contentsOf: items.dropFirst().map {
                ImportDecl(alias: $0.alias, packagePath: $0.path, location: $0.location)
            })
        return ImportDecl(alias: first.alias, packagePath: first.path, location: first.location)
    }

    /// 解析 `[当前文件名::export]` 块：条目写 `名 = 原符号` 或 `名|目标 = 原符号`。
    /// 省略目标即 `pini`；`c` 走 C 发布面。块头须等于文件名，C 产物名由此而来。
    private func parseExportBlock(headerName: String, location: SourceLocation) throws -> ExportDecl {
        guard headerName == currentFileBaseName else {
            throw ParserError.invalidDeclaration(
                reason: DiagnosticText("E2-005_r14", ["a0": String(describing: currentFileBaseName), "a1": String(describing: headerName)]),
                location: location
            )
        }
        var entries: [ExportEntry] = []
        skipNewlines()
        entryLoop: while !isEOF() {
            guard case .identifier(let name, let itemLoc) = currentToken else { break entryLoop }
            var target = ExportTarget.pini
            switch peek() {
            case .assign(_):
                advance()
                advance()
            case .doubleColon(_), .pipe(_):
                // `名::目标 = 符号` 才是条目；`main::func(...)` 这类下一顶级声明在这里闭合。
                guard case .assign(_) = peek(offset: 3) else { break entryLoop }
                advance()
                try consumeSeparator()
                guard case .identifier(let targetName, _) = currentToken else {
                    throw ParserError.invalidDeclaration(
                        reason: DiagnosticText("E2-005_r13", ["a0": String(describing: name)]), location: currentLocation)
                }
                guard let parsed = ExportTarget(name: targetName) else {
                    throw ParserError.invalidDeclaration(
                        reason: DiagnosticText("E2-005_r12", ["a0": String(describing: targetName)]),
                        location: currentLocation)
                }
                target = parsed
                advance()
                guard case .assign(_) = currentToken else {
                    throw ParserError.invalidDeclaration(
                        reason: DiagnosticText("E2-005_r11", ["a0": String(describing: name), "a1": String(describing: targetName)]), location: currentLocation)
                }
                advance()
            default:
                break entryLoop
            }
            guard case .identifier(let symbol, _) = currentToken else {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText("E2-005_r10", ["a0": String(describing: name)]), location: currentLocation)
            }
            advance()
            entries.append(
                ExportEntry(name: name, target: target, symbol: symbol, location: itemLoc))
            skipNewlines()
        }
        guard !entries.isEmpty else {
            throw ParserError.invalidDeclaration(
                reason: DiagnosticText.key("E2-005_r09"), location: location)
        }
        return ExportDecl(name: headerName, entries: entries, location: location)
    }

    private func parseBracketDecl() throws -> TopLevelDecl {
        let loc = currentLocation
        advance()  // 跳过 [

        // 解析名称：块名按普通标识符规则，关键字作块名须写反引号转义。
        let name = try parseName(missing: ParserError.missingEnumName)

        // 解析可选泛型形参 <T, E>（枚举/对象/引用均可带）
        var genericParams: [GenericParam] = []
        if case .lessThan(_) = currentToken {
            genericParams = try parseGenericParams()
        }

        // 检查是否有 | 关键字：通用块形 `[名称|关键字]`；无修饰符缺省枚举。
        var isObject = false
        var isGiven = false
        var isStruct = false
        var isTrait = false
        var isGeneralEnum = false

        if isSeparatorToken() {
            try consumeSeparator()
            if checkKeyword(.struct) {
                advance()
                isStruct = true
            } else if checkKeyword(.trait) {
                advance()
                isTrait = true
            } else if checkKeyword(.object) {
                advance()
                isObject = true
            } else if checkKeyword(.enum) {
                advance()
                isGeneralEnum = true
            } else if checkKeyword(.given) {
                // `[名称::given]`：给定块声明。
                advance()
                isGiven = true
            } else if checkKeyword(.foreign) {
                // `[名称::foreign]`：外部 C 函数声明块。
                advance()
                _ = try expectBlockEnd(.rightBracket(loc))
                return .foreignDecl(try parseForeignDecl(name: name, location: loc))
            } else if checkKeyword(.import) {
                // `[当前文件名::import]` 块——引入外部模块。
                advance()
                _ = try expectBlockEnd(.rightBracket(loc))
                return .importDecl(try parseImportBlock(headerName: name, location: loc))
            } else if checkKeyword(.export) {
                // `[当前文件名::export]` 块——显式导出表。
                advance()
                _ = try expectBlockEnd(.rightBracket(loc))
                return .exportDecl(try parseExportBlock(headerName: name, location: loc))
            } else {
                throw ParserError.invalidDeclaration(reason: DiagnosticText.key("E2-005_r08"), location: loc)
            }
        } else {
            // 缺省关键字，默认为枚举
        }

        // 期望 ]
        _ = try expectBlockEnd(.rightBracket(loc))

        if isStruct {
            return .structDecl(
                try parseStructDeclContent(
                    name: name, genericParams: genericParams, generalForm: true, location: loc))
        }
        if isTrait {
            return .traitDecl(
                try parseTraitDeclContent(
                    name: name, genericParams: genericParams, generalForm: true, location: loc))
        }
        if isGiven {
            let givenDecl = try parseGivenDeclContent(name: name, genericParams: genericParams, location: loc)
            return .givenDecl(givenDecl)
        }
        if isObject {
            let objectDecl = try parseObjectDeclContent(
                name: name, genericParams: genericParams, location: loc, generalForm: true)
            return .objectDecl(objectDecl)
        } else {
            let enumDecl = try parseEnumDeclContent(
                name: name, genericParams: genericParams, location: loc, generalForm: isGeneralEnum)
            return .enumDecl(enumDecl)
        }
    }

    // MARK: - foreign 块解析

    /// 解析 foreign 块内容（`[名称::foreign]` 的 `]` 已被消费）：块内是一张外部符号表。
    /// 条目只有一形 `名{|标志}: 类型`，类型为函数类型即外部函数。
    private func parseForeignDecl(name: String, location: SourceLocation) throws -> ForeignDecl {
        var symbols: [ForeignSymbol] = []
        skipNewlines()
        if case .indent(_) = currentToken { advance(); skipNewlines() }
        while !isEOF() {
            if case .dedent(_) = currentToken { advance(); break }
            // foreign 块结束：下一个顶层声明（顶格新声明头）
            if case .indent(_) = currentToken { advance(); skipNewlines(); continue }
            // 顶层函数 `name::func(...)` 或「裸函数签名 + 缩进体」→ foreign 块结束
            if isFreeFunctionDeclStart() || isBareFunctionWithBodyStart() { break }
            // 类型 / 实现块 / import 等声明头 → foreign 块结束。
            // 注意：不能用 isTopLevelDeclStart() 整体判断——符号条目也以标识符起头。
            if isForeignBlockEndMarker() { break }
            guard case .identifier = currentToken else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r26", ["a0": String(describing: name)]),
                    location: currentLocation
                )
            }
            symbols.append(try parseForeignSymbolEntry())
            skipNewlines()
        }
        return ForeignDecl(name: name, symbols: symbols, location: location)
    }

    /// 解析一条外部符号条目：`名{|标志}: 类型`。
    /// 标志是封闭白名单；数据符号的类型在此放行，由语义层决定是否接通。
    private func parseForeignSymbolEntry() throws -> ForeignSymbol {
        let loc = currentLocation
        let symbolName = try parseName()
        var flags: [String] = []
        while isSeparatorToken() {
            try consumeSeparator()
            let flagLoc = currentLocation
            let flag = try parseName()
            guard ForeignSymbol.knownFlags.contains(flag) else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r25", [
                        "a0": String(describing: flag),
                        "a1": ForeignSymbol.knownFlags.map { "|\($0)" }.joined(separator: " / "),
                    ]),
                    location: flagLoc
                )
            }
            guard !flags.contains(flag) else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r24", ["a0": String(describing: flag), "a1": String(describing: symbolName)]), location: flagLoc)
            }
            flags.append(flag)
        }
        guard case .colon(_) = currentToken else {
            throw ParserError.invalidStatement(
                reason: DiagnosticText("E2-007_r23", ["a0": String(describing: symbolName)]), location: currentLocation)
        }
        advance()
        let annotation = try parseTypeAnnotation()
        let symbol = ForeignSymbol(name: symbolName, annotation: annotation, flags: flags, location: loc)
        // 标志各有归属：`readonly` / `macro` 只对数据符号成立，`::varargs` 只对函数成立。
        // 数据标志落在函数上由这一层挡（读不到存储）；变参落在数据上由语义层报 E4-033。
        if symbol.isFunction, let misplaced = flags.first(where: { $0 != "varargs" }) {
            throw ParserError.invalidStatement(
                reason: DiagnosticText("E2-007_r22", ["a0": String(describing: misplaced), "a1": String(describing: symbolName)]),
                location: loc
            )
        }
        return symbol
    }

    /// 判断当前裸函数签名后是否紧跟缩进体（= 带 body 的**函数定义**）。
    /// 用于 foreign 块循环区分「纯外部签名」与「顶层函数定义」——二者同为 `IDENT(...) -> (...)` 形态。
    private func isBareFunctionWithBodyStart() -> Bool {
        guard case .identifier = currentToken else { return false }
        var offset = 1
        // 跳过可选的 ::修饰符（过渡期兼容旧 |）
        if isSeparator(peek(offset: offset)) {
            offset += 1
            if !isNameToken(peek(offset: offset)) { return false }
            offset += 1
        }
        // 跳过可选的泛型 <T,>
        if case .lessThan(_) = peek(offset: offset) {
            offset += 1
            var depth = 1
            while depth > 0 && offset < tokens.count {
                let tok = peek(offset: offset)
                if case .lessThan(_) = tok { depth += 1 }
                if case .greaterThan(_) = tok { depth -= 1 }
                // 并写的 `>>` 一次合两颗右尖号：嵌套泛型 `Collection<T>>` 全靠这里收平。
                if case .rightShift(_) = tok { depth -= 2 }
                offset += 1
            }
        }
        guard case .leftParen(_) = peek(offset: offset) else { return false }
        offset += 1
        var parenDepth = 1
        while parenDepth > 0 && offset < tokens.count {
            let tok = peek(offset: offset)
            if case .leftParen(_) = tok { parenDepth += 1 }
            if case .rightParen(_) = tok { parenDepth -= 1 }
            offset += 1
        }
        guard parenDepth == 0 else { return false }
        // 跳过 -> (rets)
        if case .arrow(_) = peek(offset: offset) {
            offset += 1
            if case .leftParen(_) = peek(offset: offset) {
                offset += 1
                var rp = 1
                while rp > 0 && offset < tokens.count {
                    let tok = peek(offset: offset)
                    if case .leftParen(_) = tok { rp += 1 }
                    if case .rightParen(_) = tok { rp -= 1 }
                    offset += 1
                }
            }
        }
        // 跳过换行与块引导冒号，看是否 indent（函数体）
        while offset < tokens.count {
            let tok = peek(offset: offset)
            if case .newline(_) = tok { offset += 1; continue }
            // 带执行块的函数以 `:` 开块，前瞻须容忍它，否则
            // foreign 块等依赖本判定的循环无法识别「下一个是带体函数」而退出。
            if case .colon(_) = tok { offset += 1; continue }
            if case .indent(_) = tok { return true }
            return false
        }
        return false
    }

    /// foreign 块的结束标记：类型 / 实现块 / import 等非签名声明头。
    /// 裸函数签名（foreign 签名本身）不是结束标记。
    private func isForeignBlockEndMarker() -> Bool {
        switch currentToken {
        case .leftParen(_), .leftBrace(_), .leftBracket(_), .lessThan(_):
            return isTopLevelDeclStart()
        case .keyword(.import, _), .keyword(.export, _):
            return true
        default:
            return false
        }
    }

    // MARK: - 实现块解析

    /// 解析实现块：糖形 `((T))` / `{{T}}` / `[[T]]` / `<<T>>` 与通用块形 `[[T|关键字 ...]]`。
    /// 行首双定界符由 Lexer 拆成 token 对送达；实现块内只收方法，禁止自由函数。
    private func parseImplDecl() throws -> ImplDecl {
        let loc = currentLocation
        let delimiterKind: ImplDecl.Kind
        switch currentToken {
        case .leftParen(_): delimiterKind = .structImpl
        case .leftBrace(_): delimiterKind = .objectImpl
        case .leftBracket(_): delimiterKind = .universalImpl
        case .lessThan(_): delimiterKind = .traitImpl
        default:
            throw ParserError.invalidDeclaration(reason: DiagnosticText.key("E2-005_r07"), location: loc)
        }
        let isUniversalSyntax = delimiterKind == .universalImpl
        var kind = delimiterKind
        advance()  // 第一个定界符
        advance()  // 第二个定界符

        let target = try parseName()

        // 可选泛型参数（`((盒<T>))` 泛型实现块）：存进节点供打印器还原，合并仍按 targetType 名称匹配。
        var genericParams: [GenericParam] = []
        if case .lessThan(_) = currentToken {
            genericParams = try parseGenericParams()
        }

        // 通用块头 `[[名|关键字 ...]]`；糖形不接受 `|`。
        var header: ImplDecl.Header? = nil
        var conformsTraits: [String] = []
        var genericConstraints: [ImplConstraint] = []
        if isSeparatorToken() {
            guard isUniversalSyntax else {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText.key("E2-005_r06"),
                    location: currentLocation)
            }
            try consumeSeparator()
            if checkKeyword(.struct) {
                advance()
                header = .struct
                kind = .structImpl
            } else if checkKeyword(.object) {
                advance()
                header = .object
                kind = .objectImpl
            } else if checkKeyword(.trait) {
                advance()
                header = .trait
                kind = .traitImpl
            } else if checkKeyword(.impl) {
                advance()
                header = .impl
                kind = .universalImpl
                // `::impl 特征+特征, T: 约束`：首项由其后是否跟 `:` 区分特征名与约束名。
                if case .comma(_) = currentToken {
                    advance()
                    genericConstraints = try parseImplGenericConstraints()
                } else if case .identifier = currentToken {
                    if case .colon(_) = peek() {
                        genericConstraints = try parseImplGenericConstraints()
                    } else {
                        conformsTraits = try parseImplTraitList()
                        if case .comma(_) = currentToken {
                            advance()
                            genericConstraints = try parseImplGenericConstraints()
                        }
                    }
                }
            } else {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText.key("E2-005_r05"),
                    location: currentLocation)
            }
            // 头后约束只能约束本块声明的泛型形参；悬空名字在解析期拦下。
            let declaredGenerics = Set(genericParams.map(\.name))
            for constraint in genericConstraints where !declaredGenerics.contains(constraint.name) {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText("E2-005_r04", ["a0": String(describing: constraint.name)]),
                    location: currentLocation)
            }
        }

        // 闭合定界符按起始定界符判：通用写法 `[[...]]` 始终两颗 `]`，糖形按各自括号。
        switch delimiterKind {
        case .structImpl:
            _ = try expectBlockEnd(.rightParen(loc)); _ = try expectBlockEnd(.rightParen(loc))
        case .objectImpl:
            _ = try expectBlockEnd(.rightBrace(loc)); _ = try expectBlockEnd(.rightBrace(loc))
        case .universalImpl:
            _ = try expectBlockEnd(.rightBracket(loc)); _ = try expectBlockEnd(.rightBracket(loc))
        case .traitImpl:
            // 闭合两颗 `>`：并写 `>>` 由拆分让出前一颗，`<<T >>` 的空格形态本就是两条单记号。
            for _ in 0..<2 {
                if !consumeTypeCloseAngle() { _ = try expectBlockEnd(.greaterThan(loc)) }
            }
        }

        // 方法体（method-body / trait-body）：实现块头与方法签名同顶格（0 层），方法体缩进；
        // 结束 = DEDENT / EOF / 下一个非 `::self` 顶级声明。
        var methods: [FuncDecl] = []
        skipNewlines()
        if case .indent(_) = currentToken { advance(); skipNewlines() }
        while !isEOF() {
            if case .dedent(_) = currentToken { advance(); break }
            let isTraitImpl = (kind == .traitImpl)
            let allowsEmptyBody = isTraitImpl || kind == .universalImpl
            if case .identifier = currentToken, isBareFunctionDeclStart(allowEmptyBody: allowsEmptyBody) {
                // `名::func(...)` 是顶层自由函数：实现块到此闭合，特征实现块也不例外。
                if isFreeFunctionDeclStart() { break }
                if !isTraitImpl && !isSelfMethodStart() {
                    // 专形实现块：顶格非 `::self`/`::own`（如 `main::func`、字段）→ 实现块结束
                    break
                }
                // 成员体可缺省：特征实现块按特征体文法收抽象签名，通用实现块交语义期按目标类别裁
                let funcDecl = try parseBareFuncDecl(position: .typeBodyMethod, allowEmptyBody: allowsEmptyBody)
                // 专形实现块与通用实现块都只收 `::self`/`::own` 成员；特征实现块保持 trait-body 宽松
                if !isTraitImpl {
                    let hasSelfModifier = funcDecl.modifiers.contains("self") || funcDecl.modifiers.contains("own")
                    if !hasSelfModifier {
                        throw ParserError.methodDefaultAssumptionTerminated(location: funcDecl.location)
                    }
                }
                methods.append(funcDecl)
                skipNewlines()
            } else if isTopLevelDeclStart() {
                break
            } else if isSeparatorToken() {
                // 行首 `::` 或旧 `|`：方法名空缺，`::self` / `::own` 修饰符悬空。
                throw ParserError.missingMethodName(location: currentLocation)
            } else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText.key("E2-007_r21"),
                    location: currentLocation
                )
            }
        }
        return ImplDecl(
            kind: kind, header: header, targetType: target, genericParams: genericParams,
            conformsTraits: conformsTraits, genericConstraints: genericConstraints,
            methods: methods, location: loc)
    }

    /// 通用实现块头部的特征遵循列表：`A+B+C`。
    private func parseImplTraitList() throws -> [String] {
        var names: [String] = [try parseName()]
        while case .plus(_) = currentToken {
            advance()
            names.append(try parseName())
        }
        return names
    }

    /// 通用实现块头部的泛型形参约束列表：`T: 特征, U: 特征`。
    private func parseImplGenericConstraints() throws -> [ImplConstraint] {
        var out: [ImplConstraint] = []
        while true {
            let name = try parseName()
            _ = try expect(.colon(currentLocation))
            let type = try parseTypeAnnotation()
            out.append(ImplConstraint(name: name, type: type))
            if case .comma(_) = currentToken {
                advance()
                continue
            }
            break
        }
        return out
    }

    /// 当前是否为 `方法名::self(...)` / `方法名::own(...)` 的方法声明头（实现块方法预判）。
    private func isSelfMethodStart() -> Bool {
        guard case .identifier = currentToken else { return false }
        guard isSeparator(peek(offset: 1)) else { return false }
        if case .keyword(.self, _) = peek(offset: 2) { return true }
        if case .keyword(.own, _) = peek(offset: 2) { return true }
        return false
    }

    // MARK: - 结构块解析

    private func parseStructDecl() throws -> StructDecl {
        let loc = currentLocation
        advance()  // 跳过 (

        // 解析名称
        let name = try parseName(missing: ParserError.missingStructName)

        // 检查泛型参数
        var genericParams: [GenericParam] = []
        if case .lessThan = currentToken {
            genericParams = try parseGenericParams()
        }

        // 期望 )
        _ = try expectBlockEnd(.rightParen(loc))
        return try parseStructDeclContent(
            name: name, genericParams: genericParams, generalForm: false, location: loc)
    }

    /// 结构体体内容态（`(名称)` 糖与 `[名称::struct]` 共用）：头部与 `)` / `]` 已消费。
    private func parseStructDeclContent(
        name: String, genericParams: [GenericParam], generalForm: Bool, location loc: SourceLocation
    ) throws -> StructDecl {
        // 内嵌组合：父类型名以「结构体内首行裸标识符」形式给出（下方检测）。
        var composedType: String? = nil

        // 内容态：类型体内只允许字段，方法移至实现块。
        var fields: [FieldDecl] = []

        skipNewlines()

        // 内嵌组合：检测结构体内首行裸父类型名（组合简写）。
        // 条件：当前 token 是 identifier，但不是裸函数也不是普通字段声明。
        if composedType == nil,
            case .identifier(let bareName, let bareLoc) = currentToken,
            !isBareFunctionDeclStart()
        {
            let nextNonNewline = peekPastNewlines(offset: 1)
            switch nextNonNewline {
            case .colon, .doubleColon(_), .pipe(_), .assign(_):
                break
            default:
                advance()
                composedType = bareName
                fields.append(
                    FieldDecl(
                        name: bareName,
                        typeAnnotation: .simple(name: bareName, location: bareLoc),
                        initializer: nil,
                        location: bareLoc
                    ))
                skipNewlines()
            }
        }

        while !isEOF() {
            skipNewlines()
            // 允许类型体首行缩进，并与 trait 体保持一致的缩进语义：
            // 遇到缩进 token 先消费；遇到反缩进（体结束）或下一个顶层声明即收尾。
            if case .indent(_) = currentToken { advance(); skipNewlines() }
            if case .dedent(_) = currentToken { advance(); break }
            // 类型体结束：顶格下一类型块头（`(`/`[`/`<`/`{`）；行首 `{名}` 恒为对象声明糖。
            // 注意：不能用 isTopLevelDeclStart()——它把 `name(...)` 裸函数也当顶级声明，会让下面的检查失效。
            if case .leftParen(_) = currentToken { break }
            if case .leftBracket(_) = currentToken { break }
            if case .lessThan(_) = currentToken { break }
            if case .leftBrace(_) = currentToken { break }
            if case .identifier = currentToken, isBareFunctionDeclStart() {
                // `name::func` 是顶级自由函数（类型体结束）；其余函数声明是类型体内方法 → 报错
                if isFreeFunctionDeclStart() { break }
                throw ParserError.methodDefaultAssumptionTerminated(location: currentLocation)
            } else {
                // 字段声明
                let field = try parseFieldDecl()
                fields.append(field)
            }
            skipNewlines()
        }

        let (traits, remainingFields) = extractTraits(from: fields)
        return StructDecl(
            name: name, genericParams: genericParams, fields: remainingFields, methods: [],
            composedType: composedType, traits: traits, generalForm: generalForm, location: loc)
    }

    // MARK: - 对象块解析

    // 名称 token：identifier 或 keyword（用于修饰符位置，因为 func/self/Self 是关键字）
    private func isNameToken(_ token: Token) -> Bool {
        switch token {
        case .identifier: return true
        case .keyword: return true
        default: return false
        }
    }

    // 解析花括号对象声明 `{name}` 或 `{name|modifier}` 的头部，然后交由 parseObjectDeclContent 解析内容态
    private func parseObjectDecl() throws -> ObjectDecl {
        let loc = currentLocation
        _ = try expect(.leftBrace(loc))  // 跳过 {

        // 解析名称
        let name = try parseName(missing: ParserError.missingObjectName)

        // 解析泛型参数（可选）
        var genericParams: [GenericParam] = []
        if case .lessThan = currentToken {
            genericParams = try parseGenericParams()
        }

        // 期望 }
        _ = try expectBlockEnd(.rightBrace(loc))

        return try parseObjectDeclContent(name: name, genericParams: genericParams, location: loc)
    }

    /// 解析类型体内容（`{名称}` 对象糖 / `[名称::object]` / `[名称::given]` 共用）。
    /// 给定块体与对象体同规：只含字段，方法移至实现块，`实现: T` 在解析期摘出，故不复写第二份语义。
    /// - Parameter implBracket: 错误提示里「方法该移到哪个实现块」的括号形态，缺省为对象实现块 `{{名称}}`，给定块传 `[[名称]]`。
    private func parseObjectDeclContent(
        name: String,
        genericParams: [GenericParam],
        location: SourceLocation,
        implBracket: String? = nil,
        generalForm: Bool = false
    ) throws -> ObjectDecl {
        let bracket = implBracket ?? "{{\(name)}}"
        // 内容态：对象体内只允许字段，方法移至实现块。
        var fields: [FieldDecl] = []

        skipNewlines()

        while !isEOF() {
            skipNewlines()
            // 允许类型体首行缩进，并与 trait 体保持一致的缩进语义：
            // 遇到缩进 token 先消费；遇到反缩进（体结束）或下一个顶层声明即收尾。
            if case .indent(_) = currentToken { advance(); skipNewlines() }
            if case .dedent(_) = currentToken { advance(); break }
            // 类型体结束：顶格下一类型块头（`(`/`[`/`<`/`{`）；行首 `{名}` 恒为对象声明糖。
            if case .leftParen(_) = currentToken { break }
            if case .leftBracket(_) = currentToken { break }
            if case .lessThan(_) = currentToken { break }
            if case .leftBrace(_) = currentToken { break }
            if case .identifier = currentToken, isBareFunctionDeclStart() {
                // `name::func` 是顶级自由函数（类型体结束）；其余函数声明是类型体内方法 → 报错
                if isFreeFunctionDeclStart() { break }
                throw ParserError.methodDefaultAssumptionTerminated(location: currentLocation)
            } else {
                // 字段声明
                let field = try parseFieldDecl()
                fields.append(field)
            }
            skipNewlines()
        }

        let (traits, remainingFields) = extractTraits(from: fields)
        return ObjectDecl(
            name: name, genericParams: genericParams, fields: remainingFields, methods: [],
            traits: traits, generalForm: generalForm, location: location)
    }

    // MARK: - 给定块解析

    /// 解析给定块内容（`[名称::given]` 的 `]` 已被消费）：与对象体同规（字段 + `实现: T`，
    /// 方法移至实现块），故复用 `parseObjectDeclContent`，只把错误提示里的实现块括号换成 `[[名称]]`。
    private func parseGivenDeclContent(name: String, genericParams: [GenericParam], location: SourceLocation) throws -> GivenDecl {
        let body = try parseObjectDeclContent(
            name: name, genericParams: genericParams, location: location,
            implBracket: "[[\(name)]]"
        )
        return GivenDecl(
            name: body.name,
            genericParams: body.genericParams,
            fields: body.fields,
            methods: body.methods,
            traits: body.traits,
            location: body.location
        )
    }

    // MARK: - 枚举块解析

    private func parseEnumDeclContent(
        name: String, genericParams: [GenericParam], location: SourceLocation, generalForm: Bool
    ) throws -> EnumDecl {
        // 内容态：枚举体内只允许用例，方法移至实现块。
        var cases: [EnumCase] = []
        // `实现:` 与用例同属体内声明，但形状是「名: 特征」，故在用例分支之前摘出。
        var traits: [String] = []

        skipNewlines()

        while !isEOF() {
            skipNewlines()
            if case .indent(_) = currentToken { advance(); skipNewlines() }
            if case .dedent(_) = currentToken { advance(); break }
            // 枚举体结束：顶格下一类型块头（`(`/`[`/`<`）；`{` 是函数声明 → 报错
            if case .leftParen(_) = currentToken { break }
            if case .leftBracket(_) = currentToken { break }
            if case .lessThan(_) = currentToken { break }
            if case .leftBrace(_) = currentToken {
                // `{{` 是对象实现块（下一顶级声明）→ 结束类型体；单 `{` 是类型体内函数声明 → 报错
                if case .leftBrace(_) = peek(offset: 1) { break }
                // 类型体内禁止函数声明；方法须移到同文件实现块并显式写 `::self` 或 `|Self`。
                throw ParserError.methodDefaultAssumptionTerminated(location: currentLocation)
            } else if case .identifier = currentToken, isBareFunctionDeclStart() {
                // `name::func` 是顶级自由函数（类型体结束）；其余函数声明是类型体内方法 → 报错
                if isFreeFunctionDeclStart() { break }
                throw ParserError.methodDefaultAssumptionTerminated(location: currentLocation)
            } else if case .identifier("实现", _) = currentToken, case .colon(_) = peek() {
                // 枚举体的特征声明：`实现: 错误`。与 struct 体同形，只是枚举体不收字段，
                // 故不能走字段解析，需在此单独消费。
                advance()
                advance()
                guard case .identifier(let traitName, _) = currentToken else {
                    throw ParserError.invalidDeclaration(
                        reason: DiagnosticText.key("E2-005_r03"), location: currentLocation)
                }
                traits.append(traitName)
                advance()
            } else {
                // 用例声明
                let enumCase = try parseEnumCase()
                cases.append(enumCase)
            }
            skipNewlines()
        }

        return EnumDecl(
            name: name, genericParams: genericParams, cases: cases, methods: [], traits: traits,
            generalForm: generalForm, location: location)
    }

    private func parseEnumCase() throws -> EnumCase {
        let loc = currentLocation

        let name = try parseName(missing: ParserError.missingCaseName)
        // 显式 `名::case` 与省略写法 `名` 等价，推荐省略。
        if isSeparatorToken() {
            try consumeSeparator()
            guard case .keyword(.case, _) = currentToken else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r20", ["a0": String(describing: name)]),
                    location: currentLocation
                )
            }
            advance()
        }

        var associatedParams: [AssociatedParam] = []
        var constantType: TypeAnnotation? = nil
        var constantValue: Expression? = nil
        if case .colon(_) = currentToken {
            // 常量枚举用例：`名: 底层标量类型 = 常量表达式`，与载荷括号互斥。
            advance()
            constantType = try parseTypeAnnotation()
            guard case .assign(_) = currentToken else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r19", ["a0": String(describing: name)]),
                    location: currentLocation
                )
            }
            advance()
            constantValue = try parseExpression()
        } else if case .assign(_) = currentToken {
            throw ParserError.invalidStatement(
                reason: DiagnosticText("E2-007_r18", ["a0": String(describing: name)]),
                location: currentLocation
            )
        } else if case .leftParen(_) = currentToken {
            advance()
            if check(.rightParen(loc)) {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r17", ["a0": String(describing: name), "a1": String(describing: name)]),
                    location: currentLocation
                )
            }
            while !check(.rightParen(loc)) && !isEOF() {
                // 载荷只写类型；`名: 类型` 与默认值、裸字面量、表达式默认值一律拒绝。
                if case .identifier(let badName, let al) = currentToken, peekIsColon() {
                    throw ParserError.invalidStatement(
                        reason: DiagnosticText("E2-007_r16", ["a0": String(describing: badName)]),
                        location: al
                    )
                }
                if case .identifier(let badName, let al) = currentToken, peekIsAssign() {
                    throw ParserError.invalidStatement(
                        reason: DiagnosticText("E2-007_r15", ["a0": String(describing: badName)]),
                        location: al
                    )
                }
                switch currentToken {
                case .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral:
                    throw ParserError.invalidStatement(
                        reason: DiagnosticText.key("E2-007_r14"),
                        location: currentLocation
                    )
                default:
                    break
                }
                // `IDENT '('` 在类型位置永不合法（泛型写 `T<U>`、数组写 `[T]`），只可能是调用表达式默认值（如 `iota()`）。
                if case .identifier(_, let cl) = currentToken, case .leftParen(_) = peek(offset: 1) {
                    throw ParserError.invalidStatement(
                        reason: DiagnosticText.key("E2-007_r13"),
                        location: cl
                    )
                }
                let type = try parseTypeAnnotation()
                associatedParams.append(AssociatedParam(type: type))
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        }

        return EnumCase(
            name: name, associatedParams: associatedParams, location: loc,
            constantType: constantType, constantValue: constantValue)
    }

    /// 下一个 token 是否为 `:`（具名参数分隔符）。
    private func peekIsColon() -> Bool {
        if case .colon(_) = peek(offset: 1) { return true }
        return false
    }

    /// 下一个 token 是否为 `=`（关联值默认分隔符）。
    private func peekIsAssign() -> Bool {
        if case .assign(_) = peek(offset: 1) { return true }
        return false
    }

    // MARK: - 字段解析

    private func extractTraits(from fields: [FieldDecl]) -> (traits: [String], remaining: [FieldDecl]) {
        var traits: [String] = []
        var remaining: [FieldDecl] = []
        for field in fields {
            if field.name == "实现" {
                if case .simple(let tn, _) = field.typeAnnotation {
                    traits.append(tn)
                }
            } else {
                remaining.append(field)
            }
        }
        return (traits, remaining)
    }

    private func parseFieldDecl() throws -> FieldDecl {
        let loc = currentLocation

        // 字段名
        let name = try parseName(missing: ParserError.missingFieldName)

        // 期望 :
        _ = try expect(.colon(loc))

        // 类型
        let type = try parseTypeAnnotation()

        // = initializer 可选
        let initializer: Expression?
        if case .assign(_) = currentToken {
            advance()
            initializer = try parseExpression()
        } else {
            initializer = nil
        }

        return FieldDecl(name: name, typeAnnotation: type, initializer: initializer, location: loc)
    }

    // MARK: - 函数签名解析

    /// 返回箭头是否在场：`->` 与 `=>` 两种写法都算写了返回。
    /// 签名位与匿名函数字面量共用此判据，缺一即「缺少返回类型」。
    private func isReturnArrowStart() -> Bool {
        if case .arrow(_) = currentToken { return true }
        if case .doubleArrow(_) = currentToken { return true }
        return false
    }

    /// 解析「参数元组 + 返回类型标注」（`-> (返回,)` / `=> (返回,)`）。
    /// 裸声明函数（parseBareFuncDecl）与匿名函数（parseFuncLiteral）共用。
    private func parseFunctionSignature(loc: SourceLocation, position: UsingParamPosition) throws -> (params: [Parameter], returnTypes: [TypeAnnotation], returnLabels: [String?], isAsync: Bool, returnAnnotated: Bool) {
        // 参数元组
        let params = try parseParameterTuple(loc: loc, position: position)

        // 返回类型：`-> (返回,)` / `=> (返回,)`；空返回函数可省略整段，等价于 `-> ()`。
        let returnAnnotated = isReturnArrowStart()
        var returnTypes: [TypeAnnotation] = []
        var returnLabels: [String?] = []
        var isAsync = false
        if case .arrow(_) = currentToken {
            advance()
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) && !isEOF() {
                // 可能是「名称: 类型」或直接「类型」；命名返回的分量标签记录进 returnLabels。
                if case .identifier(let name, _) = currentToken {
                    let nextTok = peek(offset: 1)
                    if case .colon(_) = nextTok {
                        advance()  // 跳过名称
                        advance()  // 跳过 :
                        returnLabels.append(name)
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    } else {
                        returnLabels.append(nil)
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    }
                } else {
                    returnLabels.append(nil)
                    let returnType = try parseTypeAnnotation()
                    returnTypes.append(returnType)
                }
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        } else if case .doubleArrow(_) = currentToken {
            advance()
            isAsync = true
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) {
                let returnType = try parseTypeAnnotation()
                returnTypes.append(returnType)
                returnLabels.append(nil)
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        }
        return (params, returnTypes, returnLabels, isAsync, returnAnnotated)
    }

    /// capture 上下文：nil = 不在匿名函数体解析中；非 nil = 当前块嵌套深度
    ///（0 = 正在解析字面量头与体之间，1 = 缩进体顶层语句位，≥2 = 嵌套块内）。
    /// parseCaptureStmt 依据此判定「仅匿名函数体顶层语句位」。
    private var anonCaptureDepth: Int? = nil

    /// 解析匿名函数字面量：`func (形式参数元组,) -> (返回元组,):` + 块体。
    /// `=> (返回元组,)` 为 async 形式。产出 `Expression.funcLiteral`（FuncDecl 同构表示）。
    private func parseFuncLiteral() throws -> Expression {
        let loc = currentLocation
        advance()  // 跳过 func

        // 匿名函数**允许** `using` 形参：省略式与物化在参数位同样生效。
        let (params, returnTypes, returnLabels, isAsync, returnAnnotated) = try parseFunctionSignature(
            loc: loc, position: .anonymousFunction)

        // 匿名函数是「引导子块关键字」，带 `:` 尾缀
        _ = try expect(.colon(loc))
        skipNewlines()
        // capture 声明的合法性上下文——仅本匿名函数缩进体的顶层语句位。
        // 深度基准清零后，parseBlock 逐层 +1，parseCaptureStmt 要求深度恰为 1。
        let savedCaptureDepth = anonCaptureDepth
        anonCaptureDepth = 0
        defer { anonCaptureDepth = savedCaptureDepth }
        let body: Block
        if case .indent(_) = currentToken {
            body = try parseBlock()
        } else {
            // 单行体：`return 某值` 或单表达式
            let stmt = try parseStatement()
            body = Block(statements: [stmt], location: loc)
        }

        // capture 声明聚入 FuncDecl.captured（每行恰一个，体顶层语句序即声明序）
        let captured = body.statements.compactMap { stmt -> String? in
            if case .captureStatement(let n, _) = stmt { return n }
            return nil
        }
        let decl = FuncDecl(
            name: "<anon>",
            modifiers: [],
            genericParams: [],
            params: params,
            returnTypes: returnTypes,
            returnLabels: returnLabels,
            isAsync: isAsync,
            returnAnnotated: returnAnnotated,
            body: body,
            location: loc,
            captured: captured
        )
        return .funcLiteral(decl: decl, location: loc)
    }

    private func parseFuncDeclInTypeContext() throws -> FuncDecl {
        // 在类型上下文中解析方法声明
        let loc = currentLocation
        advance()  // 跳过 {

        // 解析名称
        let name = try parseName()

        // 解析修饰符
        var modifiers: [String] = []
        if isSeparatorToken() {
            try consumeSeparator()
            let modifier = try parseIdentifier()
            modifiers.append(modifier)
        }

        // 期望 }
        _ = try expect(.rightBrace(loc))

        // 解析泛型参数（可选）
        var genericParams: [GenericParam] = []
        if case .lessThan = currentToken {
            genericParams = try parseGenericParams()
        }

        //  注意  调用者只有 `parseTraitDecl` ⇒ 服务的是 trait 抽象签名的「花括号形态」
        // `{名}(...)`，与函数名里的「类型体内」无关（名字易误导）。
        // trait 抽象签名无体 ⇒ 取用点无处插入 ⇒ 拒。
        let params = try parseParameterTuple(loc: loc, position: .traitSignature)

        // 返回类型：`-> (返回,)` / `=> (返回,)`；空返回函数可省略整段，等价于 `-> ()`。
        let returnAnnotated = isReturnArrowStart()
        var returnTypes: [TypeAnnotation] = []
        var isAsync = false
        if case .arrow(_) = currentToken {
            advance()
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) && !isEOF() {
                // 可能是 "名称: 类型" 或直接 "类型"
                if case .identifier = currentToken {
                    let nextTok = peek(offset: 1)
                    if case .colon(_) = nextTok {
                        advance()  // 跳过名称
                        advance()  // 跳过 :
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    } else {
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    }
                } else {
                    let returnType = try parseTypeAnnotation()
                    returnTypes.append(returnType)
                }
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        } else if case .doubleArrow(_) = currentToken {
            advance()
            isAsync = true
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) {
                let returnType = try parseTypeAnnotation()
                returnTypes.append(returnType)
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        }

        // 解析方法体（Block）
        var body: Block? = nil
        // 带执行块的函数一律以 `:` 开块，与 `if` / `while` 一致。记录冒号是否出现；
        // 下方见 indent（执行体）时若无冒号即报错。无执行体的签名（trait 抽象方法）不受约束。
        var sawColon = false
        if case .colon(_) = currentToken {
            advance()
            sawColon = true
        }
        skipNewlines()
        if case .indent(_) = currentToken {
            guard sawColon else {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText("E2-005_r02", ["a0": String(describing: name)]),
                    location: currentLocation
                )
            }
            body = try parseBlock()
        }

        return FuncDecl(
            name: name,
            modifiers: modifiers,
            genericParams: genericParams,
            params: params,
            returnTypes: returnTypes,
            isAsync: isAsync,
            returnAnnotated: returnAnnotated,
            body: body,
            location: loc
        )
    }

    // MARK: - 裸函数声明解析（新语法）

    // 判断标识符开头的是不是裸函数声明
    // 策略：预读 `name[(params)] ->` 或 `name[(params)] =>`，即参数元组后跟返回箭头
    // 用于区分字段声明（`name: Type = value`）与裸函数声明（`name::self(...) -> (...)`）
    private func isBareFunctionDeclStart(allowEmptyBody: Bool = false) -> Bool {
        guard case .identifier = currentToken else { return false }

        var offset = 1  // 跳过标识符
        // 跳过可选的 :: 修饰符（func/self/Self 是关键字，需用 isNameToken）
        if isSeparator(peek(offset: offset)) {
            offset += 1
            if !isNameToken(peek(offset: offset)) { return false }
            offset += 1
        }
        // 跳过可选的泛型 <T,>
        if case .lessThan(_) = peek(offset: offset) {
            offset += 1
            var depth = 1
            while depth > 0 && offset < tokens.count {
                let tok = peek(offset: offset)
                if case .lessThan(_) = tok { depth += 1 }
                if case .greaterThan(_) = tok { depth -= 1 }
                // 并写的 `>>` 一次合两颗右尖号：嵌套泛型 `Collection<T>>` 全靠这里收平。
                if case .rightShift(_) = tok { depth -= 2 }
                offset += 1
            }
        }
        // 下一个必须是 (
        guard case .leftParen(_) = peek(offset: offset) else { return false }
        offset += 1
        // 找到匹配的 )
        var parenDepth = 1
        while parenDepth > 0 && offset < tokens.count {
            let tok = peek(offset: offset)
            if case .leftParen(_) = tok { parenDepth += 1 }
            if case .rightParen(_) = tok { parenDepth -= 1 }
            offset += 1
        }
        guard parenDepth == 0 else { return false }
        // `)` 之后是 `->`/`=>`（显式返回）或 `:`（带体函数，返回子句可省略）；
        // 抽象签名允许无体，行尾即成立。
        guard offset < tokens.count else { return allowEmptyBody }
        let tok = peek(offset: offset)
        switch tok {
        case .arrow(_), .doubleArrow(_), .colon(_):
            return true
        case .newline(_), .dedent(_), .eof(_):
            return allowEmptyBody
        default:
            return false
        }
    }

    /// 顶级函数声明头：`名::func` / `名::unsafe` / `名::test` 后跟 `(...)`。
    /// 三种修饰符只出现在模块顶层，类型体遇到其一即闭合，故它区分「顶级函数（break）」与「块内函数（报错）」。
    private func isFreeFunctionDeclStart() -> Bool {
        guard case .identifier = currentToken else { return false }
        guard isSeparator(peek(offset: 1)) else { return false }
        switch peek(offset: 2) {
        case .keyword(.func, _), .keyword(.unsafe, _), .keyword(.test, _):
            break
        default:
            return false
        }
        var offset = 3
        // 跳过可选的泛型 <T,>
        if case .lessThan(_) = peek(offset: offset) {
            offset += 1
            var depth = 1
            while depth > 0 && offset < tokens.count {
                let tok = peek(offset: offset)
                if case .lessThan(_) = tok { depth += 1 }
                if case .greaterThan(_) = tok { depth -= 1 }
                // 并写的 `>>` 一次合两颗右尖号：嵌套泛型 `Collection<T>>` 全靠这里收平。
                if case .rightShift(_) = tok { depth -= 2 }
                offset += 1
            }
        }
        // 必须后跟 ( 才是函数声明
        if case .leftParen(_) = peek(offset: offset) { return true }
        return false
    }

    // 解析裸函数声明：`name[::修饰符][<泛型>](参数,) -> (返回,)`
    // 用于：对象/枚举/结构内的方法声明（新语法），以及顶级裸函数声明
    private func parseBareFuncDecl(position: UsingParamPosition, allowEmptyBody: Bool = false, allowUnsafeModifier: Bool = false) throws -> FuncDecl {
        let loc = currentLocation

        // 解析名称
        let name = try parseName()

        // 解析修饰符
        var modifiers: [String] = []
        if isSeparatorToken() {
            try consumeSeparator()
            let modifier = try parseIdentifier()
            // `::unsafe` 仅限自由函数（顶层函数或 `[名称::foreign]` 块签名）；
            // 禁止用于类型实现块方法与 trait 签名。
            if modifier == "unsafe" && !allowUnsafeModifier {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText("E2-007_r12", ["a0": String(describing: name)]),
                    location: loc
                )
            }
            modifiers.append(modifier)
        }

        // 顶层裸函数是 `main` / `::test` / 普通函数**三态合一**，而三者只能按**名字**与
        // **修饰符**分辨——两者在进入这里之前还不可知，故细分落在这里。
        // ⇒ 传 `.freeFunction` 时它是**候选**值（待细分）；其余位置原样透传。
        var paramPosition = position
        if case .freeFunction = position {
            if name == "main" {
                paramPosition = .mainEntry
            } else if modifiers.contains("test") {
                paramPosition = .testBlock
            }
        }

        // 解析泛型参数（可选）
        var genericParams: [GenericParam] = []
        if case .lessThan = currentToken {
            genericParams = try parseGenericParams()
        }

        // 参数元组
        let params = try parseParameterTuple(loc: loc, position: paramPosition)

        // 返回类型：`-> (返回,)` / `=> (返回,)`；空返回函数可省略整段，等价于 `-> ()`。
        let returnAnnotated = isReturnArrowStart()
        var returnTypes: [TypeAnnotation] = []
        var returnLabels: [String?] = []
        var isAsync = false
        if case .arrow(_) = currentToken {
            advance()
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) && !isEOF() {
                if case .identifier(let name, _) = currentToken {
                    let nextTok = peek(offset: 1)
                    if case .colon(_) = nextTok {
                        advance()  // 跳过名称
                        advance()  // 跳过 :
                        returnLabels.append(name)
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    } else {
                        returnLabels.append(nil)
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    }
                } else {
                    returnLabels.append(nil)
                    let returnType = try parseTypeAnnotation()
                    returnTypes.append(returnType)
                }
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        } else if case .doubleArrow(_) = currentToken {
            advance()
            isAsync = true
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) {
                let returnType = try parseTypeAnnotation()
                returnTypes.append(returnType)
                returnLabels.append(nil)
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        }

        // 解析函数体（Block）
        var body: Block? = nil
        // 带执行块的函数一律以 `:` 开块，与 `if` / `while` 一致。记录冒号是否出现；
        // 下方见 indent（执行体）时若无冒号即报错。无执行体的签名（trait 抽象方法）不受约束。
        var sawColon = false
        if case .colon(_) = currentToken {
            advance()
            sawColon = true
        }
        skipNewlines()
        if case .indent(_) = currentToken {
            guard sawColon else {
                throw ParserError.invalidDeclaration(
                    reason: DiagnosticText("E2-005_r01", ["a0": String(describing: name)]),
                    location: currentLocation
                )
            }
            body = try parseBlock()
        } else if !allowEmptyBody {
            // 函数体必须按层次缩进且至少缩进一层：顶格累积的裸语句不被接受
            // （`func-body` 只有缩进块一条路）。
            // trait 抽象方法（`allowEmptyBody`）除外——签名可以无 body。
            throw ParserError.invalidStatement(
                reason: DiagnosticText("E2-007_r11", ["a0": String(describing: name)]),
                location: currentLocation
            )
        }

        return FuncDecl(
            name: name,
            modifiers: modifiers,
            genericParams: genericParams,
            params: params,
            returnTypes: returnTypes,
            returnLabels: returnLabels,
            isAsync: isAsync,
            returnAnnotated: returnAnnotated,
            body: body,
            location: loc
        )
    }

    // MARK: - 特征体解析

    private func parseTraitDecl() throws -> TraitDecl {
        let loc = currentLocation
        advance()  // 跳过 <

        // 解析名称
        let name = try parseName(missing: ParserError.missingTraitName)

        // 泛型形参表（可选）：`<容器<T>>` 闭外尖号由这里消费一颗、下面再收一颗。
        var genericParams: [GenericParam] = []
        if case .lessThan(_) = currentToken {
            genericParams = try parseGenericParams()
        }

        // 期望 >
        _ = try expectBlockEnd(.greaterThan(loc))
        return try parseTraitDeclContent(
            name: name, genericParams: genericParams, generalForm: false, location: loc)
    }

    /// 特征体内容态（`<名称>` 糖与 `[名称::trait]` 共用）：头与 `>` / `]` 已消费。
    private func parseTraitDeclContent(
        name: String, genericParams: [GenericParam], generalForm: Bool, location loc: SourceLocation
    ) throws -> TraitDecl {
        // 解析内容态：函数签名（可带 body 作为默认实现）和变量签名
        var signatures: [FuncDecl] = []

        skipNewlines()

        while !isEOF() {
            skipNewlines()
            var justDedented = false
            indentLoop: while true {
                switch currentToken {
                case .indent:
                    advance()
                    skipNewlines()
                case .dedent:
                    justDedented = true
                    advance()
                    skipNewlines()
                default:
                    break indentLoop
                }
            }

            if isEOF() { break }

            if justDedented {
                if isTopLevelDeclStart() { break }
                if case .identifier = currentToken, isBareFunctionDeclStart(allowEmptyBody: true) { break }
            }

            if case .leftBrace(_) = currentToken {
                let sig = try parseFuncDeclInTypeContext()
                signatures.append(sig)
            } else if case .identifier = currentToken, isBareFunctionDeclStart(allowEmptyBody: true) {
                let sig = try parseBareFuncDecl(position: .traitSignature, allowEmptyBody: true)
                signatures.append(sig)
            } else if isTopLevelDeclStart() {
                // 顶级声明起始（结构块/实现块/对象糖/import/export/后续特征块等）→ trait 体终止。
                // 顶格方法与后续声明间无 dedent，故终止检查不能只挂在 justDedented 分支
                // （issue-trait-body-termination：对齐实现块循环的无条件收束）。
                break
            } else {
                let sig = try parseTraitVarSignature()
                let funcSig = FuncDecl(
                    name: sig.name,
                    modifiers: [],
                    genericParams: [],
                    params: [],
                    returnTypes: [sig.typeAnnotation],
                    body: nil,
                    location: sig.location
                )
                signatures.append(funcSig)
            }
        }

        return TraitDecl(
            name: name, genericParams: genericParams, signatures: signatures,
            generalForm: generalForm, location: loc)
    }

    private func parseTraitFuncSignature() throws -> FuncDecl {
        let loc = currentLocation
        advance()  // 跳过 {

        // 解析名称
        let name = try parseName()

        // 期望 }
        _ = try expect(.rightBrace(loc))

        // 参数元组
        let params = try parseParameterTuple(loc: loc, position: .traitSignature)

        // 返回类型：`-> (返回,)` / `=> (返回,)`；空返回函数可省略整段，等价于 `-> ()`。
        let returnAnnotated = isReturnArrowStart()
        var returnTypes: [TypeAnnotation] = []
        if case .arrow(_) = currentToken {
            advance()
            _ = try expect(.leftParen(loc))
            while !check(.rightParen(loc)) && !isEOF() {
                // 可能是 "名称: 类型" 或直接 "类型"
                if case .identifier = currentToken {
                    let nextTok = peek(offset: 1)
                    if case .colon(_) = nextTok {
                        advance()  // 跳过名称
                        advance()  // 跳过 :
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    } else {
                        let type = try parseTypeAnnotation()
                        returnTypes.append(type)
                    }
                } else {
                    let returnType = try parseTypeAnnotation()
                    returnTypes.append(returnType)
                }
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))
        }

        return FuncDecl(
            name: name,
            modifiers: [],
            genericParams: [],
            params: params,
            returnTypes: returnTypes,
            returnAnnotated: returnAnnotated,
            body: nil,
            location: loc
        )
    }

    private struct TraitVarSignature {
        let name: String
        let typeAnnotation: TypeAnnotation
        let location: SourceLocation
    }

    private func parseTraitVarSignature() throws -> TraitVarSignature {
        let loc = currentLocation

        // 变量名
        let name = try parseName()

        // 期望 :
        _ = try expect(.colon(loc))

        // 类型
        let type = try parseTypeAnnotation()

        return TraitVarSignature(name: name, typeAnnotation: type, location: loc)
    }

    // MARK: - Block解析

    /// capture 声明（体内部、每行恰一个外部标识符、可散落多条）。
    /// 位置合法性在此由 `anonCaptureDepth` 强制：仅匿名函数缩进体的顶层语句位。
    private func parseCaptureStmt() throws -> Statement {
        // 位置合法性：仅匿名函数缩进体的顶层语句位（深度恰为 1）
        guard let depth = anonCaptureDepth, depth == 1 else {
            throw ParserError.invalidStatement(
                reason: DiagnosticText.key("E2-007_r10"),
                location: currentLocation
            )
        }
        advance()  // 跳过 capture
        guard case .identifier(let name, let nameLoc) = currentToken else {
            throw ParserError.invalidStatement(
                reason: DiagnosticText.key("E2-007_r09"),
                location: currentLocation
            )
        }
        advance()
        // 每行恰一个捕获：逗号清单与多余标识符均不合法
        if isEOF() { return .captureStatement(name: name, location: nameLoc) }
        switch currentToken {
        case .newline, .dedent:
            break
        default:
            throw ParserError.invalidStatement(
                reason: DiagnosticText.key("E2-007_r08"),
                location: currentLocation
            )
        }
        return .captureStatement(name: name, location: nameLoc)
    }

    private func parseBlock() throws -> Block {
        let loc = currentLocation
        // 进入任何嵌套块都离开「体顶层」——深度 +1，退出恢复
        let savedCaptureDepth = anonCaptureDepth
        if savedCaptureDepth != nil { anonCaptureDepth = savedCaptureDepth! + 1 }
        defer { anonCaptureDepth = savedCaptureDepth }

        // 缩进块开始（INDENT）
        _ = try expect(.indent(loc))

        var statements: [Statement] = []

        while !check(.dedent(loc)) && !isEOF() {
            skipNewlines()
            if check(.dedent(loc)) {
                break
            }
            try parseStatementWithRecovery(into: &statements)
            skipNewlines()
        }

        // DEDENT：块内读到文件末尾仍未见反缩进 = 缩进块没有闭合。
        // 收集模式把同一事件记成一条诊断继续走，不再静默容错。
        if check(.dedent(loc)) {
            advance()
        } else if isEOF() {
            if collectMode {
                self.diagnostics.append(ParserError.missingDedent(location: loc))
            } else {
                throw ParserError.missingDedent(location: loc)
            }
        } else if !collectMode {
            _ = try expect(.dedent(loc))
        }

        return Block(statements: statements, location: loc)
    }

    private func parseControlBlock() throws -> Block {
        let loc = currentLocation

        // 期望 :
        _ = try expect(.colon(loc))

        skipNewlines()

        // 检查是否是单行表达式
        if !check(.indent(loc)) {
            // 单行表达式
            let expr = try parseExpression()
            let stmt = Statement.expressionStmt(expr: expr, location: loc)
            return Block(statements: [stmt], location: loc)
        }

        // INDENT 开始
        _ = try expect(.indent(loc))
        // 控制块同样离开「匿名函数体顶层」——深度 +1，退出恢复
        let savedCaptureDepth = anonCaptureDepth
        if savedCaptureDepth != nil { anonCaptureDepth = savedCaptureDepth! + 1 }
        defer { anonCaptureDepth = savedCaptureDepth }

        var statements: [Statement] = []

        while !check(.dedent(loc)) && !isEOF() {
            skipNewlines()
            if check(.dedent(loc)) {
                break
            }
            try parseStatementWithRecovery(into: &statements)
            skipNewlines()
        }

        // DEDENT：块内读到文件末尾仍未见反缩进 = 缩进块没有闭合。
        // 收集模式把同一事件记成一条诊断继续走，不再静默容错。
        if check(.dedent(loc)) {
            advance()
        } else if isEOF() {
            if collectMode {
                self.diagnostics.append(ParserError.missingDedent(location: loc))
            } else {
                throw ParserError.missingDedent(location: loc)
            }
        } else if !collectMode {
            _ = try expect(.dedent(loc))
        }

        return Block(statements: statements, location: loc)
    }

    // MARK: - Statement解析

    private func parseStatement() throws -> Statement {
        // capture 声明（合法性上下文见 parseCaptureStmt）
        if case .keyword(.capture, _) = currentToken {
            return try parseCaptureStmt()
        }

        // 标签语法：`标签::控制流关键字` 前缀 → 带标签语句。
        // `::` 后必须是 if/while/for，否则报错；旧 `|` 后跟控制流关键字时继续识别为标签并出警告。
        if case .identifier(let labelName, _) = currentToken, case .doubleColon(_) = peek() {
            guard case .keyword(let cfKeyword, _) = peek(offset: 2),
                cfKeyword == .if || cfKeyword == .while || cfKeyword == .for
            else {
                throw ParserError.unexpectedToken(
                    expected: "if / while / for", actual: tokenDescription(peek(offset: 2)),
                    location: currentLocation)
            }
            advance()  // 跳过标签标识符
            try consumeSeparator()  // 跳过 ::
            switch cfKeyword {
            case .if: return try parseIf(label: labelName)
            case .while: return try parseWhile(label: labelName)
            default: return try parseFor(label: labelName)
            }
        }
        if case .identifier(let labelName, _) = currentToken,
            case .pipe(_) = peek(),
            case .keyword(let cfKeyword, _) = peek(offset: 2)
        {
            switch cfKeyword {
            case .if:
                advance()  // 跳过标签标识符
                try consumeSeparator()  // 旧 |，记警告
                return try parseIf(label: labelName)
            case .while:
                advance()
                try consumeSeparator()
                return try parseWhile(label: labelName)
            case .for:
                advance()
                try consumeSeparator()
                return try parseFor(label: labelName)
            default:
                break
            }
        }

        // 标签位缺名：行首 `::`（或旧 `|`）后紧跟控制流关键字，说明标签名被漏写。
        if isSeparatorToken(), case .keyword(let cfKeyword, _) = peek() {
            switch cfKeyword {
            case .if, .while, .for:
                throw ParserError.missingLabel(location: currentLocation)
            default:
                break
            }
        }

        switch currentToken {
        case .keyword(.var, _):
            return try parseVarDecl(isMutable: true)
        case .keyword(.let, _):
            return try parseVarDecl(isMutable: false)
        case .keyword(.return, _):
            return try parseReturn()
        case .keyword(.break, _):
            return try parseBreak()
        case .keyword(.continue, _):
            return try parseContinue()
        case .keyword(.if, _):
            return try parseIf()
        case .keyword(.while, _):
            return try parseWhile()
        case .keyword(.for, _):
            return try parseFor()
        case .keyword(.unroll, _):
            return try parseUnroll()
        case .keyword(.match, _):
            return try parseMatch()
        case .keyword(.try, _):
            return try parseTry()
        case .keyword(.defer, _):
            return try parseDefer()
        case .keyword(.detach, let detachLoc):
            // `detach <expr>` 语句形式：fire-and-forget，不等结果。
            advance()  // 跳过 detach
            let expr = try parseExpression()
            return Statement.detachStatement(expression: expr, location: detachLoc)
        case .keyword(.func, _):
            let funcLoc = currentLocation
            return Statement.expressionStmt(expr: try parseFuncLiteral(), location: funcLoc)
        case .keyword(.pass, let l):
            advance()
            return .passStatement(location: l)
        case .keyword(.elif, let l):
            // elif/else 是 if 专属的延续关键字——走到此处必为「孤儿」：
            // 无同级 if 可匹配（跨级被 dedent 拦截、其他块关键字不消费它们）。明确报错，
            // 而非落入表达式解析给出笼统的「无效的表达式」。
            throw ParserError.invalidStatement(reason: DiagnosticText.key("E2-007_r07"), location: l)
        case .keyword(.else, let l):
            throw ParserError.invalidStatement(reason: DiagnosticText.key("E2-007_r06"), location: l)
        default:
            return try parseAssignOrExpr()
        }
    }

    private func parseVarDecl(isMutable: Bool) throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 var 或 let

        // 左值模式元组解构 `var (t, e) = rhs`：括号开头走解构路径，
        // 模式元组与 for-in 同构（parsePatternTuple 共享），`_` 占位忽略。
        if case .leftParen(_) = currentToken {
            let names = try parsePatternTuple()
            var typeAnnotation: TypeAnnotation? = nil
            if case .colon(_) = currentToken {
                advance()
                typeAnnotation = try parseTypeAnnotation()
            }
            guard case .assign(_) = currentToken else {
                throw ParserError.invalidStatement(reason: DiagnosticText.key("E2-007_r05"), location: loc)
            }
            advance()
            let initializer = try parseExpression()
            return Statement.varDestructure(
                names: names,
                typeAnnotation: typeAnnotation,
                initializer: initializer,
                isMutable: isMutable,
                location: loc
            )
        }

        // 变量名
        let name = try parseName()

        // 类型标注（可选）
        var typeAnnotation: TypeAnnotation? = nil
        if case .colon(_) = currentToken {
            advance()
            typeAnnotation = try parseTypeAnnotation()
        }

        // 初始值（可选）
        var initializer: Expression? = nil
        if case .assign(_) = currentToken {
            advance()
            initializer = try parseExpression()
        }

        return Statement.varDecl(
            name: name,
            typeAnnotation: typeAnnotation,
            initializer: initializer,
            isMutable: isMutable,
            location: loc
        )
    }

    private func parseAssignOrExpr() throws -> Statement {
        let loc = currentLocation

        // 解析表达式
        let expr = try parseExpression()

        // 检查是否是赋值
        if isAssignmentOperator() {
            let op = advance()
            let value = try parseExpression()

            // 构造赋值目标
            let target: AssignTarget
            switch expr {
            case .identifier(let name, _):
                target = .identifier(name: name)
            case .member(let object, let name, _):
                target = .member(object: object, name: name)
            case .subscript(let container, let index, _):
                target = .subscript(expr: container, index: index)
            default:
                throw ParserError.invalidStatement(reason: DiagnosticText.key("E2-007_r04"), location: loc)
            }

            // 复合赋值运算符：x op= y 等价于 x = x op y
            if let binOp = compoundAssignmentBinaryOp(op) {
                let combinedValue = Expression.binary(left: expr, op: binOp, right: value, location: loc)
                return Statement.assign(target: target, value: combinedValue, location: loc)
            }

            return Statement.assign(target: target, value: value, location: loc)
        }

        return Statement.expressionStmt(expr: expr, location: loc)
    }

    private func isAssignmentOperator() -> Bool {
        switch currentToken {
        case .assign(_), .plusAssign(_), .minusAssign(_), .multiplyAssign(_),
            .divideAssign(_), .moduloAssign(_), .andAssign(_), .orAssign(_),
            .xorAssign(_), .leftShiftAssign(_), .rightShiftAssign(_):
            return true
        default:
            return false
        }
    }

    // 将复合赋值 token 映射为对应的二元运算符；普通赋值返回 nil
    private func compoundAssignmentBinaryOp(_ token: Token) -> BinaryOperator? {
        switch token {
        case .plusAssign(_): return .plus
        case .minusAssign(_): return .minus
        case .multiplyAssign(_): return .multiply
        case .divideAssign(_): return .divide
        case .moduloAssign(_): return .modulo
        case .andAssign(_): return .bitwiseAnd
        case .orAssign(_): return .bitwiseOr
        case .xorAssign(_): return .bitwiseXor
        case .leftShiftAssign(_): return .leftShift
        case .rightShiftAssign(_): return .rightShift
        default: return nil
        }
    }

    private func parseReturn() throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 return

        // 可选的返回值
        var value: Expression? = nil
        if !isNewline() && !isEOF() && !check(.dedent(loc)) {
            value = try parseExpression()
        }

        return Statement.returnStatement(value: value, location: loc)
    }

    private func parseBreak() throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 break

        // 可选的标签
        var label: String? = nil
        if case .identifier(let name, _) = currentToken {
            label = name
            advance()
        }

        return Statement.breakStatement(label: label, location: loc)
    }

    private func parseContinue() throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 continue

        // 可选的标签
        var label: String? = nil
        if case .identifier(let name, _) = currentToken {
            label = name
            advance()
        }

        return Statement.continueStatement(label: label, location: loc)
    }

    private func parseIf(label: String? = nil) throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 if

        // 条件表达式
        let condition = try parseExpression()

        // then块
        let thenBlock = try parseControlBlock()

        // elif块（可选）
        var elifs: [ElifBranch] = []
        skipNewlines()
        while checkKeyword(.elif) {
            advance()
            let elifCondition = try parseExpression()
            let elifBlock = try parseControlBlock()
            elifs.append(ElifBranch(condition: elifCondition, block: elifBlock, location: currentLocation))
            skipNewlines()
        }

        // else块（可选）
        var elseBlock: Block? = nil
        if checkKeyword(.else) {
            advance()
            elseBlock = try parseControlBlock()
        }

        return Statement.ifStatement(
            condition: condition,
            thenBlock: thenBlock,
            elifs: elifs,
            elseBlock: elseBlock,
            label: label,
            location: loc
        )
    }

    private func parseWhile(label: String? = nil) throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 while

        // 注：标签绑在 while 本体上（`标签::while 条件:`），由 parseStatement
        // 的 `标签|控制流关键字` 前缀解析；`scope 块标签:` 形式不接受。

        // 条件表达式
        let condition = try parseExpression()

        // 循环体
        let body = try parseControlBlock()

        // 可选 step 步进块：step 向前就近匹配 while，
        // 在每个循环体正常结束（含 continue）后执行，break 跳过。
        var step: Block? = nil
        skipNewlines()
        if checkKeyword(.step) {
            advance()  // 跳过 step 关键字
            step = try parseControlBlock()
        }

        return Statement.whileStatement(
            condition: condition,
            body: body,
            step: step,
            label: label,
            location: loc
        )
    }

    /// 解析左值模式元组 `( 标识符|_ {, 标识符|_} )`——for-in 与元组解构共用。
    /// `_` 占位保留在数组中原样返回，由上层语义按「忽略」处理。
    private func parsePatternTuple() throws -> [String] {
        guard case .leftParen(_) = currentToken else {
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r11"), location: currentLocation)
        }
        advance()
        var pattern: [String] = []
        while true {
            if case .identifier(let name, _) = currentToken {
                pattern.append(name)
                advance()
            } else {
                throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r10"), location: currentLocation)
            }
            if case .comma(_) = currentToken {
                advance()
                if case .rightParen(_) = currentToken { break }  // 尾随逗号（(v,) 惯例）
                continue
            }
            break
        }
        guard case .rightParen(_) = currentToken else {
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r09"), location: currentLocation)
        }
        advance()
        return pattern
    }

    /// `for [@label] (模式元组,) in 集合值: body [step: block]`
    /// 模式元组 = 标识符 / `_` 列表，与集合元素**一一对应**绑定（数组、集合 = 1 字段，字典 = 2 字段 (k,v)）。
    private func parseFor(label: String? = nil) throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 for

        // 注：标签绑在 for 本体上（`标签::for ... in ...:`），由 parseStatement
        // 的 `标签|控制流关键字` 前缀解析；`scope 块标签:` 形式不接受。

        // 模式元组：( 标识符|_ {, 标识符|_} )
        let pattern = try parsePatternTuple()

        // in 关键字
        guard checkKeyword(.in) else {
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r08"), location: currentLocation)
        }
        advance()

        // 集合值表达式
        let iterable = try parseExpression()

        // 循环体
        let body = try parseControlBlock()

        // 可选 step 步进块（与 while 一致）
        var step: Block? = nil
        skipNewlines()
        if checkKeyword(.step) {
            advance()
            step = try parseControlBlock()
        }

        return Statement.forStatement(pattern: pattern, iterable: iterable, body: body, step: step, label: label, location: loc)
    }

    /// `unroll (模式元组,) in 表:` + 体内缩进块。
    /// 表在语法位只当普通表达式：字面量校验归展开器，报错才能指到作者写的那一处。
    private func parseUnroll() throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 unroll

        let pattern = try parsePatternTuple()

        guard checkKeyword(.in) else {
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r07"), location: currentLocation)
        }
        advance()

        let table = try parseExpression()
        let body = try parseControlBlock()

        return Statement.unrollStatement(pattern: pattern, table: table, body: body, location: loc)
    }

    /// `scope` 不是关键字：带标签控制流写作 `标签|控制流关键字`。
    /// scopedBlock AST 节点与 Interpreter.executeScope 仍为兼容保留。

    private func parseMatch() throws -> Statement {
        let loc = currentLocation
        advance()

        let value = try parseExpression()

        _ = try expect(.colon(loc))
        skipNewlines()

        // match 子块结构：`match 值:` 后必须缩进子块，`case` 在子块内（比 `match` 深一级）；
        // 通配写作 `case _:`。
        guard case .indent(_) = currentToken else {
            throw ParserError.invalidStatement(
                reason: DiagnosticText.key("E2-007_r03"),
                location: loc
            )
        }
        advance()  // 消费 indent

        var cases: [MatchCase] = []
        while !check(.dedent(loc)) && !isEOF() {
            skipNewlines()
            if check(.dedent(loc)) { break }

            guard checkKeyword(.case) else {
                throw ParserError.invalidStatement(
                    reason: DiagnosticText.key("E2-007_r02"),
                    location: currentLocation
                )
            }

            let caseLoc = currentLocation
            advance()
            let patternLoc = currentLocation

            let pattern: MatchPattern
            var spelling: EnumCaseSpelling = .bare
            if case .identifier("_", _) = currentToken {
                advance()
                pattern = .wildcard
            } else if case .integerLiteral(let n, let literalLocation) = currentToken {
                advance()
                pattern = .intLiteral(n, literalLocation)
            } else if case .floatLiteral(let f, let literalLocation) = currentToken {
                advance()
                pattern = .floatLiteral(f, literalLocation)
            } else if case .stringLiteral(let s, _) = currentToken {
                advance()
                pattern = .stringLiteral(s)
            } else if case .boolLiteral(let b, _) = currentToken {
                advance()
                pattern = .boolLiteral(b)
            } else if case .dot(_) = currentToken {
                advance()
                guard case .identifier(let name, _) = currentToken else {
                    throw ParserError.unexpectedToken(
                        expected: "identifier (case name after `.`)", actual: currentToken.typeName,
                        location: currentLocation)
                }
                advance()
                pattern = .enumCase(name)
                spelling = .inferred
            } else if case .identifier(let first, let firstLoc) = currentToken {
                // 枚举项只收限定名 `形状.圆`：点后必须是标识符。裸名与其余写法一律报在
                // 名字处；游标留在名字上，恢复时的重同步从这一行起跳，不牵连后续分支。
                guard case .dot(_) = peek(offset: 1), case .identifier(let leaf, _) = peek(offset: 2) else {
                    throw ParserError.invalidStatement(
                        reason: DiagnosticText("E2-007_r01", ["a0": String(describing: first)]),
                        location: firstLoc)
                }
                advance()
                advance()
                advance()
                pattern = .enumCase(leaf)
                spelling = .qualified(owner: first)
            } else if case .keyword(.nil, _) = currentToken {
                advance()
                // `nil` 在匹配模式中 = `Optional.none`；映射为 `.enumCase("none")`
                // （与既有 `case none:` 同构，解释器 matchCaseMatches 按 caseName == "none" 命中）。
                pattern = .enumCase("none")
                spelling = .nilKeyword
            } else {
                throw ParserError.unexpectedToken(expected: "match pattern (case name / literal / _)", actual: currentToken.typeName, location: currentLocation)
            }

            var bindings: [MatchBinding] = []
            if case .enumCase = pattern, case .leftParen(_) = currentToken {
                advance()
                while !check(.rightParen(caseLoc)) {
                    let firstTok = currentToken
                    if case .identifier(let possibleName, _) = firstTok {
                        let nextTok = peek(offset: 1)
                        if case .colon(let colonLoc) = nextTok {
                            // 具名绑定 `关联值名: 变量`：按关联值名对位绑定，与位置绑定并存。
                            advance()
                            advance()
                            guard case .identifier(let varIdent, _) = currentToken else {
                                throw ParserError.unexpectedToken(expected: "identifier (binding variable)", actual: currentToken.typeName, location: currentLocation)
                            }
                            advance()
                            bindings.append(MatchBinding(paramName: possibleName, varName: varIdent))
                            _ = colonLoc
                        } else if possibleName == "_" {
                            // `_` 占位：占一个关联值位置但不产生绑定变量（按位忽略）
                            advance()
                            bindings.append(MatchBinding(paramName: nil, varName: "_"))
                        } else {
                            advance()
                            bindings.append(MatchBinding(paramName: nil, varName: possibleName))
                        }
                    } else {
                        throw ParserError.unexpectedToken(expected: "identifier", actual: currentToken.typeName, location: currentLocation)
                    }
                    if case .comma(_) = currentToken {
                        advance()
                    } else {
                        break
                    }
                }
                _ = try expect(.rightParen(caseLoc))
            }

            let caseBlock = try parseControlBlock()

            cases.append(
                MatchCase(
                    pattern: pattern,
                    bindings: bindings,
                    block: caseBlock,
                    location: caseLoc,
                    spelling: spelling,
                    patternLocation: patternLoc
                ))

            skipNewlines()
        }

        // DEDENT：块内读到文件末尾仍未见反缩进 = 缩进块没有闭合。
        // 收集模式把同一事件记成一条诊断继续走，不再静默容错。
        if check(.dedent(loc)) {
            advance()
        } else if isEOF() {
            if collectMode {
                self.diagnostics.append(ParserError.missingDedent(location: loc))
            } else {
                throw ParserError.missingDedent(location: loc)
            }
        } else if !collectMode {
            _ = try expect(.dedent(loc))
        }

        return Statement.matchStatement(
            value: value,
            cases: cases,
            location: loc
        )
    }

    /// 语句位 try-else：`try <expr> else <IDENT> <handler>`，包装为 expressionStmt。
    /// 缺 `else` 报常规解析错误。
    private func parseTry() throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 try

        let operand = try parseExpression()

        try expectKeyword(.else)
        let errorVar = try parseName()
        let handler = try parseTryHandler()

        return Statement.expressionStmt(
            expr: Expression.tryExpression(
                operand: operand, errorVar: errorVar, handler: handler, location: loc
            ),
            location: loc
        )
    }

    /// try-handler 两种形态：单行形式冒号后同行跟控制流语句，白名单限 return/break/continue/pass
    /// （pass 即语句位「显式吞掉错误」惯用法）；块形式冒号后换行加缩进块，复用 parseControlBlock，
    /// 且块须以控制流语句终止——终止性由 TypeChecker 校验，解析层只收结构。
    private func parseTryHandler() throws -> Block {
        guard case .colon(_) = currentToken else {
            throw ParserError.unexpectedToken(
                expected: ":", actual: tokenDescription(currentToken), location: currentLocation)
        }
        // 冒号后同行（非换行/缩进）→ 单行 handler；否则块形式。
        let colonFollowedByStatement: Bool
        switch peek(offset: 1) {
        case .newline, .indent, .dedent, .eof: colonFollowedByStatement = false
        default: colonFollowedByStatement = true
        }

        if !colonFollowedByStatement {
            return try parseControlBlock()
        }

        advance()  // 消费冒号
        let loc = currentLocation
        let singleLine: Statement
        if checkKeyword(.return) {
            advance()
            // 裸 return：行尾 / 块尾 / 实参·下标收尾符（handler 可内嵌实参位，如
            // `print(try ok(5) else e: return)`）。
            let value: Expression?
            switch currentToken {
            case .newline, .dedent, .eof, .rightParen, .rightBracket, .rightBrace, .comma:
                value = nil
            default:
                value = try parseExpression()
            }
            singleLine = .returnStatement(value: value, location: loc)
        } else if checkKeyword(.break) {
            advance()
            singleLine = .breakStatement(label: nil, location: loc)
        } else if checkKeyword(.continue) {
            advance()
            singleLine = .continueStatement(label: nil, location: loc)
        } else if checkKeyword(.pass) {
            advance()
            singleLine = .passStatement(location: loc)
        } else {
            throw ParserError.unexpectedToken(
                expected: "return/break/continue/pass",
                actual: tokenDescription(currentToken),
                location: loc)
        }
        return Block(statements: [singleLine], location: loc)
    }

    private func parseDefer() throws -> Statement {
        let loc = currentLocation
        advance()  // 跳过 defer

        // defer 双形态：相邻单行 `defer 语句`，或 `defer:` 加缩进块。块形式复用
        // deferStatement(scopedBlock)，整个块作为**一个** defer 项入 deferStack，在包含块退出时按书写序
        // 执行；跨 defer 的 LIFO 由 deferStack 保证。
        if case .colon(_) = currentToken {
            let body = try parseControlBlock()
            let inner = Statement.scopedBlock(label: nil, body: body, location: loc)
            return Statement.deferStatement(statement: inner, location: loc)
        }

        // defer 后面可以跟赋值或表达式语句
        let stmt = try parseAssignOrExpr()

        return Statement.deferStatement(statement: stmt, location: loc)
    }

    // MARK: - Expression解析（运算符优先级爬升）

    private func parseExpression() throws -> Expression {
        return try parseAssignment()
    }

    private func parseAssignment() throws -> Expression {
        // 赋值是语句而非表达式，这里处理非赋值的表达式
        return try parseOr()
    }

    private func parseOr() throws -> Expression {
        var left = try parseAnd()

        while case .logicalOr(_) = currentToken {
            let loc = currentLocation
            advance()
            let right = try parseAnd()
            left = Expression.binary(left: left, op: .or, right: right, location: loc)
        }

        return left
    }

    private func parseAnd() throws -> Expression {
        var left = try parseEquality()

        while case .logicalAnd(_) = currentToken {
            let loc = currentLocation
            advance()
            let right = try parseEquality()
            left = Expression.binary(left: left, op: .and, right: right, location: loc)
        }

        return left
    }

    private func parseEquality() throws -> Expression {
        var left = try parseComparison()

        while true {
            let op: BinaryOperator?
            if case .equal(_) = currentToken {
                op = .equal
            } else if case .notEqual(_) = currentToken {
                op = .notEqual
            } else {
                op = nil
            }

            guard let binaryOp = op else { break }

            let loc = currentLocation
            advance()
            let right = try parseComparison()
            left = Expression.binary(left: left, op: binaryOp, right: right, location: loc)
        }

        return left
    }

    private func parseComparison() throws -> Expression {
        var left = try parseBitwise()

        while isComparisonOperator() {
            let loc = currentLocation
            let op: BinaryOperator = try getComparisonOperator()
            advance()
            let right = try parseBitwise()
            left = Expression.binary(left: left, op: op, right: right, location: loc)
        }

        return left
    }

    private func isComparisonOperator() -> Bool {
        switch currentToken {
        case .lessThan(_), .greaterThan(_), .lessThanOrEqual(_), .greaterThanOrEqual(_):
            return true
        default:
            return false
        }
    }

    private func getComparisonOperator() throws -> BinaryOperator {
        switch currentToken {
        case .lessThan(_): return .lessThan
        case .greaterThan(_): return .greaterThan
        case .lessThanOrEqual(_): return .lessThanOrEqual
        case .greaterThanOrEqual(_): return .greaterThanOrEqual
        default:
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r06"), location: currentLocation)
        }
    }

    private func parseBitwise() throws -> Expression {
        var left = try parseTerm()

        while isBitwiseOperator() {
            let loc = currentLocation
            let op: BinaryOperator = try getBitwiseOperator()
            advance()
            let right = try parseTerm()
            left = Expression.binary(left: left, op: op, right: right, location: loc)
        }

        return left
    }

    private func isBitwiseOperator() -> Bool {
        switch currentToken {
        // `|` 的记号名是 `.pipe`：只承担按位或，声明与标签分隔符已改用 `::`。
        case .bitwiseAnd(_), .bitwiseXor(_), .leftShift(_), .rightShift(_), .pipe(_):
            return true
        default:
            return false
        }
    }

    private func getBitwiseOperator() throws -> BinaryOperator {
        switch currentToken {
        case .bitwiseAnd(_): return .bitwiseAnd
        case .bitwiseXor(_): return .bitwiseXor
        case .leftShift(_): return .leftShift
        case .rightShift(_): return .rightShift
        case .pipe(_): return .bitwiseOr
        default:
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r05"), location: currentLocation)
        }
    }

    private func parseTerm() throws -> Expression {
        var left = try parseFactor()

        while true {
            let op: BinaryOperator?
            if case .plus(_) = currentToken {
                op = .plus
            } else if case .minus(_) = currentToken {
                op = .minus
            } else {
                op = nil
            }

            guard let binaryOp = op else { break }

            let loc = currentLocation
            advance()
            let right = try parseFactor()
            left = Expression.binary(left: left, op: binaryOp, right: right, location: loc)
        }

        return left
    }

    /// `as` 显式转换：`操作数 as 目标类型`。比任何二元运算符紧、比前缀一元松，故挂在
    /// `*` `/` `%` 的操作数位；连写左结合。`as` 是关键字，词法层已定类，此处只认记号。
    private func parseCast() throws -> Expression {
        var left = try parseUnary()

        while case .keyword(.as, _) = currentToken {
            let loc = currentLocation
            advance()
            let target = try parseTypeAnnotation()
            left = Expression.cast(operand: left, target: target, location: loc)
        }

        return left
    }

    private func parseFactor() throws -> Expression {
        var left = try parseCast()

        while true {
            let op: BinaryOperator?
            if case .star(_) = currentToken {
                op = .multiply
            } else if case .slash(_) = currentToken {
                op = .divide
            } else if case .percent(_) = currentToken {
                op = .modulo
            } else {
                op = nil
            }

            guard let binaryOp = op else { break }

            let loc = currentLocation
            advance()
            let right = try parseCast()
            left = Expression.binary(left: left, op: binaryOp, right: right, location: loc)
        }

        return left
    }

    private func parseUnary() throws -> Expression {
        let loc = currentLocation

        // 表达式位 try-expr 挂 primary 位，不占优先级层（`else` 天然终止操作数，无贪婪歧义）。
        // 语句位 try 由 parseStatement 派发到 parseTry，二者共用 handler 解析。
        if checkKeyword(.try) {
            advance()
            let operand = try parseExpression()
            try expectKeyword(.else)
            let errorVar = try parseName()
            let handler = try parseTryHandler()
            return Expression.tryExpression(
                operand: operand, errorVar: errorVar, handler: handler, location: loc)
        }

        // `await`/`wait` 前缀：让出式 / 占用式 join。两个关键字产出的节点相同、`form` 不同，
        // 那一位是下游唯一需要的区别信息。二者仅作表达式起始位的前缀，中缀 `<=` 是纯比较运算符。
        if case .keyword(.await, _) = currentToken {
            advance()
            let operand = try parseUnary()
            return .join(operand, loc, .awaits)
        }
        if case .keyword(.wait, _) = currentToken {
            advance()
            let operand = try parseUnary()
            return .join(operand, loc, .waits)
        }

        if case .logicalNot(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unary(op: .not, operand: operand, location: loc)
        }

        if case .increment(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unary(op: .increment, operand: operand, location: loc)
        }

        if case .decrement(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unary(op: .decrement, operand: operand, location: loc)
        }

        if case .bitwiseNot(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unary(op: .bitwiseNot, operand: operand, location: loc)
        }

        if case .plus(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unary(op: .plus, operand: operand, location: loc)
        }

        if case .minus(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unary(op: .minus, operand: operand, location: loc)
        }

        // `^` 右值糖：`^expr` 脱糖为 `try expr else err: return err`，合成名 err 遮蔽外层同名绑定，
        // 语义与手写嵌套 try-else 一致。只在操作数起始位（parseFactor 调用 parseUnary 时）生效，
        // 中缀异或由 parseBitwise 消费，类型糖 `^T` 走另一上下文。
        if case .bitwiseXor(_) = currentToken {
            advance()
            let operand = try parseUnary()
            let errRef = Expression.identifier(name: "err", location: loc)
            let handler = Block(
                statements: [.returnStatement(value: errRef, location: loc)],
                location: loc)
            return Expression.tryExpression(operand: operand, errorVar: "err", handler: handler, location: loc)
        }

        // `unsafe` 不安全消耗点前缀。
        if case .keyword(.unsafe, _) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.unsafe(operand: operand, location: loc)
        }

        // `weak` 弱引用前缀：操作数必须是对象，结果类型 `WeakRef<T>`；不进入 unsafe 上下文。
        if case .keyword(.weak, _) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.weakRef(operand: operand, location: loc)
        }

        // `&` 不安全取地址前缀（复用 .bitwiseAnd token）：
        // 前缀位置与中缀按位与靠语法位置消歧——parseUnary 在操作数起始位消费。
        if case .bitwiseAnd(_) = currentToken {
            advance()
            let operand = try parseUnary()
            return Expression.addressOf(operand: operand, location: loc)
        }

        return try parsePrimary()
    }

    private func parsePrimary() throws -> Expression {
        let expr = try parsePrimaryAtom()
        return try parsePrimarySuffix(expr: expr)
    }

    private func parsePrimaryAtom() throws -> Expression {
        let loc = currentLocation

        switch currentToken {
        case .identifier(let name, _):
            advance()
            // 右值位置下的泛型构造调用前瞻识别：identifier < 类型 > ( args )
            if case .lessThan(_) = currentToken {
                if let construct = try? parseGenericConstructLookahead(
                    typeName: name,
                    location: loc
                ) {
                    return construct
                }
            }
            return .identifier(name: name, location: loc)
        case .keyword(.self, _):
            advance()
            return .selfKeyword(location: loc)
        // `own` 在表达式位置产出 selfTypeKeyword 节点（AST case 名保持 selfTypeKeyword）
        case .keyword(.own, _):
            advance()
            return .selfTypeKeyword(location: loc)
        case .keyword(.func, _):
            return try parseFuncLiteral()
        case .integerLiteral(let value, _):
            advance()
            return .integerLiteral(value: value, location: loc)
        case .floatLiteral(let value, _):
            advance()
            return .floatLiteral(value: value, location: loc)
        case .stringLiteral(let value, _):
            advance()
            return .stringLiteral(value: value, location: loc)
        case .interpolatedString(let segments, _):
            advance()
            var astSegments: [InterpolationSegment] = []
            for seg in segments {
                switch seg {
                case .literal(let s):
                    astSegments.append(.literal(s))
                case .expression(let src):
                    let subLexer = Lexer(source: src, fileName: fileName)
                    let rawSubTokens = try subLexer.tokenize()
                    let subTokens = rawSubTokens.filter { token in
                        switch token {
                        case .indent, .dedent, .newline: return false
                        default: return true
                        }
                    }
                    let subParser = Parser(tokens: subTokens, fileName: fileName)
                    let expr = try subParser.parseExpression()
                    astSegments.append(.expression(expr))
                }
            }
            return .stringInterpolation(segments: astSegments, location: loc)
        case .boolLiteral(let value, _):
            advance()
            return .boolLiteral(value: value, location: loc)
        case .keyword(.nil, _):
            advance()
            // `nil` 是 `Optional.none` 的等效常量关键字：映射为与 `Optional.none` 完全同构的
            // `.member(identifier("Optional"), "none")` AST，全链路复用其类型推断 / 解释器 / IR 路径，
            // 不新增 Expression / Value case。
            return .member(object: .identifier(name: "Optional", location: loc), name: "none", location: loc)
        case .leftParen(_):
            // 可能是元组或优先结合表达式
            return try parseTupleOrParen()
        case .leftBracket(_):
            return try parseCollectionLiteral()
        case .leftBrace(_):
            return try parseBraceLiteral()
        case .dot(_):
            // 点号用例构造：前导点标记成员意图，解析期只产出携带名字的未解析节点，决议在类型检查阶段
            // 按期望类型完成（命中 → 该枚举；唯一父枚举 → 回退；歧义或无 → 报错要求限定或期望类型）。
            // 带实参形态 `.caseName(args)` 由 parsePrimarySuffix 的调用后缀包成 .call(.dotCaseRef, args)。
            advance()
            let name = try parseName()
            return .dotCaseRef(name: name, location: loc)
        default:
            // 表达式位已到文件末尾（可跨行尾换行与块收尾）：这是截断，不是写错的表达式。
            if isAtFileEnd() {
                throw ParserError.unexpectedEOF(location: loc)
            }
            throw ParserError.invalidExpression(reason: DiagnosticText.key("E2-006_r04"), location: loc)
        }
    }

    /// 前瞻判定 identifier<...> 是否为泛型构造调用
    /// 判定条件：< 后跟合法类型注解，且以 > 闭合，且 > 后跟 ( 或 .
    /// 若判定失败返回 nil，调用方回退为比较运算符
    private func parseGenericConstructLookahead(typeName: String, location: SourceLocation) throws -> Expression? {
        // 保存当前位置与拆分计数，回退时一并还原
        let savedPosition = position
        let splitSnapshot = splitPoints.count

        // 消费 <
        advance()  // lessThan

        // 尝试解析类型参数列表
        var typeArgs: [TypeAnnotation] = []
        while !isEOF() {
            // 跳过前导逗号（列表分隔）
            if case .comma(_) = currentToken {
                advance()
                continue
            }
            // 遇到闭合 `>` 表示列表结束；并写 `>>` 同样算闭合，嵌套实参靠它收尾
            if isAtTypeCloseAngle {
                break
            }
            // 类型实参按完整类型文法解析；解析不动就整体回滚成比较运算
            guard let typeArg = try? parseTypeAnnotation() else {
                rollbackLookahead(to: savedPosition, keepingSplits: splitSnapshot)
                return nil
            }
            typeArgs.append(typeArg)
        }

        guard consumeTypeCloseAngle() else {
            rollbackLookahead(to: savedPosition, keepingSplits: splitSnapshot)
            return nil
        }

        // > 后必须跟 ( 或 . 才认定为泛型构造调用
        let nextTok = currentToken
        let isConstructCall = { () -> Bool in
            if case .leftParen(_) = nextTok { return true }
            if case .dot(_) = nextTok { return true }
            return false
        }()

        guard isConstructCall else {
            rollbackLookahead(to: savedPosition, keepingSplits: splitSnapshot)
            return nil
        }

        // 判定通过：解析为 genericConstruct
        // 若 > 后跟 (，解析参数；若跟 .，先构造无参 genericConstruct，后续由 parsePrimarySuffix 处理成员访问
        var arguments: [CallArgument] = []
        if case .leftParen(_) = currentToken {
            let parenLoc = currentLocation
            advance()  // 消费 (
            while !check(.rightParen(parenLoc)) && !isEOF() {
                let firstTok = currentToken
                var label: String? = nil
                if case .identifier(let possibleLabel, _) = firstTok {
                    let nextTok = peek(offset: 1)
                    // 实参标签用 `=`（值的注入方向统一为 `=`）。
                    if case .assign(_) = nextTok {
                        advance()
                        advance()
                        label = possibleLabel
                    }
                }
                let argLocation = currentLocation
                let expr = try parseExpression()
                arguments.append(CallArgument(label: label, expression: expr, location: argLocation))
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(parenLoc))
        }

        return .genericConstruct(typeName: typeName, typeArgs: typeArgs, arguments: arguments, location: location)
    }

    /// 表达式起点：能进入主表达式或一元前缀的记号集合。
    /// 括号里没有起点时，缺的是右括号而不是表达式，调用方据此选 E2-001 与 E2-006。
    private func startsExpression() -> Bool {
        switch currentToken {
        case .identifier(_), .integerLiteral(_, _), .floatLiteral(_, _), .stringLiteral(_, _),
            .interpolatedString(_, _), .boolLiteral(_, _),
            .leftParen(_), .leftBracket(_), .leftBrace(_), .dot(_),
            .minus(_), .plus(_), .logicalNot(_), .bitwiseNot(_), .bitwiseXor(_), .bitwiseAnd(_),
            .increment(_), .decrement(_):
            return true
        case .keyword(.self, _), .keyword(.own, _), .keyword(.func, _), .keyword(.nil, _),
            .keyword(.unsafe, _):
            return true
        default:
            return false
        }
    }

    private func parseTupleOrParen() throws -> Expression {
        let loc = currentLocation
        advance()  // 跳过 (

        // 检查是否是空元组
        if case .rightParen(_) = currentToken {
            advance()
            return .tuple(labels: [], elements: [], location: loc)
        }

        // 命名元组 `(a: 1, b: 2,)`——元素为 `标识符: 表达式`。
        // 识别规则：当前为 identifier 且下一 token 为 `:` 即命名元素；否则为位置元素（label=nil）。
        var labels: [String?] = []
        var elements: [Expression] = []

        func parseElement() throws -> Expression {
            // 括号内没有可作表达式起点的记号时，缺的是右括号而不是表达式：
            // 报 E2-001（期望 `)`，实际得到该记号），与「表达式无效」的 E2-006 区分开。
            guard startsExpression() else {
                let actualDesc = tokenDescription(currentToken)
                throw ParserError.unexpectedToken(
                    expected: tokenDescription(.rightParen(loc)), actual: actualDesc, location: currentLocation)
            }
            // 标签元组元素同样用 `=`（构造侧同样是值的注入方向）。
            if case .identifier(let name, _) = currentToken,
                case .assign(_) = peek(offset: 1)
            {
                advance()  // 消费标识符
                advance()  // 消费等号
                labels.append(name)
                return try parseExpression()
            }
            labels.append(nil)
            return try parseExpression()
        }

        let firstElement = try parseElement()
        elements.append(firstElement)

        // 检查是否有逗号
        if case .comma(_) = currentToken {
            // 元组
            advance()  // 跳过逗号

            while !check(.rightParen(loc)) {
                let element = try parseElement()
                elements.append(element)
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }

            _ = try expect(.rightParen(loc))
            return .tuple(labels: labels, elements: elements, location: loc)
        }

        // 优先结合表达式：括号仅为分组，语义为零，直接返回内层表达式（不在核心 AST 构造 paren 节点）。
        // 例外：单元素命名元组 `(a: 1)` 无逗号，仍须保留为命名元组（标签信息不可丢）。
        _ = try expect(.rightParen(loc))
        if labels.count == 1, labels[0] != nil {
            return .tuple(labels: labels, elements: elements, location: loc)
        }
        return firstElement
    }

    /// 解析数组字面量 `[a, b,]`。
    private func parseCollectionLiteral() throws -> Expression {
        let loc = currentLocation
        advance()  // 消费 [

        if case .rightBracket(_) = currentToken {
            advance()
            return .arrayLiteral(elements: [], location: loc)
        }

        let first = try parseExpression()

        var elements: [Expression] = [first]
        while case .comma(_) = currentToken {
            advance()
            guard !check(.rightBracket(loc)) else { break }
            elements.append(try parseExpression())
        }
        _ = try expect(.rightBracket(loc))
        return .arrayLiteral(elements: elements, location: loc)
    }

    /// 解析花括号字面量：集合 `{a, b,}` 或字典 `{k = v,}` / `{k: T = v,}`。
    /// 消歧只认条目首记号：`=` 或 `:` → 字典，否则 → 集合；`{}` 恒为空集合（空字典无字面量）。
    private func parseBraceLiteral() throws -> Expression {
        let loc = currentLocation
        advance()  // 消费 {

        if case .rightBrace(_) = currentToken {
            advance()
            return .setLiteral(elements: [], location: loc)
        }

        let first = try parseExpression()
        switch currentToken {
        case .assign(_), .colon(_):
            return try parseDictionaryLiteral(firstKey: first, location: loc)
        default:
            break
        }

        var elements: [Expression] = [first]
        while case .comma(_) = currentToken {
            advance()
            guard !check(.rightBrace(loc)) else { break }
            let element = try parseExpression()
            // 集合中途出现 `=` / `:` ⇒ 集合与字典混写，按字典条目提示，不静默吞成集合元素。
            if case .assign(_) = currentToken {
                throw ParserError.invalidExpression(
                    reason: DiagnosticText.key("E2-006_r03"),
                    location: currentLocation)
            }
            if case .colon(_) = currentToken {
                throw ParserError.invalidExpression(
                    reason: DiagnosticText.key("E2-006_r02"),
                    location: currentLocation)
            }
            elements.append(element)
        }
        _ = try expect(.rightBrace(loc))
        return .setLiteral(elements: elements, location: loc)
    }

    /// 解析字典条目串：首键已消费，逐条读 `键 = 值` 或 `键: 类型 = 值`，允许尾逗号。
    private func parseDictionaryLiteral(firstKey: Expression, location: SourceLocation) throws -> Expression {
        var entries: [DictEntry] = []
        var key = firstKey
        while true {
            var valueType: TypeAnnotation? = nil
            if case .colon(_) = currentToken {
                advance()
                valueType = try parseTypeAnnotation()
            }
            guard case .assign(_) = currentToken else {
                throw ParserError.invalidExpression(
                    reason: DiagnosticText.key("E2-006_r01"),
                    location: currentLocation)
            }
            advance()
            let value = try parseExpression()
            entries.append(DictEntry(key: key, value: value, valueType: valueType))
            guard case .comma(_) = currentToken else { break }
            advance()
            guard !check(.rightBrace(location)) else { break }
            key = try parseExpression()
        }
        _ = try expect(.rightBrace(location))
        return .dictionaryLiteral(entries: entries, location: location)
    }

    private func parsePrimarySuffix(expr: Expression) throws -> Expression {
        var result = expr

        while true {
            let loc = currentLocation

            // 调用 ()
            if case .leftParen(_) = currentToken {
                advance()
                var arguments: [CallArgument] = []
                while !check(.rightParen(loc)) {
                    let firstTok = currentToken
                    var label: String? = nil
                    if case .identifier(let possibleLabel, _) = firstTok {
                        let nextTok = peek(offset: 1)
                        // 实参标签用 `=`（值的注入方向统一为 `=`）。
                        if case .assign(_) = nextTok {
                            advance()
                            advance()
                            label = possibleLabel
                        }
                    }
                    let argLocation = currentLocation
                    let expr = try parseExpression()
                    arguments.append(CallArgument(label: label, expression: expr, location: argLocation))
                    if case .comma(_) = currentToken {
                        advance()
                    } else {
                        break
                    }
                }
                _ = try expect(.rightParen(loc))
                result = Expression.call(callee: result, arguments: arguments, location: loc)
                continue
            }

            // 成员访问 . 或 元组位置访问 .0
            if case .dot(_) = currentToken {
                advance()
                // `.` 后随整数 = 元组位置访问 `.index`（如 `some_thing_error().0`）；
                // 否则为成员访问 `.名称`。与 `3.14` 浮点无冲突（`.` 前非数字）。
                if case .integerLiteral(let idx, _) = currentToken, idx >= 0 {
                    advance()
                    result = Expression.tupleIndex(object: result, index: idx, location: loc)
                    continue
                }
                // 成员位上的 `wait`：它是同步原语的条件变量方法名（`Condvar.wait`），
                // 点号后的位置无歧义，直接收作成员名而不必写反引号。
                if case .keyword(.wait, _) = currentToken {
                    advance()
                    result = Expression.member(object: result, name: "wait", location: loc)
                    continue
                }
                let name = try parseName()
                result = Expression.member(object: result, name: name, location: loc)
                continue
            }

            // 下标访问 `[index]`：容器是任意前序表达式（call/member/subscript/元组/…），不限标识符——
            // 解析累积到 `result`，故 `(expr)[i]` 天然支持。
            // 检测到冒号即进入切片脱糖（见 `sliceSugar`）：`a[i:j]` / `a[i:]` / `a[:j]` / `a[:]`。
            if case .leftBracket(_) = currentToken {
                advance()
                // 切片形态一：起始省略 `a[:j]` / `a[:]`
                if case .colon(_) = currentToken {
                    advance()  // 消费起始冒号，随后解析终止边界
                    let start = sliceNilLiteral(loc)
                    let end: Expression
                    if case .rightBracket(_) = currentToken {
                        end = sliceNilLiteral(loc)
                        advance()  // 消费 ]
                    } else {
                        end = try parseExpression()
                        _ = try expect(.rightBracket(loc))
                    }
                    result = sliceSugar(base: result, start: start, end: end, location: loc)
                    continue
                }
                let indexExpr = try parseExpression()
                // 切片形态二：起始给定，`a[i:j]` / `a[i:]`
                if case .colon(_) = currentToken {
                    advance()
                    let end: Expression
                    if case .rightBracket(_) = currentToken {
                        end = sliceNilLiteral(loc)
                        advance()  // 消费 ]
                    } else {
                        end = try parseExpression()
                        _ = try expect(.rightBracket(loc))
                    }
                    result = sliceSugar(base: result, start: indexExpr, end: end, location: loc)
                    continue
                }
                _ = try expect(.rightBracket(loc))
                result = Expression.subscript(expr: result, index: indexExpr, location: loc)
                continue
            }

            // 后缀强制解包 `!`：紧接 primary / 后缀表达式之后（标识符、调用、成员、下标、元组位置…）。
            // 与前缀逻辑非同字符，按位置消歧——parseUnary 在操作数起始位消费前缀 `!`，此处只在已取得
            // 左操作数后消费。`!=` 已被词法归并，故后缀位的 .logicalNot 必为强制解包。
            if case .logicalNot(_) = currentToken {
                advance()
                result = Expression.unary(op: .forceUnwrap, operand: result, location: loc)
                continue
            }

            break
        }

        return result
    }

    // MARK: - 切片语法脱糖

    /// 开放边界字面量：复用 `nil` 的 AST 形态（= `.member(identifier("Optional"), "none")`），
    /// 运行时求值为 `Optional.none`，切片实现据此识别为"省略该边界"。
    private func sliceNilLiteral(_ loc: SourceLocation) -> Expression {
        return .member(object: .identifier(name: "Optional", location: loc), name: "none", location: loc)
    }

    /// 将切片语法 `base[start:end]` 脱糖为成员调用 `base.slice(start, end)`，
    /// 复用既有的数组 / 字符串成员方法通道（evaluateMember + defineMethod），
    /// 不新增 AST 节点、不触碰 ~25 处 Expression 穷尽 switch。
    private func sliceSugar(base: Expression, start: Expression, end: Expression, location: SourceLocation) -> Expression {
        return .call(
            callee: .member(object: base, name: "slice", location: location),
            arguments: [CallArgument(expression: start), CallArgument(expression: end)],
            location: location
        )
    }

    // MARK: - TypeAnnotation解析

    /// 结果类型的规范形：`^T` 与只写一个实参的 `Result<T>` 都补成 `Result<T, ErrorValue>`。
    /// 同型的判据落在这里，下游不必各自认两种写法。
    private func resultAnnotation(_ payload: TypeAnnotation, location: SourceLocation) -> TypeAnnotation {
        return .generic(
            name: "Result",
            params: [payload, .simple(name: "ErrorValue", location: location)],
            location: location)
    }

    private func parseTypeAnnotation() throws -> TypeAnnotation {
        let loc = currentLocation

        // 前缀可选类型糖 ?T ≡ Optional<T>
        // 在类型注解起始处特判 ?，递归解析内层类型后映射为既有 Optional 泛型。
        if case .questionMark(_) = currentToken {
            advance()
            let inner = try parseTypeAnnotation()
            return .generic(name: "Optional", params: [inner], location: loc)
        }

        // 前缀结果类型糖 ^T ≡ Result<T, ErrorValue>（类型上下文内 ^ 仅表 Result 糖，
        // 类比 <?T> 复用 < 的上下文消歧，与表达式上下文的位异或 ^ 不冲突）。
        // 类型注解起始处特判 ^（复用 .bitwiseXor token）。
        if case .bitwiseXor(_) = currentToken {
            advance()
            let inner = try parseTypeAnnotation()
            return resultAnnotation(inner, location: loc)
        }

        // 前缀指针类型糖 *T ≡ 原始指针（复用 .star token）。
        // 元素类型为 C 兼容类型（标量 / 纯值结构体 / 另一指针）；T 禁 object（ARC 隔离）。
        if case .star(_) = currentToken {
            advance()
            let inner = try parseTypeAnnotation()
            return .pointer(element: inner, location: loc)
        }

        // 数组类型 [T] / [T,]
        if case .leftBracket(_) = currentToken {
            advance()
            let elemType = try parseTypeAnnotation()
            if case .comma(_) = currentToken { advance() }
            _ = try expect(.rightBracket(loc))
            return .generic(name: "Array", params: [elemType], location: loc)
        }

        // 集合 / 字典类型：条目含 `:` → 字典，否则 → 集合；尾逗号可选。
        if case .leftBrace(_) = currentToken {
            advance()
            if case .rightBrace(_) = currentToken {
                throw ParserError.invalidType(
                    reason: DiagnosticText.key("E2-008_r05"),
                    location: loc)
            }
            let first = try parseTypeAnnotation()
            if case .colon(_) = currentToken {
                advance()
                let value = try parseTypeAnnotation()
                if case .comma(_) = currentToken { advance() }
                _ = try expect(.rightBrace(loc))
                return .generic(name: "Dictionary", params: [first, value], location: loc)
            }
            if case .comma(_) = currentToken { advance() }
            _ = try expect(.rightBrace(loc))
            return .generic(name: "Set", params: [first], location: loc)
        }

        // 简单类型
        if case .identifier(let name, _) = currentToken {
            advance()

            // 限定类型名 `别名.类型`：别名由本文件的导入块绑定，恒等与查找只看末段名。
            if case .dot = currentToken {
                advance()
                guard case .identifier(let member, _) = currentToken else {
                    throw ParserError.invalidType(reason: DiagnosticText.key("E2-008_r04"), location: currentLocation)
                }
                advance()
                if case .lessThan = currentToken {
                    throw ParserError.invalidType(
                        reason: DiagnosticText.key("E2-008_r03"),
                        location: loc)
                }
                return .qualified(owner: name, name: member, location: loc)
            }

            // 泛型实参：`<类型 {, 类型}>`；闭合的 `>` 可能是并写 `>>` 的前一颗（嵌套实参）。
            if case .lessThan = currentToken {
                advance()
                var params: [TypeAnnotation] = []
                while !isAtTypeCloseAngle {
                    let paramType = try parseTypeAnnotation()
                    params.append(paramType)
                    if case .comma(_) = currentToken {
                        advance()
                    } else {
                        break
                    }
                }
                _ = consumeTypeCloseAngle()

                // 结果类型只写一个实参时补默认错误位，与 `^T` 落到同一个规范形。
                if name == "Result" && params.count == 1 {
                    return resultAnnotation(params[0], location: loc)
                }
                return .generic(name: name, params: params, location: loc)
            }

            return .simple(name: name, location: loc)
        }

        // 元组类型
        if case .leftParen(_) = currentToken {
            advance()
            var labels: [String?] = []
            var elements: [TypeAnnotation] = []
            while !check(.rightParen(loc)) {
                // 命名元组类型元素 `标识符: 类型`（如 `-> (商: I32, 余: I32,)`）。
                if case .identifier(let name, _) = currentToken,
                    case .colon(_) = peek(offset: 1)
                {
                    advance()
                    advance()
                    labels.append(name)
                    elements.append(try parseTypeAnnotation())
                } else {
                    labels.append(nil)
                    elements.append(try parseTypeAnnotation())
                }
                if case .comma(_) = currentToken {
                    advance()
                } else {
                    break
                }
            }
            _ = try expect(.rightParen(loc))

            // 检查是否是函数类型
            if case .arrow(_) = currentToken {
                advance()
                _ = try expect(.leftParen(loc))
                var returns: [TypeAnnotation] = []
                while !check(.rightParen(loc)) {
                    let returnType = try parseTypeAnnotation()
                    returns.append(returnType)
                    if case .comma(_) = currentToken {
                        advance()
                    } else {
                        break
                    }
                }
                _ = try expect(.rightParen(loc))
                // 函数类型参数元组中的 `名: 类型` 视为参数名，不落入 tuple labels（.function 用 elements）。
                return .function(params: elements, returns: returns, captured: [], usingIndices: [], location: loc)
            } else if case .doubleArrow(_) = currentToken {
                advance()
                _ = try expect(.leftParen(loc))
                var returns: [TypeAnnotation] = []
                while !check(.rightParen(loc)) {
                    let returnType = try parseTypeAnnotation()
                    returns.append(returnType)
                    if case .comma(_) = currentToken {
                        advance()
                    } else {
                        break
                    }
                }
                _ = try expect(.rightParen(loc))
                return .function(params: elements, returns: returns, captured: [], usingIndices: [], location: loc)
            }

            return .tuple(labels: labels, elements: elements, location: loc)
        }

        // self 与 own 类型：`own` 是 Self 的现用拼写。
        if checkKeyword(.self) {
            advance()
            return .simple(name: "self", location: loc)
        }

        if checkKeyword(.own) {
            advance()
            return .simple(name: "own", location: loc)
        }

        throw ParserError.invalidType(reason: DiagnosticText.key("E2-008_r02"), location: loc)
    }

    private func parseGenericParams() throws -> [GenericParam] {
        // <T|约束,>
        var params: [GenericParam] = []

        // 这里需要处理 <，但由于 < 也是比较运算符，需要特殊处理
        // 暂时假设是泛型参数
        if case .lessThan = currentToken {
            advance()
        }

        while true {
            let name = try parseName(missing: ParserError.missingGenericParam)

            // 可选的约束：分隔符为 `:`，与实现块特征约束 `((块:特征))` 同形；`::` 不作约束分隔符，
            // 那里是块形态的关键字位。
            var constraint: TypeAnnotation? = nil
            if case .colon(_) = currentToken {
                advance()
                constraint = try parseTypeAnnotation()
            } else if isSeparatorToken() {
                throw ParserError.invalidType(
                    reason: DiagnosticText.key("E2-008_r01"),
                    location: currentLocation
                )
            }

            params.append(GenericParam(name: name, constraint: constraint))

            if case .comma(_) = currentToken {
                advance()
            } else {
                break
            }

            // 检查是否到达结束
            if isAtTypeCloseAngle {
                break
            }
        }

        // 结束符 `>`：并写 `>>` 的第一颗在此消费，其余留给块头闭合。
        _ = consumeTypeCloseAngle()

        return params
    }

    /// `using` 形参只在有 Pini 调用方的位置合法：默认实例由编译器在调用点插入，位置的价值全看
    /// 有没有调用点可插。被宿主直接调用的位置（`main` / `::test` / `::foreign`）与无体签名都没有
    /// 插入点，故解析期响亮拒绝。
    enum UsingParamPosition {
        /// 顶层普通函数：Pini 调用方存在。
        case freeFunction
        /// 类型体内 / 实现块方法（`::self` / `::own`）：同上。
        case typeBodyMethod
        /// 匿名函数：同上。
        case anonymousFunction
        /// `main`：由运行时直接调用。
        case mainEntry
        /// `::test` 块：由测试驱动直接调用。
        case testBlock
        /// `[名::foreign]` 块签名：按 C ABI 调用。
        case foreignBlock
        /// trait 抽象签名：无函数体。
        case traitSignature

        /// 拒绝理由（即诊断正文的载荷）；`nil` = 该位置允许。
        var rejectionReason: DiagnosticText? {
            switch self {
            case .freeFunction, .typeBodyMethod, .anonymousFunction:
                return nil
            case .mainEntry:
                return DiagnosticText.key("E2-025_r02")
            case .testBlock:
                return DiagnosticText.key("E2-025_r03")
            case .foreignBlock:
                return DiagnosticText.key("E2-025_r04")
            case .traitSignature:
                return DiagnosticText.key("E2-025_r05")
            }
        }
    }

    /// 参数元组：括号内逐项解析，并校验 `using` 形参必须排在所有位置参数与具名参数之后。
    /// `using` 形参由调用点按省略式补默认实例，排在中间会让省略式与位置映射失去前缀语义。
    private func parseParameterTuple(loc: SourceLocation, position: UsingParamPosition) throws -> [Parameter] {
        _ = try expect(.leftParen(loc))
        var params: [Parameter] = []
        var firstUsingLocation: SourceLocation? = nil
        while !check(.rightParen(loc)) {
            let paramLocation = currentLocation
            let param = try parseParameter(position: position)
            if param.isUsing {
                if firstUsingLocation == nil { firstUsingLocation = paramLocation }
            } else if let usingAt = firstUsingLocation {
                throw ParserError.usingParameterNotAllowed(
                    reason: DiagnosticText.key("E2-025_r01"), location: usingAt)
            }
            params.append(param)
            if case .comma(_) = currentToken {
                advance()
            } else {
                break
            }
        }
        _ = try expect(.rightParen(loc))
        return params
    }

    private func parseParameter(position: UsingParamPosition) throws -> Parameter {
        let loc = currentLocation

        // 取用参数 `using` 的参数位前缀：`using` 是关键字，只能出现在这里，标识符位与 `|` 修饰符位
        // 一律不接受。前缀只标记参数，不在此层解析实参来源；位置合法性由 `UsingParamPosition` 收窄。
        var isUsing = false
        if checkKeyword(.using) {
            if let reason = position.rejectionReason {
                throw ParserError.usingParameterNotAllowed(reason: reason, location: loc)
            }
            advance()
            isUsing = true
        }

        // 参数名：`_名` 整串就是名字，`_` 同时使它退出标签面，名字不改写。
        // 特征抽象签名的接收者按 `self` 原样作参数名，其余关键字须写反引号。
        let name = try parseParameterName()

        // 类型标注（可选）
        var typeAnnotation: TypeAnnotation? = nil
        if case .colon(_) = currentToken {
            advance()
            typeAnnotation = try parseTypeAnnotation()
        }

        // 默认值（可选）
        // 注意：参数默认值在参数元组中使用 = 表达式 形式
        // 但这里暂时不处理

        return Parameter(name: name, typeAnnotation: typeAnnotation, isUsing: isUsing)
    }

    // MARK: - 辅助

    /// 读一个名字位：只收标识符（含反引号转义）；关键字作名字须写反引号。
    /// 缺名时按调用方给的语境码报——同一处缺名在不同块头含义不同，故由调用点决定码。
    private func parseName(missing: ((SourceLocation) -> ParserError)? = nil) throws -> String {
        if case .identifier(let name, _) = currentToken {
            advance()
            return name
        }
        if let missing = missing {
            throw missing(currentLocation)
        }
        if isEOF() {
            throw ParserError.unexpectedEOF(location: currentLocation)
        }
        throw ParserError.expectedToken(token: "identifier", location: currentLocation)
    }

    /// 参数名：普通标识符外，特征抽象签名的接收者按 `self` 原样作参数名。
    private func parseParameterName() throws -> String {
        if case .keyword(.self, _) = currentToken {
            advance()
            return "self"
        }
        return try parseName()
    }

    /// 读修饰符位的名字：`|` 后可接函数修饰关键字（`self` / `own` / `func` / `unsafe` /
    /// `foreign` / `test`）；名字位走 `parseName`，关键字作名字须写反引号。
    private func parseIdentifier(missing: ((SourceLocation) -> ParserError)? = nil) throws -> String {
        switch currentToken {
        case .identifier(let name, _):
            advance()
            return name
        case .keyword(.self, _):
            advance()
            return "self"
        case .keyword(.own, _):
            advance()
            return "own"
        case .keyword(.func, _):
            advance()
            return "func"
        case .keyword(.unsafe, _):
            advance()
            return "unsafe"
        case .keyword(.foreign, _):
            advance()
            return "foreign"
        case .keyword(.test, _):
            advance()
            return "test"
        default:
            if let missing = missing {
                throw missing(currentLocation)
            }
            if isEOF() {
                throw ParserError.unexpectedEOF(location: currentLocation)
            }
            throw ParserError.expectedToken(token: "identifier", location: currentLocation)
        }
    }

    private func isTopLevelDeclStart() -> Bool {
        switch currentToken {
        case .leftParen(_), .leftBracket(_):
            return true
        case .keyword(.import, _), .keyword(.export, _):
            return true
        case .leftBrace(_):
            // 类型体内禁止函数声明后，行首 `{` 恒为顶级声明
            //（`{name::func}` 函数块或 `{name}` 对象块），不再需要方法缺省假定区分。
            return true
        case .lessThan(_):
            // 行首 `<` 起两条顶级形态：特征声明头 `<名>` 与特征实现块头 `<<名>>`。
            if case .lessThan(_) = peek(offset: 1) { return true }
            if case .identifier(_, _) = peek(offset: 1), case .greaterThan(_) = peek(offset: 2) {
                return true
            }
            return false
        case .identifier:
            // 裸函数声明：`name(params,) -> (ret,)`
            return isBareFunctionDeclStart()
        default:
            return false
        }
    }
}
