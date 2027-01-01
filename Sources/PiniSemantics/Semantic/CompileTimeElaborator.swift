import Foundation
import PiniSyntax

/// `unroll` 的展开错误（码 E3-014..018）。类型随展开从语法层迁入语义层，供诊断发布面沿用。
public enum UnrollError: Error, Equatable {
    /// 表不是写在原地的字面量集合：要求数组字面量，元素是标量字面量或元组字面量，或 `@members(类型值)`。
    case tableNotLiteral(location: SourceLocation)
    /// 某一行分量数与模式长度不符。
    case rowMismatch(row: Int, expected: Int, actual: Int, location: SourceLocation)
    /// 体内对某个名字的用法展开后不成立：与模式同名、跨轮重名、或把模式名当赋值目标。
    case bodyNameConflict(name: String, reason: DiagnosticText, location: SourceLocation)
    /// 表里一行也没有。
    case emptyTable(location: SourceLocation)
    /// 行数超过上限。
    case tooManyRows(count: Int, limit: Int, location: SourceLocation)
}

/// 语义期编译期展开的结果：展开后的模块与本次检查收集到的错误。
public struct CompileTimeElaboration {
    public let module: Module
    public let errors: [TypeError]

    public init(module: Module, errors: [TypeError]) {
        self.module = module
        self.errors = errors
    }
}

/// 编译期展开：把 `unroll`（字面量表与 `@members(类型值)`）在语义检查前摊开，并按调用点生成
/// `T: Type` 与含 `@` 构造的 `<T>` 的普通实例函数；产物不含 `unroll` 与模板，运行期零表示。
/// 不变量：类型值只出现在编译期位；运行期位出现的类型值报 E4-057；模板未实例化前不检查体内。
public enum CompileTimeElaborator {

    /// 行数上限。再多就不是「省几行」，而是生成代码失控。
    public static let rowLimit = 256

    public static func elaborate(
        module: Module, allDeclarations: [TopLevelDecl]? = nil
    ) -> CompileTimeElaboration {
        let worker = Worker(declarations: allDeclarations ?? module.declarations)
        worker.validateTemplateShapes()
        let expanded = worker.module(module)
        return CompileTimeElaboration(module: expanded, errors: worker.errors)
    }
}

// MARK: - 工作器

extension CompileTimeElaborator {

    private final class Worker {
        private(set) var errors: [TypeError] = []

        /// 类型名 → 成员名表（结构 / 对象取非私有的声明序字段名；枚举取用例名）；无表类型不入表。
        private var memberTables: [String: [String]] = [:]
        /// 已知类型名：内建类型与用户声明类型；用于分辨「类型值」与普通标识符。
        private var knownTypeNames: Set<String> = []
        /// 编译期模板：`T: Type` 形参函数，或体内含 `@` 构造的 `<T>` 函数。
        private var templates: [String: FuncDecl] = [:]
        /// 生成并已登记的实例函数：实例名 → 声明（保持生成顺序另存一份）。
        private var generated: [String: FuncDecl] = [:]
        private var generatedList: [FuncDecl] = []
        private var generating: Set<String> = []

        private static let builtinTypeNames: Set<String> = [
            "I8", "U8", "I16", "U16", "I32", "U32", "I64", "U64", "F32", "F64",
            "Bool", "Char", "String", "Array", "Dictionary", "Set", "Slice", "Optional",
            "Result", "Future", "Chan", "Mutex", "AtomicI32", "AtomicI64", "AtomicBool",
            "Condvar", "UnownedRef", "WeakRef", "LazyRef", "Any", "Type",
            "Error", "ErrorValue", "MessageError", "CancelError",
        ]

        init(declarations: [TopLevelDecl]) {
            knownTypeNames = Self.builtinTypeNames
            for decl in declarations {
                switch decl {
                case .structDecl(let node):
                    knownTypeNames.insert(node.name)
                    memberTables[node.name] = node.fields
                        .filter { !$0.name.hasPrefix("_") }
                        .map(\.name)
                case .objectDecl(let node):
                    knownTypeNames.insert(node.name)
                    memberTables[node.name] = node.fields
                        .filter { !$0.name.hasPrefix("_") }
                        .map(\.name)
                case .enumDecl(let node):
                    knownTypeNames.insert(node.name)
                    memberTables[node.name] = node.cases.map(\.name)
                case .givenDecl(let node):
                    knownTypeNames.insert(node.name)
                case .funcDecl(let f):
                    if isTemplate(f) { templates[f.name] = f }
                default:
                    break
                }
            }
        }

        // MARK: 模板识别

        private func typeParamNames(of f: FuncDecl) -> [String] {
            f.params.compactMap { param in
                guard let annotation = param.typeAnnotation,
                    case .simple(let name, _) = annotation, name == "Type"
                else { return nil }
                return param.name
            }
        }

        private func bodyHasAtBuiltin(_ body: Block?) -> Bool {
            guard let body else { return false }
            return body.statements.contains { statementHasAtBuiltin($0) }
        }

        private func statementHasAtBuiltin(_ stmt: Statement) -> Bool {
            switch stmt {
            case .varDecl(_, _, let initializer, _, _), .varDestructure(_, _, let initializer, _, _):
                return initializer.map(expressionHasAtBuiltin) ?? false
            case .assign(let target, let value, _):
                return targetHasAtBuiltin(target) || expressionHasAtBuiltin(value)
            case .returnStatement(let value, _):
                return value.map(expressionHasAtBuiltin) ?? false
            case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
                return expressionHasAtBuiltin(condition) || blockHasAtBuiltin(thenBlock)
                    || elifs.contains { expressionHasAtBuiltin($0.condition) || blockHasAtBuiltin($0.block) }
                    || (elseBlock.map(blockHasAtBuiltin) ?? false)
            case .whileStatement(let condition, let body, let step, _, _):
                return expressionHasAtBuiltin(condition) || blockHasAtBuiltin(body)
                    || (step.map(blockHasAtBuiltin) ?? false)
            case .forStatement(_, let iterable, let body, let step, _, _):
                return expressionHasAtBuiltin(iterable) || blockHasAtBuiltin(body)
                    || (step.map(blockHasAtBuiltin) ?? false)
            case .matchStatement(let value, let cases, _):
                return expressionHasAtBuiltin(value)
                    || cases.contains { blockHasAtBuiltin($0.block) }
            case .scopedBlock(_, let body, _):
                return blockHasAtBuiltin(body)
            case .detachStatement(let expr, _), .expressionStmt(let expr, _):
                return expressionHasAtBuiltin(expr)
            case .deferStatement(let inner, _):
                return statementHasAtBuiltin(inner)
            case .unrollStatement(_, let table, let body, _):
                return expressionHasAtBuiltin(table) || blockHasAtBuiltin(body)
            case .breakStatement, .continueStatement, .passStatement, .captureStatement:
                return false
            }
        }

        private func blockHasAtBuiltin(_ block: Block) -> Bool {
            block.statements.contains { statementHasAtBuiltin($0) }
        }

        private func targetHasAtBuiltin(_ target: AssignTarget) -> Bool {
            switch target {
            case .identifier: return false
            case .member(let object, _): return expressionHasAtBuiltin(object)
            case .subscript(let expr, let index):
                return expressionHasAtBuiltin(expr) || expressionHasAtBuiltin(index)
            }
        }

        private func expressionHasAtBuiltin(_ node: Expression) -> Bool {
            switch node {
            case .identifier, .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral,
                .selfKeyword, .selfTypeKeyword, .dotCaseRef:
                return false
            case .stringInterpolation(let segments, _):
                return segments.contains {
                    if case .expression(let inner) = $0 { return expressionHasAtBuiltin(inner) }
                    return false
                }
            case .binary(let left, _, let right, _):
                return expressionHasAtBuiltin(left) || expressionHasAtBuiltin(right)
            case .unary(_, let operand, _):
                return expressionHasAtBuiltin(operand)
            case .call(let callee, let arguments, _):
                return expressionHasAtBuiltin(callee)
                    || arguments.contains { expressionHasAtBuiltin($0.expression) }
            case .member(let object, _, _), .tupleIndex(let object, _, _):
                return expressionHasAtBuiltin(object)
            case .tuple(_, let elements, _), .arrayLiteral(let elements, _), .setLiteral(let elements, _):
                return elements.contains { expressionHasAtBuiltin($0) }
            case .dictionaryLiteral(let entries, _):
                return entries.contains {
                    expressionHasAtBuiltin($0.key) || expressionHasAtBuiltin($0.value)
                }
            case .subscript(let expr, let index, _):
                return expressionHasAtBuiltin(expr) || expressionHasAtBuiltin(index)
            case .funcLiteral(let decl, _):
                return bodyHasAtBuiltin(decl.body)
            case .genericConstruct(_, _, let arguments, _):
                return arguments.contains { expressionHasAtBuiltin($0.expression) }
            case .atBuiltin(_, let arguments, _):
                return true
            case .join(let inner, _, _), .unsafe(let inner, _), .addressOf(let inner, _),
                .weakRef(let inner, _), .cast(let inner, _, _):
                return expressionHasAtBuiltin(inner)
            case .tryExpression(let operand, _, let handler, _):
                return expressionHasAtBuiltin(operand) || blockHasAtBuiltin(handler)
            }
        }

        private func isTemplate(_ f: FuncDecl) -> Bool {
            if !typeParamNames(of: f).isEmpty { return true }
            return !f.genericParams.isEmpty && bodyHasAtBuiltin(f.body)
        }

        private func isKnownTypeName(_ name: String) -> Bool {
            knownTypeNames.contains(name)
        }

        /// 值绑定名作用域栈：参数、局部变量与模式名遮蔽同名类型，遮蔽处运行期位不按类型值判。
        private var valueScopes: [Set<String>] = []

        private func isShadowedByValue(_ name: String) -> Bool {
            return valueScopes.contains { $0.contains(name) }
        }

        private func bindValue(_ name: String) {
            if let last = valueScopes.indices.last {
                valueScopes[last].insert(name)
            }
        }

        private func withValueScope<T>(_ names: [String], _ body: () -> T) -> T {
            valueScopes.append(Set(names))
            defer { valueScopes.removeLast() }
            return body()
        }

        // MARK: 模板形状预检

        /// 模板函数未实例化前也要把 `@` 的形状问题（未知名字、位置、实参个数）报出来：
        /// 合法表位与逐实例才能判定的字段名 / 接收者类型不在此处查。
        func validateTemplateShapes() {
            for template in templates.values {
                if let body = template.body {
                    validateTemplateBlock(body)
                }
            }
        }

        private func validateTemplateBlock(_ block: Block) {
            for stmt in block.statements { validateTemplateStmt(stmt) }
        }

        private func validateTemplateStmt(_ node: Statement) {
            switch node {
            case .varDecl(_, _, let initializer, _, _), .varDestructure(_, _, let initializer, _, _):
                if let initializer { validateTemplateExpr(initializer, tablePosition: false) }
            case .assign(let target, let value, _):
                validateTemplateTarget(target)
                validateTemplateExpr(value, tablePosition: false)
            case .returnStatement(let value, _):
                if let value { validateTemplateExpr(value, tablePosition: false) }
            case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
                validateTemplateExpr(condition, tablePosition: false)
                validateTemplateBlock(thenBlock)
                for branch in elifs {
                    validateTemplateExpr(branch.condition, tablePosition: false)
                    validateTemplateBlock(branch.block)
                }
                if let elseBlock { validateTemplateBlock(elseBlock) }
            case .whileStatement(let condition, let body, let step, _, _):
                validateTemplateExpr(condition, tablePosition: false)
                validateTemplateBlock(body)
                if let step { validateTemplateBlock(step) }
            case .forStatement(_, let iterable, let body, let step, _, _):
                validateTemplateExpr(iterable, tablePosition: false)
                validateTemplateBlock(body)
                if let step { validateTemplateBlock(step) }
            case .matchStatement(let value, let cases, _):
                validateTemplateExpr(value, tablePosition: false)
                for item in cases { validateTemplateBlock(item.block) }
            case .scopedBlock(_, let body, _):
                validateTemplateBlock(body)
            case .detachStatement(let expr, _), .expressionStmt(let expr, _):
                validateTemplateExpr(expr, tablePosition: false)
            case .deferStatement(let inner, _):
                validateTemplateStmt(inner)
            case .unrollStatement(_, let table, let body, _):
                if case .atBuiltin(let name, let arguments, let loc) = table, name == "members" {
                    if arguments.count != 1 {
                        errors.append(
                            .atBuiltinArgumentCountMismatch(
                                name: "members", expected: 1, got: arguments.count, location: loc))
                    }
                } else {
                    validateTemplateExpr(table, tablePosition: true)
                }
                validateTemplateBlock(body)
            case .breakStatement, .continueStatement, .passStatement, .captureStatement:
                break
            }
        }

        private func validateTemplateTarget(_ target: AssignTarget) {
            switch target {
            case .identifier:
                break
            case .member(let object, _):
                validateTemplateExpr(object, tablePosition: false)
            case .subscript(let expr, let index):
                validateTemplateExpr(expr, tablePosition: false)
                validateTemplateExpr(index, tablePosition: false)
            }
        }

        private func validateTemplateExpr(_ node: Expression, tablePosition: Bool) {
            switch node {
            case .identifier, .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral,
                .selfKeyword, .selfTypeKeyword, .dotCaseRef:
                break
            case .stringInterpolation(let segments, _):
                for segment in segments {
                    if case .expression(let inner) = segment {
                        validateTemplateExpr(inner, tablePosition: false)
                    }
                }
            case .binary(let left, _, let right, _):
                validateTemplateExpr(left, tablePosition: false)
                validateTemplateExpr(right, tablePosition: false)
            case .unary(_, let operand, _):
                validateTemplateExpr(operand, tablePosition: false)
            case .call(let callee, let arguments, _):
                validateTemplateExpr(callee, tablePosition: false)
                for item in arguments { validateTemplateExpr(item.expression, tablePosition: false) }
            case .member(let object, _, _), .tupleIndex(let object, _, _):
                validateTemplateExpr(object, tablePosition: false)
            case .tuple(_, let elements, _), .arrayLiteral(let elements, _), .setLiteral(let elements, _):
                for item in elements { validateTemplateExpr(item, tablePosition: false) }
            case .dictionaryLiteral(let entries, _):
                for entry in entries {
                    validateTemplateExpr(entry.key, tablePosition: false)
                    validateTemplateExpr(entry.value, tablePosition: false)
                }
            case .subscript(let expr, let index, _):
                validateTemplateExpr(expr, tablePosition: false)
                validateTemplateExpr(index, tablePosition: false)
            case .funcLiteral(let decl, _):
                if let body = decl.body { validateTemplateBlock(body) }
            case .genericConstruct(_, _, let arguments, _):
                for item in arguments { validateTemplateExpr(item.expression, tablePosition: false) }
            case .atBuiltin(let name, let arguments, let loc):
                switch name {
                case "members":
                    if !tablePosition {
                        errors.append(.atMembersOutsideUnrollTable(location: loc))
                    }
                case "field":
                    if arguments.count != 2 {
                        errors.append(
                            .atBuiltinArgumentCountMismatch(
                                name: "field", expected: 2, got: arguments.count, location: loc))
                    }
                    if let receiver = arguments.first {
                        validateTemplateExpr(receiver.expression, tablePosition: false)
                    }
                default:
                    errors.append(.unknownAtBuiltin(name: name, location: loc))
                    for item in arguments {
                        validateTemplateExpr(item.expression, tablePosition: false)
                    }
                }
            case .join(let inner, _, _), .unsafe(let inner, _), .addressOf(let inner, _),
                .weakRef(let inner, _), .cast(let inner, _, _):
                validateTemplateExpr(inner, tablePosition: false)
            case .tryExpression(let operand, _, let handler, _):
                validateTemplateExpr(operand, tablePosition: false)
                validateTemplateBlock(handler)
            }
        }

        /// 解析一个表达式是否为类型值：作用域内类型值绑定或已知类型名；否则 nil。
        private func resolveTypeValue(_ node: Expression, env: [String: String]) -> String? {
            guard case .identifier(let name, _) = node else { return nil }
            if let bound = env[name] { return bound }
            if isKnownTypeName(name) { return name }
            return nil
        }

        // MARK: 模块与声明

        func module(_ m: Module) -> Module {
            var decls: [TopLevelDecl] = []
            for decl in m.declarations {
                if let mapped = declaration(decl) { decls.append(mapped) }
            }
            decls.append(contentsOf: generatedList.map { .funcDecl($0) })
            return Module(
                declarations: decls, imports: m.imports,
                importBlockLocation: m.importBlockLocation,
                exports: m.exports, location: m.location)
        }

        private func declaration(_ d: TopLevelDecl) -> TopLevelDecl? {
            switch d {
            case .structDecl(let node):
                return .structDecl(
                    StructDecl(
                        name: node.name, genericParams: node.genericParams,
                        fields: node.fields.map { field($0, env: [:], isCompileTime: false) },
                        methods: node.methods.map { method($0) },
                        composedType: node.composedType, traits: node.traits,
                        generalForm: node.generalForm, location: node.location))
            case .objectDecl(let node):
                return .objectDecl(
                    ObjectDecl(
                        name: node.name, genericParams: node.genericParams,
                        fields: node.fields.map { field($0, env: [:], isCompileTime: false) },
                        methods: node.methods.map { method($0) },
                        traits: node.traits, generalForm: node.generalForm, location: node.location))
            case .givenDecl(let node):
                return .givenDecl(
                    GivenDecl(
                        name: node.name, genericParams: node.genericParams,
                        fields: node.fields.map { field($0, env: [:], isCompileTime: false) },
                        methods: node.methods.map { method($0) },
                        traits: node.traits, location: node.location))
            case .enumDecl(let node):
                let cases = node.cases.map { item in
                    EnumCase(
                        name: item.name,
                        associatedParams: item.associatedParams.map { AssociatedParam(type: substitute($0.type, [:])) },
                        location: item.location,
                        constantType: item.constantType,
                        constantValue: item.constantValue.map { expression($0, env: [:], isCompileTime: false) })
                }
                return .enumDecl(
                    EnumDecl(
                        name: node.name, genericParams: node.genericParams, cases: cases,
                        methods: node.methods.map { method($0) }, traits: node.traits,
                        generalForm: node.generalForm, location: node.location))
            case .funcDecl(let node):
                if isTemplate(node) { return nil }
                return .funcDecl(concreteFunc(node))
            case .traitDecl(let node):
                return .traitDecl(
                    TraitDecl(
                        name: node.name, genericParams: node.genericParams,
                        signatures: node.signatures.map { method($0) },
                        generalForm: node.generalForm, location: node.location))
            case .implDecl(let node):
                return .implDecl(
                    ImplDecl(
                        kind: node.kind, header: node.header, targetType: node.targetType,
                        genericParams: node.genericParams, conformsTraits: node.conformsTraits,
                        genericConstraints: node.genericConstraints,
                        methods: node.methods.map { method($0) }, location: node.location))
            case .foreignDecl(let node):
                return .foreignDecl(node)
            case .varDecl(let statement):
                var env: [String: String] = [:]
                let out = statementList(statement, env: &env, isCompileTime: false)
                if let first = out.first { return .varDecl(first) }
                return nil
            case .statement(let statement):
                var env: [String: String] = [:]
                let out = statementList(statement, env: &env, isCompileTime: false)
                if let first = out.first { return .statement(first) }
                return nil
            case .importDecl(let node):
                return .importDecl(node)
            case .exportDecl(let node):
                return .exportDecl(node)
            }
        }

        private func field(_ node: FieldDecl, env: [String: String], isCompileTime: Bool) -> FieldDecl {
            if containsType(node.typeAnnotation) {
                errors.append(.typeValueInRuntimePosition(location: node.location))
            }
            return FieldDecl(
                name: node.name,
                typeAnnotation: substitute(node.typeAnnotation, env),
                initializer: node.initializer.map { expression($0, env: env, isCompileTime: isCompileTime) },
                location: node.location)
        }

        private func method(_ node: FuncDecl) -> FuncDecl {
            concreteFunc(node)
        }

        private func concreteFunc(_ node: FuncDecl) -> FuncDecl {
            let body = withValueScope(node.params.map { $0.name }) {
                node.body.map { block($0, env: [:], isCompileTime: false) }
            }
            return FuncDecl(
                name: node.name, modifiers: node.modifiers, genericParams: node.genericParams,
                params: node.params.map {
                    Parameter(name: $0.name, typeAnnotation: $0.typeAnnotation, isUsing: $0.isUsing)
                },
                returnTypes: node.returnTypes, returnLabels: node.returnLabels,
                isAsync: node.isAsync, returnAnnotated: node.returnAnnotated,
                body: body, location: node.location, captured: node.captured)
        }

        // MARK: 类型注解

        private func optSubstitute(_ annotation: TypeAnnotation?, _ env: [String: String]) -> TypeAnnotation? {
            guard let annotation else { return nil }
            return substitute(annotation, env)
        }

        private func substitute(_ annotation: TypeAnnotation, _ env: [String: String]) -> TypeAnnotation {
            switch annotation {
            case .simple(let name, let loc):
                if let mapped = env[name] {
                    return .simple(name: mapped, location: loc)
                }
                return annotation
            case .qualified:
                return annotation
            case .tuple(let labels, let elements, let loc):
                return .tuple(labels: labels, elements: elements.map { substitute($0, env) }, location: loc)
            case .generic(let name, let params, let loc):
                return .generic(name: name, params: params.map { substitute($0, env) }, location: loc)
            case .function(let params, let returns, let captured, let usingIndices, let loc):
                return .function(
                    params: params.map { substitute($0, env) },
                    returns: returns.map { substitute($0, env) },
                    captured: captured.map { substitute($0, env) },
                    usingIndices: usingIndices, location: loc)
            case .pointer(let element, let loc):
                return .pointer(element: substitute(element, env), location: loc)
            }
        }

        private func containsType(_ annotation: TypeAnnotation) -> Bool {
            switch annotation {
            case .simple(let name, _):
                return name == "Type"
            case .qualified:
                return false
            case .tuple(_, let elements, _):
                return elements.contains { containsType($0) }
            case .generic(_, let params, _):
                return params.contains { containsType($0) }
            case .function(let params, let returns, let captured, _, _):
                return params.contains { containsType($0) } || returns.contains { containsType($0) }
                    || captured.contains { containsType($0) }
            case .pointer(let element, _):
                return containsType(element)
            }
        }

        private func canonicalTypeName(_ annotation: TypeAnnotation) -> String {
            switch annotation {
            case .simple(let name, _):
                return name
            case .qualified(_, let name, _):
                return name
            case .generic(let name, let params, _):
                return name + "_" + params.map(canonicalTypeName).joined(separator: "_")
            case .tuple(let labels, let elements, _):
                let inner = elements.map(canonicalTypeName).joined(separator: "_")
                return "tuple_" + labels.map { $0 ?? "_" }.joined(separator: "_") + "_" + inner
            case .function, .pointer:
                return annotation.describe()
                    .replacingOccurrences(of: "[^A-Za-z0-9_\u{4e00}-\u{9fff}]", with: "_", options: .regularExpression)
            }
        }

        private func instanceName(base: String, types: [String]) -> String {
            return base + "__tv_" + types.joined(separator: "_")
        }

        // MARK: 语句

        private func block(_ node: Block, env: [String: String], isCompileTime: Bool) -> Block {
            valueScopes.append([])
            defer { valueScopes.removeLast() }
            var current = env
            var out: [Statement] = []
            for item in node.statements {
                out.append(contentsOf: statementList(item, env: &current, isCompileTime: isCompileTime))
            }
            return Block(statements: out, location: node.location)
        }

        private func statementList(
            _ node: Statement, env: inout [String: String], isCompileTime: Bool
        ) -> [Statement] {
            switch node {
            case .unrollStatement(let pattern, let table, let body, let location):
                return expandUnroll(
                    pattern: pattern, table: table, body: body, location: location,
                    env: env, isCompileTime: isCompileTime)

            case .varDecl(let name, let annotation, let initializer, let isMutable, let location):
                let annotationMentionsType = annotation.map(containsType) ?? false
                let initialTypeValue = initializer.flatMap { resolveTypeValue($0, env: env) }
                if isMutable && annotationMentionsType {
                    errors.append(.typeValueInRuntimePosition(location: location))
                    return []
                }
                if !isMutable, isCompileTime, annotationMentionsType || initialTypeValue != nil {
                    if let value = initialTypeValue {
                        env[name] = value
                        return []
                    }
                    if annotationMentionsType, let annotation {
                        errors.append(.typeValueInRuntimePosition(location: annotationLocation(annotation)))
                        return []
                    }
                }
                if annotationMentionsType || initialTypeValue != nil {
                    errors.append(.typeValueInRuntimePosition(location: location))
                    return []
                }
                let mappedInit = initializer.map { expression($0, env: env, isCompileTime: isCompileTime) }
                bindValue(name)
                return [
                    .varDecl(
                        name: name, typeAnnotation: optSubstitute(annotation, env),
                        initializer: mappedInit, isMutable: isMutable, location: location)
                ]

            case .varDestructure(let names, let annotation, let initializer, let isMutable, let location):
                if let annotation, containsType(annotation) {
                    errors.append(.typeValueInRuntimePosition(location: location))
                    return []
                }
                let mappedInit = initializer.map { expression($0, env: env, isCompileTime: isCompileTime) }
                for name in names { bindValue(name) }
                return [
                    .varDestructure(
                        names: names, typeAnnotation: optSubstitute(annotation, env),
                        initializer: mappedInit,
                        isMutable: isMutable, location: location)
                ]

            case .assign(let target, let value, let location):
                if case .identifier(let name) = target, env[name] != nil {
                    errors.append(.typeValueInRuntimePosition(location: location))
                    return []
                }
                return [
                    .assign(
                        target: assignTarget(target, env: env, isCompileTime: isCompileTime),
                        value: expression(value, env: env, isCompileTime: isCompileTime), location: location)
                ]

            case .returnStatement(let value, let location):
                return [
                    .returnStatement(
                        value: value.map { expression($0, env: env, isCompileTime: isCompileTime) },
                        location: location)
                ]

            case .breakStatement, .continueStatement, .passStatement, .captureStatement:
                return [node]

            case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, let label, let location):
                return [
                    .ifStatement(
                        condition: expression(condition, env: env, isCompileTime: isCompileTime),
                        thenBlock: block(thenBlock, env: env, isCompileTime: isCompileTime),
                        elifs: elifs.map {
                            ElifBranch(
                                condition: expression($0.condition, env: env, isCompileTime: isCompileTime),
                                block: block($0.block, env: env, isCompileTime: isCompileTime),
                                location: $0.location)
                        },
                        elseBlock: elseBlock.map { block($0, env: env, isCompileTime: isCompileTime) },
                        label: label, location: location)
                ]

            case .whileStatement(let condition, let body, let step, let label, let location):
                return [
                    .whileStatement(
                        condition: expression(condition, env: env, isCompileTime: isCompileTime),
                        body: block(body, env: env, isCompileTime: isCompileTime),
                        step: step.map { block($0, env: env, isCompileTime: isCompileTime) },
                        label: label, location: location)
                ]

            case .forStatement(let pattern, let iterable, let body, let step, let label, let location):
                let loopBody = withValueScope(pattern) {
                    block(body, env: env, isCompileTime: isCompileTime)
                }
                let loopStep = withValueScope(pattern) {
                    step.map { block($0, env: env, isCompileTime: isCompileTime) }
                }
                return [
                    .forStatement(
                        pattern: pattern,
                        iterable: expression(iterable, env: env, isCompileTime: isCompileTime),
                        body: loopBody,
                        step: loopStep,
                        label: label, location: location)
                ]

            case .matchStatement(let value, let cases, let location):
                return [
                    .matchStatement(
                        value: expression(value, env: env, isCompileTime: isCompileTime),
                        cases: cases.map { branch in
                            MatchCase(
                                pattern: branch.pattern, bindings: branch.bindings,
                                block: withValueScope(branch.bindings.map { $0.varName }) {
                                    block(branch.block, env: env, isCompileTime: isCompileTime)
                                },
                                location: branch.location, spelling: branch.spelling,
                                patternLocation: branch.patternLocation)
                        },
                        location: location)
                ]

            case .scopedBlock(let label, let body, let location):
                return [
                    .scopedBlock(
                        label: label, body: block(body, env: env, isCompileTime: isCompileTime),
                        location: location)
                ]

            case .detachStatement(let expr, let location):
                return [
                    .detachStatement(
                        expression: expression(expr, env: env, isCompileTime: isCompileTime),
                        location: location)
                ]

            case .expressionStmt(let expr, let location):
                return [
                    .expressionStmt(
                        expr: expression(expr, env: env, isCompileTime: isCompileTime),
                        location: location)
                ]

            case .deferStatement(let inner, let location):
                var localEnv = env
                let mapped = statementList(inner, env: &localEnv, isCompileTime: isCompileTime)
                if let first = mapped.first { return [.deferStatement(statement: first, location: location)] }
                return []
            }
        }

        private func annotationLocation(_ annotation: TypeAnnotation) -> SourceLocation {
            switch annotation {
            case .simple(_, let loc), .qualified(_, _, let loc), .tuple(_, _, let loc),
                .generic(_, _, let loc), .function(_, _, _, _, let loc), .pointer(_, let loc):
                return loc
            }
        }

        private func assignTarget(
            _ target: AssignTarget, env: [String: String], isCompileTime: Bool
        ) -> AssignTarget {
            switch target {
            case .identifier:
                return target
            case .member(let object, let name):
                return .member(
                    object: expression(object, env: env, isCompileTime: isCompileTime), name: name)
            case .subscript(let expr, let index):
                return .subscript(
                    expr: expression(expr, env: env, isCompileTime: isCompileTime),
                    index: expression(index, env: env, isCompileTime: isCompileTime))
            }
        }

        // MARK: unroll 展开

        private func expandUnroll(
            pattern: [String], table: Expression, body: Block, location: SourceLocation,
            env: [String: String], isCompileTime: Bool
        ) -> [Statement] {
            let before = errors.count
            guard let rows = tableRows(table, env: env) else { return [] }
            checkUnrollBody(body, pattern: pattern, base: envelope())
            guard errors.count == before else { return [] }

            var out: [Statement] = []
            for (index, row) in rows.enumerated() {
                guard row.count == pattern.count else {
                    errors.append(
                        .unrollRowMismatch(
                            row: index + 1, expected: pattern.count, actual: row.count,
                            location: row.first?.location ?? location))
                    continue
                }
                var map: [String: Expression] = [:]
                for (slot, name) in pattern.enumerated() where name != "_" {
                    map[name] = row[slot]
                }
                let cloned = substituteBlock(body, map: map)
                out.append(contentsOf: block(cloned, env: env, isCompileTime: isCompileTime).statements)
            }
            return out
        }

        private func envelope() -> SourceLocation {
            return SourceLocation(line: 0, column: 0, fileName: "")
        }

        /// 表求值：就地字面量数组或 `@members(类型值)`；不合规时登记错误并返回 nil。
        private func tableRows(_ table: Expression, env: [String: String]) -> [[Expression]]? {
            if case .arrayLiteral(let elements, let loc) = table {
                if elements.isEmpty {
                    errors.append(.unrollEmptyTable(location: table.location))
                    return nil
                }
                if elements.count > CompileTimeElaborator.rowLimit {
                    errors.append(
                        .unrollTooManyRows(
                            count: elements.count, limit: CompileTimeElaborator.rowLimit, location: loc))
                    return nil
                }
                var out: [[Expression]] = []
                for element in elements {
                    if case .tuple(_, let components, _) = element {
                        guard components.allSatisfy(isScalarLiteral) else {
                            errors.append(.unrollTableNotLiteral(location: element.location))
                            return nil
                        }
                        out.append(components)
                        continue
                    }
                    guard isScalarLiteral(element) else {
                        errors.append(.unrollTableNotLiteral(location: element.location))
                        return nil
                    }
                    out.append([element])
                }
                return out
            }
            if case .atBuiltin(let name, let arguments, let tableLoc) = table {
                guard name == "members" else {
                    errors.append(.unrollTableNotLiteral(location: table.location))
                    return nil
                }
                guard arguments.count == 1 else {
                    errors.append(
                        .atBuiltinArgumentCountMismatch(
                            name: "members", expected: 1, got: arguments.count, location: tableLoc))
                    return nil
                }
                let argument = arguments[0].expression
                guard let typeName = resolveTypeValue(argument, env: env) else {
                    errors.append(.atMembersArgumentNotTypeValue(location: argument.location))
                    return nil
                }
                guard let members = memberTables[typeName], !members.isEmpty else {
                    errors.append(.typeHasNoMemberTable(typeName: typeName, location: tableLoc))
                    return nil
                }
                if members.count > CompileTimeElaborator.rowLimit {
                    errors.append(
                        .unrollTooManyRows(
                            count: members.count, limit: CompileTimeElaborator.rowLimit, location: tableLoc))
                    return nil
                }
                return members.map { [.stringLiteral(value: $0, location: tableLoc)] }
            }
            errors.append(.unrollTableNotLiteral(location: table.location))
            return nil
        }

        private func isScalarLiteral(_ node: Expression) -> Bool {
            switch node {
            case .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral:
                return true
            case .unary(let op, let operand, _):
                guard op == .minus else { return false }
                if case .integerLiteral = operand { return true }
                if case .floatLiteral = operand { return true }
                return false
            default:
                return false
            }
        }

        // MARK: 表达式

        private func expression(
            _ node: Expression, env: [String: String], isCompileTime: Bool
        ) -> Expression {
            switch node {
            case .identifier(let name, let loc):
                if env[name] != nil || (isKnownTypeName(name) && !isShadowedByValue(name)) {
                    errors.append(.typeValueInRuntimePosition(location: loc))
                }
                return node

            case .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral,
                .selfKeyword, .selfTypeKeyword, .dotCaseRef:
                return node

            case .stringInterpolation(let segments, let loc):
                let mapped: [InterpolationSegment] = segments.map { segment in
                    if case .expression(let inner) = segment {
                        return .expression(expression(inner, env: env, isCompileTime: isCompileTime))
                    }
                    return segment
                }
                return .stringInterpolation(segments: mapped, location: loc)

            case .binary(let left, let op, let right, let loc):
                return .binary(
                    left: expression(left, env: env, isCompileTime: isCompileTime), op: op,
                    right: expression(right, env: env, isCompileTime: isCompileTime), location: loc)

            case .unary(let op, let operand, let loc):
                return .unary(
                    op: op, operand: expression(operand, env: env, isCompileTime: isCompileTime),
                    location: loc)

            case .call(let callee, let arguments, let loc):
                return call(callee: callee, arguments: arguments, location: loc,
                            env: env, isCompileTime: isCompileTime)

            case .member(let object, let name, let loc):
                // `类型.名字()` 的接收者位保持静态派发语义：类型名在此不是运行期值。
                if case .identifier(let typeName, _) = object, isKnownTypeName(typeName) {
                    return .member(object: object, name: name, location: loc)
                }
                return .member(
                    object: expression(object, env: env, isCompileTime: isCompileTime),
                    name: name, location: loc)

            case .tupleIndex(let object, let index, let loc):
                return .tupleIndex(
                    object: expression(object, env: env, isCompileTime: isCompileTime),
                    index: index, location: loc)

            case .tuple(let labels, let elements, let loc):
                return .tuple(
                    labels: labels,
                    elements: elements.map { expression($0, env: env, isCompileTime: isCompileTime) },
                    location: loc)

            case .arrayLiteral(let elements, let loc):
                return .arrayLiteral(
                    elements: elements.map { expression($0, env: env, isCompileTime: isCompileTime) },
                    location: loc)

            case .dictionaryLiteral(let entries, let loc):
                return .dictionaryLiteral(
                    entries: entries.map {
                        DictEntry(
                            key: expression($0.key, env: env, isCompileTime: isCompileTime),
                            value: expression($0.value, env: env, isCompileTime: isCompileTime),
                            valueType: optSubstitute($0.valueType, env))
                    },
                    location: loc)

            case .setLiteral(let elements, let loc):
                return .setLiteral(
                    elements: elements.map { expression($0, env: env, isCompileTime: isCompileTime) },
                    location: loc)

            case .subscript(let expr, let index, let loc):
                return .subscript(
                    expr: expression(expr, env: env, isCompileTime: isCompileTime),
                    index: expression(index, env: env, isCompileTime: isCompileTime), location: loc)

            case .funcLiteral(let decl, let loc):
                return .funcLiteral(decl: literalFunc(decl, env: env, isCompileTime: isCompileTime), location: loc)

            case .genericConstruct(let typeName, let typeArgs, let arguments, let loc):
                let substitutedArgs = typeArgs.map { substitute($0, env) }
                if let template = templates[typeName], !template.genericParams.isEmpty {
                    guard substitutedArgs.count == template.genericParams.count else {
                        errors.append(
                            .genericArgumentCountMismatch(
                                typeName: typeName, expected: template.genericParams.count,
                                got: substitutedArgs.count, location: loc))
                        return node
                    }
                    let names = substitutedArgs.map(canonicalTypeName)
                    var bindings: [String: String] = [:]
                    for (index, param) in template.genericParams.enumerated() {
                        bindings[param.name] = names[index]
                    }
                    let concreteName = ensureInstance(template: template, bindings: bindings, typeNames: names)
                    let mappedArgs = arguments.map {
                        CallArgument(
                            label: $0.label,
                            expression: expression($0.expression, env: env, isCompileTime: isCompileTime),
                            location: $0.location)
                    }
                    return .call(callee: .identifier(name: concreteName, location: loc), arguments: mappedArgs, location: loc)
                }
                return .genericConstruct(
                    typeName: typeName, typeArgs: substitutedArgs,
                    arguments: arguments.map {
                        CallArgument(
                            label: $0.label,
                            expression: expression($0.expression, env: env, isCompileTime: isCompileTime),
                            location: $0.location)
                    },
                    location: loc)

            case .atBuiltin(let name, let arguments, let loc):
                return atBuiltin(name: name, arguments: arguments, location: loc,
                                 env: env, isCompileTime: isCompileTime)

            case .join(let inner, let loc, let form):
                return .join(expression(inner, env: env, isCompileTime: isCompileTime), loc, form)

            case .tryExpression(let operand, let errorVar, let handler, let loc):
                let handlerBlock = withValueScope(errorVar.isEmpty ? [] : [errorVar]) {
                    block(handler, env: env, isCompileTime: isCompileTime)
                }
                return .tryExpression(
                    operand: expression(operand, env: env, isCompileTime: isCompileTime),
                    errorVar: errorVar,
                    handler: handlerBlock,
                    location: loc)

            case .unsafe(let operand, let loc):
                return .unsafe(operand: expression(operand, env: env, isCompileTime: isCompileTime), location: loc)

            case .weakRef(let operand, let loc):
                return .weakRef(operand: expression(operand, env: env, isCompileTime: isCompileTime), location: loc)

            case .addressOf(let operand, let loc):
                return .addressOf(operand: expression(operand, env: env, isCompileTime: isCompileTime), location: loc)

            case .cast(let operand, let target, let loc):
                return .cast(
                    operand: expression(operand, env: env, isCompileTime: isCompileTime),
                    target: substitute(target, env), location: loc)
            }
        }

        private func literalFunc(
            _ decl: FuncDecl, env: [String: String], isCompileTime: Bool
        ) -> FuncDecl {
            let body = withValueScope(decl.params.map { $0.name }) {
                decl.body.map { block($0, env: env, isCompileTime: isCompileTime) }
            }
            return FuncDecl(
                name: decl.name, modifiers: decl.modifiers, genericParams: decl.genericParams,
                params: decl.params.map {
                    Parameter(
                        name: $0.name, typeAnnotation: optSubstitute($0.typeAnnotation, env),
                        isUsing: $0.isUsing)
                },
                returnTypes: decl.returnTypes.map { substitute($0, env) },
                returnLabels: decl.returnLabels, isAsync: decl.isAsync,
                returnAnnotated: decl.returnAnnotated, body: body,
                location: decl.location, captured: decl.captured)
        }

        private func call(
            callee: Expression, arguments: [CallArgument], location: SourceLocation,
            env: [String: String], isCompileTime: Bool
        ) -> Expression {
            if case .identifier(let calleeName, _) = callee, let template = templates[calleeName],
                !typeParamNames(of: template).isEmpty
            {
                let typeParams = typeParamNames(of: template)
                if arguments.count != template.params.count {
                    errors.append(
                        .argumentCountMismatch(
                            expected: template.params.count, got: arguments.count, location: location))
                    return nodeCall(callee: callee, arguments: arguments, location: location,
                                    env: env, isCompileTime: isCompileTime)
                }
                var typeBindings: [String: String] = [:]
                var typeNames: [String] = []
                var consumed = Set<Int>()
                var failed = false
                for param in template.params {
                    guard let index = argumentIndex(for: param, in: arguments) else {
                        failed = true
                        errors.append(
                            .argumentCountMismatch(
                                expected: template.params.count, got: arguments.count, location: location))
                        break
                    }
                    if typeParams.contains(param.name) {
                        consumed.insert(index)
                        let argument = arguments[index]
                        guard let typeName = resolveTypeValue(argument.expression, env: env) else {
                            failed = true
                            errors.append(
                                .typeValueArgumentNotTypeValue(
                                    param: param.name,
                                    location: argument.location ?? argument.expression.location))
                            continue
                        }
                        typeBindings[param.name] = typeName
                        typeNames.append(typeName)
                    }
                }
                if failed {
                    return nodeCall(callee: callee, arguments: arguments, location: location,
                                    env: env, isCompileTime: isCompileTime)
                }
                let concreteName = ensureInstance(
                    template: template, bindings: typeBindings, typeNames: typeNames)
                let runtimeArguments = arguments.enumerated().compactMap { index, argument -> CallArgument? in
                    if consumed.contains(index) { return nil }
                    return CallArgument(
                        label: argument.label,
                        expression: expression(argument.expression, env: env, isCompileTime: isCompileTime),
                        location: argument.location)
                }
                return .call(
                    callee: .identifier(name: concreteName, location: location),
                    arguments: runtimeArguments, location: location)
            }
            return nodeCall(callee: callee, arguments: arguments, location: location,
                            env: env, isCompileTime: isCompileTime)
        }

        private func nodeCall(
            callee: Expression, arguments: [CallArgument], location: SourceLocation,
            env: [String: String], isCompileTime: Bool
        ) -> Expression {
            let mappedCallee: Expression
            if case .identifier(let name, _) = callee, isKnownTypeName(name) {
                mappedCallee = callee
            } else {
                mappedCallee = expression(callee, env: env, isCompileTime: isCompileTime)
            }
            let mappedArgs = arguments.map {
                CallArgument(
                    label: $0.label,
                    expression: expression($0.expression, env: env, isCompileTime: isCompileTime),
                    location: $0.location)
            }
            return .call(callee: mappedCallee, arguments: mappedArgs, location: location)
        }

        private func argumentIndex(for param: Parameter, in arguments: [CallArgument]) -> Int? {
            if let labeled = arguments.firstIndex(where: { $0.label == param.name }) {
                return labeled
            }
            if param.name.hasPrefix("_") {
                return arguments.firstIndex(where: { $0.label == nil })
            }
            return nil
        }

        private func atBuiltin(
            name: String, arguments: [CallArgument], location: SourceLocation,
            env: [String: String], isCompileTime: Bool
        ) -> Expression {
            if name == "field" {
                guard arguments.count == 2 else {
                    errors.append(
                        .atBuiltinArgumentCountMismatch(
                            name: name, expected: 2, got: arguments.count, location: location))
                    return .atBuiltin(
                        name: name,
                        arguments: arguments.map {
                            CallArgument(
                                label: nil,
                                expression: expression($0.expression, env: env, isCompileTime: isCompileTime),
                                location: $0.location)
                        },
                        location: location)
                }
                let receiver = expression(arguments[0].expression, env: env, isCompileTime: isCompileTime)
                let nameArgument = arguments[1]
                switch nameArgument.expression {
                case .stringLiteral:
                    break
                default:
                    errors.append(.atFieldNameNotCompileTime(location: nameArgument.expression.location))
                }
                return .atBuiltin(
                    name: name,
                    arguments: [
                        CallArgument(label: nil, expression: receiver, location: arguments[0].location),
                        CallArgument(label: nil, expression: nameArgument.expression, location: nameArgument.location),
                    ],
                    location: location)
            }
            // `@members` 出现在表位以外与未知 `@` 名由类型检查统一报（E4-059 / E4-065）。
            return .atBuiltin(
                name: name,
                arguments: arguments.map {
                    CallArgument(
                        label: nil,
                        expression: expression($0.expression, env: env, isCompileTime: isCompileTime),
                        location: $0.location)
                },
                location: location)
        }

        // MARK: 实例生成

        private func ensureInstance(
            template: FuncDecl, bindings: [String: String], typeNames: [String]
        ) -> String {
            let name = instanceName(base: template.name, types: typeNames)
            if generated[name] != nil || generating.contains(name) { return name }
            generating.insert(name)
            defer { generating.remove(name) }
            let typeParams = Set(typeParamNames(of: template))
            let runtimeParams = template.params.filter { !typeParams.contains($0.name) }
            let newParams = runtimeParams.map { param in
                Parameter(
                    name: param.name, typeAnnotation: optSubstitute(param.typeAnnotation, bindings),
                    isUsing: param.isUsing)
            }
            let newReturns = template.returnTypes.map { substitute($0, bindings) }
            let newBody = template.body.map { block($0, env: bindings, isCompileTime: true) }
            let decl = FuncDecl(
                name: name, modifiers: template.modifiers, genericParams: [],
                params: newParams, returnTypes: newReturns, returnLabels: template.returnLabels,
                isAsync: template.isAsync, returnAnnotated: template.returnAnnotated,
                body: newBody, location: template.location, captured: template.captured)
            generated[name] = decl
            generatedList.append(decl)
            return name
        }

        // MARK: 同名预检（unroll 体）

        private func checkUnrollBody(_ body: Block, pattern: [String], base: SourceLocation) {
            let names = Set(pattern.filter { $0 != "_" })
            for item in body.statements { checkUnrollStmt(item, names: names, topLevel: true, base: base) }
        }

        private func conflict(
            _ name: String, names: Set<String>, topLevel: Bool, _ loc: SourceLocation
        ) {
            if names.contains(name) {
                errors.append(
                    .unrollBodyNameConflict(
                        name: name, reason: DiagnosticText.key("E3-016_r01"), location: loc))
            } else if topLevel {
                errors.append(
                    .unrollBodyNameConflict(
                        name: name, reason: DiagnosticText.key("E3-016_r02"), location: loc))
            }
        }

        private func checkUnrollStmt(
            _ node: Statement, names: Set<String>, topLevel: Bool, base: SourceLocation
        ) {
            switch node {
            case .varDecl(let name, _, _, _, let loc):
                conflict(name, names: names, topLevel: topLevel, loc)
            case .varDestructure(let list, _, _, _, let loc):
                for name in list { conflict(name, names: names, topLevel: topLevel, loc) }
            case .captureStatement(let name, let loc):
                conflict(name, names: names, topLevel: topLevel, loc)
            case .assign(let target, let value, let loc):
                if case .identifier(let name) = target, names.contains(name) {
                    errors.append(
                        .unrollBodyNameConflict(
                            name: name, reason: DiagnosticText.key("E3-016_r03"), location: loc))
                }
                if case .member(let object, _) = target {
                    scanUnrollExpr(object, names: names, base: base)
                }
                if case .subscript(let expr, let index) = target {
                    scanUnrollExpr(expr, names: names, base: base)
                    scanUnrollExpr(index, names: names, base: base)
                }
                scanUnrollExpr(value, names: names, base: base)
            case .returnStatement(let value, _):
                if let value { scanUnrollExpr(value, names: names, base: base) }
            case .breakStatement, .continueStatement, .passStatement:
                break
            case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
                scanUnrollExpr(condition, names: names, base: base)
                for item in thenBlock.statements {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
                for branch in elifs {
                    scanUnrollExpr(branch.condition, names: names, base: base)
                    for item in branch.block.statements {
                        checkUnrollStmt(item, names: names, topLevel: false, base: base)
                    }
                }
                for item in elseBlock?.statements ?? [] {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            case .whileStatement(let condition, let body, let step, _, _):
                scanUnrollExpr(condition, names: names, base: base)
                for item in body.statements {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
                for item in step?.statements ?? [] {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            case .forStatement(let pattern, let iterable, let body, let step, _, let loc):
                for name in pattern { conflict(name, names: names, topLevel: false, loc) }
                scanUnrollExpr(iterable, names: names, base: base)
                for item in body.statements {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
                for item in step?.statements ?? [] {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            case .matchStatement(let value, let cases, _):
                scanUnrollExpr(value, names: names, base: base)
                for item in cases {
                    for binding in item.bindings {
                        conflict(binding.varName, names: names, topLevel: false, item.location)
                    }
                    for statement in item.block.statements {
                        checkUnrollStmt(statement, names: names, topLevel: false, base: base)
                    }
                }
            case .scopedBlock(_, let body, _):
                for item in body.statements {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            case .detachStatement(let expr, _):
                scanUnrollExpr(expr, names: names, base: base)
            case .expressionStmt(let expr, _):
                scanUnrollExpr(expr, names: names, base: base)
            case .deferStatement(let inner, _):
                checkUnrollStmt(inner, names: names, topLevel: false, base: base)
            case .unrollStatement(let pattern, let table, let body, let loc):
                for name in pattern { conflict(name, names: names, topLevel: false, loc) }
                scanUnrollExpr(table, names: names, base: base)
                for item in body.statements {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            }
        }

        private func scanUnrollExpr(_ node: Expression, names: Set<String>, base: SourceLocation) {
            switch node {
            case .identifier, .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral,
                .selfKeyword, .selfTypeKeyword, .dotCaseRef:
                break
            case .stringInterpolation(let segments, _):
                for segment in segments {
                    if case .expression(let inner) = segment {
                        scanUnrollExpr(inner, names: names, base: base)
                    }
                }
            case .binary(let left, _, let right, _):
                scanUnrollExpr(left, names: names, base: base)
                scanUnrollExpr(right, names: names, base: base)
            case .unary(_, let operand, _):
                scanUnrollExpr(operand, names: names, base: base)
            case .call(let callee, let arguments, _):
                scanUnrollExpr(callee, names: names, base: base)
                for item in arguments { scanUnrollExpr(item.expression, names: names, base: base) }
            case .member(let object, _, _), .tupleIndex(let object, _, _):
                scanUnrollExpr(object, names: names, base: base)
            case .tuple(_, let elements, _), .arrayLiteral(let elements, _), .setLiteral(let elements, _):
                for item in elements { scanUnrollExpr(item, names: names, base: base) }
            case .dictionaryLiteral(let entries, _):
                for entry in entries {
                    scanUnrollExpr(entry.key, names: names, base: base)
                    scanUnrollExpr(entry.value, names: names, base: base)
                }
            case .subscript(let expr, let index, _):
                scanUnrollExpr(expr, names: names, base: base)
                scanUnrollExpr(index, names: names, base: base)
            case .genericConstruct(_, _, let arguments, _):
                for item in arguments { scanUnrollExpr(item.expression, names: names, base: base) }
            case .atBuiltin(_, let arguments, _):
                for item in arguments { scanUnrollExpr(item.expression, names: names, base: base) }
            case .join(let inner, _, _), .unsafe(let inner, _), .addressOf(let inner, _),
                .weakRef(let inner, _):
                scanUnrollExpr(inner, names: names, base: base)
            case .cast(let operand, _, _):
                scanUnrollExpr(operand, names: names, base: base)
            case .funcLiteral(let decl, _):
                for param in decl.params {
                    conflict(param.name, names: names, topLevel: false, decl.location)
                }
                for item in decl.body?.statements ?? [] {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            case .tryExpression(let operand, let errorVar, let handler, _):
                scanUnrollExpr(operand, names: names, base: base)
                conflict(errorVar, names: names, topLevel: false, handler.location)
                for item in handler.statements {
                    checkUnrollStmt(item, names: names, topLevel: false, base: base)
                }
            }
        }

        // MARK: 模式替换克隆

        private func substituteBlock(_ block: Block, map: [String: Expression]) -> Block {
            Block(
                statements: block.statements.map { substituteStatement($0, map: map) },
                location: block.location)
        }

        private func substituteStatement(_ node: Statement, map: [String: Expression]) -> Statement {
            switch node {
            case .varDecl(let name, let type, let initializer, let isMutable, let loc):
                return .varDecl(
                    name: name, typeAnnotation: type,
                    initializer: initializer.map { substituteExpr($0, map: map) },
                    isMutable: isMutable, location: loc)
            case .varDestructure(let names, let type, let initializer, let isMutable, let loc):
                return .varDestructure(
                    names: names, typeAnnotation: type,
                    initializer: initializer.map { substituteExpr($0, map: map) },
                    isMutable: isMutable, location: loc)
            case .assign(let target, let value, let loc):
                let mappedTarget: AssignTarget
                switch target {
                case .identifier:
                    mappedTarget = target
                case .member(let object, let name):
                    mappedTarget = .member(object: substituteExpr(object, map: map), name: name)
                case .subscript(let expr, let index):
                    mappedTarget = .subscript(
                        expr: substituteExpr(expr, map: map), index: substituteExpr(index, map: map))
                }
                return .assign(
                    target: mappedTarget, value: substituteExpr(value, map: map), location: loc)
            case .returnStatement(let value, let loc):
                return .returnStatement(value: value.map { substituteExpr($0, map: map) }, location: loc)
            case .breakStatement, .continueStatement, .passStatement, .captureStatement:
                return node
            case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, let label, let loc):
                return .ifStatement(
                    condition: substituteExpr(condition, map: map),
                    thenBlock: substituteBlock(thenBlock, map: map),
                    elifs: elifs.map {
                        ElifBranch(
                            condition: substituteExpr($0.condition, map: map),
                            block: substituteBlock($0.block, map: map), location: $0.location)
                    },
                    elseBlock: elseBlock.map { substituteBlock($0, map: map) },
                    label: label, location: loc)
            case .whileStatement(let condition, let body, let step, let label, let loc):
                return .whileStatement(
                    condition: substituteExpr(condition, map: map),
                    body: substituteBlock(body, map: map),
                    step: step.map { substituteBlock($0, map: map) },
                    label: label, location: loc)
            case .forStatement(let pattern, let iterable, let body, let step, let label, let loc):
                return .forStatement(
                    pattern: pattern, iterable: substituteExpr(iterable, map: map),
                    body: substituteBlock(body, map: map),
                    step: step.map { substituteBlock($0, map: map) },
                    label: label, location: loc)
            case .matchStatement(let value, let cases, let loc):
                return .matchStatement(
                    value: substituteExpr(value, map: map),
                    cases: cases.map {
                        MatchCase(
                            pattern: $0.pattern, bindings: $0.bindings,
                            block: substituteBlock($0.block, map: map), location: $0.location,
                            spelling: $0.spelling, patternLocation: $0.patternLocation)
                    },
                    location: loc)
            case .scopedBlock(let label, let body, let loc):
                return .scopedBlock(label: label, body: substituteBlock(body, map: map), location: loc)
            case .detachStatement(let expr, let loc):
                return .detachStatement(expression: substituteExpr(expr, map: map), location: loc)
            case .expressionStmt(let expr, let loc):
                return .expressionStmt(expr: substituteExpr(expr, map: map), location: loc)
            case .deferStatement(let inner, let loc):
                return .deferStatement(statement: substituteStatement(inner, map: map), location: loc)
            case .unrollStatement(let pattern, let table, let body, let loc):
                return .unrollStatement(
                    pattern: pattern, table: substituteExpr(table, map: map),
                    body: substituteBlock(body, map: map), location: loc)
            }
        }

        private func substituteExpr(_ node: Expression, map: [String: Expression]) -> Expression {
            switch node {
            case .identifier(let name, _):
                return map[name] ?? node
            case .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral,
                .selfKeyword, .selfTypeKeyword, .dotCaseRef:
                return node
            case .stringInterpolation(let segments, let loc):
                return .stringInterpolation(
                    segments: segments.map { segment in
                        if case .expression(let inner) = segment {
                            return .expression(substituteExpr(inner, map: map))
                        }
                        return segment
                    },
                    location: loc)
            case .binary(let left, let op, let right, let loc):
                return .binary(
                    left: substituteExpr(left, map: map), op: op,
                    right: substituteExpr(right, map: map), location: loc)
            case .unary(let op, let operand, let loc):
                return .unary(op: op, operand: substituteExpr(operand, map: map), location: loc)
            case .call(let callee, let arguments, let loc):
                return .call(
                    callee: substituteExpr(callee, map: map),
                    arguments: arguments.map {
                        CallArgument(
                            label: $0.label, expression: substituteExpr($0.expression, map: map),
                            location: $0.location)
                    },
                    location: loc)
            case .member(let object, let name, let loc):
                return .member(object: substituteExpr(object, map: map), name: name, location: loc)
            case .tupleIndex(let object, let index, let loc):
                return .tupleIndex(object: substituteExpr(object, map: map), index: index, location: loc)
            case .tuple(let labels, let elements, let loc):
                return .tuple(
                    labels: labels, elements: elements.map { substituteExpr($0, map: map) }, location: loc)
            case .arrayLiteral(let elements, let loc):
                return .arrayLiteral(
                    elements: elements.map { substituteExpr($0, map: map) }, location: loc)
            case .dictionaryLiteral(let entries, let loc):
                return .dictionaryLiteral(
                    entries: entries.map {
                        DictEntry(
                            key: substituteExpr($0.key, map: map),
                            value: substituteExpr($0.value, map: map), valueType: $0.valueType)
                    },
                    location: loc)
            case .setLiteral(let elements, let loc):
                return .setLiteral(elements: elements.map { substituteExpr($0, map: map) }, location: loc)
            case .subscript(let expr, let index, let loc):
                return .subscript(
                    expr: substituteExpr(expr, map: map), index: substituteExpr(index, map: map),
                    location: loc)
            case .funcLiteral(let decl, let loc):
                return .funcLiteral(
                    decl: substituteFuncDecl(decl, map: map), location: loc)
            case .genericConstruct(let typeName, let typeArgs, let arguments, let loc):
                return .genericConstruct(
                    typeName: typeName, typeArgs: typeArgs,
                    arguments: arguments.map {
                        CallArgument(
                            label: $0.label, expression: substituteExpr($0.expression, map: map),
                            location: $0.location)
                    },
                    location: loc)
            case .atBuiltin(let name, let arguments, let loc):
                return .atBuiltin(
                    name: name,
                    arguments: arguments.map {
                        CallArgument(
                            label: nil, expression: substituteExpr($0.expression, map: map),
                            location: $0.location)
                    },
                    location: loc)
            case .join(let inner, let loc, let form):
                return .join(substituteExpr(inner, map: map), loc, form)
            case .tryExpression(let operand, let errorVar, let handler, let loc):
                return .tryExpression(
                    operand: substituteExpr(operand, map: map), errorVar: errorVar,
                    handler: substituteBlock(handler, map: map), location: loc)
            case .unsafe(let operand, let loc):
                return .unsafe(operand: substituteExpr(operand, map: map), location: loc)
            case .weakRef(let operand, let loc):
                return .weakRef(operand: substituteExpr(operand, map: map), location: loc)
            case .addressOf(let operand, let loc):
                return .addressOf(operand: substituteExpr(operand, map: map), location: loc)
            case .cast(let operand, let target, let loc):
                return .cast(operand: substituteExpr(operand, map: map), target: target, location: loc)
            }
        }

        private func substituteFuncDecl(_ decl: FuncDecl, map: [String: Expression]) -> FuncDecl {
            FuncDecl(
                name: decl.name, modifiers: decl.modifiers, genericParams: decl.genericParams,
                params: decl.params, returnTypes: decl.returnTypes, returnLabels: decl.returnLabels,
                isAsync: decl.isAsync, returnAnnotated: decl.returnAnnotated,
                body: decl.body.map { substituteBlock($0, map: map) },
                location: decl.location, captured: decl.captured)
        }
    }
}
