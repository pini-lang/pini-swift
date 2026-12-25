import Foundation
import PiniCore
import PiniSyntax
import PiniSemantics
import PiniIR
import PiniBackendLLVM
import PiniHost

// MARK: - 记号描述

func describeToken(_ token: Token) -> String {
    let loc = token.location
    return "\(loc.line):\(loc.column) \(token.typeName) \(token.lexeme)"
}

// MARK: - AST 描述

func describeTypeAnnotation(_ type: TypeAnnotation, indent: String = "") -> String {
    switch type {
    case .simple(let name, _):
        return name
    case .qualified(let owner, let name, _):
        return "\(owner).\(name)"
    case .tuple(let labels, let elements, _):
        let elementStrs = elements.enumerated().map { i, t in
            if labels.indices.contains(i), let l = labels[i] {
                return "\(l): " + describeTypeAnnotation(t, indent: indent)
            }
            return describeTypeAnnotation(t, indent: indent)
        }
        return "(" + elementStrs.joined(separator: ", ") + ")"
    case .generic(let name, let params, _):
        let paramStrs = params.map { describeTypeAnnotation($0, indent: indent) }
        return "\(name)<" + paramStrs.joined(separator: ", ") + ">"
    case .function(let params, let returns, _, _, _):
        let paramStrs = params.map { describeTypeAnnotation($0, indent: indent) }
        let returnStrs = returns.map { describeTypeAnnotation($0, indent: indent) }
        let returnStr = returnStrs.count == 1 ? returnStrs[0] : "(" + returnStrs.joined(separator: ", ") + ")"
        return "(" + paramStrs.joined(separator: ", ") + ") -> " + returnStr
    case .pointer(let element, _):
        return "*" + describeTypeAnnotation(element, indent: indent)
    }
}

func describeExpression(_ expr: PiniCore.Expression, indent: String = "") -> String {
    switch expr {
    case .identifier(let name, _):
        return "\(indent)identifier: \(name)"
    case .integerLiteral(let value, _):
        return "\(indent)int: \(value)"
    case .floatLiteral(let value, _):
        return "\(indent)float: \(value)"
    case .stringLiteral(let value, _):
        return "\(indent)string: \"\(value)\""
    case .stringInterpolation(let segments, _):
        var result = "\(indent)stringInterpolation:\n"
        for (i, seg) in segments.enumerated() {
            switch seg {
            case .literal(let s):
                result += "\(indent) [\(i)] literal: \"\(s)\"\n"
            case .expression(let e):
                result += describeExpression(e, indent: indent + " [\(i)] ")
            }
        }
        return result
    case .boolLiteral(let value, _):
        return "\(indent)bool: \(value)"
    case .binary(let left, let op, let right, _):
        var result = "\(indent)binary:\n"
        result += "\(indent) op: \(op)\n"
        result += "\(indent) left:\n"
        result += describeExpression(left, indent: indent + " ") + "\n"
        result += "\(indent) right:\n"
        result += describeExpression(right, indent: indent + " ")
        return result
    case .unary(let op, let operand, _):
        var result = "\(indent)unary:\n"
        result += "\(indent) op: \(op)\n"
        result += "\(indent) operand:\n"
        result += describeExpression(operand, indent: indent + " ")
        return result
    case .call(let callee, let arguments, _):
        var result = "\(indent)call:\n"
        result += "\(indent) callee:\n"
        result += describeExpression(callee, indent: indent + " ") + "\n"
        result += "\(indent) args:"
        if arguments.isEmpty {
            result += " (none)"
        } else {
            result += "\n"
            for arg in arguments {
                if let label = arg.label {
                    result += "\(indent) \(label):\n"
                    result += describeExpression(arg.expression, indent: indent + " ") + "\n"
                } else {
                    result += describeExpression(arg.expression, indent: indent + " ") + "\n"
                }
            }
            result = String(result.dropLast())
        }
        return result
    case .member(let object, let name, _):
        var result = "\(indent)member:\n"
        result += "\(indent) object:\n"
        result += describeExpression(object, indent: indent + " ") + "\n"
        result += "\(indent) name: \(name)"
        return result
    case .tupleIndex(let object, let index, _):
        var result = "\(indent)tupleIndex:\n"
        result += "\(indent) object:\n"
        result += describeExpression(object, indent: indent + " ") + "\n"
        result += "\(indent) index: \(index)"
        return result
    case .tuple(_, let elements, _):
        var result = "\(indent)tuple:"
        if elements.isEmpty {
            result += " (empty)"
        } else {
            result += "\n"
            for elem in elements {
                result += describeExpression(elem, indent: indent + " ") + "\n"
            }
            result = String(result.dropLast())
        }
        return result
    case .funcLiteral(let decl, _):
        var result = "\(indent)funcLiteral:\n"
        result += "\(indent) params: \(decl.params.map { $0.name })\n"
        if !decl.returnTypes.isEmpty {
            result += "\(indent) returnTypes: \(decl.returnTypes.map { String(describing: $0) })\n"
        }
        if let body = decl.body {
            result += "\(indent) body:\n"
            for stmt in body.statements {
                result += describeStatement(stmt, indent: indent + " ") + "\n"
            }
            result = String(result.dropLast())
        }
        return result
    case .join(let inner, _, let form):
        return "\(indent)join(\(form.keyword)):\n" + describeExpression(inner, indent: indent + " ")
    case .tryExpression(let operand, let errorVar, let handler, _):
        var result = "\(indent)tryExpression(try-else, errorVar=\(errorVar)):\n"
        result += describeExpression(operand, indent: indent + " ") + "\n"
        result += "\(indent) handler:\n"
        for s in handler.statements {
            result += describeStatement(s, indent: indent + " ") + "\n"
        }
        return String(result.dropLast())
    case .selfKeyword:
        return "\(indent)self"
    case .selfTypeKeyword:
        return "\(indent)Self"
    case .arrayLiteral(let elements, _):
        var result = "\(indent)array:"
        if elements.isEmpty {
            result += " (empty)"
        } else {
            result += "\n"
            for elem in elements {
                result += describeExpression(elem, indent: indent + " ") + "\n"
            }
            result = String(result.dropLast())
        }
        return result
    case .dictionaryLiteral(let entries, _):
        var result = "\(indent)dictionary:"
        if entries.isEmpty {
            result += " (empty)"
        } else {
            result += "\n"
            for entry in entries {
                result += "\(indent) key:\n" + describeExpression(entry.key, indent: indent + " ") + "\n"
                result += "\(indent) value:\n" + describeExpression(entry.value, indent: indent + " ") + "\n"
            }
            result = String(result.dropLast())
        }
        return result
    case .setLiteral(let elements, _):
        var result = "\(indent)set:"
        if elements.isEmpty {
            result += " (empty)"
        } else {
            result += "\n"
            for elem in elements {
                result += describeExpression(elem, indent: indent + " ") + "\n"
            }
            result = String(result.dropLast())
        }
        return result
    case .subscript(let container, let index, _):
        var result = "\(indent)subscript:\n"
        result += "\(indent) container:\n" + describeExpression(container, indent: indent + " ") + "\n"
        result += "\(indent) index:\n" + describeExpression(index, indent: indent + " ")
        return result
    case .genericConstruct(let typeName, let typeArgs, let arguments, _):
        var result = "\(indent)genericConstruct:\n"
        result += "\(indent) type: \(typeName)"
        if !typeArgs.isEmpty {
            result += "<"
            let parts = typeArgs.map { describeTypeAnnotation($0) }
            result += parts.joined(separator: ", ")
            result += ">"
        }
        result += "\n\(indent) args:"
        if arguments.isEmpty {
            result += " (none)"
        } else {
            result += "\n"
            for arg in arguments {
                if let label = arg.label {
                    result += "\(indent) \(label):\n"
                    result += describeExpression(arg.expression, indent: indent + " ") + "\n"
                } else {
                    result += describeExpression(arg.expression, indent: indent + " ") + "\n"
                }
            }
            result = String(result.dropLast())
        }
        return result
    case .unsafe(let operand, _):
        return "\(indent)unsafe:\n" + describeExpression(operand, indent: indent + " ")
    case .weakRef(let operand, _):
        return "\(indent)weakRef(weak):\n" + describeExpression(operand, indent: indent + " ")
    case .addressOf(let operand, _):
        return "\(indent)addressOf(&):\n" + describeExpression(operand, indent: indent + " ")
    case .dotCaseRef(let name, _):
        return "\(indent)dotCaseRef(.): \(name)"
    case .cast(let operand, _, _):
        return "\(indent)cast(as):\n" + describeExpression(operand, indent: indent + " ")
    }
}

func describeStatement(_ stmt: Statement, indent: String = "") -> String {
    switch stmt {
    case .varDecl(let name, let typeAnnotation, let initializer, let isMutable, _):
        var result = "\(indent)varDecl:\n"
        result += "\(indent) name: \(name)\n"
        result += "\(indent) mutable: \(isMutable)"
        if let type = typeAnnotation {
            result += "\n\(indent) type: \(describeTypeAnnotation(type))"
        }
        if let initExpr = initializer {
            result += "\n\(indent) initializer:\n"
            result += describeExpression(initExpr, indent: indent + " ")
        }
        return result
    case .varDestructure(let names, let typeAnnotation, let initializer, let isMutable, _):
        // 解构声明：名字列表、可选类型标注与初始化式按同一缩进铺开。
        var result = "\(indent)varDestructure:\n"
        result += "\(indent) names: \(names.joined(separator: ", "))\n"
        result += "\(indent) mutable: \(isMutable)"
        if let type = typeAnnotation {
            result += "\n\(indent) type: \(describeTypeAnnotation(type))"
        }
        if let initExpr = initializer {
            result += "\n\(indent) initializer:\n"
            result += describeExpression(initExpr, indent: indent + " ")
        }
        return result
    case .assign(let target, let value, _):
        var result = "\(indent)assign:\n"
        result += "\(indent) target: "
        switch target {
        case .identifier(let name):
            result += "\(name)\n"
        case .member(let obj, let name):
            result += "member\n"
            result += describeExpression(obj, indent: indent + " ") + "\n"
            result += "\(indent) member: \(name)\n"
        case .subscript(let containerExpr, let indexExpr):
            result += "subscript\n"
            result += describeExpression(containerExpr, indent: indent + " ") + "\n"
            result += "\(indent) index:\n"
            result += describeExpression(indexExpr, indent: indent + " ")
        }
        result += "\(indent) value:\n"
        result += describeExpression(value, indent: indent + " ")
        return result
    case .returnStatement(let value, _):
        var result = "\(indent)return"
        if let val = value {
            result += ":\n"
            result += describeExpression(val, indent: indent + " ")
        }
        return result
    case .breakStatement(let label, _):
        if let l = label {
            return "\(indent)break: \(l)"
        }
        return "\(indent)break"
    case .continueStatement(let label, _):
        if let l = label {
            return "\(indent)continue: \(l)"
        }
        return "\(indent)continue"
    case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
        var result = "\(indent)if:\n"
        result += "\(indent) condition:\n"
        result += describeExpression(condition, indent: indent + " ") + "\n"
        result += "\(indent) then:\n"
        for s in thenBlock.statements {
            result += describeStatement(s, indent: indent + " ") + "\n"
        }
        for elif in elifs {
            result += "\(indent) elif:\n"
            result += "\(indent) condition:\n"
            result += describeExpression(elif.condition, indent: indent + " ") + "\n"
            result += "\(indent) then:\n"
            for s in elif.block.statements {
                result += describeStatement(s, indent: indent + " ") + "\n"
            }
        }
        if let els = elseBlock {
            result += "\(indent) else:\n"
            for s in els.statements {
                result += describeStatement(s, indent: indent + " ") + "\n"
            }
        }
        return String(result.dropLast())
    case .whileStatement(let condition, let body, let step, let label, _):
        var result = "\(indent)while"
        if let l = label {
            result += " (\(l))"
        }
        result += ":\n"
        result += "\(indent) condition:\n"
        result += describeExpression(condition, indent: indent + " ") + "\n"
        result += "\(indent) body:\n"
        for s in body.statements {
            result += describeStatement(s, indent: indent + " ") + "\n"
        }
        // step 块与 body 同形渲染：`step:` 段内每条语句一行，缩进与 body 一致。
        if let step = step {
            result += "\n\(indent) step:\n"
            for s in step.statements {
                result += describeStatement(s, indent: indent + " ") + "\n"
            }
        }
        return String(result.dropLast())
    case .forStatement(let pattern, let iterable, let body, let step, let label, _):
        var result = "\(indent)for (\(pattern.joined(separator: ", ")))"
        if let l = label {
            result += " (@\(l))"
        }
        result += ":\n"
        result += "\(indent) iterable:\n"
        result += describeExpression(iterable, indent: indent + " ") + "\n"
        result += "\(indent) body:\n"
        for s in body.statements {
            result += describeStatement(s, indent: indent + " ") + "\n"
        }
        if let step = step {
            result += "\(indent) step:\n"
            for s in step.statements {
                result += describeStatement(s, indent: indent + " ") + "\n"
            }
        }
        return String(result.dropLast())
    case .matchStatement(let value, let cases, _):
        var result = "\(indent)match:\n"
        result += "\(indent) value:\n"
        result += describeExpression(value, indent: indent + " ") + "\n"
        for c in cases {
            result += "\(indent) case \(c.pattern)"
            if !c.bindings.isEmpty {
                let bindingStrs = c.bindings.map { b in
                    if let paramName = b.paramName {
                        return "\(paramName): \(b.varName)"
                    } else {
                        return b.varName
                    }
                }
                result += "(\(bindingStrs.joined(separator: ", ")))"
            }
            result += ":\n"
            for s in c.block.statements {
                result += describeStatement(s, indent: indent + " ") + "\n"
            }
        }
        // `case _:` 通配作为 case 进入 cases，无独立 default/wildcard 块。
        return String(result.dropLast())
    case .expressionStmt(let expr, _):
        return "\(indent)exprStmt:\n" + describeExpression(expr, indent: indent + " ")
    case .detachStatement(let expr, _):
        return "\(indent)detach:\n" + describeExpression(expr, indent: indent + " ")
    case .deferStatement(let statement, _):
        var result = "\(indent)defer:\n"
        result += describeStatement(statement, indent: indent + " ")
        return result
    case .scopedBlock(let label, let body, _):
        var result = "\(indent)scopedBlock"
        if let l = label {
            result += " (\(l))"
        }
        result += ":\n"
        result += "\(indent) body:\n"
        for s in body.statements {
            result += describeStatement(s, indent: indent + " ") + "\n"
        }
        return String(result.dropLast())
    case .unrollStatement(let pattern, let table, let body, _):
        var result = "\(indent)unroll(\(pattern.joined(separator: ", "))):\n"
        result += "\(indent) table:\n"
        result += describeExpression(table, indent: indent + " ") + "\n"
        result += "\(indent) body:\n"
        for s in body.statements {
            result += describeStatement(s, indent: indent + " ") + "\n"
        }
        return String(result.dropLast())
    case .passStatement(_):
        return "\(indent)pass"
    case .captureStatement(let name, _):
        return "\(indent)capture \(name)"
    }
}

func describeFuncDecl(_ funcDecl: FuncDecl, indent: String = "") -> String {
    var result = "\(indent)func \(funcDecl.name)"

    if !funcDecl.genericParams.isEmpty {
        result += "<" + funcDecl.genericParams.map { $0.name }.joined(separator: ", ") + ">"
    }

    result += "("
    result += funcDecl.params.map { p in
        if let type = p.typeAnnotation {
            return "\(p.name): \(describeTypeAnnotation(type))"
        }
        return p.name
    }.joined(separator: ", ")
    result += ")"

    if !funcDecl.returnTypes.isEmpty {
        let returns = funcDecl.returnTypes.map { describeTypeAnnotation($0) }
        result += " -> " + (returns.count == 1 ? returns[0] : "(" + returns.joined(separator: ", ") + ")")
    }

    if !funcDecl.modifiers.isEmpty {
        result += " [\(funcDecl.modifiers.joined(separator: ", "))]"
    }

    if let body = funcDecl.body {
        result += ":\n"
        for stmt in body.statements {
            result += describeStatement(stmt, indent: indent + " ") + "\n"
        }
        result = String(result.dropLast())
    } else {
        result += " (no body)"
    }

    return result
}

func describeFieldDecl(_ field: FieldDecl, indent: String = "") -> String {
    var result = "\(indent)field \(field.name): \(describeTypeAnnotation(field.typeAnnotation))"
    // 字段带初始化器时追加 ` = <表达式>`。
    if let initExpr = field.initializer {
        result += " = \(describeExpression(initExpr, indent: ""))"
    }
    return result
}

func describeStructDecl(_ structDecl: StructDecl, indent: String = "") -> String {
    var result = "\(indent)struct \(structDecl.name)"

    if let composed = structDecl.composedType {
        result += " embeds \(composed)"
    }

    if !structDecl.genericParams.isEmpty {
        result += "<" + structDecl.genericParams.map { $0.name }.joined(separator: ", ") + ">"
    }

    result += ":\n"

    for field in structDecl.fields {
        result += describeFieldDecl(field, indent: indent + " ") + "\n"
    }

    for method in structDecl.methods {
        result += describeFuncDecl(method, indent: indent + " ") + "\n"
    }

    return String(result.dropLast())
}

/// 给定块的 AST dump（`pini parse` 面）：与对象同构，故同形渲染。
func describeGivenDecl(_ givenDecl: GivenDecl, indent: String = "") -> String {
    var result = "\(indent)given \(givenDecl.name)"

    if !givenDecl.genericParams.isEmpty {
        result += "<" + givenDecl.genericParams.map { $0.name }.joined(separator: ", ") + ">"
    }

    result += ":\n"

    for field in givenDecl.fields {
        result += describeFieldDecl(field, indent: indent + " ") + "\n"
    }

    for method in givenDecl.methods {
        result += describeFuncDecl(method, indent: indent + " ") + "\n"
    }

    return String(result.dropLast())
}

func describeObjectDecl(_ objectDecl: ObjectDecl, indent: String = "") -> String {
    var result = "\(indent)object \(objectDecl.name)"

    if !objectDecl.genericParams.isEmpty {
        result += "<" + objectDecl.genericParams.map { $0.name }.joined(separator: ", ") + ">"
    }

    result += ":\n"

    for field in objectDecl.fields {
        result += describeFieldDecl(field, indent: indent + " ") + "\n"
    }

    for method in objectDecl.methods {
        result += describeFuncDecl(method, indent: indent + " ") + "\n"
    }

    return String(result.dropLast())
}

func describeEnumDecl(_ enumDecl: EnumDecl, indent: String = "") -> String {
    var result = "\(indent)enum \(enumDecl.name)"

    if !enumDecl.genericParams.isEmpty {
        result += "<" + enumDecl.genericParams.map { $0.name }.joined(separator: ", ") + ">"
    }

    result += ":\n"

    if !enumDecl.traits.isEmpty {
        result += "\(indent) 实现: " + enumDecl.traits.joined(separator: ", ") + "\n"
    }

    for c in enumDecl.cases {
        result += "\(indent) case \(c.name)"
        if !c.associatedParams.isEmpty {
            let paramStrs = c.associatedParams.map { ap in
                describeTypeAnnotation(ap.type)
            }
            result += "(" + paramStrs.joined(separator: ", ") + ")"
        }
        result += "\n"
    }

    for method in enumDecl.methods {
        result += describeFuncDecl(method, indent: indent + " ") + "\n"
    }

    return String(result.dropLast())
}

func describeTraitDecl(_ traitDecl: TraitDecl, indent: String = "") -> String {
    var result = "\(indent)trait \(traitDecl.name)"

    if !traitDecl.genericParams.isEmpty {
        result += "<" + traitDecl.genericParams.map { $0.name }.joined(separator: ", ") + ">"
    }

    result += ":\n"

    for sig in traitDecl.signatures {
        result += describeFuncDecl(sig, indent: indent + " ") + "\n"
    }

    return String(result.dropLast())
}

func describeTopLevelDecl(_ decl: TopLevelDecl, indent: String = "") -> String {
    switch decl {
    case .structDecl(let structDecl):
        return describeStructDecl(structDecl, indent: indent)
    case .objectDecl(let objectDecl):
        return describeObjectDecl(objectDecl, indent: indent)
    case .givenDecl(let givenDecl):
        return describeGivenDecl(givenDecl, indent: indent)
    case .enumDecl(let enumDecl):
        return describeEnumDecl(enumDecl, indent: indent)
    case .funcDecl(let funcDecl):
        return describeFuncDecl(funcDecl, indent: indent)
    case .traitDecl(let traitDecl):
        return describeTraitDecl(traitDecl, indent: indent)
    case .varDecl(let stmt):
        return describeStatement(stmt, indent: indent)
    case .statement(let stmt):
        return describeStatement(stmt, indent: indent)
    case .importDecl(let importDecl):
        // 块形式 import 的 dump 形态：`import 别名 = 路径`，一行一条。
        return "\(indent)import \(importDecl.alias) = \(importDecl.packagePath)"
    case .exportDecl(let exportDecl):
        // dump 形态：`export 名|c = 原符号`；pini 目标省略标签，与源码默认一致。
        var out = ""
        for entry in exportDecl.entries {
            let target = entry.target == .c ? "|c" : ""
            out += "\(indent)export \(entry.name)\(target) = \(entry.symbol)\n"
        }
        return out.hasSuffix("\n") ? String(out.dropLast()) : out
    case .implDecl(let ext):
        var result = "\(indent)impl \(ext.targetType):\n"
        for m in ext.methods {
            result += describeFuncDecl(m, indent: indent + " ") + "\n"
        }
        return String(result.dropLast())
    case .foreignDecl(let fd):
        var result = "\(indent)foreign \(fd.name):\n"
        for symbol in fd.symbols {
            let flags = symbol.flags.map { "|" + $0 }.joined()
            result += "\(indent) \(symbol.name)\(flags): \(symbol.annotation.describe())\n"
        }
        return String(result.dropLast())
    }
}

func describeAST(_ module: Module) -> String {
    var result = "Module:\n"
    // import/export 存于 `Module.imports`/`exports` 而非 `declarations`，故在此单独遍历。
    // 宿主未保留三者交错的顺序，固定按 imports → declarations → exports 输出。
    for imp in module.imports {
        result += describeTopLevelDecl(.importDecl(imp), indent: " ") + "\n"
    }
    for decl in module.declarations {
        result += describeTopLevelDecl(decl, indent: " ") + "\n"
    }
    for exp in module.exports {
        result += describeTopLevelDecl(.exportDecl(exp), indent: " ") + "\n"
    }
    return String(result.dropLast())
}

// MARK: - CLI 命令

/// `pini bind <header>`：头文件 → `[名称|foreign]` 块。跳过项打到 stderr，
/// 生成文本默认写 stdout，`-o` 落文件。翻译只读头文件与 C 工具链，不碰构建状态。
func runBindCommand(_ arguments: [String]) {
    var header: String?
    var includePaths: [String] = []
    var defines: [String] = []
    var blockName: String?
    var outputPath: String?
    var cursor = 0
    func usage() -> Never {
        printError("用法：pini bind <header.h> [-I <dir>]... [-D <name>]... [--block <name>] [-o <path>]")
        exit(1)
    }
    while cursor < arguments.count {
        let argument = arguments[cursor]
        switch argument {
        case "-I", "--include":
            guard cursor + 1 < arguments.count else { usage() }
            includePaths.append(arguments[cursor + 1])
            cursor += 2
        case "-D", "--define":
            guard cursor + 1 < arguments.count else { usage() }
            defines.append(arguments[cursor + 1])
            cursor += 2
        case "--block":
            guard cursor + 1 < arguments.count else { usage() }
            blockName = arguments[cursor + 1]
            cursor += 2
        case "-o", "--output":
            guard cursor + 1 < arguments.count else { usage() }
            outputPath = arguments[cursor + 1]
            cursor += 2
        case "-h", "--help":
            printHelp()
            return
        default:
            guard !argument.hasPrefix("-"), header == nil else { usage() }
            header = argument
            cursor += 1
        }
    }
    guard let header = header else { usage() }
    do {
        let result = try CHeaderTranslator.translate(
            CHeaderTranslator.Options(
                header: header, includePaths: includePaths, defines: defines,
                blockName: blockName))
        if let outputPath = outputPath {
            try result.text.write(toFile: outputPath, atomically: true, encoding: .utf8)
            print("已写入 \(outputPath)（块 \(result.blockName)，跳过 \(result.skipped.count) 条）")
        } else {
            print(result.text, terminator: "")
        }
        for skip in result.skipped {
            printError("跳过 \(skip.name)：\(skip.reason)")
        }
        if result.fromIncludedHeaders > 0 {
            printError("其中 \(result.fromIncludedHeaders) 条声明来自被包含的头文件")
        }
    } catch {
        printError("Error: \(error)")
        exit(1)
    }
}

func printHelp() {
    print("Pini - A programming language")
    print("")
    print("Usage: pini <command> [arguments]")
    print("")
    print("Commands:")
    print(" run <path> Run a Pini program (single .pini file or a directory/module)")
    print(" check <path> Type check a Pini program (file or directory/module)")
    print(" build <path> Check a package, or build a workspace's targets in dependency order")
    print(" build <path> --print-plan Print the build plan without running any translation")
    print(" build --shared <path> [-o out] Link the export block's |c entries into lib<file>.{dylib,so}")
    print(" test [path] [--filter <text>] [--skip <text>]... Run |test blocks; a workspace root runs every [[test]] target")
    print(" test-llvm [path] [--filter <text>] [--skip <text>]... Same collection and report as `test`, emitted as a native binary (single module)")
    print("   --skip excludes by name substring; repeatable, applied after --filter. A workspace root rejects a skip rule that matches nothing")
    print(" parse <file.pini> Parse and print the AST")
    print(" parse --sig <file.pini> Parse and print statement signature (SIG) lines")
    print(" fmt <path>... Reformat sources; -w writes in place, --check lists files that need formatting")
    print(" expand <file.pini> Print the source after constant folding and unroll expansion (comments dropped)")
    print(" tokens <file.pini> Print tokens from lexical analysis")
    print(" emit <file.pini> [-o <out>] [--backend <name>] Emit a target listing to stdout or the given file")
    print(" bind <header.h> [-I <dir>]... [-D <name>]... [--block <name>] [-o <out>] Translate a C header into a [name|foreign] block")
    print(" backends [--tsv] Print the backend capability matrix (family x channel)")
    print(" compile <file.pini> Compile via clang and run (needs LLVM; set PINI_LLVM_BIN if not on PATH)")
    print(" run-llvm <file.pini> Run via LLVM JIT (lli) (needs LLVM; set PINI_LLVM_BIN if not on PATH)")
    print(" (LLVM backend requires clang/lli on PATH or PINI_LLVM_BIN. For interpreter-only execution, use 'run'.)")
    print(" lsp Start LSP server (Language Server Protocol)")
    print(" debug <path> Source-level debugger (single .pini file or a directory/module)")
    print(" dap <path> DAP debug adapter for VS Code (single .pini file or a directory/module)")
    print(" repl Start interactive REPL session")
    print(" help Print this help message")
    print(" version Print version information")
    print("")
    print("Directory / module mode:")
    print(" A directory containing pini.toml is treated as one multi-file module.")
    print(" A directory without pini.toml is checked file-by-file as independent programs.")
}

/// 后端能力表：行是节点族，列是装配表里的通道。表由各通道自述，此处不做核对。
func printBackendMatrix(tsv: Bool) {
    let registry = Backends.registry
    let channels = registry.entries.compactMap { registry.make($0.identifier) }
    let families = BackendCapabilities.Family.allCases
    if tsv {
        print((["family"] + registry.identifiers).joined(separator: "\t"))
        var outputs = ["output"]
        for channel in channels {
            outputs.append(type(of: channel).capabilities.output.rawValue)
        }
        print(outputs.joined(separator: "\t"))
        for family in families {
            var row = [family.rawValue]
            for channel in channels {
                row.append(type(of: channel).capabilities.supports(family) ? "yes" : "no")
            }
            print(row.joined(separator: "\t"))
        }
        return
    }
    var header = ["family"]
    for name in registry.identifiers { header.append(name) }
    print(header.joined(separator: "\t"))
    for family in families {
        var row = [family.rawValue]
        for channel in channels {
            row.append(type(of: channel).capabilities.supports(family) ? "yes" : "no")
        }
        print(row.joined(separator: "\t"))
    }
}

func printVersion() {
    // CLI 版本号对齐 spec 版本语义（历史曾滞后于 spec minor）。
    print("Pini \(PiniVersion.current)")
}

func readFile(_ path: String) throws -> String {
    let url = URL(fileURLWithPath: path)
    return try String(contentsOf: url, encoding: .utf8)
}

/// 以收集模式解析：有解析错误就把全部诊断格式化后退出，无错才返回 module。
/// 词法错误同样渲染后退出；`withStdlib` 关闭时只交出用户源码的树——`parse` / `fmt` 要的正是那一份。
func parseOrReport(source: String, fileName: String, withStdlib: Bool = true) -> Module {
    let scan = FrontEnd.scan(source: source, fileName: fileName)
    switch scan.outcome {
    case .parsed(let module):
        // 警告只在编译继续时呈现：有错就只报错，别让同一份源码的提示与错误抢注意力。
        emitLexerWarnings(scan.warnings)
        return withStdlib ? FrontEnd.assemble(module: module) : module
    case .lexFailed(let error):
        printError(formatCLIError(error: error, source: source))
        exit(1)
    case .parseFailed(_, let errors):
        for error in errors {
            FileHandle.standardError.write(Data((ErrorFormatter.formatParserError(error, source: source) + "\n").utf8))
        }
        exit(1)
    case .expandFailed(let errors):
        // 整批报出：一条 unroll 的表与体可能各错一处，只报首个会让作者改一轮跑一轮。
        for error in errors {
            FileHandle.standardError.write(
                Data((ErrorFormatter.formatDiagnostic(error, source: source) + "\n").utf8))
        }
        exit(1)
    }
}

func runTokensCommand(source: String, fileName: String) throws {
    let lexer = Lexer(source: source, fileName: fileName)
    let tokens = try lexer.tokenize()

    for token in tokens {
        print(describeToken(token))
    }
}

func runParseCommand(source: String, fileName: String, signaturesOnly: Bool = false) throws {
    let module = parseOrReport(source: source, fileName: fileName, withStdlib: false)
    if signaturesOnly {
        for line in SignatureSerializer.signatureLines(module: module) {
            print(line)
        }
        return
    }
    print(describeAST(module))
}

// `pini mod {tidy, refresh, verify, graph}`：依赖清单的离线维护入口。
// tidy 对齐 [require] ↔ 代码 import；refresh 重解版本并写 `pini-summary.toml`（远程 tap 报错退出）；
// verify 只读比对锁文件校验和；graph 输出依赖树，`--cycles` 时列环路径。
func runModCommand(_ rest: [String]) {
    guard let sub = rest.first else {
        print("用法: pini mod {tidy|refresh|verify|graph} [--cycles] [模块根]")
        exit(1)
    }
    let flags = Set(rest.dropFirst().filter { $0.hasPrefix("--") })
    let pathArg = rest.dropFirst().first { !$0.hasPrefix("--") }

    do {
        let root: String
        if let p = pathArg {
            root = absoluteProgramBase(p)
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            guard let found = try FileLoader.locateModuleRoot(for: cwd) else {
                printError("Error: \(cwd) 不属于任何模块（向上未找到清单）；请在模块内运行或显式指定模块根")
                exit(1)
            }
            root = found
        }
        guard let manifest = try FileLoader.loadManifest(directory: root) else {
            printError("Error: \(root) 不含 pini.toml")
            exit(1)
        }

        switch sub {
        case "tidy":
            let pkg = try FileLoader.loadDirectory(path: root, manifest: manifest)
            let report = try ModuleToolchain.tidy(rootDir: root, manifest: manifest, package: pkg)
            if report.isEmpty {
                print("tidy：[require] 已与 import 对齐（\(report.kept) 条），无改动")
            } else {
                if !report.added.isEmpty { print("tidy：新增 \(report.added.joined(separator: ", "))（约束 *，由 refresh 回填）") }
                if !report.removed.isEmpty { print("tidy：移除 \(report.removed.joined(separator: ", "))（代码中已无 import）") }
                print("tidy：保留 \(report.kept) 条既有约束。下一步：pini mod refresh")
            }
        case "refresh":
            let text = try ModuleToolchain.refresh(
                rootDir: root, manifest: manifest,
                toolchainVersion: "pini \(PiniVersion.current) (spec 0.1)")
            print("refresh：pini-summary.toml 已生成（\(text.components(separatedBy: "\n").count) 行）。须提交进版本库（G52 R3）")
        case "verify":
            let report = try ModuleToolchain.verify(rootDir: root)
            if report.isOK {
                print("verify：\(report.checked) 项校验和全部匹配")
            } else {
                printError("verify：发现 \(report.mismatches.count) 处不符：")
                for m in report.mismatches { FileHandle.standardError.write(Data((" - " + m + "\n").utf8)) }
                exit(1)
            }
        case "graph":
            let (tree, cycles) = try ModuleToolchain.graph(rootDir: root, manifest: manifest)
            if flags.contains("--cycles") {
                if cycles.isEmpty {
                    print("无环（require 图为 DAG）")
                } else {
                    for c in cycles { print(c.joined(separator: " → ")) }
                    exit(1)
                }
            } else {
                print(tree)
                print("---")
                print("环：\(cycles.isEmpty ? "无" : "\(cycles.count) 个（--cycles 查看）")")
            }
        default:
            print("用法: pini mod {tidy|refresh|verify|graph} [--cycles] [模块根]")
            exit(1)
        }
    } catch {
        printError("Error: \(error.localizedDescription)")
        exit(1)
    }
}

/// 警告的中文消息。CLI 的三个出口共用这一份：switch 分三处写，改文案时必有漏网。
func semanticWarningMessage(_ warning: SemanticWarning) -> String {
    switch warning {
    case .implicitAliasNameMismatch(let alias, let target, _):
        return "隐式别名 '\(alias)' 与目标模块名 '\(target)' 不一致（仅提醒）"
    case .unusedVariable(let name, _):
        return "未使用的变量 '\(name)'"
    case .givenCycle:
        return "给定块物化环：" + (warning.cyclePathText ?? "")
    case .automaticErrorCode(let typeName, let code, _):
        return
            "类型 '\(typeName)' 未指定错误码，已自动分配 \(code)。该码不保证跨版本稳定；"
            + "要固定它，在实现块写 `码() -> (I32,)` 返回一个常量"
    case .duplicateErrorCode(let code, let first, let others, _):
        return
            "错误码 \(code) 同时属于 '\(first)' 与 \(others)：C 侧无法据此区分两者。"
            + "改掉其中一个手写码；若有意合并成同一个状态，可忽略"
    case .variadicForeignSymbol(let name, _):
        return
            "外部函数 '\(name)' 声明为变参：变参调用只在 `run-llvm` 上成立，"
            + "解释器会在调用点拒绝。要两通道都能跑，请在 C 侧写一个固定参数的 shim"
    case .stringHandleForeignSymbol(let name, _):
        return
            "外部函数 '\(name)' 用了字符串句柄：句柄由运行时段持有，只在 `run-llvm` 与 "
            + "`build --shared` 上成立，解释器会在调用点拒绝"
    case .confusableIdentifier(let name, let existing, _):
        return
            "标识符 '\(name)' 与 '\(existing)' 看起来一样：两者的 UTS #39 骨架相同而编码不同。"
            + "若是有意为之可忽略，否则改名以示区别"
    case .usingParameterWrite(let parameterName, _):
        return
            "`using` 形参 '\(parameterName)' 写入给定默认实例：该实例跨调用点共享，"
            + "多处（尤其并发任务）写入存在数据竞争风险"
    case .unusedInjectedAlias(let alias, let target, _):
        return
            "注入别名 '\(alias)' 未被使用：它把 '\(target)' 的公开名灌进本文件裸名空间，"
            + "本文件一处未引用；删掉这行 import 即可"
    case .sameTypeCast(let typeName, _):
        return "`as` 两侧类型相同（\(typeName)）：这次转换不改变值"
    }
}

/// 一条警告的完整渲染：一个出口写 stderr，另一个并进 check 结果，源码片段两处都要。
func renderedWarning(_ warning: SemanticWarning, source: String) -> String {
    ErrorFormatter.format(
        errorType: "语义警告", message: semanticWarningMessage(warning),
        location: warning.diagnosticLocation, source: source,
        code: warning.diagnosticCode, severity: .warning, suggestion: warning.suggestion)
}

// 输出语义警告（E7 段，弱警告不阻断 run/check，exit 0）。走 stderr，不污染 stdout——
// golden 测试按 stdout 对账。
func emitSemanticWarnings(_ analyzer: SemanticAnalyzer) {
    for w in analyzer.warnings { emitSemanticWarning(w) }
}

func emitSemanticWarning(_ warning: SemanticWarning) {
    FileHandle.standardError.write(Data((renderedWarning(warning, source: sourceFor(warning)) + "\n").utf8))
}

/// 类型检查期警告（同型 `as`）：与语义警告同一出口，走 stderr，不阻断。
func emitCheckerWarnings(_ checker: TypeChecker) {
    for warning in checker.warnings { emitSemanticWarning(warning) }
}

/// 词法警告：不阻断编译，走 stderr 与语义警告同一出口。文案由资源表给出，这里只补源码片段。
/// 包级调用在语义与类型检查之前 —— 它只依赖源码文本，与检查结果无关。
func emitLexerWarnings(_ warnings: [LexerWarning]) {
    for warning in warnings {
        let source = (try? readFile(warning.diagnosticLocation.fileName)) ?? ""
        FileHandle.standardError.write(
            Data((ErrorFormatter.formatDiagnostic(warning, source: source) + "\n").utf8))
    }
}

/// 诊断所在文件的源码。模块检查没有单一 source，但位置自带文件名 —— 回读一次比传一份全文省事。
/// 读不到（预置声明、文件已不在）就返回空串，渲染退回无片段的形态。
func sourceFor(_ error: Error) -> String {
    guard let diagnostic = error as? any DiagnosticProviding else { return "" }
    return (try? readFile(diagnostic.diagnosticLocation.fileName)) ?? ""
}

/// 给定块声明的位置表：键是块名。环警告要指到声明处，而边表里只有名字。
func givenBlockLocations(in declarations: [TopLevelDecl]) -> [String: SourceLocation] {
    var locations: [String: SourceLocation] = [:]
    for decl in declarations {
        if case .givenDecl(let given) = decl { locations[given.name] = given.location }
    }
    return locations
}

/// 环 → 警告：位置取环起点（旋转后的最小给定块）的声明处。预置块不在声明表里，取不到位置就跳过。
func givenCycleWarnings(
    references: [String: [String]], calls: [String: [String]],
    declarations: [TopLevelDecl], labels: [String: String]
) -> [SemanticWarning] {
    let locations = givenBlockLocations(in: declarations)
    // 给定块的名单取自声明面，不从边表推：图上函数名与给定块名混在一起，值面已分不出谁是谁。
    var edges = references
    for (name, targets) in calls { edges[name, default: []] += targets }
    return GivenCycleDetector.cycles(in: edges, givenBlocks: Set(locations.keys)).compactMap { path in
        guard let start = path.first, let location = locations[start] else { return nil }
        // 环的身份仍用 IR 名（去重与旋转都按它），只在呈现时翻成源码写法。
        return .givenCycle(path: path.map { labels[$0] ?? $0 }, location: location)
    }
}

/// 空降载一次，取边表找环。降载抛错就静默跳过 —— check 不看降载层错误，显示它们会收窄通过面。
/// 代价明写：含其他降载错误的文件拿不到环检测。
func givenCycleWarnings(module: Module, checker: TypeChecker) -> [SemanticWarning] {
    checker.typeInference.environment?.persistAcrossScopesForCodegen = true
    // 宏常量求不出就照样跳过环检测：这条通道本来就是 best-effort，缺值不该把它变成错误。
    // 求值器只在工具链故障时抛，单条失败已在失败表里，这里只用得到有值的那半。
    guard
        let macros = try? evaluateForeignMacros(
            symbols: foreignSymbols(in: module), config: .default),
        let ir = try? IRLowerer.lower(
            module: module, typeInference: checker.typeInference,
            foreignConstants: macros.values, requiresMain: false)
    else { return [] }
    return givenCycleWarnings(
        references: ir.givenReferences, calls: ir.callReferences,
        declarations: module.declarations, labels: ir.displayNames)
}

/// 整包版本：环只可能在同一模块内出现，位置取各文件声明的并集（import 进来的外部声明不参与）。
func givenCycleWarnings(package: Package, checker: TypeChecker) -> [SemanticWarning] {
    checker.typeInference.environment?.persistAcrossScopesForCodegen = true
    guard
        let macros = try? evaluateForeignMacros(
            symbols: package.fileUnits.flatMap { foreignSymbols(in: $0.module) },
            config: .default),
        let ir = try? IRLowerer.lower(
            package: package, typeInference: checker.typeInference,
            foreignConstants: macros.values, requiresMain: false)
    else { return [] }
    return givenCycleWarnings(
        references: ir.givenReferences, calls: ir.callReferences,
        declarations: package.fileUnits.flatMap { $0.module.declarations },
        labels: ir.displayNames)
}

// 程序基准：相对给定的文件/目录路径求绝对基准——目录取自身，文件取所在目录。
// 相对输入先按当前 CWD 绝对化并标准化。
func absoluteProgramBase(_ path: String) -> String {
    var abs = path
    if !abs.hasPrefix("/") {
        abs = FileManager.default.currentDirectoryPath + "/" + abs
    }
    abs = (abs as NSString).standardizingPath
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: abs, isDirectory: &isDir), !isDir.boolValue {
        abs = (abs as NSString).deletingLastPathComponent
    }
    return abs
}

// MARK: - 执行引擎

// 引擎开关随 AST 走查一并退役：走查删除后只剩一台引擎，「选哪台」没有第二个答案。
// 取值合法性检查也一并消失——它防的是「静默回退到另一台引擎跑出结果」，没有第二台就没这个失败方式。
// 刻意不做「读到 ast 就报错」的兼容闸：本项目不设 CLI 兼容开关，已无意义的变量名不构成契约。

// 单文件走 IR 执行引擎；目录/模块由 `runIRPackageEngine` 整包 lower 再执行。
// 前段与 `typeCheckThenGenerate` 一致：lowering 需要 checker 的 `typeInference`，故本路径必须跑
// 类型检查（IR 是类型化树，没有推断出的类型就 lower 不出来）。`programBase` 取入口文件所在目录。
private func runIREngine(
    module: Module, source: String, programBase: String?,
    argv: [String] = []
) throws {
    // 单文件没有清单：失败表恒为「缺头文件」，不启动工具链；求值只产出空值表与理由。
    let macros =
        (try? evaluateForeignMacros(symbols: foreignSymbols(in: module), config: .default))
        ?? ForeignMacroEvaluation(values: [], failures: [:])
    let checker = TypeChecker()
    let typeErrors = checker.checkCollecting(
        module: module, foreignConstantFailures: macros.failures)
    if !typeErrors.isEmpty {
        for e in typeErrors {
            printError(ErrorFormatter.formatTypeError(e, source: source))
        }
        exit(1)
    }
    emitCheckerWarnings(checker)
    // 与 emit / compile / run-llvm 同款：lowering 会在 checker 弹出作用域之后重推
    // match scrutinee 的类型，需持久表兜底。
    checker.typeInference.environment?.persistAcrossScopesForCodegen = true
    let irModule = try IRLowerer.lower(
        module: module, typeInference: checker.typeInference,
        foreignConstants: macros.values)
    let executor = IRExecutor(programBase: programBase)
    executor.processArguments = argv
    try executor.run(module: irModule)
}

// IR 引擎的包运行入口：整包降载（`IRLowerer.lower(package:)`）后交给 IR 执行器，
// 与单文件路径同走「共享前端 → 执行」；调用方必须已完成包级语义与类型检查。
// `moduleRoot` 取含清单的目录：IO 的非前缀相对路径须两通道解析到同一份文件，否则静默读错。
private func runIRPackageEngine(
    package: Package, moduleRoot: String,
    typeInference: TypeInference,
    ffiConfig: FFIConfig,
    foreignConstants: [IRForeignConstant],
    argv: [String] = []
) throws {
    let irModule = try IRLowerer.lower(
        package: package, typeInference: typeInference,
        foreignConstants: foreignConstants)
    let executor = IRExecutor(programBase: absoluteProgramBase(moduleRoot), ffiConfig: ffiConfig)
    executor.processArguments = argv
    try executor.run(module: irModule)
}

// run 接收文件或目录：文件 → 单文件运行（零回归）；目录含 `pini.toml` → 多文件模块运行
// （跨文件运行时链接）；目录无清单 → 无法定位单一入口，报错（运行一组独立程序无意义）。
func runRunPath(_ path: String, argv: [String] = []) {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        printError("Error: 路径不存在：\(path)"); exit(1)
    }

    if !isDir.boolValue {
        let source: String
        do { source = try readFile(path) } catch {
            printError("Error: \(error.localizedDescription)"); exit(1)
        }
        let module = parseOrReport(source: source, fileName: path)
        // 单文件 run 过语义门禁（仅语义层 E3）；类型层维持单文件宽松，不假装全检。
        do {
            let analyzer = SemanticAnalyzer()
            try analyzer.analyze(module: module)
            emitSemanticWarnings(analyzer)
        } catch {
            printError(formatCLIError(error: error, source: source)); exit(1)
        }
        // 单文件基准 = 入口文件所在目录：IO 节点的非前缀相对路径以此为根，
        // 否则会在 IR 侧静默读到 CWD 里的同名文件。
        let programBase = absoluteProgramBase(path)
        do { try runIREngine(module: module, source: source, programBase: programBase, argv: argv) } catch { printError(formatCLIError(error: error, source: source)); exit(1) }
        return
    }

    // 目录/包路径：与单文件共用同一前端（清单 / 漂移 / 语义 / 类型），
    // 之后由 `runIRPackageEngine` 整包 lower 再执行。
    let manifest: ModuleManifest?
    do { manifest = try FileLoader.loadManifest(directory: path) } catch {
        printError(formatCLIError(error: error, source: nil)); exit(1)
    }
    guard let manifest = manifest else {
        printError("Error: 目录 '\(path)' 不含 pini.toml，无法作为多文件模块运行。请运行单个 .pini 文件，或在该目录添加 pini.toml。")
        exit(1)
    }
    let pkg: Package
    do { pkg = try loadPackageWithGenerated(path: path, manifest: manifest) } catch {
        printError(formatCLIError(error: error, source: nil)); exit(1)
    }
    emitLexerWarnings(pkg.warnings)
    // build 时校验 require ↔ import 一致性（与 verify 的防篡改是两个检查）。
    // 仅对采用依赖通道的清单生效；不符报错并提示 `pini mod tidy`。
    let driftResult = Result {
        try ModuleToolchain.checkRequireImportAlignment(
            rootDir: absoluteProgramBase(path), manifest: manifest, package: pkg)
    }
    if case .success(.some(let drift)) = driftResult, drift.hasDrift {
        var parts: [String] = []
        if !drift.missingInRequire.isEmpty {
            parts.append("import 了但 [require] 缺失：\(drift.missingInRequire.joined(separator: ", "))")
        }
        if !drift.extraInRequire.isEmpty {
            parts.append("[require] 有但未 import：\(drift.extraInRequire.joined(separator: ", "))")
        }
        printError("Error: 依赖清单与代码漂移——\(parts.joined(separator: "；"))。请运行 `pini mod tidy`")
        exit(1)
    }
    // 与 runCheckPath 模块分支对齐：run 前先做语义 + 类型层可见性 enforce，
    // 使 `pini run` 同样受 4 级访问控制约束；门禁通过后才执行，与单文件路径同形。
    do {
        let analyzer = SemanticAnalyzer()
        try analyzer.analyze(package: pkg)
        emitSemanticWarnings(analyzer)
        let config = foreignConfigFor(root: path, manifest: manifest)
        let macros = try evaluateForeignMacros(
            symbols: pkg.fileUnits.flatMap { foreignSymbols(in: $0.module) }, config: config)
        let checker = TypeChecker()
        try checker.check(package: pkg, foreignConstantFailures: macros.failures)
        emitCheckerWarnings(checker)
        // 降载会在 checker 弹出作用域之后重推 match scrutinee 的类型，
        // 需持久表兜底（与单文件、emit、compile 三条路径同款）。
        checker.typeInference.environment?.persistAcrossScopesForCodegen = true
        // 模块基准 = 模块根（含 pini.toml 的目录），IO 相对路径以此为根。
        try runIRPackageEngine(
            package: pkg, moduleRoot: path,
            typeInference: checker.typeInference,
            ffiConfig: config, foreignConstants: macros.values, argv: argv)
    } catch {
        printError(formatCLIError(error: error, source: nil)); exit(1)
    }
}

// MARK: - 调试器

/// 从 stdin 读取命令的调试驱动。
struct CLIDebugDriver: DebugDriver {
    func nextCommand(_ event: StopEvent) -> DebugCommand {
        while true {
            print("debug> ", terminator: "")
            guard let line = readLine() else {
                return .quit  // EOF：结束调试会话
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
            let cmd = parts[0].lowercased()
            let arg = parts.count > 1 ? parts[1] : ""
            switch cmd {
            case "c", "continue": return .continue
            case "n", "next": return .stepOver
            case "s", "step": return .stepIn
            case "q", "quit": return .quit
            case "l", "list": return .listBreakpoints
            case "bt", "backtrace": return .backtrace
            case "b", "break":
                if let (file, line) = parseBreakpoint(arg, defaultFile: event.location.fileName) {
                    return .addBreakpoint(fileName: file, line: line)
                }
                print(" usage: b <line> | b <file>:<line>")
                continue
            case "p", "print":
                guard !arg.isEmpty else { print(" usage: p <var>"); continue }
                return .printVariable(arg)
            default:
                print(" unknown command: \(cmd) (c/n/s/q/b/l/p/bt)")
                continue
            }
        }
    }

    private func parseBreakpoint(_ arg: String, defaultFile: String) -> (String, Int)? {
        let comps = arg.split(separator: ":").map(String.init)
        if comps.count == 2, let line = Int(comps[1]) {
            return (comps[0], line)
        }
        if comps.count == 1, let line = Int(comps[0]) {
            return (defaultFile, line)
        }
        return nil
    }
}

/// 源码级调试入口：单 `.pini` 文件或含 `pini.toml` 的目录/模块均可。
func runDebugPath(_ path: String) {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        printError("Error: 路径不存在：\(path)"); exit(1)
    }
    if isDir.boolValue {
        runDebugDirectory(path)
    } else {
        runDebugFile(path)
    }
}

// 单文件调试：直接解析并用 SourceMap(sources:) 承载该文件源码。引擎走 `check → lower → execute`，
// 调试入口是该能力的唯一实现、没有第二条臂可换，故换引擎时必须先把它接上（否则能力净减）。
private func runDebugFile(_ path: String) {
    let source: String
    do { source = try readFile(path) } catch {
        printError("Error: \(error.localizedDescription)"); exit(1)
    }
    let module = parseOrReport(source: source, fileName: path)
    let sources = [path: source]
    // 单文件没有清单：求值器直接给出「缺头文件」失败表，不启动工具链。
    let macros =
        (try? evaluateForeignMacros(symbols: foreignSymbols(in: module), config: .default))
        ?? ForeignMacroEvaluation(values: [], failures: [:])
    let checker = TypeChecker()
    let errors = checker.checkCollecting(
        module: module, foreignConstantFailures: macros.failures)
    guard errors.isEmpty else {
        printError(
            errors.map { ErrorFormatter.formatTypeError($0, source: source) }
                .joined(separator: "\n"))
        exit(1)
    }
    emitCheckerWarnings(checker)
    checker.typeInference.environment?.persistAcrossScopesForCodegen = true
    let executor = IRExecutor(programBase: absoluteProgramBase(path))
    startDebugger(
        run: DebugRun(host: executor) {
            let ir = try IRLowerer.lower(
                module: module, typeInference: checker.typeInference,
                foreignConstants: macros.values)
            try executor.run(module: ir)
        }, sources: sources, primaryName: path)
}

// 目录/模块调试：用 FileLoader 载入包，按 `unit.fileName` 收集各文件源码，供 SourceMap 跨文件
// 展示断点上下文；运行时 `SourceLocation.fileName` 为全路径，由 `Debugger.breakpointMatches` 容差匹配。
private func runDebugDirectory(_ path: String) {
    let manifest: ModuleManifest?
    do {
        manifest = try FileLoader.loadManifest(directory: path)
        let pkg = try loadPackageWithGenerated(path: path, manifest: manifest)
        var sources: [String: String] = [:]
        for unit in pkg.fileUnits {
            if let src = try? readFile(unit.fileName) {
                sources[unit.fileName] = src
            }
        }
        let config = foreignConfigFor(root: path, manifest: manifest)
        let macros = try evaluateForeignMacros(
            symbols: pkg.fileUnits.flatMap { foreignSymbols(in: $0.module) },
            config: config)
        let checker = TypeChecker()
        try checker.check(package: pkg, foreignConstantFailures: macros.failures)
        emitCheckerWarnings(checker)
        checker.typeInference.environment?.persistAcrossScopesForCodegen = true
        let executor = IRExecutor(
            programBase: absoluteProgramBase(path),
            ffiConfig: config)
        startDebugger(
            run: DebugRun(host: executor) {
                let ir = try IRLowerer.lower(
                    package: pkg, typeInference: checker.typeInference,
                    foreignConstants: macros.values)
                try executor.run(module: ir)
            }, sources: sources, primaryName: sources.keys.first ?? path)
    } catch {
        printError(formatCLIError(error: error, source: nil))
        exit(1)
    }
}

// 装配一次调试会话：入参是 `DebugRun` 而非具体引擎，装配只认协议面与「开始跑」的动作，
// 故同一份样板同时服务两条输入形状，换默认引擎时这里不动——引擎由调用方选并随启动动作交进来。
private func startDebugger(run: DebugRun, sources: [String: String], primaryName: String) {
    let debugger = Debugger(driver: CLIDebugDriver())
    debugger.stopAtEntry = true
    debugger.sourceMap = SourceMap(sources: sources)
    run.host.debugHook = { ctx in
        try debugger.consult(ctx)
    }
    do {
        try run.start()
    } catch is DebuggerError {
        print("调试会话已结束。")
    } catch {
        printError(formatCLIError(error: error, source: sources[primaryName])); exit(1)
    }
}

/// 单文件 check 的结果：诊断行按输出顺序排好，另带一位「有没有阻断性诊断」。
/// 警告与错误混在一个数组会逼调用方按「非空」定退出码 ⇒ 一条未使用变量就让 check 返回 1。
/// 退出码只认这一位；输出顺序与文案不变。
struct FileCheckResult {
    var diagnostics: [String] = []
    var hasBlockingDiagnostics = false
}

/// 单文件收集式 check：返回诊断与阻断位，**不在此处退出**——
/// 供目录逐文件聚合场景复用（见 `runCheckPath`）。
/// 模块里声明的全部外部符号（各 foreign 块摊平）。
func foreignSymbols(in module: Module) -> [ForeignSymbol] {
    module.declarations.flatMap { decl -> [ForeignSymbol] in
        guard case .foreignDecl(let block) = decl else { return [] }
        return block.symbols
    }
}

/// 求值宏常量：没有 `|macro` 的模块不碰工具链，返回值恒空。
/// 单条失败不抛，进失败表随声明留给读点；只有工具链故障才抛。
func evaluateForeignMacros(
    symbols: [ForeignSymbol], config: FFIConfig
) throws -> ForeignMacroEvaluation {
    guard symbols.contains(where: { $0.flags.contains("macro") }) else {
        return ForeignMacroEvaluation(values: [], failures: [:])
    }
    return try ForeignMacroEvaluator.evaluate(symbols: symbols, config: config)
}

/// 未求值的提示行：`check` 通过也要说一声，避免退成 Swift 那种静默跳过。
/// 按名字排序，行数恒为零或一；不进诊断流，不改退出码。
func foreignMacroHintLines(_ failures: [String: ForeignConstantFailure]) -> [String] {
    guard !failures.isEmpty else { return [] }
    let names = failures.keys.sorted()
    return ["注意 \(names.count) 条宏常量未求值：\(names.joined(separator: "、"))。用到时才报错。"]
}

func checkSingleFileDiagnostics(source: String, fileName: String, withStdlib: Bool = true) -> FileCheckResult {
    let module = parseOrReport(source: source, fileName: fileName, withStdlib: withStdlib)

    let analyzer = SemanticAnalyzer()
    let semanticErrors = analyzer.analyzeCollecting(module: module)
    var result = FileCheckResult()
    result.diagnostics = semanticErrors.map {
        ErrorFormatter.formatSemanticError($0, source: source)
    }
    result.hasBlockingDiagnostics = !semanticErrors.isEmpty
    // 语义警告随单文件 check 一并输出（E7 段，弱警告不阻断）。
    for w in analyzer.warnings {
        result.diagnostics.append(renderedWarning(w, source: source))
    }

    // 类型检查阶段：收集模式一次性同报多错；仅在无语义错误时进入，
    // 免得语义层与类型层对同一处重复报。
    if semanticErrors.isEmpty {
        // 单文件没有清单：求值器直接给出「缺头文件」失败表，不启动工具链。
        let macros =
            (try? evaluateForeignMacros(symbols: foreignSymbols(in: module), config: .default))
            ?? ForeignMacroEvaluation(values: [], failures: [:])
        let checker = TypeChecker()
        let typeErrors = checker.checkCollecting(
            module: module, foreignConstantFailures: macros.failures)
        result.diagnostics += typeErrors.map {
            ErrorFormatter.formatTypeError($0, source: source)
        }
        for w in checker.warnings {
            result.diagnostics.append(renderedWarning(w, source: source))
        }
        if typeErrors.isEmpty {
            result.diagnostics += foreignMacroHintLines(macros.failures)
            for w in givenCycleWarnings(module: module, checker: checker) {
                result.diagnostics.append(renderedWarning(w, source: source))
            }
        } else {
            result.hasBlockingDiagnostics = true
        }
    }
    return result
}

func runCheckCommand(source: String, fileName: String, withStdlib: Bool = true) throws {
    let result = checkSingleFileDiagnostics(source: source, fileName: fileName, withStdlib: withStdlib)
    for d in result.diagnostics {
        FileHandle.standardError.write(Data((d + "\n").utf8))
    }
    if result.hasBlockingDiagnostics { exit(1) }
    print("检查通过：\(fileName)")
    CommentStyleHint.emit()
}

// 测试执行通道：同一套收集范围与门禁，两条后端。它只决定最后一步怎么跑（解释器执行 / 发射后运行），
// 不影响「收集哪些」与「门禁怎么做」——那两件事两条通道共用同一份代码，否则「两后端一致」没有载体。
enum TestChannel {
    case interpreter
    case llvm

    /// 消息里要用的子命令名 —— 提示得说对用户刚敲的那一个。
    var commandName: String {
        switch self {
        case .interpreter: return "test"
        case .llvm: return "test-llvm"
        }
    }
}

// 测试执行的收窄选项：位置参数至多一个（文件 / 目录 / 工作区根），`--filter` 按测试名子串收窄，
// `--skip` 在同一面上排除；两者可同时给，先筛选后排除。`--skip` 可重复，空值忽略。
struct TestInvocation {
    let path: String?
    let filter: String?
    let skip: [String]
    /// 工作区分片：只跑点名的包，装载仍按整个工作区；空表示整片。
    let packages: [String]
}

func parseTestInvocation(_ args: [String]) -> TestInvocation {
    var path: String?
    var filter: String?
    var skip: [String] = []
    var packages: [String] = []
    var cursor = 2
    while cursor < args.count {
        let argument = args[cursor]
        if argument == "--filter" {
            guard cursor + 1 < args.count else {
                printError("Error: --filter 需要一个参数")
                exit(2)
            }
            filter = args[cursor + 1]
            cursor += 2
            continue
        }
        if argument.hasPrefix("--filter=") {
            filter = String(argument.dropFirst("--filter=".count))
            cursor += 1
            continue
        }
        if argument == "--skip" {
            guard cursor + 1 < args.count else {
                printError("Error: --skip 需要一个参数")
                exit(2)
            }
            skip.append(args[cursor + 1])
            cursor += 2
            continue
        }
        if argument.hasPrefix("--skip=") {
            skip.append(String(argument.dropFirst("--skip=".count)))
            cursor += 1
            continue
        }
        if argument == "--package" {
            guard cursor + 1 < args.count else {
                printError("Error: --package 需要一个包名")
                exit(2)
            }
            packages.append(args[cursor + 1])
            cursor += 2
            continue
        }
        if argument.hasPrefix("--package=") {
            packages.append(String(argument.dropFirst("--package=".count)))
            cursor += 1
            continue
        }
        guard !argument.hasPrefix("-") else {
            printError("Error: 未知选项 \(argument)")
            exit(2)
        }
        guard path == nil else {
            printError("Error: 多余的参数 \(argument)")
            exit(2)
        }
        path = argument
        cursor += 1
    }
    let normalized = (filter?.isEmpty ?? true) ? nil : filter
    let skipList = skip.filter { !$0.isEmpty }
    return TestInvocation(
        path: path, filter: normalized, skip: skipList,
        packages: packages.filter { !$0.isEmpty })
}

// `pini test [path]`：收集顶级 `|test` 逐条执行并汇总；path 可为工作区根、模块、目录或文件。
// 工作区根按 `[[test]]` target 的拓扑序执行；模块内可再用路径收窄（显式路径可加回 `[build] exclude`）。
// 全通过 0、有失败测试 1、文件/解析/框架/收集错误 2。
func runTestPath(
    _ path: String?, filter: String? = nil, skip: [String] = [], packages: [String] = [],
    channel: TestChannel = .interpreter
) {
    do {
        // 工作区根先于模块根判定：根清单本身就是测试收集单位，不按单模块装载。
        if let plan = try WorkspaceBuilder.plan(
            rootDirectory: path ?? FileManager.default.currentDirectoryPath)
        {
            try runWorkspaceTests(
                plan: plan, rootLabel: path ?? ".", filter: filter, skip: skip,
                packages: packages, channel: channel)
            return
        }
        // 分片只在工作区成立：模块模式不收集邻居包的让位主张，切出来的片与整片不同源。
        guard packages.isEmpty else {
            printError("Error: --package 只在工作区根上生效；模块、目录与文件用路径收窄")
            exit(2)
        }

        // 无参：收集当前目录所属模块根
        guard let path = path else {
            let cwd = FileManager.default.currentDirectoryPath
            guard let root = try FileLoader.locateModuleRoot(for: cwd) else {
                printError("Error: \(cwd) 不属于任何模块（向上未找到清单）；请在模块内运行 `pini \(channel.commandName)`，或显式指定路径")
                exit(1)
            }
            try runModuleTests(
                moduleRoot: root, scopePath: nil, filter: filter, skip: skip, channel: channel)
            return
        }

        let abs = URL(fileURLWithPath: path).standardized.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: abs, isDirectory: &isDir) else {
            printError("Error: 路径不存在：\(path)")
            exit(1)
        }

        // 模块内（文件或目录）：模块模式
        if let root = try FileLoader.locateModuleRoot(for: abs) {
            try runModuleTests(
                moduleRoot: root, scopePath: abs, filter: filter, skip: skip, channel: channel)
            return
        }

        if isDir.boolValue {
            // 模块外目录：聚合为包后全量收集（隐式根模块兜底）
            let pkg = try FileLoader.loadDirectory(path: abs)
            try gateAndRunTests(
                pkg: pkg, scope: nil, scopeLabel: nil, ffiConfig: .default,
                programBase: absoluteProgramBase(abs), filter: filter, skip: skip, channel: channel)
            return
        }

        // 模块外单文件：走单文件测试，不加载包清单。
        try runSingleFileTests(path: abs, filter: filter, skip: skip, channel: channel)
    } catch let err as SemanticError {
        handleSemanticError(err); exit(1)
    } catch let err as TypeError {
        handleTypeError(err); exit(1)
    } catch {
        printError(formatCLIError(error: error, source: nil))
        exit(2)
    }
}

/// 工作区测试入口：发现与执行在 `WorkspaceTestRunner`，这里只呈现报告并落退出码。
private func runWorkspaceTests(
    plan: WorkspaceBuildPlan, rootLabel: String, filter: String?, skip: [String],
    packages: [String], channel: TestChannel
) throws {
    guard channel == .interpreter else {
        throw SharedBuildError(
            message: "工作区测试聚合走解释器通道；单模块原生测试请用 `pini test-llvm <path>`")
    }
    let report = try WorkspaceTestRunner.run(
        plan: plan, filter: filter, skip: skip, packages: packages)
    for suite in report.suites {
        for warning in suite.warnings { emitSemanticWarning(warning) }
    }
    print(report.rendered(rootLabel: rootLabel))
    if report.failed > 0 { exit(1) }
}

/// 模块模式测试：整包加载（`[build] exclude` 生效）、显式路径加回、收集范围限定。
private func runModuleTests(
    moduleRoot: String, scopePath: String?, filter: String?, skip: [String],
    channel: TestChannel
) throws {
    let manifest = try FileLoader.loadManifest(directory: moduleRoot)
    var pkg = try loadPackageWithGenerated(path: moduleRoot, manifest: manifest)

    var scope: ((String) -> Bool)? = nil
    var scopeLabel: String? = nil
    if let sp = scopePath {
        // 收集范围限定显式路径（文件或目录）
        scope = { $0 == sp || $0.hasPrefix(sp + "/") }
        scopeLabel = sp
        // 显式路径加回：若该路径下的源文件未进包（整体被 `[build] exclude` 排除），逐文件补载
        let covered = pkg.fileUnits.contains { $0.fileName == sp || $0.fileName.hasPrefix(sp + "/") }
        if !covered {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: sp, isDirectory: &isDir), isDir.boolValue {
                let files = try FileManager.default.subpathsOfDirectory(atPath: sp)
                    .filter { $0.hasSuffix(LangConfig.sourceSuffix) && !$0.contains("__MACOSX") && !FileLoader.isInsideDotPath($0) }  // R5 点前缀不扫描
                    .sorted()
                for rel in files {
                    let full = (sp as NSString).appendingPathComponent(rel)
                    let unit = try FileLoader.loadFile(path: full)
                    pkg = Package(name: pkg.name, fileUnits: pkg.fileUnits + unit.fileUnits)
                }
            } else {
                let unit = try FileLoader.loadFile(path: sp)
                pkg = Package(name: pkg.name, fileUnits: pkg.fileUnits + unit.fileUnits)
            }
        }
    }

    try gateAndRunTests(
        pkg: pkg, scope: scope, scopeLabel: scopeLabel,
        ffiConfig: foreignConfigFor(root: moduleRoot, manifest: manifest),
        programBase: absoluteProgramBase(moduleRoot), filter: filter, skip: skip, channel: channel)
}

/// 语义/类型门禁（整包，与 `check` 目录模式同口径）→ 包级测试 → 汇总报告。
///
/// `channel` 只影响最后怎么跑；门禁、报告首行与「跑哪些」的收窄两条通道同规。
private func gateAndRunTests(
    pkg: Package, scope: ((String) -> Bool)?, scopeLabel: String?,
    ffiConfig: FFIConfig, programBase: String? = nil,
    filter: String? = nil, skip: [String] = [], channel: TestChannel = .interpreter
) throws {
    emitLexerWarnings(pkg.warnings)
    do {
        let analyzer = SemanticAnalyzer()
        try analyzer.analyze(package: pkg)
        emitSemanticWarnings(analyzer)
        let macros = try evaluateForeignMacros(
            symbols: pkg.fileUnits.flatMap { foreignSymbols(in: $0.module) },
            config: ffiConfig)
        let checker = TypeChecker()
        try checker.check(package: pkg, foreignConstantFailures: macros.failures)
        emitCheckerWarnings(checker)
    } catch let err as SemanticError {
        handleSemanticError(err); exit(1)
    } catch let err as TypeError {
        handleTypeError(err); exit(1)
    }

    // 报告首行：两条通道是**同一个字符串** —— 解释器打印它，LLVM 把它交给产物自己打印。
    //  注意  两边各拼一次就迟早会不一致，故这里只拼一处。
    let header: String
    if let label = scopeLabel {
        header = "测试目标: 模块 \(pkg.name)（\(pkg.fileUnits.count) 个文件，范围 \(label)）"
    } else {
        header = "测试目标: 模块 \(pkg.name)（\(pkg.fileUnits.count) 个文件）"
    }

    // 测试运行注入程序基准（模块根 / 显式目录），IO 相对路径与 run 一致。
    let runner = ProgramRunner(ffiConfig: ffiConfig, programBase: programBase)

    switch channel {
    case .interpreter:
        let results = try runner.runTests(
            package: pkg, fileScope: scope, nameFilter: filter, nameSkip: skip)
        if results.isEmpty {
            if let filter, !skip.isEmpty { reportAllSkipped(filter: filter, skip: skip) }
            if let filter { reportEmptyFilter(filter) }
        }
        print(header)
        var passed = 0, failed = 0
        for r in results {
            if r.passed {
                passed += 1
                print(" ✓ \(r.name)")
            } else {
                failed += 1
                print(" ✗ \(r.name)\(r.positionLabel): \(r.message)")
            }
        }
        if results.isEmpty { print(" （未找到 |test 测试函数）") }
        print("结果: \(passed) 通过, \(failed) 失败")
        if failed > 0 { exit(1) }

    case .llvm:
        //  重要  降载走 `lowerTests` —— 与上面那条通道**同一份**降载（理由见它的注释）。
        let lowered = try runner.lowerTests(package: pkg)
        try emitAndRunLLVMTests(
            module: lowered, fileScope: scope, header: header, programBase: programBase,
            ffiConfig: ffiConfig, nameFilter: filter, nameSkip: skip)
    }
}

/// 筛选后一条测试都不剩：按框架错落码，不能让空跑读成通过。
private func reportEmptyFilter(_ filter: String) -> Never {
    printError("Error: 没有测试名匹配筛选条件 '\(filter)'")
    exit(2)
}

/// 筛选命中、却被跳过名单全数排空：同样落框架错，消息要说出是跳过造成的。
private func reportAllSkipped(filter: String? = nil, skip: [String]) -> Never {
    let listed = skip.map { "'\($0)'" }.joined(separator: " ")
    if let filter {
        printError("Error: 筛选与跳过之后没有测试可跑（--filter '\(filter)'，--skip \(listed)）")
    } else {
        printError("Error: 跳过之后没有测试可跑（--skip \(listed)）")
    }
    exit(2)
}

/// 模块外单文件测试：直接解析该文件、跑其 `|test` 函数，不加载包。
private func runSingleFileTests(
    path: String, filter: String? = nil, skip: [String] = [],
    channel: TestChannel = .interpreter
) throws {
    let source = try readFile(path)
    let checkResult = checkSingleFileDiagnostics(source: source, fileName: path)
    for d in checkResult.diagnostics {
        FileHandle.standardError.write(Data((d + "\n").utf8))
    }
    if checkResult.hasBlockingDiagnostics { exit(1) }
    let module = FrontEnd.assemble(module: try FrontEnd.parse(source: source, fileName: path))
    // 单文件测试若位于含清单的模块内，加载其 `[ffi]` 配置，使 foreign 块经 search_paths
    // 解析到项目内依赖（如 vendored lib/），而不依赖 cwd 或系统库。
    let dir = (path as NSString).deletingLastPathComponent
    let manifest = try? FileLoader.loadManifest(directory: dir)
    // 单文件测试基准 = 该文件所在目录。
    let runner = ProgramRunner(
        ffiConfig: manifest?.ffi ?? .default,
        programBase: absoluteProgramBase(path))

    // 报告首行：两条通道同一个字符串（同 `gateAndRunTests` 的理由）。
    let header = "测试文件: \(path)"

    switch channel {
    case .interpreter:
        let results = try runner.runTests(module: module, nameFilter: filter, nameSkip: skip)
        if results.isEmpty {
            if let filter, !skip.isEmpty { reportAllSkipped(filter: filter, skip: skip) }
            if let filter { reportEmptyFilter(filter) }
        }
        var passed = 0, failed = 0
        print(header)
        for r in results {
            if r.passed {
                passed += 1
                print(" ✓ \(r.name)")
            } else {
                failed += 1
                print(" ✗ \(r.name)\(r.positionLabel): \(r.message)")
            }
        }
        if results.isEmpty { print(" （未找到 |test 测试函数）") }
        print("结果: \(passed) 通过, \(failed) 失败")
        if failed > 0 { exit(1) }

    case .llvm:
        let lowered = try runner.lowerTests(module: module)
        try emitAndRunLLVMTests(
            module: lowered, fileScope: nil, header: header,
            programBase: absoluteProgramBase(path),
            ffiConfig: manifest?.ffi, nameFilter: filter, nameSkip: skip)
    }
}

// LLVM 通道的测试运行：发射（测试模式）→ 建链 → 运行 → 退出码透传。本函数不产出报告，
// 报告由产物自己给出（发射侧按测试模式合成），故它只剩落盘 `.ll`、调 clang、交子进程状态三件事。
// 退出码必须透传（丢掉会让 abort 被读成 rc=0、判据恒绿）；测试模式允许模块无 `main`，入口由发射器合成。
func emitAndRunLLVMTests(
    module: IRModule, fileScope: ((String) -> Bool)?, header: String, programBase: String?,
    ffiConfig: FFIConfig? = nil, nameFilter: String? = nil, nameSkip: [String] = []
) throws {
    // 选中面：与解释器同规 —— 按文件收窄的是**跑哪些**， 行不通  不是「能看到什么」。
    //  注意  清单顺序即执行顺序；取不到时（`fileScope` 为空）为 nil，由发射器按模块声明序全收。
    try IRValidator.check(module)
    let scoped: [String]? = fileScope.map { scope in
        module.functions.filter { $0.isTest && scope($0.sourceFile) }.map { $0.name }
    }
    // 名字筛选与跳过在同一份清单上先后生效；收窄后为空必须落成框架错，不能发射一个空跑驱动器。
    let selection: [String]?
    if nameFilter != nil || !nameSkip.isEmpty {
        let base = scoped ?? module.functions.filter(\.isTest).map(\.name)
        let names = base.filter {
            ProgramRunner.selectsTest(name: $0, nameFilter: nameFilter, nameSkip: nameSkip)
        }
        if names.isEmpty {
            if let nameFilter, !nameSkip.isEmpty {
                reportAllSkipped(filter: nameFilter, skip: nameSkip)
            }
            if let nameFilter { reportEmptyFilter(nameFilter) }
            reportAllSkipped(skip: nameSkip)
        }
        selection = names
    } else {
        selection = scoped
    }
    let emitter = IREmitter()
    emitter.programBase = programBase
    emitter.testReportHeader = header
    emitter.testSelection = selection
    let ir = try emitter.emit(module: module)

    let tmpIR = "/tmp/pini_\(UUID().uuidString).ll"
    let tmpBin = "/tmp/pini_\(UUID().uuidString)"
    try ir.write(toFile: tmpIR, atomically: true, encoding: .utf8)
    // 调试出口：把测试模式的产物留一份（与本文件既有 `PINI_RUNTIME_LIB` / 借助 `PINI_LLVM_BIN`
    // 的惯例同规）。 注意  存在的理由很具体：本通道的产物是**合成**出来的（驱动器 + 入口），
    // 出问题时 clang 的报错只给行号，而临时文件随后就被删了 —— 没有这一手就只能靠猜。
    if let keep = ProcessInfo.processInfo.environment["PINI_TEST_LLVM_IR"] {
        try? ir.write(toFile: keep, atomically: true, encoding: .utf8)
    }
    defer {
        try? FileManager.default.removeItem(atPath: tmpIR)
        try? FileManager.default.removeItem(atPath: tmpBin)
    }

    guard let clang = LLVMToolchain.clangPath else {
        throw NSError(
            domain: "ToolchainError", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "clang not found. Install LLVM (e.g. `brew install llvm`) or set PINI_LLVM_BIN."])
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: clang)
    var clangArgs = ["-o", tmpBin, tmpIR]
    if let dylib = runtimeLibraryPath() {
        let dir = (dylib as NSString).deletingLastPathComponent
        clangArgs.insert(contentsOf: ["-L\(dir)", "-lPiniRuntime", "-Wl,-rpath,\(dir)"], at: 0)
    }
    // 测试跑在 LLVM 通道上时，foreign 符号同样要靠清单里的 `libs` 落定。
    let foreign = foreignLinkArguments(ffiConfig)
    if !foreign.isEmpty { clangArgs.insert(contentsOf: foreign, at: 0) }
    process.arguments = clangArgs
    let pipe = Pipe()
    process.standardError = pipe
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        let data = pipe.fileHandleForReading.readAllData()
        let err = String(data: data, encoding: .utf8) ?? ""
        throw NSError(
            domain: "CompileError", code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "clang failed: \(err)"])
    }

    let run = Process()
    run.executableURL = URL(fileURLWithPath: tmpBin)
    try run.run()
    run.waitUntilExit()
    exit(childExitStatus(of: run))
}

// check / build 接收文件或目录：文件 → 单文件收集式 check；目录含 `pini.toml` → 显式多文件模块，
// 跨文件 analyze/check 首个错误即报；目录无清单 → 逐 `.pini` 独立 check，并跳过嵌套模块子目录。
func runCheckPath(_ path: String, withStdlib: Bool = true) {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        printError("Error: 路径不存在：\(path)")
        exit(1)
    }

    if !isDir.boolValue {
        let source: String
        do { source = try readFile(path) } catch {
            printError("Error: \(error.localizedDescription)"); exit(1)
        }
        do {
            try runCheckCommand(source: source, fileName: path, withStdlib: withStdlib)
        } catch {
            if !diagnosticRow(error) { printError("Error: \(error.localizedDescription)") }
            exit(1)
        }
        return
    }

    // —— 目录 ——
    // 工作区根先于单包判定：根清单本身是检查单位，按拓扑序逐包检查并比对接口记录。
    do {
        if let workspace = try WorkspaceBuilder.plan(rootDirectory: path) {
            checkWorkspace(workspace, withStdlib: withStdlib)
            return
        }
    } catch {
        if !diagnosticRow(error) { printError(formatCLIError(error: error, source: nil)) }
        exit(1)
    }
    let manifest: ModuleManifest?
    do { manifest = try FileLoader.loadManifest(directory: path) } catch {
        if !diagnosticRow(error) { printError(formatCLIError(error: error, source: nil)) }
        exit(1)
    }

    if let manifest = manifest {
        // 显式多文件模块
        let pkg: Package
        do { pkg = try loadPackageWithGenerated(path: path, manifest: manifest, withStdlib: withStdlib) } catch {
            if !diagnosticRow(error) { printError(formatCLIError(error: error, source: nil)) }
            exit(1)
        }
        // build 漂移检查（run 同款；仅对采用依赖通道的清单生效）。
        let driftResult = Result {
            try ModuleToolchain.checkRequireImportAlignment(
                rootDir: absoluteProgramBase(path), manifest: manifest, package: pkg)
        }
        if case .success(.some(let drift)) = driftResult, drift.hasDrift {
            var parts: [String] = []
            if !drift.missingInRequire.isEmpty {
                parts.append("import 了但 [require] 缺失：\(drift.missingInRequire.joined(separator: ", "))")
            }
            if !drift.extraInRequire.isEmpty {
                parts.append("[require] 有但未 import：\(drift.extraInRequire.joined(separator: ", "))")
            }
            printError("Error: 依赖清单与代码漂移——\(parts.joined(separator: "；"))。请运行 `pini mod tidy`")
            exit(1)
        }
        emitLexerWarnings(pkg.warnings)
        do {
            let analyzer = SemanticAnalyzer()
            try analyzer.analyze(package: pkg)
            emitSemanticWarnings(analyzer)
            // 先求值再检查：未求值的宏只在使用点报，检查期要能读到失败表。
            // 失败不抛，未使用即零诊断；通过后补一行提示，避免静默。
            let macros = try evaluateForeignMacros(
                symbols: pkg.fileUnits.flatMap { foreignSymbols(in: $0.module) },
                config: foreignConfigFor(root: path, manifest: manifest))
            let checker = TypeChecker()
            try checker.check(package: pkg, foreignConstantFailures: macros.failures)
            emitCheckerWarnings(checker)
            for warning in givenCycleWarnings(package: pkg, checker: checker) {
                emitSemanticWarning(warning)
            }
            print("检查通过（模块 \(pkg.name)，\(pkg.fileUnits.count) 个文件）：\(path)")
            for line in foreignMacroHintLines(macros.failures) { print(line) }
            CommentStyleHint.emit()
        } catch let err as SemanticError {
            handleSemanticError(err); exit(1)
        } catch let err as TypeError {
            handleTypeError(err); exit(1)
        } catch {
            if !diagnosticRow(error) { printError("Error: \(error.localizedDescription)") }
            exit(1)
        }
        return
    }

    // 无清单：独立程序逐文件 check
    let fm = FileManager.default
    let files: [String]
    do {
        files = try fm.subpathsOfDirectory(atPath: path)
            .filter { $0.hasSuffix(LangConfig.sourceSuffix) && !$0.contains("__MACOSX") && !FileLoader.isInsideDotPath($0) }  // R5 点前缀不扫描
            .filter { !isInsideNestedModule($0, root: path) }
            .sorted()
    } catch {
        printError("Error: \(error.localizedDescription)"); exit(1)
    }

    var failed: [String] = []
    for rel in files {
        let full = (path as NSString).appendingPathComponent(rel)
        let source: String
        do {
            source = try readFile(full)
        } catch {
            let base = (full as NSString).lastPathComponent
            failed.append(base)
            FileHandle.standardError.write(Data(("\(base): 读取失败：\(error.localizedDescription)\n").utf8))
            continue
        }
        let fileName = (full as NSString).lastPathComponent
        let checkResult = checkSingleFileDiagnostics(source: source, fileName: fileName, withStdlib: withStdlib)
        if !checkResult.diagnostics.isEmpty {
            for d in checkResult.diagnostics {
                FileHandle.standardError.write(Data(("\(fileName): " + d + "\n").utf8))
            }
        }
        if checkResult.hasBlockingDiagnostics { failed.append(fileName) }
    }
    if !failed.isEmpty { exit(1) }
    print("检查通过（\(files.count) 个独立文件）：\(path)")
    CommentStyleHint.emit()
}

/// 判断某 `.pini`（相对路径）是否位于「含自身 pini.toml 的嵌套模块目录」内；
/// 若是则其归属该嵌套模块，父级目录的逐文件 check 应跳过，避免误报未定义符号。
private func isInsideNestedModule(_ relativePiniPath: String, root: String) -> Bool {
    var dir = (root as NSString).appendingPathComponent(
        (relativePiniPath as NSString).deletingLastPathComponent)
    while dir != root {
        if FileManager.default.fileExists(
            atPath: (dir as NSString).appendingPathComponent("pini.toml"))
        {
            return true
        }
        let parent = (dir as NSString).deletingLastPathComponent
        if parent == dir { break }
        dir = parent
    }
    return false
}

/// 入口要求的三种口径：`main` 只有「要落地成进程」时才必需，库模块没有它是常态。
/// 判「是不是库」只看 export 块里有没有 `|c` 条目 —— 那是模块对外发布 C 面的唯一声明。
private enum EntryPolicy {
    /// 可执行程序：`compile` 与 `run-llvm` 都要跑起来，缺 `main` 就到不了。
    case required
    /// 发布面：带 `|c` 条目时放行，其余模块照旧要求入口，免得漏写 `main` 的程序安静出产物。
    case waivedForLibrary
    /// 共享库：产物是库，与模块内容无关。
    case notRequired

    func requiresMain(hasCSurface: Bool) -> Bool {
        switch self {
        case .required:
            return true
        case .waivedForLibrary:
            return !hasCSurface
        case .notRequired:
            return false
        }
    }
}

/// 模块里有没有 `|c` 条目：这是「算不算 C 库」的唯一判据，单文件与包共用。
private func hasCSurface(_ exports: [ExportDecl]) -> Bool {
    exports.contains { block in
        block.entries.contains { $0.target == .c }
    }
}

/// LLVM 管线先类型检查，再以类型推断结果降载到 IR：零类型信息的 codegen 解构不了 Optional.some。
/// 与解释器同一套静态校验；类型错误一次性同报并退出（同 `runCheckCommand` 的收集模式）。
/// - Parameter policy: 入口要求，由命令决定；判据见 `EntryPolicy`。
private func lowerSingleFile(
    source: String, fileName: String, policy: EntryPolicy
) throws -> IRModule {
    let module = parseOrReport(source: source, fileName: fileName)
    // 语义层先过：它管捕获声明、未定义名与可见性，与 `check` 的顺序相同。
    // 只在某个后端前跑就成不了检查，只会掩盖 E3-008 这类后端差异。
    let analyzer = SemanticAnalyzer()
    let semanticErrors = analyzer.analyzeCollecting(module: module)
    if !semanticErrors.isEmpty {
        for e in semanticErrors {
            FileHandle.standardError.write(
                Data((ErrorFormatter.formatSemanticError(e, source: source) + "\n").utf8))
        }
        exit(1)
    }
    let macros = try evaluateForeignMacros(
        symbols: foreignSymbols(in: module), config: .default)
    let checker = TypeChecker()
    let typeErrors = checker.checkCollecting(
        module: module, foreignConstantFailures: macros.failures)
    if !typeErrors.isEmpty {
        for e in typeErrors {
            FileHandle.standardError.write(Data((ErrorFormatter.formatTypeError(e, source: source) + "\n").utf8))
        }
        exit(1)
    }
    emitCheckerWarnings(checker)
    // 开启持久表兜底：codegen 重推 match scrutinee 类型时不受 check 后作用域 pop 影响。
    checker.typeInference.environment?.persistAcrossScopesForCodegen = true
    let irModule = try IRLowerer.lower(
        module: module, typeInference: checker.typeInference,
        foreignConstants: macros.values,
        requiresMain: policy.requiresMain(hasCSurface: hasCSurface(module.exports)))
    // 结构不变量先过一遍：后端读 IR 时按它们取槽、取字段、取用例，破了就是进程信号而不是诊断。
    try IRValidator.check(irModule)
    return irModule
}

/// - Parameter policy: 入口要求，与 `lowerSingleFile` 同一口径。
private func typeCheckThenGenerate(
    source: String, fileName: String, policy: EntryPolicy, backend: any PiniBackend = IREmitter()
) throws -> String {
    let irModule = try lowerSingleFile(source: source, fileName: fileName, policy: policy)
    // 注入程序基准，与解释器同规则。需要它的通道自己覆写，其余保持默认。
    backend.setProgramBase(absoluteProgramBase(fileName))
    return try backend.emit(module: irModule)
}

func runEmitCommand(
    source: String, fileName: String, outputPath: String?, backend: any PiniBackend = IREmitter()
) throws {
    // 发布面两种模块都收：程序有 `main`，库有 `|c` 条目，各自都是完整声明，故按内容判入口。
    let ir = try typeCheckThenGenerate(
        source: source, fileName: fileName, policy: .waivedForLibrary, backend: backend)

    if let out = outputPath {
        try ir.write(toFile: out, atomically: true, encoding: .utf8)
    } else {
        print(ir)
    }
}

// `path` 若在含清单的模块内（所在目录或上层有 `pini.toml`），把整个模块载为 `Package`，
// 与 `pini run <dir>` 同一入口；裸文件或目录路径返回 nil。向上查找与检查器同规，命中时一并交出模块根。
private func loadOwningPackageIfModule(path: String) throws -> (package: Package, moduleRoot: String)? {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
        !isDir.boolValue
    else { return nil }
    guard let moduleRoot = try FileLoader.locateModuleRoot(for: path) else { return nil }
    let manifest = try FileLoader.loadManifest(directory: moduleRoot)
    return try (loadPackageWithGenerated(path: moduleRoot, manifest: manifest), moduleRoot)
}

// 包级 IR 发射：语义 → 类型检查 → `IRLowerer.lower(package:)` → IREmitter。
// 可见性已由检查器裁定，IR 通道不再重复校验。`moduleRoot` 是包自身目录，整个包作为一个单元降载。
private func runIRPackageEmit(
    package: Package, moduleRoot: String, outputPath: String?,
    backend: any PiniBackend = IREmitter()
) throws {
    let irModule = try lowerPackage(package: package, moduleRoot: moduleRoot, policy: .waivedForLibrary)
    // 模块基准 = 模块根，与解释器模块路径一致。
    backend.setProgramBase(absoluteProgramBase(moduleRoot))
    let ir = try backend.emit(module: irModule)
    if let out = outputPath {
        try ir.write(toFile: out, atomically: true, encoding: .utf8)
    } else {
        print(ir)
    }
}

/// 包级降载：语义 → 类型 → IR → 结构校验。`emit` 与 `build --shared` 共用这一份 —— 各抄一份就会在
/// 「少一次语义分析」这类分叉上静默漂移，而两条命令读的必须是同一棵树。
/// - Parameter policy: 入口要求，与 `lowerSingleFile` 同一口径。
private func lowerPackage(
    package: Package, moduleRoot: String, policy: EntryPolicy
) throws -> IRModule {
    let analyzer = SemanticAnalyzer()
    try analyzer.analyze(package: package)
    let config = foreignConfigFor(
        root: moduleRoot, manifest: try? FileLoader.loadManifest(directory: moduleRoot))
    let macros = try evaluateForeignMacros(
        symbols: package.fileUnits.flatMap { foreignSymbols(in: $0.module) }, config: config)
    let checker = TypeChecker()
    try checker.check(package: package, foreignConstantFailures: macros.failures)
    emitCheckerWarnings(checker)
    // 与单文件管线同一份持久表兜底。
    checker.typeInference.environment?.persistAcrossScopesForCodegen = true
    let irModule = try IRLowerer.lower(
        package: package, typeInference: checker.typeInference,
        foreignConstants: macros.values,
        requiresMain: policy.requiresMain(
            hasCSurface: package.fileUnits.contains { hasCSurface($0.module.exports) }))
    try IRValidator.check(irModule)
    return irModule
}

/// 装载包并接上计划里的生成模块。需要看见生成声明的命令都走这里：
/// `.build` 路径只在生成模块装载器里拼一份，命令层不自行拼。
func loadPackageWithGenerated(path: String, manifest: ModuleManifest?, withStdlib: Bool = true) throws -> Package {
    let package = try FileLoader.loadDirectory(path: path, manifest: manifest, withStdlib: withStdlib)
    return try GeneratedModules.attach(to: package, packageRoot: path)
}

/// 宏求值用的 FFI 配置：清单 `[ffi]` 加上计划里翻译步声明的头文件、包含路径与定义。
/// 生成的 `|macro` 条目值只能来自声明它的那个头文件；两处各抄一份就会各算一套值。
func foreignConfigFor(root: String, manifest: ModuleManifest?) -> FFIConfig {
    let base = manifest?.ffi ?? .default
    guard let layout = try? BuildLayout.locate(packageRoot: root),
        let plan = try? BuildPlan.read(at: layout.planPath, layout: layout),
        let name = manifest?.name
    else { return base }
    return plan.ffiConfig(for: name, base: base)
}

/// `pini build`：先配置（登记翻译步，出计划），再执行（翻译），最后才是发射与链接。
/// 单包在翻译之后仍走 check，工作区根则按计划产出接口、IR 和可执行文件。
func runBuildPath(_ path: String, printPlan: Bool = false, withStdlib: Bool = true) {
    do {
        let configured = try BuildRunner.configure(rootDirectory: path)
        if printPlan {
            guard let configured = configured else {
                print("\(path) 不是包或工作区，没有构建计划")
                return
            }
            print(try configured.plan.render(layout: configured.layout), terminator: "")
            return
        }
        if let configured = configured {
            let report = try BuildRunner.execute(configured)
            for outcome in report.outcomes {
                let output = configured.layout.relativeToRoot(outcome.step.planned.output)
                if outcome.translated {
                    print("已翻译 \(output)（跳过 \(outcome.skipped.count) 条）")
                    for skip in outcome.skipped {
                        printError("  跳过 \(skip.name)：\(skip.reason)")
                    }
                } else {
                    print("未变 \(output)")
                }
            }
            // 宏段在翻译之后写：生成块的 `|macro` 值只能来自刚落盘的头文件与计划步骤。
            let plan = try BuildRunner.recordMacros(report.plan, layout: configured.layout)
            if !plan.macros.isEmpty {
                let unresolved = plan.macros.filter { !$0.isResolved }.count
                print("宏常量 \(plan.macros.count) 条（未求值 \(unresolved)）")
            }
            if !report.plan.steps.isEmpty {
                print(
                    "构建计划 \(configured.layout.relativeToRoot(report.planPath))："
                        + "\(report.plan.steps.count) 条翻译步")
            }
        }
        guard let workspace = try WorkspaceBuilder.plan(rootDirectory: path) else {
            runCheckPath(path, withStdlib: withStdlib)
            return
        }
        try buildWorkspace(workspace, withStdlib: withStdlib)
        CommentStyleHint.emit()
    } catch {
        if !diagnosticRow(error) { printError(formatCLIError(error: error, source: nil)) }
        exit(1)
    }
}

/// 整图校验先于逐 target 发射；任何上游失败都阻止下游产物，避免留下半张构建图。
private struct BuiltPackageSummary: Sendable {
    let name: String
    let source: String
    let interfaceText: String
    let messages: [String]
}

private final class PackageBuildResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Result<BuiltPackageSummary, Error>] = [:]
    func set(_ name: String, _ value: Result<BuiltPackageSummary, Error>) {
        lock.lock()
        values[name] = value
        lock.unlock()
    }
    func get(_ name: String) -> Result<BuiltPackageSummary, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return values[name]
    }
}

private final class TargetBuildResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int: Result<(String, String, [LexerWarning]), Error>] = [:]
    func set(_ index: Int, _ value: Result<(String, String, [LexerWarning]), Error>) {
        lock.lock()
        values[index] = value
        lock.unlock()
    }
    func get(_ index: Int) -> Result<(String, String, [LexerWarning]), Error>? {
        lock.lock()
        defer { lock.unlock() }
        return values[index]
    }
}

private let workspaceBuildLogLock = NSLock()

private func workspacePackageClean(
    _ package: WorkspacePackagePlan, source: String, deps: String,
    previousEntry: WorkspaceBuildCacheEntry?, identity: String
) -> Bool {
    guard let recorded = previousEntry, recorded.identity == identity,
        recorded.source == source, recorded.deps == deps,
        !recorded.interfaceHash.isEmpty
    else { return false }
    for target in package.targets where target.isBuiltByDefault {
        if !FileManager.default.fileExists(atPath: target.irPath) { return false }
        if let executablePath = target.executablePath,
            !FileManager.default.fileExists(atPath: executablePath)
        {
            return false
        }
    }
    guard let interfacePath = package.targets.first(where: { $0.isBuiltByDefault })?.interfacePath,
        let data = try? Data(contentsOf: URL(fileURLWithPath: interfacePath))
    else { return false }
    return WorkspaceBuildDigest.dataDigest(data) == recorded.interfaceHash
}

private func buildWorkspacePackage(
    package: WorkspacePackagePlan, source: String, deps: String,
    previousEntry: WorkspaceBuildCacheEntry?, identity: String,
    withStdlib: Bool, claims: FrontEnd.StdlibClaims?
) -> Result<BuiltPackageSummary, Error> {
    let name = package.name
    if workspacePackageClean(
        package, source: source, deps: deps, previousEntry: previousEntry, identity: identity),
        let interfacePath = package.targets.first(where: { $0.isBuiltByDefault })?.interfacePath,
        let data = try? Data(contentsOf: URL(fileURLWithPath: interfacePath)),
        let text = String(data: data, encoding: .utf8)
    {
        var messages: [String] = []
        for target in package.targets where target.isBuiltByDefault {
            messages.append("未变 \(target.irPath)")
        }
        return .success(
            BuiltPackageSummary(name: name, source: source, interfaceText: text, messages: messages))
    }
    let buildTargets = package.targets.filter(\.isBuiltByDefault)
    do {
        var interfaceText: String = ""
        var messages: [String] = []
        var warnings: [LexerWarning] = []
        if buildTargets.count > 1 {
            let targetResults = TargetBuildResults()
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "pini.package.targets", attributes: .concurrent)
            for (index, target) in buildTargets.enumerated() {
                group.enter()
                queue.async {
                    let outcome = Result<(String, String, [LexerWarning]), Error> {
                        let loaded = try WorkspaceBuilder.load(
                            package: package, target: target, withStdlib: withStdlib, claims: claims)
                        let policy: EntryPolicy =
                            target.kind == .executable ? .required : .notRequired
                        let module = try lowerPackage(
                            package: loaded.package, moduleRoot: package.rootPath, policy: policy)
                        let emitter = IREmitter()
                        emitter.setProgramBase(absoluteProgramBase(package.rootPath))
                        let ir = try emitter.emit(module: module)
                        try writeWorkspaceArtifact(ir, at: target.irPath)
                        var msgs: [String] = []
                        if let executablePath = target.executablePath {
                            try linkWorkspaceExecutable(
                                irPath: target.irPath, outputPath: executablePath,
                                ffiConfig: package.manifest.ffi)
                            msgs.append("已生成 \(executablePath)")
                        }
                        msgs.append("已生成 \(target.irPath)")
                        return (loaded.publicInterface, msgs.joined(separator: "\n"),
                            loaded.package.warnings)
                    }
                    targetResults.set(index, outcome)
                    group.leave()
                }
            }
            group.wait()
            var interfaceFlag = false
            for index in 0..<buildTargets.count {
                guard let outcome = targetResults.get(index) else { continue }
                let value = try outcome.get()
                if !interfaceFlag {
                    interfaceFlag = true
                    interfaceText = value.0
                    warnings = value.2
                    try writeWorkspaceArtifact(value.0, at: buildTargets[index].interfacePath)
                }
                if !value.1.isEmpty { messages.append(value.1) }
            }
        } else if let target = buildTargets.first {
            let loaded = try WorkspaceBuilder.load(
                package: package, target: target, withStdlib: withStdlib, claims: claims)
            let policy: EntryPolicy = target.kind == .executable ? .required : .notRequired
            let module = try lowerPackage(
                package: loaded.package, moduleRoot: package.rootPath, policy: policy)
            let emitter = IREmitter()
            emitter.setProgramBase(absoluteProgramBase(package.rootPath))
            let ir = try emitter.emit(module: module)
            try writeWorkspaceArtifact(ir, at: target.irPath)
            try writeWorkspaceArtifact(loaded.publicInterface, at: target.interfacePath)
            interfaceText = loaded.publicInterface
            warnings = loaded.package.warnings
            if let executablePath = target.executablePath {
                try linkWorkspaceExecutable(
                    irPath: target.irPath, outputPath: executablePath,
                    ffiConfig: package.manifest.ffi)
                messages.append("已生成 \(executablePath)")
            }
            messages.append("已生成 \(target.irPath)")
        }
        workspaceBuildLogLock.lock()
        emitLexerWarnings(warnings)
        workspaceBuildLogLock.unlock()
        return .success(
            BuiltPackageSummary(
                name: name, source: source, interfaceText: interfaceText, messages: messages))
    } catch {
        return .failure(error)
    }
}

private func buildWorkspace(_ plan: WorkspaceBuildPlan, withStdlib: Bool) throws {
    let root = plan.rootPath
    let profile = plan.profile
    let cachePath = WorkspaceBuildCache.path(root: root, profile: profile)
    let previous = WorkspaceBuildCache.read(at: cachePath)
    let previousByName: [String: WorkspaceBuildCacheEntry] = Dictionary(
        uniqueKeysWithValues: (previous?.entries ?? []).map { ($0.name, $0) })
    let layout = BuildLayout(root: root, profile: profile)
    let planDigest = (try? Data(contentsOf: URL(fileURLWithPath: layout.planPath)))
        .map { WorkspaceBuildDigest.dataDigest($0) } ?? ""
    let identity = WorkspaceInterfaceLedger.digest(
        WorkspaceBuildDigest.hostIdentity() + "|stdlib=\(withStdlib)|plan=\(planDigest)")
    let memberNames = Set(plan.packages.map(\.name))
    var sourceMap: [String: String] = [:]
    var directDeps: [String: [String]] = [:]
    for package in plan.packages {
        sourceMap[package.name] = WorkspaceBuildDigest.packageSource(
            rootPath: package.rootPath, profile: profile, name: package.name,
            manifest: package.manifest)
        var deps = Set(package.manifest.require.keys)
        for table in package.manifest.requireTaps.values { deps.formUnion(table.keys) }
        directDeps[package.name] = deps.filter { memberNames.contains($0) }.sorted()
    }
    var waveOf: [String: Int] = [:]
    for package in plan.packages {
        var depth = 0
        for dep in directDeps[package.name] ?? [] {
            if let known = waveOf[dep] { depth = max(depth, known + 1) }
        }
        waveOf[package.name] = depth
    }
    let maxWave = waveOf.values.max() ?? 0
    var waves: [[WorkspacePackagePlan]] = Array(repeating: [], count: maxWave + 1)
    for package in plan.packages { waves[waveOf[package.name] ?? 0].append(package) }
    let claims = withStdlib ? try WorkspaceBuilder.claims(for: plan) : nil
    let results = PackageBuildResults()
    var interfaceHashes: [String: String] = [:]
    var interfaceTexts: [String: String] = [:]
    var sourceDigests: [String: String] = [:]
    var newEntries: [WorkspaceBuildCacheEntry] = []
    for wave in waves {
        if wave.isEmpty { continue }
        var depsByName: [String: String] = [:]
        for package in wave {
            let rows = (directDeps[package.name] ?? []).map {
                "\($0):\(interfaceHashes[$0] ?? "")"
            }
            depsByName[package.name] = rows.joined(separator: ",")
        }
        if wave.count == 1 {
            let package = wave[0]
            results.set(
                package.name,
                buildWorkspacePackage(
                    package: package, source: sourceMap[package.name] ?? "",
                    deps: depsByName[package.name] ?? "",
                    previousEntry: previousByName[package.name], identity: identity,
                    withStdlib: withStdlib, claims: claims))
        } else {
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "pini.workspace.build", attributes: .concurrent)
            for package in wave {
                let source = sourceMap[package.name] ?? ""
                let deps = depsByName[package.name] ?? ""
                let previousEntry = previousByName[package.name]
                group.enter()
                queue.async {
                    let outcome = buildWorkspacePackage(
                        package: package, source: source, deps: deps,
                        previousEntry: previousEntry, identity: identity,
                        withStdlib: withStdlib, claims: claims)
                    results.set(package.name, outcome)
                    group.leave()
                }
            }
            group.wait()
        }
        let waveDepth = waveOf[wave[0].name] ?? 0
        for package in plan.packages where waveOf[package.name] == waveDepth {
            guard let outcome = results.get(package.name) else { continue }
            let built = try outcome.get()
            for message in built.messages {
                workspaceBuildLogLock.lock()
                print(message)
                workspaceBuildLogLock.unlock()
            }
            interfaceTexts[package.name] = built.interfaceText
            sourceDigests[package.name] = built.source
            interfaceHashes[package.name] = WorkspaceInterfaceLedger.digest(built.interfaceText)
            newEntries.append(
                WorkspaceBuildCacheEntry(
                    name: package.name, source: sourceMap[package.name] ?? "",
                    deps: depsByName[package.name] ?? "", identity: identity,
                    interfaceHash: interfaceHashes[package.name] ?? ""))
        }
    }
    try writeInterfaceLedger(plan: plan, texts: interfaceTexts, sources: sourceDigests)
    let cache = WorkspaceBuildCache(profile: profile, entries: newEntries)
    try writeWorkspaceArtifact(cache.render(), at: cachePath)
}

/// 工作区接口记录：按拓扑序写，依赖摘要只取已处理包的条目，故上游接口变化会进下游记录。
private func writeInterfaceLedger(
    plan: WorkspaceBuildPlan, texts: [String: String], sources: [String: String]
) throws {
    var entries: [WorkspaceInterfaceEntry] = []
    var hashes: [String: String] = [:]
    for package in plan.packages {
        guard let text = texts[package.name] else { continue }
        var deps: [WorkspaceInterfaceDep] = []
        for name in package.manifest.require.keys.sorted() {
            if let hash = hashes[name] { deps.append(WorkspaceInterfaceDep(name: name, hash: hash)) }
        }
        let hash = WorkspaceInterfaceLedger.digest(text)
        entries.append(
            WorkspaceInterfaceEntry(
                name: package.name,
                path: ".build/\(plan.profile)/packages/\(package.name)/interface.txt",
                hash: hash,
                source: sources[package.name] ?? "",
                deps: deps))
        hashes[package.name] = hash
    }
    let ledger = WorkspaceInterfaceLedger(profile: plan.profile, entries: entries)
    try writeWorkspaceArtifact(
        ledger.render(),
        at: WorkspaceInterfaceLedger.path(root: plan.rootPath, profile: plan.profile))
}

/// 工作区检查：逐包做语义与类型检查，再按记录判接口漂移。记录缺失是首次检查的常态，不报漂移；
/// 记录只在 build 写，check 只读。
private func checkWorkspace(_ plan: WorkspaceBuildPlan, withStdlib: Bool) {
    var texts: [String: String] = [:]
    var hashes: [String: String] = [:]
    var failures = 0
    var claims: FrontEnd.StdlibClaims? = nil
    if withStdlib {
        do {
            claims = try WorkspaceBuilder.claims(for: plan)
        } catch {
            if !diagnosticRow(error) { printError(formatCLIError(error: error, source: nil)) }
            exit(1)
        }
    }
    for package in plan.packages {
        guard let target = package.targets.first(where: { $0.isBuiltByDefault }) else { continue }
        do {
            let loaded = try WorkspaceBuilder.load(
                package: package, target: target, withStdlib: withStdlib, claims: claims)
            emitLexerWarnings(loaded.package.warnings)
            let analyzer = SemanticAnalyzer()
            try analyzer.analyze(package: loaded.package)
            emitSemanticWarnings(analyzer)
            let checker = TypeChecker()
            // 接口面只收公开名：宏是否求值不影响这份文本，失败表传空。
            try checker.check(package: loaded.package, foreignConstantFailures: [:])
            emitCheckerWarnings(checker)
            texts[package.name] = loaded.publicInterface
            hashes[package.name] = WorkspaceInterfaceLedger.digest(loaded.publicInterface)
        } catch let err as SemanticError {
            handleSemanticError(err)
            failures += 1
        } catch let err as TypeError {
            handleTypeError(err)
            failures += 1
        } catch {
            if !diagnosticRow(error) { printError(formatCLIError(error: error, source: nil)) }
            failures += 1
        }
    }
    if failures > 0 { exit(1) }
    guard
        let recorded = WorkspaceInterfaceLedger.read(
            at: WorkspaceInterfaceLedger.path(root: plan.rootPath, profile: plan.profile))
    else {
        print("工作区检查通过（\(plan.packages.count) 个包，无接口记录）：\(plan.rootPath)")
        CommentStyleHint.emit()
        return
    }
    var drifted = 0
    for package in plan.packages {
        guard let entry = recorded.entries.first(where: { $0.name == package.name }),
            let currentHash = hashes[package.name]
        else { continue }
        if entry.hash != currentHash {
            let snapshot = WorkspaceInterfaceLedger.artifactPath(
                root: plan.rootPath, profile: plan.profile, name: package.name)
            let oldText = (try? String(contentsOfFile: snapshot, encoding: .utf8)) ?? ""
            let detail =
                WorkspaceInterfaceLedger.diffDetail(
                    recorded: oldText, current: texts[package.name] ?? "")
                ?? "接口文本已变更"
            reportInterfaceDrift(package: package.name, detail: detail)
            drifted += 1
        }
        for dep in entry.deps where hashes[dep.name] != dep.hash {
            reportInterfaceDrift(
                package: package.name, detail: "依赖 \(dep.name) 的接口与记录不一致")
            drifted += 1
        }
    }
    if drifted > 0 { exit(1) }
    print("工作区检查通过（\(plan.packages.count) 个包）：\(plan.rootPath)")
    CommentStyleHint.emit()
}

private func reportInterfaceDrift(package name: String, detail: String) {
    let error = WorkspaceInterfaceDriftError(packageName: name, detailText: detail)
    if !diagnosticRow(error) {
        printError(ErrorFormatter.formatDiagnostic(error, source: ""))
    }
}

private func writeWorkspaceArtifact(_ text: String, at path: String) throws {
    let parent = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// 工作区可执行文件必须显式带运行时；缺工具链时不能留下一个无法启动的产物。
private func linkWorkspaceExecutable(
    irPath: String, outputPath: String, ffiConfig: FFIConfig?
) throws {
    guard let clang = LLVMToolchain.clangPath else {
        throw SharedBuildError(message: "clang not found. Install LLVM or set PINI_LLVM_BIN.")
    }
    guard let runtime = runtimeLibraryPath() else {
        throw SharedBuildError(message: "找不到 libPiniRuntime：请与 pini 同目录放置或用 PINI_RUNTIME_LIB 指定")
    }
    let parent = (outputPath as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    let runtimeDir = (runtime as NSString).deletingLastPathComponent
    var arguments = [
        "-o", outputPath, irPath,
        "-L\(runtimeDir)", "-lPiniRuntime", "-Wl,-rpath,\(runtimeDir)",
    ]
    arguments.insert(contentsOf: foreignLinkArguments(ffiConfig), at: 0)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: clang)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardError = pipe
    try process.run()
    let errorData = pipe.fileHandleForReading.readAllData()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw SharedBuildError(
            message: "clang 链接失败（rc=\(process.terminationStatus)）："
                + String(decoding: errorData, as: UTF8.self))
    }
}

// 定位集合运行时动态库：优先 env `PINI_RUNTIME_LIB`，否则取 CLI 可执行文件
// 同级目录的 `libPiniRuntime.{dylib,so}`；找不到返回 nil，调用方据此 best-effort 跳过加载。
private func runtimeLibraryPath() -> String? {
    if let override = ProcessInfo.processInfo.environment["PINI_RUNTIME_LIB"],
        !override.isEmpty, FileManager.default.fileExists(atPath: override)
    {
        return override
    }
    let executable = CommandLine.arguments[0]
    let executableURL = URL(
        fileURLWithPath: executable,
        relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ).standardized
    let dir = executableURL.deletingLastPathComponent().path
    for ext in ["dylib", "so"] {
        let cand = (dir as NSString).appendingPathComponent("libPiniRuntime.\(ext)")
        if FileManager.default.fileExists(atPath: cand) { return cand }
    }
    return nil
}


/// 清单 `[ffi]` 的链接口径。块名不参与：foreign 块名只决定解释器默认加载 `lib<块名>`，
/// 与链接哪几个库无关 —— 库名由 `libs` 显式给出，两者可以脱钩。
/// 没有清单或清单没写 `[ffi]` 时答 nil：没有声明过的库，就没有链接参数可加。
private func foreignConfig(around path: String) throws -> FFIConfig? {
    guard let root = try FileLoader.locateModuleRoot(for: path) else { return nil }
    return try FileLoader.loadManifest(directory: root)?.ffi
}

/// `search_paths` → `-L`（非系统目录另加 rpath），`libs` → `-l`。
/// rpath 只给非系统目录：vendored 库的 install name 常是裸文件名，缺它在编译期看不出来，
/// 运行期才报找不到映像。
private func foreignLinkArguments(_ config: FFIConfig?) -> [String] {
    guard let config else { return [] }
    let systemDirs: Set<String> = ["/usr/lib", "/usr/local/lib"]
    var args: [String] = []
    for dir in config.searchPaths where FileManager.default.fileExists(atPath: dir) {
        args.append("-L\(dir)")
        if !systemDirs.contains(dir) { args.append("-Wl,-rpath,\(dir)") }
    }
    args += config.libs.map { "-l\($0)" }
    return args
}

/// 按 `search_paths` 找 `lib<名称>.{dylib,so}`，与解释器 `FFILoader` 的命名同规。
private func libraryPath(named name: String, in searchPaths: [String]) -> String? {
    for dir in searchPaths {
        for ext in ["dylib", "so"] {
            let candidate = (dir as NSString).appendingPathComponent("lib\(name).\(ext)")
            if FileManager.default.fileExists(atPath: candidate) { return candidate }
        }
    }
    return nil
}

func runCompileCommand(source: String, fileName: String) throws {
    let ir = try typeCheckThenGenerate(source: source, fileName: fileName, policy: .required)

    let tmpIR = "/tmp/pini_\(UUID().uuidString).ll"
    let tmpBin = "/tmp/pini_\(UUID().uuidString)"
    try ir.write(toFile: tmpIR, atomically: true, encoding: .utf8)

    defer {
        try? FileManager.default.removeItem(atPath: tmpIR)
        try? FileManager.default.removeItem(atPath: tmpBin)
    }

    guard let clang = LLVMToolchain.clangPath else {
        throw NSError(
            domain: "ToolchainError", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "clang not found. Install LLVM (e.g. `brew install llvm`) or set PINI_LLVM_BIN."])
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: clang)
    // 并发后端抽象 阶段1：链接集合运行时（best-effort，找不到则跳过——非集合程序无需）。
    var clangArgs = ["-o", tmpBin, tmpIR]
    if let dylib = runtimeLibraryPath() {
        let dir = (dylib as NSString).deletingLastPathComponent
        clangArgs.insert(contentsOf: ["-L\(dir)", "-lPiniRuntime", "-Wl,-rpath,\(dir)"], at: 0)
    }
    // `[ffi]` 声明的外部库：解释器经 dlsym，这里经链接器，两条通道读同一份清单。
    let foreign = foreignLinkArguments(try foreignConfig(around: fileName))
    if !foreign.isEmpty { clangArgs.insert(contentsOf: foreign, at: 0) }
    process.arguments = clangArgs
    let pipe = Pipe()
    process.standardError = pipe

    try process.run()
    process.waitUntilExit()

    if process.terminationStatus != 0 {
        let data = pipe.fileHandleForReading.readAllData()
        let err = String(data: data, encoding: .utf8) ?? ""
        throw NSError(
            domain: "CompileError", code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "clang failed: \(err)"])
    }

    let run = Process()
    run.executableURL = URL(fileURLWithPath: tmpBin)
    try run.run()
    run.waitUntilExit()
    // 把子进程的退出码交出去：丢掉它会让 `pini compile` 对一个 abort 掉的程序报 rc=0，而本仓门禁
    // 正是看退出码（三态 0/1/2），任何建在 `compile` / `run-llvm` 上的判据都会恒绿。
    exit(childExitStatus(of: run))
}

/// 子进程的退出码，按 **shell 惯例**归一：被信号杀死 ⇒ `128 + 信号`（`abort()` ⇒ 134），
/// 而不是 `terminationStatus` 直接给出的裸信号号（那会是 6）。两者都非零、都能判失败，
/// 但惯例那一支才是调用方（与人）预期的数。
func childExitStatus(of process: Process) -> Int32 {
    if process.terminationReason == .uncaughtSignal {
        return 128 + process.terminationStatus
    }
    return process.terminationStatus
}

// MARK: - 共享库产物

/// `build --shared` 的失败面：路径、C 面、工具链与链接器各一类，消息直接指向下一步动作。
struct SharedBuildError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// `build --shared` 一条命令出库：降载 → 发 IR → clang 链成动态库。库没有进程入口，故不要求 `main`。
/// 产物名取自 export 块的文件名（已转写成 C 标识符），调用方按同一个名字写 `-l`。
func runBuildShared(path: String, outputPath: String?) {
    do {
        let (irModule, programBase) = try lowerForShared(path: path)
        guard let export = irModule.export else {
            throw SharedBuildError(
                message: "模块没有带 `|c` 条目的 export 块 —— C 符号由条目决定，产物名取文件名")
        }
        let emitter = IREmitter()
        emitter.setProgramBase(programBase)
        let ir = try emitter.emit(module: irModule)
        let irPath = NSTemporaryDirectory() + "pini_\(UUID().uuidString).ll"
        defer { try? FileManager.default.removeItem(atPath: irPath) }
        try ir.write(toFile: irPath, atomically: true, encoding: .utf8)
        let libraryPath = sharedLibraryPath(outputPath, blockName: export.name)
        // 父目录不存在时先建：`-o out/libx.dylib` 是最常见的写法，让链接器去报 open() 失败读不出原因。
        let parent = (libraryPath as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try FileManager.default.createDirectory(
                atPath: parent, withIntermediateDirectories: true)
        }
        try linkSharedLibrary(
            irPath: irPath, outputPath: libraryPath, ffiConfig: try foreignConfig(around: path))
        print("已生成 \(libraryPath)")
        CommentStyleHint.emit()
    } catch {
        printError(formatCLIError(error: error, source: nil))
        exit(1)
    }
}

/// 共享库的降载入口：单文件、模块内文件、含 `pini.toml` 的目录三条路都收。
/// 目录没有清单时拒绝 —— 散放的多份文件各是独立程序，拼不出一个 C 面。
private func lowerForShared(path: String) throws -> (module: IRModule, programBase: String) {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        throw SharedBuildError(message: "路径不存在：\(path)")
    }
    if isDir.boolValue {
        guard let manifest = try FileLoader.loadManifest(directory: path) else {
            throw SharedBuildError(
                message: "目录里没有 pini.toml：共享库要一个模块，散放的多份文件各是独立程序")
        }
        let package = try loadPackageWithGenerated(path: path, manifest: manifest)
        return (
            try lowerPackage(package: package, moduleRoot: path, policy: .notRequired),
            absoluteProgramBase(path)
        )
    }
    if let loaded = try loadOwningPackageIfModule(path: path) {
        return (
            try lowerPackage(
                package: loaded.package, moduleRoot: loaded.moduleRoot, policy: .notRequired),
            absoluteProgramBase(loaded.moduleRoot)
        )
    }
    let source = try readFile(path)
    return (
        try lowerSingleFile(source: source, fileName: path, policy: .notRequired),
        absoluteProgramBase(path)
    )
}

/// 产物落点：`-o` 说了算；没给时按块名落在当前目录。`-o` 指到已存在的目录时，文件名仍按块名补。
private func sharedLibraryPath(_ outputPath: String?, blockName: String) -> String {
    #if os(macOS)
    let suffix = "dylib"
    #else
    let suffix = "so"
    #endif
    let fileName = "lib\(blockName).\(suffix)"
    guard let outputPath, !outputPath.isEmpty else {
        return (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(fileName)
    }
    var isDir: ObjCBool = false
    let pointsAtDirectory =
        (FileManager.default.fileExists(atPath: outputPath, isDirectory: &isDir) && isDir.boolValue)
        || outputPath.hasSuffix("/")
    if pointsAtDirectory {
        return (outputPath as NSString).appendingPathComponent(fileName)
    }
    return outputPath
}

/// 交给 clang 链成动态库：运行时动态链接，并把它的目录写进 rpath，否则调用方加载时找不到符号。
/// 缺 clang 或运行时直接失败 —— 发一个注定加载不了的库，比不发更难排查。
private func linkSharedLibrary(
    irPath: String, outputPath: String, ffiConfig: FFIConfig? = nil
) throws {
    guard let clang = LLVMToolchain.clangPath else {
        throw SharedBuildError(
            message: "clang not found. Install LLVM (e.g. `brew install llvm`) or set PINI_LLVM_BIN.")
    }
    guard let runtime = runtimeLibraryPath() else {
        throw SharedBuildError(
            message: "找不到 libPiniRuntime.{dylib,so}：它与 pini 可执行文件同目录，或用 PINI_RUNTIME_LIB 指定")
    }
    let runtimeDir = (runtime as NSString).deletingLastPathComponent
    var clangArgs = [
        "-shared", "-o", outputPath, irPath,
        "-L\(runtimeDir)", "-lPiniRuntime", "-Wl,-rpath,\(runtimeDir)",
    ]
    // 库自己也可能调外部 C：`[ffi]` 的 `libs` 决定链接什么，缺了它符号落不下来。
    clangArgs.insert(contentsOf: foreignLinkArguments(ffiConfig), at: 0)
    #if !os(macOS)
    // Darwin 的 `-shared` 默认就要求符号全部落定；GNU ld 相反，不加这条会把缺符号的库静默发出去。
    clangArgs.insert("-Wl,--no-undefined", at: 0)
    #endif
    let process = Process()
    process.executableURL = URL(fileURLWithPath: clang)
    process.arguments = clangArgs
    let pipe = Pipe()
    process.standardError = pipe
    try process.run()
    let errData = pipe.fileHandleForReading.readAllData()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let err = String(decoding: errData, as: UTF8.self)
        throw SharedBuildError(
            message: "clang 链接失败（rc=\(process.terminationStatus)）：\(err)")
    }
}

func runLLICommand(source: String, fileName: String) throws {
    let ir = try typeCheckThenGenerate(source: source, fileName: fileName, policy: .required)

    let tmpIR = "/tmp/pini_\(UUID().uuidString).ll"
    defer { try? FileManager.default.removeItem(atPath: tmpIR) }
    try ir.write(toFile: tmpIR, atomically: true, encoding: .utf8)

    guard let lli = LLVMToolchain.lliPath else {
        throw NSError(
            domain: "ToolchainError", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "lli not found. Install LLVM (e.g. `brew install llvm`) or set PINI_LLVM_BIN."])
    }
    var lliArgs = [tmpIR]
    // 并发后端抽象 阶段1：加载集合运行时（best-effort，找不到则跳过——非集合程序无需）。
    if let dylib = runtimeLibraryPath() {
        lliArgs.insert("--dlopen=\(dylib)", at: 0)
    }
    // `[ffi]` 的库：lli 没有链接期，只能把映像预载进 JIT。找不到的不报错 ——
    // 系统库在 macOS 上位于共享缓存、磁盘上没有文件，抢先报错会误伤它们；
    // 真缺符号时 lli 自己的 undefined symbol 更准确。
    let ffi = try foreignConfig(around: fileName)
    for lib in ffi?.libs ?? [] {
        if let path = libraryPath(named: lib, in: ffi?.searchPaths ?? []) {
            lliArgs.insert("--dlopen=\(path)", at: 0)
        }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: lli)
    process.arguments = lliArgs

    try process.run()
    process.waitUntilExit()
    // 同上（`runCompileCommand` 的注释有完整理由）：状态必须交出去， 行不通  不能丢。
    exit(childExitStatus(of: process))
}

/// 结构化诊断开关：语料对照读它；关着时输出与既有渲染逐字节相同。
nonisolated(unsafe) var diagnosticsTSV = false

/// 开结构化诊断时打一行（文件、起止行列、严重级、码）并返回真；否则返回假，调用方按原样渲染。
@discardableResult
func diagnosticRow(_ error: Error) -> Bool {
    guard diagnosticsTSV else { return false }
    guard let d = error as? any DiagnosticProviding else {
        print("\t0\t0\t0\t0\terror\t")
        return true
    }
    let loc = d.diagnosticLocation
    let span = d.span
    let severity: String
    switch d.diagnosticSeverity {
    case .error: severity = "error"
    case .warning: severity = "warning"
    case .information, .hint: severity = "info"
    }
    print(
        "\(loc.fileName)\t\(span.startLine)\t\(span.startColumn)\t"
            + "\(span.endLine)\t\(span.endColumn)\t\(severity)\t\(d.diagnosticCode)")
    return true
}

func handleSemanticError(_ error: SemanticError) {
    // 收敛消息源：check 多文件路径复用 ErrorFormatter，源码按诊断位置回读。
    guard !diagnosticRow(error) else { return }
    printError(ErrorFormatter.formatSemanticError(error, source: sourceFor(error)))
}

func handleTypeError(_ error: TypeError) {
    guard !diagnosticRow(error) else { return }
    printError(ErrorFormatter.formatTypeError(error, source: sourceFor(error)))
}

// MARK: - 错误输出

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func formatCLIError(error: Error, source: String?) -> String {
    // 诊断驱动渲染：错误码 + 中文消息 + 跨度下划线 + 建议（DiagnosticProviding 协议元数据）。
    if let d = error as? any DiagnosticProviding {
        _ = d
        return ErrorFormatter.formatDiagnostic(error, source: source ?? "")
    }
    // 通道拒绝不是语言诊断：它说的是「这条路走不了」，故按通道自己的话说，不套诊断码。
    if let backend = error as? BackendError {
        return "Error: \(backend.description)"
    }
    return "Error: \(error.localizedDescription)"
}

// MARK: - 主入口

// 执行线程栈放大：深递归命令在主线程 8MB 栈上被递归守卫限深（单帧 ≈47–80KB，有效深度 ~85）。
// 瓶颈是栈供给，故把 CLI 逻辑搬进 256MB 栈的工作线程重入一次，守卫读实况自动适配，语义零改动。
// 重入标记走 setenv；主线程 wait 到子线程退出后统一 exit。
let alreadyWidened = ProcessInfo.processInfo.environment["PINI_STACK_WIDENED"] != nil
if !alreadyWidened {
    setenv("PINI_STACK_WIDENED", "1", 1)
    let sem = DispatchSemaphore(value: 0)
    let cliThread = Thread {
        cliMain()
        sem.signal()
    }
    cliThread.stackSize = 256 * 1024 * 1024
    cliThread.name = "pini-cli-256MB"
    cliThread.start()
    sem.wait()
    exit(0)
}

func cliMain() {
var args = CommandLine.arguments

// --lang zh|en 选择诊断语言（TOML 资源驱动；默认 zh，未覆盖码回退 zh）。
// 解析后从 args 移除该参数对，避免干扰命令的路径/子参数解析。
if let langIdx = args.firstIndex(of: "--lang"), langIdx + 1 < args.count,
    let lang = DiagnosticLanguage(rawValue: args[langIdx + 1])
{
    DiagnosticResources.shared.setLanguage(lang)
    args.removeSubrange(langIdx...langIdx + 1)
}

if args.count < 2 {
    printHelp()
    exit(0)
}

let command = args[1]

switch command {
case "help", "--help", "-h":
    printHelp()
case "version", "--version", "-v":
    printVersion()
case "tokens":
    guard args.count >= 3 else {
        printError("Error: tokens command requires a file path")
        exit(1)
    }
    let filePath = args[2]
    let source: String
    do {
        source = try readFile(filePath)
    } catch {
        printError("Error: \(error.localizedDescription)")
        exit(1)
    }
    do {
        try runTokensCommand(source: source, fileName: filePath)
    } catch {
        printError(formatCLIError(error: error, source: source))
        exit(1)
    }
case "parse":
    var parseRest = Array(args.dropFirst(2))
    let signaturesOnly = parseRest.contains("--sig")
    if signaturesOnly {
        parseRest.removeAll { $0 == "--sig" }
    }
    guard let filePath = parseRest.first else {
        printError("Error: parse command requires a file path")
        exit(1)
    }
    let source: String
    do {
        source = try readFile(filePath)
    } catch {
        printError("Error: \(error.localizedDescription)")
        exit(1)
    }
    do {
        try runParseCommand(source: source, fileName: filePath, signaturesOnly: signaturesOnly)
    } catch {
        printError(formatCLIError(error: error, source: source))
        exit(1)
    }
case "fmt":
    runFmtCommand(Array(args.dropFirst(2)))
case "expand":
    runExpandCommand(Array(args.dropFirst(2)))
case "run":
    guard args.count >= 3 else {
        printError("Error: run command requires a file or directory path")
        exit(1)
    }
    runRunPath(args[2], argv: Array(args.dropFirst(3)))
case "mod":
    runModCommand(Array(args.dropFirst(2)))
case "repl":
    ReplSession().run()
    exit(0)
case "check":
    var checkPath: String? = nil
    for arg in args.dropFirst(2) {
        if arg == "--diagnostics-tsv" {
            diagnosticsTSV = true
        } else if arg.hasPrefix("--") {
            printError("Error: \(arg)")
            printError("  合法用法：pini \(command) <路径>")
            exit(1)
        } else if checkPath == nil {
            checkPath = arg
        } else {
            printError("Error: 多余的参数 \(arg)")
            exit(1)
        }
    }
    guard let path = checkPath else {
        printError("Error: \(command) command requires a file or directory path")
        exit(1)
    }
    runCheckPath(path)
case "bind":
    runBindCommand(Array(args.dropFirst(2)))
case "build":
    var shared = false
    var printPlan = false
    var noStdlib = false
    var outputPath: String?
    var positional: [String] = []
    var cursor = 2
    while cursor < args.count {
        switch args[cursor] {
        case "--shared":
            shared = true
            cursor += 1
        case "--print-plan":
            printPlan = true
            cursor += 1
        case "--no-stdlib":
            noStdlib = true
            cursor += 1
        case "--diagnostics-tsv":
            diagnosticsTSV = true
            cursor += 1
        case "-o":
            guard cursor + 1 < args.count else {
                printError("Error: -o 需要一个输出路径")
                exit(1)
            }
            outputPath = args[cursor + 1]
            cursor += 2
        default:
            guard !args[cursor].hasPrefix("-") else {
                printError("Error: \(args[cursor])")
                printError(
                    "  合法用法：pini build <路径> [--no-stdlib]｜pini build --shared <路径> [-o <产物路径>]"
                )
                exit(1)
            }
            positional.append(args[cursor])
            cursor += 1
        }
    }
    guard let path = positional.first else {
        printError("Error: build command requires a file or directory path")
        exit(1)
    }
    if shared {
        guard !printPlan else {
            printError("Error: --print-plan 只用于普通构建，不与 --shared 同用")
            exit(1)
        }
        guard !noStdlib else {
            printError("Error: --no-stdlib 只用于普通构建，不与 --shared 同用")
            exit(1)
        }
        runBuildShared(path: path, outputPath: outputPath)
    } else {
        guard outputPath == nil else {
            printError("Error: -o 只跟 --shared 一起用")
            exit(1)
        }
        runBuildPath(path, printPlan: printPlan, withStdlib: !noStdlib)
    }
case "test":
    // 测试子命令：path 可选；无参 = 收集当前目录所属模块或工作区。
    let invocation = parseTestInvocation(args)
    runTestPath(
        invocation.path, filter: invocation.filter, skip: invocation.skip,
        packages: invocation.packages)
case "test-llvm":
    // 与 `test` **同一套**收集范围、门禁与报告；差别只在最后一步跑在 LLVM 通道上
    // （发射成原生程序再运行）。命名照 `run` / `run-llvm` 的既有惯例。
    let invocation = parseTestInvocation(args)
    runTestPath(
        invocation.path, filter: invocation.filter, skip: invocation.skip,
        packages: invocation.packages, channel: .llvm)
case "backends":
    printBackendMatrix(tsv: args.contains("--tsv"))
case "emit":
    guard args.count >= 3 else {
        printError("Error: emit command requires a file path")
        exit(1)
    }
    do {
        // 选项从位置参数里挑出来：`--backend <name>` 与 `-o <path>`，剩下的是源文件与可选输出文件。
        //  注意  不认识的 `-` 开头参数一律报错 —— 当成路径收下会静默写到错误的名字上。
        var backendName = Backends.registry.defaultIdentifier
        var flagOutput: String?
        var positional: [String] = []
        var cursor = 2
        while cursor < args.count {
            switch args[cursor] {
            case "--backend":
                guard cursor + 1 < args.count else {
                    printError("Error: --backend 需要一个名字")
                    exit(1)
                }
                backendName = args[cursor + 1]
                cursor += 2
            case "-o":
                guard cursor + 1 < args.count else {
                    printError("Error: -o 需要一个输出路径")
                    exit(1)
                }
                flagOutput = args[cursor + 1]
                cursor += 2
            default:
                guard !args[cursor].hasPrefix("-") else {
                    printError("Error: \(args[cursor])")
                    printError("  合法用法：pini emit <file.pini> [-o <输出路径>] [--backend <name>]")
                    exit(1)
                }
                positional.append(args[cursor])
                cursor += 1
            }
        }
        guard let backend = Backends.registry.make(backendName) else {
            printError(
                "Error: unknown backend '\(backendName)'. Available: "
                    + Backends.registry.identifiers.joined(separator: ", "))
            exit(1)
        }
        guard let path = positional.first else {
            printError("Error: emit command requires a file path")
            exit(1)
        }
        guard positional.count <= 2 else {
            printError("Error: emit 只收一个源文件与一个输出文件")
            printError("  合法用法：pini emit <file.pini> [-o <输出路径>] [--backend <name>]")
            exit(1)
        }
        guard !(flagOutput != nil && positional.count == 2) else {
            printError("Error: 输出路径给了两次（位置参数与 -o）")
            exit(1)
        }
        let outputPath = flagOutput ?? (positional.count == 2 ? positional[1] : nil)
        // 文件在含清单的模块内时走包管线，整个包一起降载；模块外的裸文件保持单文件行为。
        // 这里不收目录参数，故没有目录分支。
        if let loaded = try loadOwningPackageIfModule(path: path) {
            try runIRPackageEmit(
                package: loaded.package, moduleRoot: loaded.moduleRoot,
                outputPath: outputPath, backend: backend)
        } else {
            let source = try readFile(path)
            try runEmitCommand(
                source: source, fileName: path, outputPath: outputPath, backend: backend)
        }
    } catch {
        printError(formatCLIError(error: error, source: nil))
        exit(1)
    }
case "compile":
    guard args.count >= 3 else {
        printError("Error: compile command requires a file path")
        exit(1)
    }
    do {
        let source = try readFile(args[2])
        try runCompileCommand(source: source, fileName: args[2])
    } catch {
        printError(formatCLIError(error: error, source: nil))
        exit(1)
    }
case "run-llvm":
    guard args.count >= 3 else {
        printError("Error: run-llvm command requires a file path")
        exit(1)
    }
    do {
        let source = try readFile(args[2])
        try runLLICommand(source: source, fileName: args[2])
    } catch {
        printError(formatCLIError(error: error, source: nil))
        exit(1)
    }
case "lsp":
    let server = LSPServer()
    server.start()
case "debug":
    guard args.count >= 3 else {
        printError("Error: debug command requires a file path")
        exit(1)
    }
    runDebugPath(args[2])
case "dap":
    guard args.count >= 3 else {
        printError("Error: dap command requires a file path")
        exit(1)
    }
    let server = DAPServer()
    server.run()
default:
    printError("Error: Unknown command '\(command)'")
    printHelp()
    exit(1)
}
}
