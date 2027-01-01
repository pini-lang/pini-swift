import Foundation

/// 源码打印器：AST → 源码。`fmt` 与展开出口共用这一条映射：只从 AST 重建，原文本只经 `PrintHints` 取旁路。
/// 版面三条：缩进落 2 / 4 / 8 三档；块内空行至多一行、块间按原文行数；行内空白归一。
/// 不看列宽、不折行、不做列对齐；仅超过五个参数的函数签名逐项换行。
public enum Printer {

    /// 打印整模块。结论以「重新解析得到同一棵树」验收，不以观感验收。
    public static func print(module: Module) -> String {
        print(module: module, comments: [])
    }

    /// 带注释表打印。`comments` 为空即无源文本模式（`pini expand` 走这条）。
    public static func print(module: Module, comments: CommentTable) -> String {
        print(module: module, comments: comments, hints: .empty)
    }

    /// 带位置旁路打印：字面量原文与行前导空格从 `hints` 取。空表等同于无源模式。
    public static func print(module: Module, comments: CommentTable, hints: PrintHints) -> String {
        var writer = SourceWriter(fileName: module.location.fileName, hints: hints)
        writer.write(module: module)
        return writer.finish(comments: comments)
    }

    /// 名字输出：关键字（含真假字面量）作标识符时按反引号转义，其余原样。
    static func name(_ name: String) -> String {
        if name.isEmpty { return name }
        if Keyword(rawValue: name) != nil || name == "true" || name == "false" {
            return "`\(name)`"
        }
        return name
    }

    /// 参数名输出：特征抽象签名的接收者 `self` 保持裸写，其余按名字规则转义。
    static func parameterName(_ name: String) -> String {
        if name == "self" { return name }
        return Printer.name(name)
    }

    /// 类型名输出：`self` / `own` 是关键字类型拼写，其余按名字规则转义。
    static func typeName(_ name: String) -> String {
        if name == "self" || name == "own" { return name }
        return Printer.name(name)
    }

    /// 中缀运算符的写出形态。与解析共用一张表，避免只在一侧认得的记号。
    static func spelling(_ op: BinaryOperator) -> String {
        switch op {
        case .plus: return "+"
        case .minus: return "-"
        case .multiply: return "*"
        case .divide: return "/"
        case .modulo: return "%"
        case .equal: return "=="
        case .notEqual: return "!="
        case .lessThan: return "<"
        case .greaterThan: return ">"
        case .lessThanOrEqual: return "<="
        case .greaterThanOrEqual: return ">="
        case .bitwiseAnd: return "&"
        case .bitwiseOr: return "|"
        case .bitwiseXor: return "^"
        case .leftShift: return "<<"
        case .rightShift: return ">>"
        case .assign: return "="
        case .plusAssign: return "+="
        case .minusAssign: return "-="
        case .multiplyAssign: return "*="
        case .divideAssign: return "/="
        case .moduloAssign: return "%="
        case .andAssign: return "&="
        case .orAssign: return "|="
        case .xorAssign: return "^="
        case .leftShiftAssign: return "<<="
        case .rightShiftAssign: return ">>="
        case .and: return "&&"
        case .or: return "||"
        }
    }

    /// 一元运算符：`postfix` 为真时写在操作数右侧。
    static func spelling(_ op: UnaryOperator) -> (text: String, postfix: Bool) {
        switch op {
        case .minus: return ("-", false)
        case .plus: return ("+", false)
        case .logicalNot, .not: return ("!", false)
        case .bitwiseNot: return ("~", false)
        case .increment: return ("++", false)
        case .decrement: return ("--", false)
        case .forceUnwrap: return ("!", true)
        }
    }

    /// 二元优先级：数字越大结合越紧。同层右操作数须加括号，左操作数不必（左结合）。
    static func precedence(_ op: BinaryOperator) -> Int {
        switch op {
        case .or: return 1
        case .and: return 2
        case .equal, .notEqual: return 3
        case .lessThan, .greaterThan, .lessThanOrEqual, .greaterThanOrEqual: return 4
        case .bitwiseAnd, .bitwiseOr, .bitwiseXor, .leftShift, .rightShift: return 5
        case .plus, .minus: return 6
        case .multiply, .divide, .modulo: return 7
        default: return 0
        }
    }

    /// 求值上下文里不能再接后缀 / 会被更大范围吃掉的节点：作成员、调用、下标基座时加括号。
    /// 转换不算原子：语言面要求它落在行尾或括号内，作基座时同样要套一层。
    static func isAtomic(_ expr: Expression) -> Bool {
        switch expr {
        case .binary, .unary, .join, .tryExpression, .unsafe, .addressOf, .cast:
            return false
        default:
            return true
        }
    }
}

// MARK: - 写入器

extension Printer {

    /// 缩进的两套坐标：`column` 是输出列，`source` 是父块首行的源宽度。
    /// `step` 恒为文件级步长，合成块与跨行字面量都沿用它，同一文件不会有两种步长。
    struct Indent: Equatable {
        var column: Int
        var source: Int
        var step: Int = 4
        static let zero = Indent(column: 0, source: 0)
    }

    /// 行缓冲 + 缩进坐标。所有输出都经 `line` 一处落行，缩进才不会分叉。
    /// 每行登记生成它的节点位置：注释锚回靠这份对照，不靠重新解析原文本。
    struct SourceWriter {
        /// 一条物理输出行。`anchor` 是写出该行的节点位置；续行与合成行（空行、`pass`、收尾括号）为 nil。
        struct Line: Equatable {
            var text: String
            var column: Int
            var anchor: SourceLocation?
        }

        private(set) var lines: [Line] = []
        var indent: Indent = .zero
        private var savedIndents: [Indent] = []
        let fileName: String
        /// 位置旁路：字面量原文、行前导空格、行上空行数与文件步长，供写出分支按锚点取用。
        let hints: PrintHints
        /// 当前锚点。写语句 / 声明 / 块头之前设置，`line` 据此登记；续行不继承。
        var anchor: SourceLocation?

        init(fileName: String, hints: PrintHints = .empty) {
            self.fileName = fileName
            self.hints = hints
            self.indent = Indent(column: 0, source: 0, step: hints.step)
        }

        /// 全部行按换行拼接。内联函数字面量与 try 处理器要把自己的行塞回调用方的字符串。
        var text: String { lines.map(\.text).joined(separator: "\n") }

        /// `text` 内的换行就地拆成多行：首行带锚点，续行只保留已含缩进的原文。
        mutating func line(_ text: String) {
            let head = String(repeating: " ", count: indent.column) + text
            var isFirst = true
            for physical in head.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append(Line(text: String(physical), column: indent.column, anchor: isFirst ? anchor : nil))
                isFirst = false
            }
        }

        mutating func blank() {
            if lines.last?.text != "" { lines.append(Line(text: "", column: 0, anchor: nil)) }
        }

        /// 连写 n 行空行，不折叠：块间段距要按原文行数还原，去重只对单行 `blank()` 成立。
        mutating func blankLines(_ n: Int) {
            for _ in 0..<max(0, n) { lines.append(Line(text: "", column: 0, anchor: nil)) }
        }

        /// 进入缩进块：增量恒取文件级步长。逐块按源宽度差分会让归一过块头的文件算出两倍步长，
        /// 例如四格文件的实现块头归一成顶格后，体就变成八格。`source` 只留给跨行字面量算相对列。
        mutating func enterBlock(sourceLine: Int?) {
            savedIndents.append(indent)
            let step = hints.step
            let childSource = sourceLine.flatMap { hints.indents[$0] }
            indent = Indent(
                column: indent.column + step, source: childSource ?? indent.source + step, step: step)
        }

        mutating func exitBlock() {
            indent = savedIndents.removeLast()
        }

        /// 块头名：文件名去目录、去 `.pini`。import / export 块头由它派生。
        var baseName: String {
            let name = (fileName as NSString).lastPathComponent
            return name.hasSuffix(".pini") ? String(name.dropLast(5)) : name
        }

        /// 收尾：先按锚点插回注释，再去掉尾部空行。注释段落上方的空行由旁路还原。
        mutating func finish(comments: CommentTable) -> String {
            let out = CommentAnchoring.apply(lines: lines, comments: comments, hints: hints)
            var trimmed = out
            while trimmed.last?.text == "" { trimmed.removeLast() }
            guard !trimmed.isEmpty else { return "" }
            return trimmed.map(\.text).joined(separator: "\n") + "\n"
        }
    }
}

// MARK: - 模块与声明

extension Printer.SourceWriter {

    mutating func write(module: Module) {
        if !module.imports.isEmpty {
            write(imports: module.imports, blockLocation: module.importBlockLocation)
            blank()
        }
        if !module.exports.isEmpty {
            for export in module.exports {
                write(export: export)
                blank()
            }
        }
        for (index, decl) in module.declarations.enumerated() {
            if index > 0 { blankLines(max(1, hints.blanks(at: decl.location.line))) }
            write(decl: decl)
        }
    }

    /// 导入块：块头锚在块头自身位置，块内注释留在源序；缺块头位置退回首条目。
    mutating func write(imports: [ImportDecl], blockLocation: SourceLocation? = nil) {
        anchor = blockLocation ?? imports.first?.location
        line("[\(Printer.name(baseName))::import]")
        for item in imports {
            anchor = item.location
            line("\(Printer.name(item.alias)) = \(Printer.quote(item.packagePath))")
        }
    }

    mutating func write(export: ExportDecl) {
        anchor = export.location
        line("[\(Printer.name(export.name))::export]")
        for entry in export.entries {
            anchor = entry.location
            switch entry.target {
            case .pini: line("\(Printer.name(entry.name)) = \(Printer.name(entry.symbol))")
            case .c: line("\(Printer.name(entry.name))::c = \(Printer.name(entry.symbol))")
            }
        }
    }

    mutating func write(decl: TopLevelDecl) {
        anchor = decl.location
        switch decl {
        case .structDecl(let node):
            let name = "\(Printer.name(node.name))\(Printer.genericParams(node.genericParams))"
            line(node.generalForm ? "[\(name)::struct]" : "(\(name))")
            write(structBody: node)
        case .objectDecl(let node):
            let name = "\(Printer.name(node.name))\(Printer.genericParams(node.genericParams))"
            line(node.generalForm ? "[\(name)::object]" : "{\(name)}")
            write(fields: node.fields)
            write(traits: node.traits)
            for method in node.methods { write(funcDecl: method) }
        case .givenDecl(let node):
            line("[\(Printer.name(node.name))\(Printer.genericParams(node.genericParams))::given]")
            write(fields: node.fields)
            write(traits: node.traits)
            for method in node.methods { write(funcDecl: method) }
        case .enumDecl(let node):
            let name = "\(Printer.name(node.name))\(Printer.genericParams(node.genericParams))"
            line(node.generalForm ? "[\(name)::enum]" : "[\(name)]")
            for item in node.cases {
                anchor = item.location
                line(Printer.enumCase(item, indent: indent, fileName: fileName, hints: hints))
            }
            write(traits: node.traits)
            for method in node.methods { write(funcDecl: method) }
        case .traitDecl(let node):
            let name = "\(Printer.name(node.name))\(Printer.genericParams(node.genericParams))"
            line(node.generalForm ? "[\(name)::trait]" : "<\(name)>")
            for signature in node.signatures { write(funcDecl: signature) }
        case .implDecl(let node):
            line(Printer.implHeader(node))
            for method in node.methods { write(funcDecl: method) }
        case .foreignDecl(let node):
            line("[\(Printer.name(node.name))::foreign]")
            for symbol in node.symbols {
                anchor = symbol.location
                line(Printer.foreignSymbol(symbol))
            }
        case .funcDecl(let node):
            write(funcDecl: node)
        case .varDecl(let statement), .statement(let statement):
            write(statement: statement)
        case .importDecl(let item):
            write(imports: [item])
        case .exportDecl(let node):
            write(export: node)
        }
    }

    /// 结构体体：内嵌父类型先出，随后字段与 `实现:`。父类型同时占一条字段，故跳过那一条。
    mutating func write(structBody node: StructDecl) {
        if let composed = node.composedType { line(Printer.name(composed)) }
        var fields = node.fields
        if let composed = node.composedType, let first = fields.first,
            first.name == composed, first.initializer == nil
        {
            fields.removeFirst()
        }
        write(fields: fields)
        write(traits: node.traits)
        for method in node.methods { write(funcDecl: method) }
    }

    mutating func write(fields: [FieldDecl]) {
        for (index, field) in fields.enumerated() {
            if index > 0, hints.blanks(at: field.location.line) > 0 { blank() }
            anchor = field.location
            var text = "\(Printer.name(field.name)): \(Printer.type(field.typeAnnotation))"
            if let initializer = field.initializer {
                text += " = \(Printer.expr(initializer, indent: indent, fileName: fileName, hints: hints))"
            }
            line(text)
        }
    }

    mutating func write(traits: [String]) {
        for trait in traits { line("实现: \(Printer.name(trait))") }
    }

    mutating func write(funcDecl node: FuncDecl) {
        anchor = node.location
        let signature = Printer.funcSignature(node, indent: indent)
        guard let body = node.body else {
            line(signature)
            return
        }
        line(signature + ":")
        write(nested: body)
    }

    mutating func write(statements list: [Statement]) {
        for (index, statement) in list.enumerated() {
            if index > 0, hints.blanks(at: statement.location.line) > 0 { blank() }
            write(statement: statement)
        }
    }
}

// MARK: - 语句

extension Printer.SourceWriter {

    mutating func write(statement: Statement) {
        anchor = statement.location
        switch statement {
        case .varDecl(let name, let type, let initializer, let isMutable, _):
            var text = "\(isMutable ? "var" : "let") \(Printer.name(name))"
            if let type { text += ": \(Printer.type(type))" }
            if let initializer { text += " = \(Printer.expr(initializer, indent: indent, fileName: fileName, hints: hints))" }
            line(text)

        case .varDestructure(let names, let type, let initializer, let isMutable, _):
            let parts = names.map { Printer.name($0) }.joined(separator: ", ")
            var text = "\(isMutable ? "var" : "let") (\(parts),)"
            if let type { text += ": \(Printer.type(type))" }
            if let initializer { text += " = \(Printer.expr(initializer, indent: indent, fileName: fileName, hints: hints))" }
            line(text)

        case .assign(let target, let value, _):
            let right = Printer.expr(value, indent: indent, fileName: fileName, hints: hints)
            line("\(Printer.assignTarget(target, indent: indent, fileName: fileName, hints: hints)) = \(right)")

        case .returnStatement(let value, _):
            if let value {
                line("return \(Printer.expr(value, indent: indent, fileName: fileName, hints: hints))")
            } else {
                line("return")
            }

        case .breakStatement(let label, _):
            line(label.map { "break \(Printer.name($0))" } ?? "break")

        case .continueStatement(let label, _):
            line(label.map { "continue \(Printer.name($0))" } ?? "continue")

        case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, let label, _):
            let head = Printer.labelPrefix(label) + "if " + Printer.expr(condition, indent: indent, fileName: fileName, hints: hints)
            write(branchHead: head, body: thenBlock)
            for branch in elifs {
                anchor = branch.block.location
                let elifHead = "elif " + Printer.expr(branch.condition, indent: indent, fileName: fileName, hints: hints)
                write(branchHead: elifHead, body: branch.block)
            }
            if let elseBlock {
                anchor = elseBlock.location
                line("else:")
                write(nested: elseBlock)
            }

        case .whileStatement(let condition, let body, let step, let label, _):
            let head = Printer.labelPrefix(label) + "while " + Printer.expr(condition, indent: indent, fileName: fileName, hints: hints)
            line(head + ":")
            write(nested: body)
            write(step: step)

        case .forStatement(let pattern, let iterable, let body, let step, let label, _):
            let patternText = pattern.map { Printer.name($0) }.joined(separator: ", ")
            let head = Printer.labelPrefix(label) + "for (" + patternText + ",) in "
                + Printer.expr(iterable, indent: indent, fileName: fileName, hints: hints)
            line(head + ":")
            write(nested: body)
            write(step: step)

        case .unrollStatement(let pattern, let table, let body, _):
            line(
                "unroll (" + pattern.map { Printer.name($0) }.joined(separator: ", ") + ",) in "
                    + Printer.expr(table, indent: indent, fileName: fileName, hints: hints) + ":")
            write(nested: body)

        case .matchStatement(let value, let cases, _):
            line("match \(Printer.expr(value, indent: indent, fileName: fileName, hints: hints)):")
            enterBlock(sourceLine: cases.first?.location.line)
            for matchCase in cases {
                anchor = matchCase.location
                line(Printer.matchCaseHead(matchCase, hints: hints))
                enterBlock(sourceLine: matchCase.block.statements.first?.location.line)
                write(statements: matchCase.block.statements)
                exitBlock()
            }
            exitBlock()

        case .scopedBlock(_, let body, _):
            // 唯一来源是 `defer:` 的块形体，由 defer 分支拦下；走到这里只可能是手上构的树。
            write(statements: body.statements)

        case .detachStatement(let expression, _):
            line("detach \(Printer.expr(expression, indent: indent, fileName: fileName, hints: hints))")

        case .expressionStmt(let expression, _):
            line(Printer.expr(expression, indent: indent, fileName: fileName, hints: hints))

        case .deferStatement(let inner, _):
            if case .scopedBlock(_, let body, _) = inner {
                line("defer:")
                write(nested: body)
            } else {
                line("defer " + (Printer.inlineStatement(inner, indent: indent, fileName: fileName, hints: hints) ?? ""))
            }

        case .passStatement:
            line("pass")

        case .captureStatement(let name, _):
            line("capture \(Printer.name(name))")
        }
    }

    /// 分支体：能写成一行就与块头同行，否则换行下潜。判据只在 `inlineBranch` 一处。
    mutating func write(branchHead head: String, body: Block) {
        if let inline = inlineBranch(body) {
            line(head + ": " + inline)
        } else {
            line(head + ":")
            write(nested: body)
        }
    }

    /// 单行体判据：恰一条表达式语句，且与块头同源行。块的 `location` 就是块头冒号的位置，
    /// 故两种写法都拿它当基准。解析器的单行分支只调 `parseExpression`，声明与 `return`
    /// 写在同一行读不回来，所以只认表达式语句。
    private func inlineBranch(_ block: Block) -> String? {
        guard block.statements.count == 1,
            case .expressionStmt(let expression, let location) = block.statements[0],
            location.line == block.location.line
        else { return nil }
        return Printer.expr(expression, indent: indent, fileName: fileName, hints: hints)
    }

    /// 缩进块：按本块首行宽度下潜，再逐句写。空块写 `pass`，否则重新解析时该块无体可依。
    /// 合成 `pass` 没有源位置，锚点置空：它不该被当成注释的落点。
    mutating func write(nested block: Block) {
        enterBlock(sourceLine: block.statements.first?.location.line)
        if block.statements.isEmpty {
            anchor = nil
            line("pass")
        } else {
            write(statements: block.statements)
        }
        exitBlock()
    }

    mutating func write(step block: Block?) {
        guard let block else { return }
        anchor = block.location
        line("step:")
        write(nested: block)
    }
}

// MARK: - 表达式

extension Printer {

    /// 行内表达式文本。函数字面量的多语句体自带换行与缩进，故这里要带 `depth`。
    static func expr(_ node: Expression, indent: Indent, fileName: String, hints: PrintHints) -> String {
        switch node {
        case .identifier(let name, _):
            return Printer.name(name)
        case .integerLiteral(let value, let location):
            return hints.spelling(at: location) ?? "\(value)"
        case .floatLiteral(let value, let location):
            return hints.spelling(at: location) ?? float(value)
        case .stringLiteral(let value, _):
            return quote(value)
        case .stringInterpolation(let segments, _):
            return interpolated(segments, indent: indent, fileName: fileName, hints: hints)
        case .boolLiteral(let value, _):
            return value ? "true" : "false"
        case .selfKeyword:
            return "self"
        case .selfTypeKeyword:
            return "own"
        case .dotCaseRef(let name, _):
            return "." + Printer.name(name)
        case .binary(let left, let op, let right, _):
            return binaryText(left: left, op: op, right: right, tail: true, indent: indent, fileName: fileName, hints: hints)
        case .unary(let op, let operand, _):
            return unaryText(op: op, operand: operand, indent: indent, fileName: fileName, hints: hints)
        case .call(let callee, let arguments, _):
            return wrapper(
                atom(callee, indent: indent, fileName: fileName, hints: hints) + "(",
                callArguments(arguments, indent: indent, fileName: fileName, hints: hints), ")", column: indent.column)
        case .member(let object, let name, _):
            return atom(object, indent: indent, fileName: fileName, hints: hints) + "." + Printer.name(name)
        case .tupleIndex(let object, let index, _):
            return atom(object, indent: indent, fileName: fileName, hints: hints) + ".\(index)"
        case .subscript(let target, let index, _):
            return wrapper(
                atom(target, indent: indent, fileName: fileName, hints: hints) + "[",
                expr(index, indent: indent, fileName: fileName, hints: hints), "]", column: indent.column)
        case .tuple(let labels, let elements, let location):
            return tupleText(
                labels: labels, elements: elements, literal: location,
                indent: indent, fileName: fileName, hints: hints)
        case .arrayLiteral(let elements, let location):
            let inner = lineBreakIndent(
                elements.map(\.location), literal: location, indent: indent, hints: hints)
            return collectionLiteral(
                head: "[", tail: "]",
                texts: elements.map { expr($0, indent: inner ?? indent, fileName: fileName, hints: hints) },
                inner: inner, column: indent.column, trailing: false)
        case .dictionaryLiteral(let entries, let location):
            let inner = lineBreakIndent(
                entries.map(\.key.location), literal: location, indent: indent, hints: hints)
            return collectionLiteral(
                head: "{", tail: "}",
                texts: entries.map {
                    dictionaryEntry($0, indent: inner ?? indent, fileName: fileName, hints: hints)
                },
                inner: inner, column: indent.column, trailing: false)
        case .setLiteral(let elements, let location):
            let inner = lineBreakIndent(
                elements.map(\.location), literal: location, indent: indent, hints: hints)
            return collectionLiteral(
                head: "{", tail: "}",
                texts: elements.map { expr($0, indent: inner ?? indent, fileName: fileName, hints: hints) },
                inner: inner, column: indent.column, trailing: false)
        case .funcLiteral(let decl, _):
            return funcLiteral(decl, indent: indent, fileName: fileName, hints: hints)
        case .genericConstruct(let typeName, let typeArgs, let arguments, _):
            let types = typeArgs.map { type($0) }.joined(separator: ", ")
            let head = Printer.typeName(typeName) + "<" + types + ">("
            return wrapper(
                head,
                callArguments(arguments, indent: indent, fileName: fileName, hints: hints), ")", column: indent.column)
        case .atBuiltin(let name, let arguments, _):
            return wrapper(
                "@" + Printer.name(name) + "(",
                callArguments(arguments, indent: indent, fileName: fileName, hints: hints), ")", column: indent.column)
        case .join(let operand, _, let form):
            return "\(form.keyword) " + atom(operand, indent: indent, fileName: fileName, hints: hints)
        case .tryExpression(let operand, let errorVar, let handler, _):
            return tryText(operand: operand, errorVar: errorVar, handler: handler, indent: indent, fileName: fileName, hints: hints)
        case .unsafe(let operand, _):
            return "unsafe " + atom(operand, indent: indent, fileName: fileName, hints: hints)
        case .weakRef(let operand, _):
            return "weak " + atom(operand, indent: indent, fileName: fileName, hints: hints)
        case .addressOf(let operand, _):
            return "&" + atom(operand, indent: indent, fileName: fileName, hints: hints)
        case .cast(let operand, let target, _):
            return atom(operand, indent: indent, fileName: fileName, hints: hints)
                + " as " + type(target)
        }
    }

    /// 基座位：不是原子节点就套括号，避免后缀落到子树里层去。
    static func atom(_ node: Expression, indent: Indent, fileName: String, hints: PrintHints) -> String {
        isAtomic(node) ? expr(node, indent: indent, fileName: fileName, hints: hints) : "(" + expr(node, indent: indent, fileName: fileName, hints: hints) + ")"
    }

    /// 拼包围结构：体内出现换行时，收尾符号另起一行并回到语句缩进。
    /// 不然多语句函数字面量作实参时，`)` 会黏在最后一条语句尾巴上。
    static func wrapper(_ head: String, _ body: String, _ tail: String, column: Int) -> String {
        guard body.contains("\n") else { return head + body + tail }
        return head + body + "\n" + String(repeating: " ", count: column) + tail
    }

    static func binaryText(left: Expression, op: BinaryOperator, right: Expression, tail: Bool, indent: Indent, fileName: String, hints: PrintHints) -> String {
        let level = precedence(op)
        var leftText = tailOperand(left, tail: false, indent: indent, fileName: fileName, hints: hints)
        var rightText = tailOperand(right, tail: tail, indent: indent, fileName: fileName, hints: hints)
        if case .binary(_, let childOp, _, _) = left, precedence(childOp) < level {
            leftText = "(" + leftText + ")"
        }
        if case .binary(_, let childOp, _, _) = right, precedence(childOp) <= level {
            rightText = "(" + rightText + ")"
        }
        return leftText + " " + spelling(op) + " " + rightText
    }

    /// 转换只许落在行尾或括号内：二元子项按它右侧还有没有内容决定套不套括号。
    /// 左子项永远不是行尾；右子项继承父节点的收尾身份，链条末尾那一处才是行尾。
    static func tailOperand(_ node: Expression, tail: Bool, indent: Indent, fileName: String, hints: PrintHints) -> String {
        switch node {
        case .cast where !tail:
            return "(" + expr(node, indent: indent, fileName: fileName, hints: hints) + ")"
        case .binary(let left, let op, let right, _):
            return binaryText(left: left, op: op, right: right, tail: tail, indent: indent, fileName: fileName, hints: hints)
        default:
            return expr(node, indent: indent, fileName: fileName, hints: hints)
        }
    }

    static func unaryText(op: UnaryOperator, operand: Expression, indent: Indent, fileName: String, hints: PrintHints) -> String {
        let form = spelling(op)
        let text = atom(operand, indent: indent, fileName: fileName, hints: hints)
        return form.postfix ? text + form.text : form.text + text
    }

    static func tupleText(
        labels: [String?], elements: [Expression], literal: SourceLocation,
        indent: Indent, fileName: String, hints: PrintHints
    ) -> String {
        if elements.isEmpty { return "()" }
        let parts = elements.enumerated().map { index, element -> String in
            let text = expr(element, indent: indent, fileName: fileName, hints: hints)
            if labels.indices.contains(index), let label = labels[index] {
                return "\(Printer.name(label)) = \(text)"
            }
            return text
        }
        return collectionLiteral(
            head: "(", tail: ")",
            texts: parts,
            inner: lineBreakIndent(
                elements.map(\.location), literal: literal, indent: indent, hints: hints),
            column: indent.column, trailing: true)
    }

    /// 跨行字面量里元素的落位：首个不在字面量首行的元素定增量，落档后使用。
    /// 源缩进未知或差值非正时跟随父块步长；内层字面量按这个落位再算，收尾括号才不会退回语句列。
    static func lineBreakIndent(
        _ starts: [SourceLocation], literal: SourceLocation, indent: Indent, hints: PrintHints
    ) -> Indent? {
        guard let first = starts.first(where: { $0.line != literal.line }) else { return nil }
        let observed = (hints.indents[first.line] ?? (indent.source + indent.step)) - indent.source
        let step = observed > 0 ? PrintHints.quantizedStep(observed) : indent.step
        return Indent(column: indent.column + step, source: indent.source + step, step: step)
    }

    /// 拼集合字面量。单行沿用原拼接；作者断过行则一行一元素、末元素带逗号，收尾回父列。
    /// 多行是规范形，只保留「断不断」，不还原元素原本挤在第几行。
    static func collectionLiteral(
        head: String, tail: String, texts: [String], inner: Indent?, column: Int, trailing: Bool
    ) -> String {
        let singleLine = texts.joined(separator: ", ") + (trailing ? "," : "")
        guard let inner, !texts.isEmpty else {
            return wrapper(head, singleLine, tail, column: column)
        }
        let pad = String(repeating: " ", count: inner.column)
        let body = texts.map { pad + $0 + "," }.joined(separator: "\n")
        return head + "\n" + body + "\n" + String(repeating: " ", count: column) + tail
    }

    static func dictionaryEntry(_ entry: DictEntry, indent: Indent, fileName: String, hints: PrintHints) -> String {
        let key = expr(entry.key, indent: indent, fileName: fileName, hints: hints)
        let value = expr(entry.value, indent: indent, fileName: fileName, hints: hints)
        if let valueType = entry.valueType {
            return "\(key): \(type(valueType)) = \(value)"
        }
        return "\(key) = \(value)"
    }

    static func callArguments(_ arguments: [CallArgument], indent: Indent, fileName: String, hints: PrintHints) -> String {
        arguments.map { argument -> String in
            let text = expr(argument.expression, indent: indent, fileName: fileName, hints: hints)
            guard let label = argument.label else { return text }
            return "\(Printer.name(label)) = \(text)"
        }.joined(separator: ", ")
    }

    /// 函数字面量：单语句体写成同一行，多语句体另起缩进块。
    static func funcLiteral(_ decl: FuncDecl, indent: Indent, fileName: String, hints: PrintHints) -> String {
        var head = "func (" + parameters(decl.params) + ")"
        if decl.returnAnnotated {
            head += (decl.isAsync ? " => " : " -> ") + "(" + returnTypes(decl.returnTypes, labels: decl.returnLabels) + ")"
        }
        guard let body = decl.body else { return head }
        if body.statements.count == 1,
            let inline = inlineStatement(
                body.statements[0], indent: indent, fileName: fileName, hints: hints)
        {
            return head + ": " + inline
        }
        var writer = SourceWriter(fileName: fileName, hints: hints)
        writer.indent = indent
        writer.enterBlock(sourceLine: body.statements.first?.location.line)
        writer.write(statements: body.statements)
        return head + ":\n" + writer.text
    }

    static func tryText(operand: Expression, errorVar: String, handler: Block, indent: Indent, fileName: String, hints: PrintHints) -> String {
        let head = "try " + expr(operand, indent: indent, fileName: fileName, hints: hints) + " else " + Printer.name(errorVar) + ":"
        var writer = SourceWriter(fileName: fileName, hints: hints)
        writer.indent = indent
        writer.enterBlock(sourceLine: handler.statements.first?.location.line)
        if handler.statements.isEmpty {
            writer.line("pass")
        } else {
            writer.write(statements: handler.statements)
        }
        return head + "\n" + writer.text
    }

    /// 单行语句的文本；写不成一行的返回 nil，由调用方改走缩进块。
    static func inlineStatement(_ statement: Statement, indent: Indent, fileName: String, hints: PrintHints) -> String? {
        switch statement {
        case .expressionStmt(let expression, _):
            return expr(expression, indent: indent, fileName: fileName, hints: hints)
        case .returnStatement(let value, _):
            guard let value else { return "return" }
            return "return " + expr(value, indent: indent, fileName: fileName, hints: hints)
        case .assign(let target, let value, _):
            return assignTarget(target, indent: indent, fileName: fileName, hints: hints) + " = "
                + expr(value, indent: indent, fileName: fileName, hints: hints)
        case .passStatement:
            return "pass"
        case .breakStatement(let label, _):
            return label.map { "break \(Printer.name($0))" } ?? "break"
        case .continueStatement(let label, _):
            return label.map { "continue \(Printer.name($0))" } ?? "continue"
        case .captureStatement(let name, _):
            return "capture \(Printer.name(name))"
        case .detachStatement(let expression, _):
            return "detach " + expr(expression, indent: indent, fileName: fileName, hints: hints)
        case .varDecl(let name, let annotation, let initializer, let isMutable, _):
            var text = "\(isMutable ? "var" : "let") \(Printer.name(name))"
            if let annotation { text += ": \(type(annotation))" }
            if let initializer { text += " = \(expr(initializer, indent: indent, fileName: fileName, hints: hints))" }
            return text
        default:
            return nil
        }
    }

    static func assignTarget(_ target: AssignTarget, indent: Indent, fileName: String, hints: PrintHints) -> String {
        switch target {
        case .identifier(let name):
            return Printer.name(name)
        case .member(let object, let name):
            return atom(object, indent: indent, fileName: fileName, hints: hints) + "." + Printer.name(name)
        case .subscript(let target, let index):
            return atom(target, indent: indent, fileName: fileName, hints: hints) + "["
                + expr(index, indent: indent, fileName: fileName, hints: hints) + "]"
        }
    }
}

// MARK: - 声明头与类型

extension Printer {

    static func labelPrefix(_ label: String?) -> String {
        guard let label else { return "" }
        return "\(Printer.name(label))::"
    }

    static func genericParams(_ params: [GenericParam]) -> String {
        guard !params.isEmpty else { return "" }
        let parts = params.map { param -> String in
            let name = Printer.name(param.name)
            guard let constraint = param.constraint else { return name }
            return "\(name): \(type(constraint))"
        }
        return "<" + parts.joined(separator: ", ") + ">"
    }

    /// 参数个数的换行阈值：超过这个数，函数签名的参数表逐项换行。
    static let parameterWrapThreshold = 5

    /// 参数逐项文本：`using` 前缀、名字与类型；不含分隔逗号。
    static func parameterTexts(_ params: [Parameter]) -> [String] {
        params.map { parameter -> String in
            let name = Printer.parameterName(parameter.name)
            var text = parameter.isUsing ? "using \(name)" : name
            if let annotation = parameter.typeAnnotation { text += ": \(type(annotation))" }
            return text
        }
    }

    static func parameters(_ params: [Parameter]) -> String {
        guard !params.isEmpty else { return "" }
        return parameterTexts(params).joined(separator: ", ") + ","
    }

    static func returnTypes(_ types: [TypeAnnotation], labels: [String?]) -> String {
        guard !types.isEmpty else { return "" }
        let parts = types.enumerated().map { index, annotation -> String in
            if labels.indices.contains(index), let label = labels[index] {
                return "\(Printer.name(label)): \(type(annotation))"
            }
            return type(annotation)
        }
        return parts.joined(separator: ", ") + ","
    }

    /// 函数签名（不含体与结尾冒号）。匿名函数也走这里，故名字为空时不写名字与修饰符。
    /// 参数超过阈值时逐项换行：开括号留在名后一行，每项一行带尾逗号，收尾括号回函数所在列。
    static func funcSignature(_ node: FuncDecl, indent: Indent) -> String {
        var text = Printer.name(node.name)
        for modifier in node.modifiers { text += "::\(modifier)" }
        text += genericParams(node.genericParams)
        let parts = parameterTexts(node.params)
        if parts.count > parameterWrapThreshold {
            let pad = String(repeating: " ", count: indent.column + indent.step)
            let closePad = String(repeating: " ", count: indent.column)
            var body = "(\n"
            for part in parts { body += pad + part + ",\n" }
            text += body + closePad + ")"
        } else {
            text += "(" + (parts.isEmpty ? "" : parts.joined(separator: ", ") + ",") + ")"
        }
        if node.returnAnnotated {
            text += (node.isAsync ? " => " : " -> ") + "(" + returnTypes(node.returnTypes, labels: node.returnLabels) + ")"
        }
        return text
    }

    static func enumCase(_ node: EnumCase, indent: Indent, fileName: String, hints: PrintHints) -> String {
        let name = Printer.name(node.name)
        if let constantType = node.constantType, let constantValue = node.constantValue {
            let value = Printer.expr(constantValue, indent: indent, fileName: fileName, hints: hints)
            return name + ": " + type(constantType) + " = " + value
        }
        guard !node.associatedParams.isEmpty else { return name }
        let parts = node.associatedParams.map { param in type(param.type) }
        return name + "(" + parts.joined(separator: ", ") + ",)"
    }

    static func foreignSymbol(_ node: ForeignSymbol) -> String {
        var text = Printer.name(node.name)
        for flag in node.flags { text += "::\(Printer.name(flag))" }
        return text + ": " + type(node.annotation)
    }

    static func implHeader(_ node: ImplDecl) -> String {
        if let header = node.header {
            var text = "[[\(Printer.typeName(node.targetType))\(genericParams(node.genericParams))::\(header.rawValue)"
            if !node.conformsTraits.isEmpty {
                text += " " + node.conformsTraits.map { Printer.name($0) }.joined(separator: "+")
            }
            if !node.genericConstraints.isEmpty {
                let constraints = node.genericConstraints.map {
                    "\(Printer.name($0.name)): \(type($0.type))"
                }.joined(separator: ", ")
                text += node.conformsTraits.isEmpty ? " " + constraints : ", " + constraints
            }
            return text + "]]"
        }
        let delimiters: (String, String)
        switch node.kind {
        case .structImpl: delimiters = ("((", "))")
        case .objectImpl: delimiters = ("{{", "}}")
        case .universalImpl: delimiters = ("[[", "]]")
        case .traitImpl: delimiters = ("<<", ">>")
        }
        return delimiters.0 + Printer.typeName(node.targetType) + genericParams(node.genericParams) + delimiters.1
    }

    static func matchCaseHead(_ node: MatchCase, hints: PrintHints) -> String {
        let pattern = matchPattern(node.pattern, spelling: node.spelling, hints: hints)
        guard !node.bindings.isEmpty else { return "case \(pattern):" }
        let parts = node.bindings.map { binding -> String in
            let varName = Printer.name(binding.varName)
            guard let param = binding.paramName else { return varName }
            return "\(Printer.name(param)): \(varName)"
        }
        return "case \(pattern)(" + parts.joined(separator: ", ") + ",):"
    }

    static func matchPattern(_ pattern: MatchPattern, spelling: EnumCaseSpelling, hints: PrintHints) -> String {
        switch pattern {
        case .wildcard: return "_"
        case .enumCase(let name):
            if case .nilKeyword = spelling { return "nil" }
            return spelling.namePrefix + Printer.name(name)
        case .intLiteral(let value, let location):
            return hints.spelling(at: location) ?? "\(value)"
        case .floatLiteral(let value, let location):
            return hints.spelling(at: location) ?? float(value)
        case .stringLiteral(let value): return quote(value)
        case .boolLiteral(let value): return value ? "true" : "false"
        }
    }

    static func type(_ annotation: TypeAnnotation) -> String {
        switch annotation {
        case .simple(let name, _):
            return Printer.typeName(name)
        case .qualified(let owner, let name, _):
            return Printer.typeName(owner) + "." + Printer.typeName(name)
        case .pointer(let element, _):
            return "*" + type(element)
        case .generic(let name, let params, _)
        where name == "Result" && params.count == 2 && isErrorValueAnnotation(params[1]):
            return "^" + type(params[0])
        case .generic(let name, let params, _):
            // 嵌套泛型照原样并写 `>>` 收尾：解析器在类型位按两颗 `>` 消费并写记号，打印不补空格。
            let inner = params.map { type($0) }.joined(separator: ", ")
            return Printer.typeName(name) + "<" + inner + ">"
        case .function(let params, let returns, _, _, _):
            let parameters = params.isEmpty ? "" : params.map { type($0) }.joined(separator: ", ") + ","
            let results = returns.isEmpty ? "" : returns.map { type($0) }.joined(separator: ", ") + ","
            return "(" + parameters + ") -> (" + results + ")"
        case .tuple(let labels, let elements, _):
            if elements.isEmpty { return "()" }
            let parts = elements.enumerated().map { index, element -> String in
                if labels.indices.contains(index), let label = labels[index] {
                    return "\(Printer.name(label)): \(type(element))"
                }
                return type(element)
            }
            return "(" + parts.joined(separator: ", ") + ",)"
        }
    }

    /// 错误位是否就是 `ErrorValue`：是则结果类型回写成 `^T`，与解析期的归一化互逆。
    private static func isErrorValueAnnotation(_ annotation: TypeAnnotation) -> Bool {
        if case .simple(let name, _) = annotation { return name == "ErrorValue" }
        return false
    }
}

// MARK: - 锚点位置

extension Statement {
    /// 语句起点的源位置。没有 `default:`：新增语句分支会在这里编译失败，不会静默取错锚点。
    var location: SourceLocation {
        switch self {
        case .varDecl(_, _, _, _, let l): return l
        case .varDestructure(_, _, _, _, let l): return l
        case .assign(_, _, let l): return l
        case .returnStatement(_, let l): return l
        case .breakStatement(_, let l): return l
        case .continueStatement(_, let l): return l
        case .ifStatement(_, _, _, _, _, let l): return l
        case .whileStatement(_, _, _, _, let l): return l
        case .forStatement(_, _, _, _, _, let l): return l
        case .unrollStatement(_, _, _, let l): return l
        case .matchStatement(_, _, let l): return l
        case .scopedBlock(_, _, let l): return l
        case .detachStatement(_, let l): return l
        case .expressionStmt(_, let l): return l
        case .deferStatement(_, let l): return l
        case .passStatement(let l): return l
        case .captureStatement(_, let l): return l
        }
    }
}

extension TopLevelDecl {
    /// 声明起点的源位置，转发到各节点自带的 `location`。
    var location: SourceLocation {
        switch self {
        case .structDecl(let node): return node.location
        case .objectDecl(let node): return node.location
        case .givenDecl(let node): return node.location
        case .enumDecl(let node): return node.location
        case .funcDecl(let node): return node.location
        case .traitDecl(let node): return node.location
        case .implDecl(let node): return node.location
        case .foreignDecl(let node): return node.location
        case .varDecl(let statement), .statement(let statement): return statement.location
        case .importDecl(let node): return node.location
        case .exportDecl(let node): return node.location
        }
    }
}

// MARK: - 字面量转义

extension Printer {

    /// 字符串字面量：反斜杠与 `$` 先转义，否则 `\$` 与 `${` 会被重新读成转义或插值。
    /// 按标量遍历而非字素：CRLF 是一个字素簇，按簇比对会把 `\r\n` 原样写进字面量。
    static func quote(_ value: String) -> String {
        var text = "\""
        let scalars = Array(value.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            switch scalar {
            case "\\": text += "\\\\"
            case "\"": text += "\\\""
            case "\n": text += "\\n"
            case "\t": text += "\\t"
            case "\r": text += "\\r"
            case "\0": text += "\\0"
            case "$" where index + 1 < scalars.count && scalars[index + 1] == "{":
                text += "\\$"
            default: text.unicodeScalars.append(scalar)
            }
        }
        return text + "\""
    }

    static func interpolated(_ segments: [InterpolationSegment], indent: Indent, fileName: String, hints: PrintHints) -> String {
        var text = "\""
        for segment in segments {
            switch segment {
            case .literal(let value):
                text += String(quote(value).dropFirst().dropLast())
            case .expression(let expression):
                text += "${" + expr(expression, indent: indent, fileName: fileName, hints: hints) + "}"
            }
        }
        return text + "\""
    }

    /// 浮点：沿用最短往返表示；整数形态补 `.0`，否则重新解析会落成整数字面量。
    static func float(_ value: Double) -> String {
        if value.isNaN { return "0.0" }
        if value.isInfinite { return value < 0 ? "-1e308" : "1e308" }
        let text = String(value)
        if !text.contains(".") && !text.contains("e") && !text.contains("E") {
            return text + ".0"
        }
        return text
    }
}
