public class Lexer {
    private let source: String
    /// 可写：转义符与其后组合附加符号同属一个字素簇时，只吃掉簇里的首个标量，余下写回原位。
    private var chars: [Character]
    private let fileName: String
    private var position: Int
    private var line: Int
    private var column: Int
    private var indentTracker: IndentTracker
    /// 上一个已产出 token 是否为 `.`（dot）。
    /// 用于元组位置访问 `.index` 的词法消歧：`.` 后随数字时只读整数、不进浮点，
    /// 避免 `t.0.1` 中 `0.1` 被读成浮点字面量（`0.1` 本应拆为 `.0` `.1`）。
    private var prevTokenIsDot = false

    /// 行首判定：本行尚未产出 token 时为 true，此时行首 `<<` 拆成两个 `.lessThan`——正是 Parser
    /// `parseTopLevelDecl` 分派特征实现块所需的 token 对；行内 `<<` 仍按移位合并。每行开工置位、
    /// 产出 token 后清除；整行注释不发 token，故不影响判定。
    private var awaitingFirstTokenOfLine = true

    /// 括号栈：每项记开括号字符与是否「块携带」（开括号后同行紧跟 `func`，即 IIFE 与实参位函数字面量）。
    /// 布局抑制判据 = 栈顶为普通括号：行尾不发 newline、行首跳过缩进，括号深度即结构；栈顶块携带则布局照常。
    /// 边界：`< >` 不跟踪深度，前瞻仅限同行，反引号转义的 `func` 不算块携带，未闭合到 EOF 静默，不匹配 closer 一律 pop。
    private var bracketStack: [(char: Character, blockCarrying: Bool)] = []

    /// 词法旁路表：注释不进 token 流，只在跳过时登记，供打印器锚回原位。
    /// 顺序即出现顺序；一次 `tokenize()` 之内只增不改。
    public private(set) var comments: [CommentEntry] = []

    /// 字面量原拼写：AST 只存值，打印器要原文只能在这里取。
    public private(set) var spellings: [PrintHints.Spelling] = []

    /// 每行前导空格数：缩进块还原宽度的依据。只登记代码行。
    public private(set) var indents: [Int: Int] = [:]

    /// 每行正上方的空行数：打印器据此保留作者的分组空行。键是非空行行号。
    public private(set) var blankAbove: [Int: Int] = [:]

    /// 词法警告：扫描不中断。与 `comments` 同生命周期，一次 `tokenize()` 之内只增不改。
    /// 只承载「看见了但继续编译」的事实；是否阻断由调用方按严重度决定。
    public private(set) var warnings: [LexerWarning] = []

    /// 本次扫描的位置旁路。词法失败时只含失败点之前的部分。
    public var hints: PrintHints {
        PrintHints(
            spellings: spellings, indents: indents, blankAbove: blankAbove,
            step: PrintHints.quantizedStep(inferredStep))
    }

    /// 一级缩进的观测值：取最小的正缩进。跨行字面量的对齐列不算——它们只是排在同一列，不是块步长。
    private var inferredStep: Int {
        indents.values.filter { $0 > 0 }.min() ?? 4
    }

    /// 收集每行上方的空行数。键取非空行，注释行同样登记：注释段落之间的空行也要还原。
    private func collectBlankLines() {
        var counts: [Int: Int] = [:]
        var run = 0
        for (index, raw) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if raw.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
                run += 1
                continue
            }
            if run > 0 { counts[index + 1] = run }
            run = 0
        }
        blankAbove = counts
    }

    public init(source: String, fileName: String) {
        self.source = source
        self.chars = Array(source)
        self.fileName = fileName
        self.position = 0
        self.line = 1
        self.column = 1
        self.indentTracker = IndentTracker()
    }

    public func tokenize() throws -> [Token] {
        var tokens: [Token] = []

        // 起始 BOM 不属于任何词法类。规范不接受 BOM，且它不可见，落到解析期只会变成
        // 一句指向空白的语法错误，故在入口处按位置 1:1 直接拒绝。
        if let first = chars.first, first == "\u{FEFF}" {
            throw LexerError.invisibleCharacter(
                InvisibleScalars.label(0xFEFF),
                SourceLocation(line: 1, column: 1, fileName: fileName))
        }

        while !isAtEnd {
            if skipBlankOrCommentLine() {
                continue
            }

            if isAtEnd {
                break
            }

            // 栈顶为普通括号 → 布局抑制：前导空白仅消费、不触缩进栈（不发 INDENT/DEDENT）。
            // 缩进仍要登记：跨行字面量的元素落位靠它，不登记就只能退回四格。
            if suppressesLayout {
                let loc = currentLocation
                indents[loc.line] = countLeadingWhitespace()
            } else {
                let loc = currentLocation
                let indentCount = countLeadingWhitespace()
                indents[loc.line] = indentCount
                let indentTokens = try indentTracker.processLineStart(whitespaceCount: indentCount, location: loc)
                tokens.append(contentsOf: indentTokens)
            }

            awaitingFirstTokenOfLine = true
            while !isAtEnd && currentChar != "\n" {
                guard let char = currentChar else { break }

                if char == " " || char == "\t" {
                    _ = advance()
                    continue
                }

                if char == ";" || char == "#" {
                    // `;` 行注释 / `#` 文档注释（行首=文档注释，行中=退化行注释）；均持续到行尾
                    recordComment(column: column, ownLine: awaitingFirstTokenOfLine)
                    break
                }

                let token = try nextToken()
                awaitingFirstTokenOfLine = false
                prevTokenIsDot = isDotToken(token)
                tokens.append(token)
                updateBracketStack(with: token)
            }

            // 栈顶为普通括号 → 行尾不发 newline（换行在括号内等同空白）。
            // 在此时刻求值：若本行内括号已闭合，栈顶已变，newline 照常发射。
            if !isAtEnd && currentChar == "\n" {
                if !suppressesLayout {
                    let nlLoc = currentLocation
                    _ = advance()
                    tokens.append(.newline(nlLoc))
                } else {
                    _ = advance()
                }
            }
        }

        let loc = currentLocation
        tokens.append(contentsOf: indentTracker.finalize(location: loc))
        tokens.append(.eof(loc))
        collectBlankLines()
        return tokens
    }

    private var isAtEnd: Bool {
        return position >= chars.count
    }

    // 布局抑制判据——栈顶（最内层未闭合括号）存在且为普通括号（非块携带）。
    // 栈为空（不在任何括号内）或栈顶为块携带括号 → 布局照常。
    private var suppressesLayout: Bool {
        return bracketStack.last?.blockCarrying == false
    }

    // token 发射点维护括号栈（唯一汇聚处——字符串/插值/反引号内部括号
    // 不经此处，天然不参与深度跟踪）。
    // closer 一律 pop（不校验种类匹配：宽松、限制级联）。
    private func updateBracketStack(with token: Token) {
        switch token {
        case .leftParen:
            bracketStack.append((char: "(", blockCarrying: isBlockCarryingOpen()))
        case .leftBracket:
            bracketStack.append((char: "[", blockCarrying: isBlockCarryingOpen()))
        case .leftBrace:
            bracketStack.append((char: "{", blockCarrying: isBlockCarryingOpen()))
        case .rightParen, .rightBracket, .rightBrace:
            if !bracketStack.isEmpty {
                bracketStack.removeLast()
            }
        default:
            break
        }
    }

    // 判断刚发射的开括号是否「块携带」——其后同行（仅跳过空格/制表符，
    // 不跨行）紧跟关键字 `func`（边界：后随字符不得为 IDENT 续字符）。
    // `` `func` `` 反引号转义在此处表现为反引号字符 → 不满足 → 不算块携带。
    private func isBlockCarryingOpen() -> Bool {
        var idx = position
        while idx < chars.count, chars[idx] == " " || chars[idx] == "\t" {
            idx += 1
        }
        guard idx + 4 <= chars.count else { return false }
        guard chars[idx] == "f", chars[idx + 1] == "u", chars[idx + 2] == "n", chars[idx + 3] == "c" else {
            return false
        }
        let end = idx + 4
        if end < chars.count {
            let next = chars[end]
            if next.isLetter || next.isNumber || next == "_" {
                return false
            }
        }
        return true
    }

    private func isDotToken(_ token: Token) -> Bool {
        if case .dot = token { return true }
        return false
    }

    private var currentChar: Character? {
        guard position < chars.count else { return nil }
        return chars[position]
    }

    private var currentLocation: SourceLocation {
        return SourceLocation(line: line, column: column, fileName: fileName)
    }

    @discardableResult
    private func advance() -> Character? {
        guard position < chars.count else { return nil }
        let char = chars[position]
        position += 1
        if char == "\n" {
            line += 1
            column = 1
        } else {
            column += 1
        }
        return char
    }

    private func match(_ expected: Character) -> Bool {
        guard let char = currentChar, char == expected else { return false }
        _ = advance()
        return true
    }

    /// 不消费的前瞻：距当前位置 offset 个字符（越界为 nil）。
    private func peekAfter(offset: Int) -> Character? {
        let idx = position + offset
        return idx < chars.count ? chars[idx] : nil
    }

    private func peek(offset: Int = 0) -> Character? {
        let idx = position + offset
        guard idx < chars.count else { return nil }
        return chars[idx]
    }

    private func countLeadingWhitespace() -> Int {
        var count = 0
        while let char = currentChar, char == " " || char == "\t" {
            count += 1
            _ = advance()
        }
        return count
    }

    private func skipToEndOfLine() {
        while let char = currentChar, char != "\n" {
            _ = advance()
        }
    }

    /// 登记一条注释并消费到行尾。缩进不进 `text`：打印器按锚点位置重新缩进，原列号只作判别依据。
    private func recordComment(column: Int, ownLine: Bool) {
        let start = position
        skipToEndOfLine()
        recordBidiWarnings(in: start, until: position, role: .comment, firstColumn: column)
        var text = String(chars[start..<min(position, chars.count)])
        while let last = text.last, last == " " || last == "\t" {
            text.removeLast()
        }
        comments.append(CommentEntry(line: line, column: column, text: text, ownLine: ownLine))
    }

    private func skipBlankOrCommentLine() -> Bool {
        let savedPos = position
        let savedLine = line
        let savedCol = column

        while let char = currentChar, char == " " || char == "\t" {
            _ = advance()
        }

        if isAtEnd || currentChar == "\n" || currentChar == ";" || currentChar == "#" {
            if currentChar == ";" || currentChar == "#" {
                recordComment(column: column, ownLine: true)
            }
            skipToEndOfLine()
            if !isAtEnd && currentChar == "\n" {
                _ = advance()
            }
            return true
        }

        position = savedPos
        line = savedLine
        column = savedCol
        return false
    }

    /// 登记区间内的双向控制字符：一个字符一条，位置按起始列号推算。
    /// 注释不跨行，故列号可以直接累加；区间端点先夹紧，越界只可能是调用方算错。
    private func recordBidiWarnings(
        in start: Int, until end: Int, role: LexerWarning.TextRole, firstColumn: Int
    ) {
        let limit = min(end, chars.count)
        guard start < limit else { return }
        for index in start..<limit {
            for scalar in chars[index].unicodeScalars where InvisibleScalars.isBidiControl(scalar) {
                warnings.append(
                    .bidirectionalControl(
                        label: InvisibleScalars.label(scalar), role: role,
                        location: SourceLocation(
                            line: line, column: firstColumn + (index - start), fileName: fileName)))
            }
        }
    }

    /// 单个字符里的双向控制字符：注释与字符串都允许承载任意文字，故只提醒、不拒绝。
    /// 位置取字符自身，不取所在字面量的开头——多字节字符按字素簇计一列。
    private func recordBidiWarning(in char: Character, role: LexerWarning.TextRole) {
        for scalar in char.unicodeScalars where InvisibleScalars.isBidiControl(scalar) {
            warnings.append(
                .bidirectionalControl(
                    label: InvisibleScalars.label(scalar), role: role, location: currentLocation))
        }
    }

    private func nextToken() throws -> Token {
        guard let char = currentChar else {
            return .eof(currentLocation)
        }

        let loc = currentLocation

        switch char {
        case "\"":
            return try stringLiteral()
        case "0"..."9":
            return try numberLiteral()
        case "(":
            _ = advance()
            return .leftParen(loc)
        case ")":
            _ = advance()
            return .rightParen(loc)
        case "[":
            _ = advance()
            return .leftBracket(loc)
        case "]":
            _ = advance()
            return .rightBracket(loc)
        case "{":
            _ = advance()
            return .leftBrace(loc)
        case "}":
            _ = advance()
            return .rightBrace(loc)
        case ":":
            _ = advance()
            return .colon(loc)
        case ",":
            _ = advance()
            return .comma(loc)
        case "|":
            _ = advance()
            if match("|") { return .logicalOr(loc) }
            if match("=") { return .orAssign(loc) }
            return .pipe(loc)
        case ".":
            _ = advance()
            return .dot(loc)
        case "@":
            _ = advance()
            return .at(loc)
        case "`":
            // 反引号转义：`` `名称` `` 整体产出 IDENT token 并跳过关键字分类，使关键字可作标识符与构造标签。
            // 未闭合（行尾 / EOF）或空内容回退为单字符 IDENT，保持「词法器零错误」的契约。
            _ = advance()
            var escaped = ""
            var closed = false
            while let c = currentChar {
                if c == "`" {
                    _ = advance()
                    closed = true
                    break
                }
                if c == "\n" { break }
                // 反引号内的字符同样是标识符内容：零宽与双向控制字符不因转义而放行。
                if let forbidden = InvisibleScalars.firstForbidden(in: c) {
                    throw LexerError.invisibleCharacter(
                        InvisibleScalars.label(forbidden), currentLocation)
                }
                escaped.append(c)
                _ = advance()
            }
            if closed && !escaped.isEmpty {
                // 转义只跳过关键字分类，不豁免标识符规则。
                try rejectMixedScript(escaped, loc)
                return .identifier(escaped, loc)
            }
            return .identifier("`", loc)
        // `#` 已由行级注释拦截（文档注释 / 退化行注释），不再产出 token；
        // 若意外到达此处则落入 default → invalidCharacter；`.hash` token 定义仍在 Token.swift 里闲置。
        case "?":
            _ = advance()
            return .questionMark(loc)
        case "+", "-", "*", "/", "%", "!", "~", "&", "^", "<", ">", "=":
            return try operatorToken(char)
        case "_":
            return try underscoreToken()
        default:
            if char.isLetter {
                return try identifierOrKeyword()
            }
            // 宽松词法对不可见字符不适用：它没有可读拼写，推迟到解析期只会得到一句无关的语法错误。
            if let forbidden = InvisibleScalars.firstForbidden(in: char) {
                throw LexerError.invisibleCharacter(InvisibleScalars.label(forbidden), loc)
            }
            // 组合附加符号可以续写但不能起头：单独出现时给出专用错误，不退化成杂散标识符。
            if let mark = CombiningMarks.leading(char), CombiningMarks.isCombiningMark(mark) {
                throw LexerError.misplacedCombiningMark(InvisibleScalars.label(mark), loc)
            }
            // 宽松词法：宽松词法——未匹配任何词法类的字符产出单字符标识符，
            // 错误报告后移到解析/语义阶段（标识符落在不合适的位置被拒）。
            _ = advance()
            return .identifier(String(char), loc)
        }
    }

    private func operatorToken(_ head: Character) throws -> Token {
        let loc = currentLocation

        switch currentChar {
        case "+":
            _ = advance()
            if match("=") { return .plusAssign(loc) }
            if match("+") { return .increment(loc) }
            return .plus(loc)
        case "-":
            _ = advance()
            if match("=") { return .minusAssign(loc) }
            if match(">") { return .arrow(loc) }
            if match("-") { return .decrement(loc) }
            return .minus(loc)
        case "*":
            _ = advance()
            if match("=") { return .multiplyAssign(loc) }
            return .star(loc)
        case "/":
            _ = advance()
            if match("=") { return .divideAssign(loc) }
            return .slash(loc)
        case "%":
            _ = advance()
            if match("=") { return .moduloAssign(loc) }
            return .percent(loc)
        case "!":
            _ = advance()
            if match("=") { return .notEqual(loc) }
            return .logicalNot(loc)
        case "~":
            _ = advance()
            return .bitwiseNot(loc)
        case "&":
            _ = advance()
            if match("&") { return .logicalAnd(loc) }
            if match("=") { return .andAssign(loc) }
            return .bitwiseAnd(loc)
        case "^":
            _ = advance()
            if match("=") { return .xorAssign(loc) }
            return .bitwiseXor(loc)
        case "<":
            _ = advance()
            // 行首 `<<` 是特征实现块：只消费第一个 `<` 返回 `.lessThan`，第二个由下一轮正常路径产出，
            // 恰为 `parseTopLevelDecl` 分派期望的 lessThan 对；括号内续行的 `<<` 仍是移位。
            // 排除 `<<=`（行首 `<<=` 在合法语句中不可达），词法层最长匹配契约不变。
            if awaitingFirstTokenOfLine, !suppressesLayout, currentChar == "<", peekAfter(offset: 1) != "=" {
                return .lessThan(loc)
            }
            if match("<") {
                if match("=") { return .leftShiftAssign(loc) }
                return .leftShift(loc)
            }
            if match("=") { return .lessThanOrEqual(loc) }
            return .lessThan(loc)
        case ">":
            _ = advance()
            if match(">") {
                if match("=") { return .rightShiftAssign(loc) }
                return .rightShift(loc)
            }
            if match("=") { return .greaterThanOrEqual(loc) }
            return .greaterThan(loc)
        case "=":
            _ = advance()
            if match("=") { return .equal(loc) }
            if match(">") { return .doubleArrow(loc) }
            return .assign(loc)
        default:
            // 宽松词法：宽松词法兜底（防御分支，现有 12 字符均有 case）
            return .identifier(String(head), loc)
        }
    }

    private func underscoreToken() throws -> Token {
        let loc = currentLocation
        // 先消费开头的 `_`，再以其为前缀续读，避免把 `_密钥` 误读成 `__密钥`
        // （readIdentifier 的循环会把起始字符再扫一遍，导致前导下划线被重复）。
        _ = advance()
        let name = try readIdentifier(startingWith: "_")
        return try makeIdentifierOrKeyword(name, loc)
    }

    private func identifierOrKeyword() throws -> Token {
        let loc = currentLocation
        let name = try readIdentifier(startingWith: "")
        return try makeIdentifierOrKeyword(name, loc)
    }

    private func readIdentifier(startingWith prefix: String) throws -> String {
        // IDENT 续字符放宽：IDENT 续字符 = \p{L} ∪ numeric property ∪ `_`——按 isNumber 语义
        // （严格超集 \p{N}）对齐本实现；INT 字面量仍限 [0-9]。
        var name = prefix
        while let char = currentChar, char.isLetter || char.isNumber || char == "_" {
            // 变体选择符与零宽字符能与基字合成同一个字素簇，只看簇属性会漏掉，故逐标量查。
            if let forbidden = InvisibleScalars.firstForbidden(in: char) {
                throw LexerError.invisibleCharacter(
                    InvisibleScalars.label(forbidden), currentLocation)
            }
            name.append(char)
            _ = advance()
        }
        return name
    }

    private func makeIdentifierOrKeyword(_ name: String, _ loc: SourceLocation) throws -> Token {
        if let keyword = Keyword(rawValue: name) {
            return .keyword(keyword, loc)
        }
        if name == "true" {
            return .boolLiteral(true, loc)
        }
        if name == "false" {
            return .boolLiteral(false, loc)
        }
        try rejectMixedScript(name, loc)
        return .identifier(name, loc)
    }

    /// 混写判定只对标识符做：关键字与字面量都是纯 ASCII，不参与。
    private func rejectMixedScript(_ name: String, _ loc: SourceLocation) throws {
        if IdentifierScripts.isMixed(name) {
            throw LexerError.mixedScriptIdentifier(name, loc)
        }
    }

    private func numberLiteral() throws -> Token {
        let loc = currentLocation
        let start = position

        // 进制前缀：0x / 0b / 0o
        if let first = currentChar, first == "0", let second = peek(offset: 1) {
            switch second {
            case "x", "X":
                // 宽松词法：前缀后无有效数字 → 只消费 '0' 产出 int 0，余下按标识符走
                // （注意检查的是「前缀字母 + 后随数字」，x 本身不是 hex 字符）
                _ = advance()
                if let d3 = currentChar, d3 == "x" || d3 == "X",
                    let d4 = peek(offset: 1), "0123456789abcdefABCDEF".contains(d4)
                {
                    _ = advance()
                    let rest = readRadixDigits("0123456789abcdefABCDEF")
                    if let value = Int(rest, radix: 16) {
                        return spelled(.integerLiteral(value, loc), from: start, at: loc)
                    }
                }
                return spelled(.integerLiteral(0, loc), from: start, at: loc)
            case "b":
                _ = advance()
                if let d3 = currentChar, d3 == "b", let d4 = peek(offset: 1), "01".contains(d4) {
                    _ = advance()
                    let rest = readRadixDigits("01")
                    if let value = Int(rest, radix: 2) {
                        return spelled(.integerLiteral(value, loc), from: start, at: loc)
                    }
                }
                return spelled(.integerLiteral(0, loc), from: start, at: loc)
            case "o":
                _ = advance()
                if let d3 = currentChar, d3 == "o", let d4 = peek(offset: 1), "01234567".contains(d4) {
                    _ = advance()
                    let rest = readRadixDigits("01234567")
                    if let value = Int(rest, radix: 8) {
                        return spelled(.integerLiteral(value, loc), from: start, at: loc)
                    }
                }
                return spelled(.integerLiteral(0, loc), from: start, at: loc)
            default:
                break
            }
        }

        var digits = ""
        while let char = currentChar, char.isNumber {
            digits.append(char)
            _ = advance()
        }

        var isFloat = false
        // `.` 后随数字 = 元组位置访问 `.index`（如 `t.0.1` 拆为 `.0` `.1`），
        // 数字只读整数部分、不进入浮点；其余位置（前 token 非 `.`）照常支持 `3.14` 浮点。
        if !prevTokenIsDot, let char = currentChar, char == ".", let next = peek(offset: 1), next.isNumber {
            isFloat = true
            digits.append(char)
            _ = advance()
            while let c = currentChar, c.isNumber {
                digits.append(c)
                _ = advance()
            }
        }

        // 科学计数法：e/E[+-]?digits——宽松词法：仅当指数位确有数字才消费，
        // 否则 e 留给标识符通道（如 `1e` → int 1 + identifier e）
        if let char = currentChar, char == "e" || char == "E" {
            var offset = 1
            var hasExpDigit = false
            if let sign = peek(offset: offset), sign == "+" || sign == "-" {
                offset += 1
            }
            if let d = peek(offset: offset), d.isNumber {
                hasExpDigit = true
            }
            if hasExpDigit {
                isFloat = true
                digits.append(char)
                _ = advance()
                if let sign = currentChar, sign == "+" || sign == "-" {
                    digits.append(sign)
                    _ = advance()
                }
                while let c = currentChar, c.isNumber {
                    digits.append(c)
                    _ = advance()
                }
            }
        }

        if isFloat {
            if let value = Double(digits) {
                return spelled(.floatLiteral(value, loc), from: start, at: loc)
            }
            throw LexerError.invalidCharacter("Invalid float literal: \(digits)", loc)
        }

        if let value = Int(digits) {
            return spelled(.integerLiteral(value, loc), from: start, at: loc)
        }
        throw LexerError.invalidCharacter("Invalid integer literal: \(digits)", loc)
    }

    /// 交出记号的同时登记原文。原文取扫描前后的字符区间，故前缀大小写与指数写法原样保留。
    private func spelled(_ token: Token, from start: Int, at loc: SourceLocation) -> Token {
        guard start < position else { return token }
        spellings.append(
            PrintHints.Spelling(line: loc.line, column: loc.column, text: String(chars[start..<position])))
        return token
    }

    private func readRadixDigits(_ allowed: String) -> String {
        var s = ""
        while let char = currentChar, allowed.contains(String(char)) {
            s.append(char)
            _ = advance()
        }
        return s
    }

    private func stringLiteral() throws -> Token {
        let loc = currentLocation
        _ = advance()

        var segments: [StringSegment] = []
        var literal = ""
        // `\0` = 内容终止符：命中后不再追加内容、不再产出插值段；
        // 但 `\(` 仍要扫过去 —— 边界靠扫描推进， 行不通  不能跳。
        var truncated = false

        func flushLiteral() {
            if !literal.isEmpty {
                segments.append(.literal(literal))
                literal = ""
            }
        }

        while let char = currentChar, char != "\"" {
            if char == "\n" {
                // 宽松词法：宽松词法——字符串在行尾隐式终止（换行不消费，
                // 版面处理照常），不再抛 unterminatedString
                break
            }
            if char == "\\" {
                _ = advance()
                guard let cluster = currentChar else {
                    throw LexerError.unterminatedString(loc)
                }
                // 转义只认簇的首个标量：`\t` 后紧跟组合附加符号时两者会粘成一个字素簇，
                // 整簇比对认不出转义字母，反斜杠会被原样写进值里。
                let scalars = cluster.unicodeScalars
                let esc = Character(String(scalars.first!))
                if esc == "(" {
                    let exprSource = try scanInterpolationExpression()
                    if !truncated {
                        flushLiteral()
                        segments.append(.expression(exprSource))
                    }
                } else {
                    if scalars.count > 1 {
                        chars.replaceSubrange(
                            position...position, with: Array(String(scalars.dropFirst())))
                    } else {
                        _ = advance()
                    }
                    if esc == "0" {
                        flushLiteral()
                        truncated = true
                    } else if !truncated {
                        switch esc {
                        case "n": literal.append("\n")
                        case "t": literal.append("\t")
                        case "r": literal.append("\r")
                        case "\\": literal.append("\\")
                        case "\"": literal.append("\"")
                        default:
                            // 宽松词法：非法转义原样保留（反斜杠 + 字符），不报错
                            literal.append("\\")
                            literal.append(esc)
                        }
                    }
                }
            } else {
                recordBidiWarning(in: char, role: .string)
                if !truncated {
                    literal.append(char)
                }
                _ = advance()
            }
        }

        if currentChar == "\"" {
            _ = advance()
        }

        flushLiteral()

        // 无插值段时仍发 .stringLiteral，保持向后兼容（不破坏现有测试）
        //  注意  段表退化（`\0` 截断后只剩一个字面段）也走这条 —— 与自举侧同一约定。
        if segments.count == 1, case .literal(let s) = segments[0] {
            return .stringLiteral(s, loc)
        }
        return .interpolatedString(segments: segments, loc)
    }

    /// 扫描 `\(` 之后的插值表达式源码，直到匹配的 `)` 结束。
    /// 表达式内可含嵌套 `()[]{}` 与字符串字面量；MVP 不支持插值内再嵌套 `\(`。
    private func scanInterpolationExpression() throws -> String {
        // 进入时 currentChar 为 '('（即 '\' 之后的 '('）
        _ = advance()
        var depth = 1
        var text = ""
        while let char = currentChar {
            if char == "\"" {
                text.append(char)
                _ = advance()
                while let c = currentChar, c != "\"" {
                    if c == "\\" {
                        text.append(c)
                        _ = advance()
                        if let n = currentChar {
                            recordBidiWarning(in: n, role: .string)
                            text.append(n)
                            _ = advance()
                        } else {
                            throw LexerError.unterminatedString(currentLocation)
                        }
                    } else {
                        recordBidiWarning(in: c, role: .string)
                        text.append(c)
                        _ = advance()
                    }
                }
                if currentChar == "\"" {
                    text.append("\"")
                    _ = advance()
                }
                continue
            }
            if char == "(" {
                depth += 1
                text.append(char)
                _ = advance()
                continue
            }
            if char == ")" {
                depth -= 1
                if depth == 0 {
                    _ = advance()
                    return text
                }
                text.append(char)
                _ = advance()
                continue
            }
            if char == "[" || char == "{" || char == "]" || char == "}" {
                text.append(char)
                _ = advance()
                continue
            }
            if char == "\n" {
                throw LexerError.unterminatedString(currentLocation)
            }
            text.append(char)
            _ = advance()
        }
        throw LexerError.unterminatedString(currentLocation)
    }
}
