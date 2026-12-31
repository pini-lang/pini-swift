import Foundation
import PiniSyntax

/// 写自身方法分析：直接写 `self` 字段/下标，或经调用写自身方法的，标为写自身。
/// 特征抽象签名无方法体，保守标为写自身；特征默认体按方法体判定后继承到遵循类型。
public struct WriteSelfAnalysis: Sendable {
    private var writing: Set<String> = []
    private var methodBodies: [String: (owner: String, body: Block?)] = [:]
    private var dependencies: [String: Set<String>] = [:]

    public init() {}

    public init(declarations: [TopLevelDecl]) {
        var bodies: [String: (owner: String, body: Block?)] = [:]
        var deps: [String: Set<String>] = [:]
        var direct: Set<String> = []
        for decl in declarations {
            switch decl {
            case .structDecl(let s):
                for m in s.methods { add(m, owner: s.name, bodies: &bodies, deps: &deps, direct: &direct) }
            case .objectDecl(let o):
                for m in o.methods { add(m, owner: o.name, bodies: &bodies, deps: &deps, direct: &direct) }
            case .givenDecl(let g):
                for m in g.methods { add(m, owner: g.name, bodies: &bodies, deps: &deps, direct: &direct) }
            case .enumDecl(let e):
                for m in e.methods { add(m, owner: e.name, bodies: &bodies, deps: &deps, direct: &direct) }
            case .traitDecl(let t):
                for m in t.signatures { add(m, owner: t.name, bodies: &bodies, deps: &deps, direct: &direct) }
            case .implDecl(let x):
                for m in x.methods { add(m, owner: x.targetType, bodies: &bodies, deps: &deps, direct: &direct) }
            default:
                continue
            }
        }
        methodBodies = bodies
        dependencies = deps
        writing = direct
        var changed = true
        while changed {
            changed = false
            for (key, targets) in dependencies where !writing.contains(key) {
                if targets.contains(where: { writing.contains($0) }) {
                    writing.insert(key)
                    changed = true
                }
            }
        }
    }

    public mutating func merge(_ other: WriteSelfAnalysis) {
        writing.formUnion(other.writing)
        methodBodies.merge(other.methodBodies) { _, new in new }
        for (key, value) in other.dependencies {
            dependencies[key, default: []].formUnion(value)
        }
    }

    /// 特征默认方法写自身时，把结论登记到遵循类型名下，供值类型接收者判定使用。
    public mutating func inheritTraitMethod(traitName: String, methodName: String, into typeName: String) {
        if writesSelf(typeName: traitName, methodName: methodName) {
            writing.insert(Self.key(typeName, methodName))
        }
    }

    public func writesSelf(typeName: String, methodName: String) -> Bool {
        writing.contains(Self.key(typeName, methodName))
    }

    private mutating func add(
        _ method: FuncDecl,
        owner: String,
        bodies: inout [String: (owner: String, body: Block?)],
        deps: inout [String: Set<String>],
        direct: inout Set<String>
    ) {
        guard method.modifiers.contains("self") else { return }
        let key = Self.key(owner, method.name)
        bodies[key] = (owner, method.body)
        guard method.body != nil else { return }
        var found = false
        var called: Set<String> = []
        if let body = method.body {
            scanStatements(body.statements, owner: owner, direct: &found, deps: &called)
        }
        if found { direct.insert(key) }
        if !called.isEmpty { deps[key] = called }
    }

    private static func key(_ typeName: String, _ methodName: String) -> String {
        "\(typeName).\(methodName)"
    }

    private func scanStatements(
        _ statements: [Statement], owner: String, direct: inout Bool, deps: inout Set<String>
    ) {
        for stmt in statements { scanStatement(stmt, owner: owner, direct: &direct, deps: &deps) }
    }

    private func scanStatement(
        _ stmt: Statement, owner: String, direct: inout Bool, deps: inout Set<String>
    ) {
        switch stmt {
        case .varDecl(_, _, let initializer, _, _):
            if let initializer { scanExpression(initializer, owner: owner, direct: &direct, deps: &deps) }
        case .varDestructure(_, _, let initializer, _, _):
            if let initializer { scanExpression(initializer, owner: owner, direct: &direct, deps: &deps) }
        case .assign(let target, let value, _):
            if Self.targetRootsAtSelf(target) { direct = true }
            scanTargetExpressions(target, owner: owner, direct: &direct, deps: &deps)
            scanExpression(value, owner: owner, direct: &direct, deps: &deps)
        case .returnStatement(let value, _):
            if let value { scanExpression(value, owner: owner, direct: &direct, deps: &deps) }
        case .breakStatement, .continueStatement, .passStatement, .captureStatement:
            break
        case .expressionStmt(let expr, _):
            scanExpression(expr, owner: owner, direct: &direct, deps: &deps)
        case .detachStatement(let expr, _):
            scanExpression(expr, owner: owner, direct: &direct, deps: &deps)
        case .deferStatement(let inner, _):
            scanStatement(inner, owner: owner, direct: &direct, deps: &deps)
        case .unrollStatement(let pattern, let table, let body, _):
            scanExpression(table, owner: owner, direct: &direct, deps: &deps)
            scanStatements(body.statements, owner: owner, direct: &direct, deps: &deps)
        case .scopedBlock(_, let body, _):
            scanStatements(body.statements, owner: owner, direct: &direct, deps: &deps)
        case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
            scanExpression(condition, owner: owner, direct: &direct, deps: &deps)
            scanStatements(thenBlock.statements, owner: owner, direct: &direct, deps: &deps)
            for e in elifs {
                scanExpression(e.condition, owner: owner, direct: &direct, deps: &deps)
                scanStatements(e.block.statements, owner: owner, direct: &direct, deps: &deps)
            }
            if let elseBlock { scanStatements(elseBlock.statements, owner: owner, direct: &direct, deps: &deps) }
        case .whileStatement(let condition, let body, let step, _, _):
            scanExpression(condition, owner: owner, direct: &direct, deps: &deps)
            scanStatements(body.statements, owner: owner, direct: &direct, deps: &deps)
            if let step { scanStatements(step.statements, owner: owner, direct: &direct, deps: &deps) }
        case .forStatement(_, let iterable, let body, let step, _, _):
            scanExpression(iterable, owner: owner, direct: &direct, deps: &deps)
            scanStatements(body.statements, owner: owner, direct: &direct, deps: &deps)
            if let step { scanStatements(step.statements, owner: owner, direct: &direct, deps: &deps) }
        case .matchStatement(let value, let cases, _):
            scanExpression(value, owner: owner, direct: &direct, deps: &deps)
            for c in cases { scanStatements(c.block.statements, owner: owner, direct: &direct, deps: &deps) }
        }
    }

    private func scanTargetExpressions(
        _ target: AssignTarget, owner: String, direct: inout Bool, deps: inout Set<String>
    ) {
        switch target {
        case .identifier:
            break
        case .subscript(let expr, let index):
            scanExpression(expr, owner: owner, direct: &direct, deps: &deps)
            scanExpression(index, owner: owner, direct: &direct, deps: &deps)
        case .member(let object, _):
            scanExpression(object, owner: owner, direct: &direct, deps: &deps)
        }
    }

    private func scanExpression(
        _ expr: Expression, owner: String, direct: inout Bool, deps: inout Set<String>
    ) {
        switch expr {
        case .identifier, .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral,
            .selfKeyword, .selfTypeKeyword, .dotCaseRef:
            break
        case .stringInterpolation(let segments, _):
            for seg in segments {
                if case .expression(let inner) = seg {
                    scanExpression(inner, owner: owner, direct: &direct, deps: &deps)
                }
            }
        case .binary(let left, _, let right, _):
            scanExpression(left, owner: owner, direct: &direct, deps: &deps)
            scanExpression(right, owner: owner, direct: &direct, deps: &deps)
        case .unary(let op, let operand, _):
            if op == .increment || op == .decrement {
                if Self.expressionRootsAtSelf(operand) { direct = true }
            }
            scanExpression(operand, owner: owner, direct: &direct, deps: &deps)
        case .call(let callee, let arguments, _):
            if case .member(let object, let name, _) = callee, Self.expressionRootsAtSelf(object) {
                deps.insert(Self.key(owner, name))
            }
            scanExpression(callee, owner: owner, direct: &direct, deps: &deps)
            for arg in arguments { scanExpression(arg.expression, owner: owner, direct: &direct, deps: &deps) }
        case .member(let object, _, _):
            scanExpression(object, owner: owner, direct: &direct, deps: &deps)
        case .tupleIndex(let object, _, _):
            scanExpression(object, owner: owner, direct: &direct, deps: &deps)
        case .tuple(_, let elements, _):
            for e in elements { scanExpression(e, owner: owner, direct: &direct, deps: &deps) }
        case .arrayLiteral(let elements, _):
            for e in elements { scanExpression(e, owner: owner, direct: &direct, deps: &deps) }
        case .dictionaryLiteral(let entries, _):
            for e in entries {
                scanExpression(e.key, owner: owner, direct: &direct, deps: &deps)
                scanExpression(e.value, owner: owner, direct: &direct, deps: &deps)
            }
        case .setLiteral(let elements, _):
            for e in elements { scanExpression(e, owner: owner, direct: &direct, deps: &deps) }
        case .subscript(let inner, let index, _):
            scanExpression(inner, owner: owner, direct: &direct, deps: &deps)
            scanExpression(index, owner: owner, direct: &direct, deps: &deps)
        case .funcLiteral(let decl, _):
            if let body = decl.body {
                scanStatements(body.statements, owner: owner, direct: &direct, deps: &deps)
            }
        case .genericConstruct(_, _, let arguments, _):
            for arg in arguments { scanExpression(arg.expression, owner: owner, direct: &direct, deps: &deps) }
        case .atBuiltin(_, let arguments, _):
            for arg in arguments { scanExpression(arg.expression, owner: owner, direct: &direct, deps: &deps) }
        case .join(let inner, _, _), .unsafe(let inner, _), .addressOf(let inner, _),
            .weakRef(let inner, _), .cast(let inner, _, _):
            scanExpression(inner, owner: owner, direct: &direct, deps: &deps)
        case .tryExpression(let operand, _, let handler, _):
            scanExpression(operand, owner: owner, direct: &direct, deps: &deps)
            scanStatements(handler.statements, owner: owner, direct: &direct, deps: &deps)
        }
    }

    private static func targetRootsAtSelf(_ target: AssignTarget) -> Bool {
        switch target {
        case .identifier: return false
        case .member(let object, _): return expressionRootsAtSelf(object)
        case .subscript(let expr, _): return expressionRootsAtSelf(expr)
        }
    }

    private static func expressionRootsAtSelf(_ expr: Expression) -> Bool {
        switch expr {
        case .selfKeyword: return true
        case .identifier(let name, _): return name == "self"
        case .member(let object, _, _), .tupleIndex(let object, _, _):
            return expressionRootsAtSelf(object)
        case .subscript(let inner, _, _): return expressionRootsAtSelf(inner)
        default: return false
        }
    }
}
