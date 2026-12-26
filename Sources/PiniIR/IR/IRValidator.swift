import Foundation
import PiniSemantics
import PiniSyntax

/// IR 结构不变量验证器：在任何后端读取 `IRModule` 之前走一遍整棵树，逐条核出「后端假定成立、
/// 而 IR 自己从未检查过」的事实。它不判语义（那在降载之前已定），也不判能力（那属后端声明）；
/// 违约报 `E6-011` 并附源码位置，后端里的 `fatalError` 由此退为兜底。
public enum IRValidator {

    /// 诊断码：E6「IR 生成」域的第十一号槽。全部规则共用一码，按规则键区分 —— 与能力门控同规，
    /// 资源层据此分派而不是读消息文本。
    public static let code = "\(DiagnosticDomain.irgen.rawValue)-011"

    /// 一条规则：稳定的英文键 + 一句中文说明「查的是什么」。键进诊断文本，测试与巡检验按它断言，
    /// 故不随文案改动。规则与后端 `fatalError` 的前置条件一一对应，后端加了新假定而这里没有
    /// 对应规则，即为缺口。
    public enum Rule: String, CaseIterable, Sendable {
        case blockPositions = "block-positions"
        case undeclaredVariable = "undeclared-variable"
        case undeclaredTarget = "undeclared-target"
        case nodeShape = "node-shape"
        case unknownNominal = "unknown-nominal"
        case unknownField = "unknown-field"
        case unknownEnumCase = "unknown-enum-case"
        case enumPayloadArity = "enum-payload-arity"
        case matchCase = "match-case"
        case controlFlowDepth = "control-flow-depth"
        case captureVisibility = "capture-visibility"
        case closureShape = "closure-shape"
        case joinShape = "join-shape"
        case typeMismatch = "type-mismatch"
        case asyncBody = "async-body"
        case frameSlotTable = "frame-slot-table"
        case resumeEntry = "resume-entry"
        case blockShape = "block-shape"
        case asyncForm = "async-form"
        case suspendSite = "suspend-site"

        /// 这条规则守的是什么，一句话。
        public var summary: DiagnosticText {
            switch self {
            case .blockPositions: return DiagnosticText.key("E6-011_s01")
            case .undeclaredVariable: return DiagnosticText.key("E6-011_s02")
            case .undeclaredTarget: return DiagnosticText.key("E6-011_s03")
            case .nodeShape: return DiagnosticText.key("E6-011_s04")
            case .unknownNominal: return DiagnosticText.key("E6-011_s05")
            case .unknownField: return DiagnosticText.key("E6-011_s06")
            case .unknownEnumCase: return DiagnosticText.key("E6-011_s07")
            case .enumPayloadArity: return DiagnosticText.key("E6-011_s08")
            case .matchCase: return DiagnosticText.key("E6-011_s09")
            case .controlFlowDepth: return DiagnosticText.key("E6-011_s10")
            case .captureVisibility: return DiagnosticText.key("E6-011_s11")
            case .closureShape: return DiagnosticText.key("E6-011_s12")
            case .joinShape: return DiagnosticText.key("E6-011_s13")
            case .typeMismatch: return DiagnosticText.key("E6-011_s14")
            case .asyncBody: return DiagnosticText.key("E6-011_s15")
            case .frameSlotTable: return DiagnosticText.key("E6-011_s16")
            case .resumeEntry: return DiagnosticText.key("E6-011_s17")
            case .blockShape: return DiagnosticText.key("E6-011_s18")
            case .asyncForm: return DiagnosticText.key("E6-011_s19")
            case .suspendSite: return DiagnosticText.key("E6-011_s20")
            }
        }
    }

    /// 一处违约。位置来自语句块的位置表（`IRBlock.positions`），能取到就带上文件名与行列。
    public struct Issue: Equatable, Sendable, CustomStringConvertible, DiagnosticProviding {
        public let rule: Rule
        /// 出事的函数名（源码名，方法带 mangle 后的后缀）。
        public let function: String
        public let location: SourceLocation
        /// 具体到哪个名字、哪个类型、哪一层深度。
        public let detail: DiagnosticText

        public init(rule: Rule, function: String, location: SourceLocation, detail: DiagnosticText) {
            self.rule = rule
            self.function = function
            self.location = location
            self.detail = detail
        }

        public var description: String { "[\(rule.rawValue)] \(function): \(detail.key)" }

        public var diagnosticCode: String { IRValidator.code }
        public var diagnosticSeverity: DiagnosticSeverity { .error }
        public var suggestion: String? { nil }
        public var diagnosticLocation: SourceLocation { location }
    }

    /// 一次验证的全部违约。首处的码位与位置供诊断渲染，`issues` 供调用方与测试逐条读。
    public struct Failure: Error, Sendable, CustomStringConvertible, LocalizedError, DiagnosticProviding {
        public let issues: [Issue]

        public init(issues: [Issue]) {
            self.issues = issues
        }

        /// 一行一条，供不套诊断模板的调用方直出。
        public var report: String { issues.map(\.description).joined(separator: "；") }

        public var description: String { "IR validation failed (\(issues.count)): \(report)" }
        public var errorDescription: String? { description }

        public var diagnosticCode: String { IRValidator.code }
        public var diagnosticSeverity: DiagnosticSeverity { .error }
        public var suggestion: String? { nil }
        public var diagnosticLocation: SourceLocation {
            issues.first?.location ?? SourceLocation(line: 0, column: 0, fileName: "")
        }
    }

    /// 全量验证：一次走完，不在首错停下 —— 一处形状错会连带出它的下游，逐条给全才看得出根因。
    public static func validate(_ module: IRModule) -> [Issue] {
        var walker = Walker(module: module)
        walker.run()
        return walker.issues
    }

    /// 验证并在有违约时抛出。CLI 与解释器入口用它，后端拿到的模块因此已经过一遍。
    public static func check(_ module: IRModule) throws {
        let issues = validate(module)
        guard issues.isEmpty else { throw Failure(issues: issues) }
    }
}

// MARK: - 行走

/// 一次验证的游标：模块级名字表 + 逐函数的作用域栈与控制流深度。
/// 作用域模型与发射器逐条同规（同名遮蔽、闭包体重置、try 的错误变量登记在当前帧）——
/// 判据是「发射器会不会在这里找不到槽」，不是「语言是否该允许」。
private typealias Issue = IRValidator.Issue
private typealias Rule = IRValidator.Rule

private struct Walker {

    let module: IRModule
    /// 已知函数名：源码名与 mangle 名各收一份，函数值取哪一种拼法都算数。
    let functionNames: Set<String>
    /// 按名取函数体：判「这次调用是不是派发」要读被调者自己的 `isAsync`，类型回答不了。
    let functions: [String: IRFunction]
    let types: [String: IRTypeDecl]
    let enums: [String: IREnumDecl]
    /// 外部数据符号的声明类型：不在函数作用域里，故单独一张表。
    let foreignData: [String: IRType]

    var issues: [Issue] = []

    var functionName = ""
    var fallbackLocation = SourceLocation(line: 0, column: 0, fileName: "")
    var returnType: IRType?
    var scopes: [[String: IRType]] = []
    var breakableFrames = 0
    var loopFrames = 0
    /// 当前函数是不是成形后的可恢复体：只有它允许块节点与挂起节点，且启函数级帧槽作用域。
    var formedAsync = false
    /// 帧槽表按变量名的类型索引；只在 `formedAsync` 时有效。
    var frameSlotTypes: [String: IRType] = [:]
    /// 续跑表：站点编号到续跑块号。
    var resumeBlocks: [Int: Int] = [:]
    /// 正在遍历未展开结构化语句的子块：可恢复节点不得出现在这里。
    var structuredNesting = 0

    init(module: IRModule) {
        self.module = module
        var names: Set<String> = []
        var table: [String: IRTypeDecl] = [:]
        var bodies: [String: IRFunction] = [:]
        for function in module.functions {
            names.insert(function.name)
            names.insert(IRName.mangle(function.name))
            bodies[function.name] = function
            bodies[IRName.mangle(function.name)] = function
        }
        for type in module.types {
            table[type.name] = type
            for method in type.methods {
                names.insert(method.name)
                names.insert(IRName.mangle(method.name))
                bodies[method.name] = method
                bodies[IRName.mangle(method.name)] = method
            }
        }
        var enumTable: [String: IREnumDecl] = [:]
        for decl in module.enums { enumTable[decl.name] = decl }
        var foreignDataTable: [String: IRType] = [:]
        for block in module.foreigns {
            for entry in block.data { foreignDataTable[entry.name] = entry.type }
        }
        self.functionNames = names
        self.functions = bodies
        self.types = table
        self.enums = enumTable
        self.foreignData = foreignDataTable
    }

    mutating func run() {
        var seen: Set<String> = []
        for function in module.functions where seen.insert(function.name).inserted {
            walk(function)
        }
        for type in module.types {
            for method in type.methods where seen.insert(method.name).inserted {
                walk(method)
            }
        }
        walkFieldDefaults()
    }

    /// 字段初值在构造点求值，取不到任何局部槽：以空作用域验，函数名记作 `类型.字段`。
    mutating func walkFieldDefaults() {
        for type in module.types {
            for field in type.fields {
                guard let defaultValue = field.defaultValue else { continue }
                functionName = "\(type.name).\(field.name)"
                fallbackLocation = SourceLocation(line: 0, column: 0, fileName: "")
                returnType = nil
                scopes = [[:]]
                breakableFrames = 0
                loopFrames = 0
                walk(defaultValue, at: nil)
            }
        }
    }

    mutating func report(_ rule: Rule, _ detail: DiagnosticText, at location: SourceLocation?) {
        issues.append(
            Issue(rule: rule, function: functionName, location: location ?? fallbackLocation, detail: detail))
    }

    mutating func walk(_ function: IRFunction) {
        functionName = function.name
        fallbackLocation = SourceLocation(line: 0, column: 0, fileName: function.sourceFile)
        returnType = function.returnType
        breakableFrames = 0
        loopFrames = 0
        formedAsync = false
        frameSlotTypes = [:]
        resumeBlocks = [:]
        scopes = [[:]]
        if function.isAsync, function.returnType?.resultOkType == nil {
            report(
                .asyncBody,
                DiagnosticText("E6-011_d01", nested: ["a0": function.returnType.map { .raw($0.display) } ?? DiagnosticText.key("E6-011_t01")]),
                at: nil)
        }
        let recoverable =
            function.isAsync
            && (!function.frameSlots.isEmpty || !function.resumeEntries.isEmpty
                || Self.containsRecoverableNode(function.body))
        if recoverable {
            formedAsync = true
            for (index, slot) in function.frameSlots.enumerated() {
                if slot.slot != index + 1 {
                    report(
                        .frameSlotTable,
                        DiagnosticText("E6-011_d02", ["a0": String(describing: index + 1), "a1": String(describing: slot.name), "a2": String(describing: slot.slot)]),
                        at: nil)
                }
                if frameSlotTypes[slot.name] != nil {
                    report(.frameSlotTable, DiagnosticText("E6-011_d03", ["a0": String(describing: slot.name)]), at: nil)
                }
                frameSlotTypes[slot.name] = slot.type
            }
            for parameter in function.params {
                guard let slotType = frameSlotTypes[parameter.name] else {
                    report(.frameSlotTable, DiagnosticText("E6-011_d04", ["a0": String(describing: parameter.name)]), at: nil)
                    continue
                }
                if !slotType.isAssignable(to: parameter.type), !parameter.type.isAssignable(to: slotType) {
                    report(
                        .frameSlotTable,
                        DiagnosticText("E6-011_d05", ["a0": String(describing: parameter.name), "a1": String(describing: parameter.type.display), "a2": String(describing: slotType.display)]),
                        at: nil)
                }
            }
            for (index, entry) in function.resumeEntries.enumerated() {
                if entry.site < 1 || resumeBlocks[entry.site] != nil {
                    report(.resumeEntry, DiagnosticText("E6-011_d06", ["a0": String(describing: entry.site)]), at: nil)
                }
                if index > 0, entry.site <= function.resumeEntries[index - 1].site {
                    report(.resumeEntry, DiagnosticText("E6-011_d07", ["a0": String(describing: entry.site)]), at: nil)
                }
                resumeBlocks[entry.site] = entry.block
            }
            // 成形后的变量可见域是函数级：帧槽表就是声明表，形参已并入其中。
            for slot in function.frameSlots { scopes[0][slot.name] = slot.type }
            validateFormedBody(function)
        } else {
            for parameter in function.params { scopes[0][parameter.name] = parameter.type }
        }
        walkStatements(function.body, inherited: nil)
    }

    // MARK: 可恢复体结构

    /// 体外层是否出现只属于成形可恢复体的语句节点（块标号、跳转、挂起、续跑取回）。
    /// 只看语句与子块，不看表达式：表达式里的取消查询由遍历表达式时按 `formedAsync` 判定。
    static func containsRecoverableNode(_ block: IRBlock) -> Bool {
        for statement in block.statements {
            switch statement {
            case .markBlock, .jumpBlock, .branchBlock, .suspend, .resumeBind:
                return true
            case .ifStmt(_, _, let thenBody, let elseBody):
                if containsRecoverableNode(thenBody) { return true }
                if let elseBody, containsRecoverableNode(elseBody) { return true }
            case .whileStmt(_, let body, let step):
                if containsRecoverableNode(body) { return true }
                if let step, containsRecoverableNode(step) { return true }
            case .forInStmt(_, _, _, _, let body, let step):
                if containsRecoverableNode(body) { return true }
                if let step, containsRecoverableNode(step) { return true }
            case .deferStmt(let body):
                if containsRecoverableNode(body) { return true }
            case .tryStmt(_, _, let handler, _, _):
                if containsRecoverableNode(handler) { return true }
            case .matchStmt(_, let cases, _):
                if cases.contains(where: { containsRecoverableNode($0.body) }) { return true }
            default:
                break
            }
        }
        return false
    }

    /// 成形后可恢复体的结构规则：块表、终结语句、续跑表与挂起点配对。
    mutating func validateFormedBody(_ function: IRFunction) {
        let statements = function.body.statements
        guard case .markBlock(let head)? = statements.first, head == 0 else {
            report(.blockShape, DiagnosticText.key("E6-011_d08"), at: nil)
            return
        }
        var blockRanges: [Int: Range<Int>] = [:]
        var currentBlock: Int?
        var currentStart = 0
        for (index, statement) in statements.enumerated() {
            guard case .markBlock(let id) = statement else { continue }
            if let previous = currentBlock {
                blockRanges[previous] = (currentStart + 1)..<index
            } else if id != 0 || index != 0 {
                report(.blockShape, DiagnosticText.key("E6-011_d09"), at: nil)
            }
            if blockRanges[id] != nil || currentBlock == id {
                report(.blockShape, DiagnosticText("E6-011_d10", ["a0": String(describing: id)]), at: nil)
            }
            if index != 0, id == 0 {
                report(.blockShape, DiagnosticText.key("E6-011_d11"), at: nil)
            }
            currentBlock = id
            currentStart = index
        }
        if let last = currentBlock {
            blockRanges[last] = (currentStart + 1)..<statements.count
        }
        let blockIds = Set(blockRanges.keys)
        var suspendSites: Set<Int> = []
        var resumeBindBlocks: [Int: Int] = [:]
        for blockId in blockRanges.keys.sorted() {
            guard let range = blockRanges[blockId] else { continue }
            var terminated = false
            for index in range {
                let statement = statements[index]
                switch statement {
                case .jumpBlock(let target):
                    if !blockIds.contains(target) {
                        report(.blockShape, DiagnosticText("E6-011_d12", ["a0": String(describing: blockId), "a1": String(describing: target)]), at: nil)
                    }
                    terminated = true
                case .branchBlock(_, let thenBlock, let elseBlock):
                    if !blockIds.contains(thenBlock) {
                        report(.blockShape, DiagnosticText("E6-011_d13", ["a0": String(describing: blockId), "a1": String(describing: thenBlock)]), at: nil)
                    }
                    if !blockIds.contains(elseBlock) {
                        report(.blockShape, DiagnosticText("E6-011_d14", ["a0": String(describing: blockId), "a1": String(describing: elseBlock)]), at: nil)
                    }
                    terminated = true
                case .returnStmt, .panicStmt:
                    terminated = true
                case .suspend(let site, _, _, _, _):
                    if site < 1 || !suspendSites.insert(site).inserted {
                        report(.resumeEntry, DiagnosticText("E6-011_d15", ["a0": String(describing: site)]), at: nil)
                    }
                case .resumeBind(let site, _, _, _):
                    if resumeBindBlocks[site] != nil {
                        report(.resumeEntry, DiagnosticText("E6-011_d16", ["a0": String(describing: site)]), at: nil)
                    }
                    resumeBindBlocks[site] = blockId
                    if index != range.lowerBound {
                        report(.resumeEntry, DiagnosticText("E6-011_d17", ["a0": String(describing: site), "a1": String(describing: blockId)]), at: nil)
                    }
                default:
                    break
                }
                if terminated {
                    if index + 1 < range.upperBound {
                        report(.blockShape, DiagnosticText("E6-011_d18", ["a0": String(describing: blockId)]), at: nil)
                    }
                    break
                }
            }
            if !terminated {
                report(.blockShape, DiagnosticText("E6-011_d19", ["a0": String(describing: blockId)]), at: nil)
            }
        }
        for entry in function.resumeEntries {
            guard blockIds.contains(entry.block) else {
                report(.resumeEntry, DiagnosticText("E6-011_d20", ["a0": String(describing: entry.site), "a1": String(describing: entry.block)]), at: nil)
                continue
            }
            if !suspendSites.contains(entry.site) {
                report(.resumeEntry, DiagnosticText("E6-011_d21", ["a0": String(describing: entry.site)]), at: nil)
            }
            if resumeBindBlocks[entry.site] != entry.block {
                let actual: DiagnosticText = resumeBindBlocks[entry.site].map { .raw(String($0)) } ?? DiagnosticText.key("E6-011_t02")
                report(
                    .resumeEntry,
                    DiagnosticText("E6-011_d22", ["a0": String(describing: entry.site), "a1": String(describing: entry.block)], nested: ["a2": actual]),
                    at: nil)
            }
        }
        for site in suspendSites.sorted() where resumeBlocks[site] == nil {
            report(.resumeEntry, DiagnosticText("E6-011_d23", ["a0": String(describing: site)]), at: nil)
        }
        for site in resumeBindBlocks.keys.sorted() where resumeBlocks[site] == nil {
            report(.resumeEntry, DiagnosticText("E6-011_d24", ["a0": String(describing: site)]), at: nil)
        }
    }

    // MARK: 作用域

    func lookup(_ name: String) -> IRType? {
        for frame in scopes.reversed() {
            if let type = frame[name] { return type }
        }
        return nil
    }

    /// 值位上的类型：在节点的 `staticType` 之外修正一处 —— 调用节点带的是被调方**体内**产出的类型
    /// （异步函数是 `Result`），而调用点拿到的是句柄 `Future`。判据取被调者自己的 `isAsync`：
    /// 「这次调用是不是派发」只有函数自己的事实能回答，类型不能。
    func effectiveType(of expr: IRExpr) -> IRType? {
        if case .call(let name, _, let bodyReturn) = expr,
            let callee = functions[name], callee.isAsync,
            let ok = bodyReturn?.resultOkType
        {
            return .future(ok: ok)
        }
        return expr.staticType
    }

    /// 下标位的容器：数组按元素类型算，字典的值类型就是「这一层拆出来的子容器」。
    /// 字典那一路由 `pini_dict_*` 自己拷键、定值，元素类型那一栏不参与，故不比对。
    mutating func checkSubscriptContainer(
        _ container: IRExpr, elementType: IRType, writing: Bool, at location: SourceLocation?
    ) {
        guard let containerType = effectiveType(of: container) else { return }
        switch containerType {
        case .array(let element), .slice(let element):
            if !element.isAssignable(to: elementType), !elementType.isAssignable(to: element) {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d25", ["a0": String(describing: elementType.display), "a1": String(describing: element.display)]),
                    at: location)
            }
        case .dict:
            break
        default:
            report(
                .nodeShape,
                DiagnosticText("E6-011_d26", ["a0": String(describing: containerType.display)]),
                at: location)
        }
    }

    mutating func declare(_ name: String, _ type: IRType) {
        scopes[scopes.count - 1][name] = type
    }

    mutating func walkStatements(_ block: IRBlock, inherited: SourceLocation?) {
        if !block.positions.isEmpty, block.positions.count != block.statements.count {
            report(
                .blockPositions,
                DiagnosticText("E6-011_d27", ["a0": String(describing: block.statements.count), "a1": String(describing: block.positions.count)]),
                at: inherited)
        }
        for (index, statement) in block.statements.enumerated() {
            walk(statement, at: block.position(at: index) ?? inherited)
        }
    }

    /// 子块：自身一帧，退出即弹；成形体内它只从结构化语句抵达，故计入嵌套层数。
    mutating func walk(_ block: IRBlock, at location: SourceLocation?) {
        scopes.append([:])
        structuredNesting += 1
        walkStatements(block, inherited: location)
        structuredNesting -= 1
        scopes.removeLast()
    }

    // MARK: 语句

    mutating func walk(_ statement: IRStmt, at location: SourceLocation?) {
        switch statement {
        case .allocVar(let name, let type, _, let initializer, _):
            // 登记排在初值求值之后：`var x = x` 的右边取的是外层那个 x，不是刚分配的空槽。
            if let initializer {
                if let valueType = effectiveType(of: initializer), !valueType.isAssignable(to: type) {
                    report(
                        .typeMismatch,
                        DiagnosticText("E6-011_d28", ["a0": String(describing: name), "a1": String(describing: valueType.display), "a2": String(describing: type.display)]),
                        at: location)
                }
                walk(initializer, at: location)
            }
            declare(name, type)

        case .storeVar(let name, let type, let value, _, _):
            if let declared = lookup(name) {
                if !declared.isAssignable(to: type), !type.isAssignable(to: declared) {
                    report(
                        .typeMismatch,
                        DiagnosticText("E6-011_d29", ["a0": String(describing: name), "a1": String(describing: type.display), "a2": String(describing: declared.display)]),
                        at: location)
                }
            } else {
                report(.undeclaredVariable, DiagnosticText("E6-011_d30", ["a0": String(describing: name)]), at: location)
            }
            if let valueType = effectiveType(of: value), !valueType.isAssignable(to: type) {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d31", ["a0": String(describing: name), "a1": String(describing: valueType.display), "a2": String(describing: type.display)]),
                    at: location)
            }
            walk(value, at: location)

        case .releaseVar(let name, let type):
            // 槽必须已声明且类型一致：释放错槽等于还掉别人的那一份，出口还要再还一次不存在的份额。
            if let declared = lookup(name) {
                if !declared.isAssignable(to: type), !type.isAssignable(to: declared) {
                    report(
                        .typeMismatch,
                        DiagnosticText("E6-011_d32", ["a0": String(describing: name), "a1": String(describing: type.display), "a2": String(describing: declared.display)]),
                        at: location)
                }
            } else {
                report(.undeclaredVariable, DiagnosticText("E6-011_d33", ["a0": String(describing: name)]), at: location)
            }

        case .ifStmt(let label, let condition, let thenBody, let elseBody):
            if let conditionType = effectiveType(of: condition), conditionType != .boolean {
                report(.typeMismatch, DiagnosticText("E6-011_d34", ["a0": String(describing: conditionType.display)]), at: location)
            }
            walk(condition, at: location)
            if label != nil { breakableFrames += 1 }
            walk(thenBody, at: location)
            if let elseBody { walk(elseBody, at: location) }
            if label != nil { breakableFrames -= 1 }

        case .whileStmt(let condition, let body, let step):
            if let conditionType = effectiveType(of: condition), conditionType != .boolean {
                report(.typeMismatch, DiagnosticText("E6-011_d35", ["a0": String(describing: conditionType.display)]), at: location)
            }
            walk(condition, at: location)
            breakableFrames += 1
            loopFrames += 1
            walk(body, at: location)
            if let step { walk(step, at: location) }
            loopFrames -= 1
            breakableFrames -= 1

        case .forInStmt(let pattern, let elementTypes, let kind, let iterable, let body, let step):
            if pattern.count != elementTypes.count {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d36", ["a0": String(describing: pattern.count), "a1": String(describing: elementTypes.count)]),
                    at: location)
            }
            checkIterable(kind: kind, iterable, at: location)
            walk(iterable, at: location)
            breakableFrames += 1
            loopFrames += 1
            walk(pattern: pattern, elementTypes: elementTypes, block: body, at: location)
            if let step {
                walk(pattern: pattern, elementTypes: elementTypes, block: step, at: location)
            }
            loopFrames -= 1
            breakableFrames -= 1

        case .returnStmt(let value, _):
            if let value {
                if let declared = returnType {
                    if let valueType = effectiveType(of: value), !valueType.isAssignable(to: declared) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d37", ["a0": String(describing: valueType.display), "a1": String(describing: declared.display)]),
                            at: location)
                    }
                } else {
                    report(.typeMismatch, DiagnosticText.key("E6-011_d38"), at: location)
                }
                walk(value, at: location)
            } else if let declared = returnType {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d39", ["a0": String(describing: declared.display)]),
                    at: location)
            }

        case .exprStmt(let expression):
            walk(expression, at: location)

        case .deferStmt(let body):
            walk(body, at: location)

        case .tryStmt(let operand, let errorVar, let handler, let okTarget, let type):
            if let operandType = effectiveType(of: operand), operandType.resultOkType == nil {
                report(
                    .nodeShape,
                    DiagnosticText("E6-011_d40", ["a0": String(describing: operandType.display)]),
                    at: location)
            }
            if type.resultOkType == nil {
                report(.nodeShape, DiagnosticText("E6-011_d41", ["a0": String(describing: type.display)]), at: location)
            }
            walk(operand, at: location)
            // 错误变量登记在当前帧：发射层在分派前就把它写进作用域，handler 与后续语句都看得见。
            declare(errorVar, type.resultErrorType ?? .i64)
            walk(handler, at: location)
            if let okTarget, lookup(okTarget) == nil {
                report(.undeclaredTarget, DiagnosticText("E6-011_d42", ["a0": String(describing: okTarget)]), at: location)
            }

        case .subscriptStore(let container, let index, let value, let elementType, _):
            checkSubscriptContainer(container, elementType: elementType, writing: true, at: location)
            walk(container, at: location)
            walk(index, at: location)
            walk(value, at: location)

        case .breakStmt(let depth):
            if depth < 1 || depth > breakableFrames {
                report(
                    .controlFlowDepth,
                    DiagnosticText("E6-011_d43", ["a0": String(describing: depth), "a1": String(describing: breakableFrames)]),
                    at: location)
            }

        case .continueStmt(let depth):
            if depth < 1 || depth > loopFrames {
                report(
                    .controlFlowDepth,
                    DiagnosticText("E6-011_d44", ["a0": String(describing: depth), "a1": String(describing: loopFrames)]),
                    at: location)
            }

        case .panicStmt:
            break

        case .matchStmt(let scrutinee, let cases, let scrutineeType):
            if let actual = effectiveType(of: scrutinee), !actual.isAssignable(to: scrutineeType) {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d45", ["a0": String(describing: actual.display), "a1": String(describing: scrutineeType.display)]),
                    at: location)
            }
            walk(scrutinee, at: location)
            walk(cases: cases, scrutineeType: scrutineeType, at: location)

        case .fieldStore(let base, let slot, let value, let fieldType, _, _):
            checkField(base: base, slot: slot, type: fieldType, at: location)
            if let valueType = effectiveType(of: value), !valueType.isAssignable(to: fieldType) {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d46", ["a0": String(describing: slot), "a1": String(describing: valueType.display), "a2": String(describing: fieldType.display)]),
                    at: location)
            }
            walk(base, at: location)
            walk(value, at: location)

        case .captureMarker:
            break

        case .detachStmt(let inner):
            if let innerType = effectiveType(of: inner), case .future = innerType {} else {
                report(
                    .joinShape,
                    DiagnosticText("E6-011_d47", nested: ["a0": effectiveType(of: inner).map { .raw($0.display) } ?? DiagnosticText.key("E6-011_t01")]),
                    at: location)
            }
            walk(inner, at: location)

        case .markBlock, .jumpBlock:
            if !formedAsync || structuredNesting > 0 {
                report(.asyncForm, DiagnosticText.key("E6-011_d48"), at: location)
            }

        case .branchBlock(let condition, _, _):
            if !formedAsync || structuredNesting > 0 {
                report(.asyncForm, DiagnosticText.key("E6-011_d48"), at: location)
            }
            if let conditionType = effectiveType(of: condition), conditionType != .boolean {
                report(.typeMismatch, DiagnosticText("E6-011_d49", ["a0": String(describing: conditionType.display)]), at: location)
            }
            walk(condition, at: location)

        case .suspend(_, let future, let handleVar, let resultVar, let resultType):
            walk(future, at: location)
            if !formedAsync || structuredNesting > 0 {
                report(.asyncForm, DiagnosticText.key("E6-011_d50"), at: location)
                break
            }
            checkSuspendSite(
                future: future, handleVar: handleVar, resultVar: resultVar, resultType: resultType,
                at: location)

        case .resumeBind(_, let handleVar, let resultVar, let resultType):
            if !formedAsync || structuredNesting > 0 {
                report(.asyncForm, DiagnosticText.key("E6-011_d51"), at: location)
                break
            }
            checkResumeBind(
                handleVar: handleVar, resultVar: resultVar, resultType: resultType, at: location)
        }
    }

    /// 挂起点的类型相容：future 是任务句柄，句柄槽与结果槽都在帧槽表内且与站点类型一致。
    mutating func checkSuspendSite(
        future: IRExpr, handleVar: String, resultVar: String, resultType: IRType,
        at location: SourceLocation?
    ) {
        if resultType.resultOkType == nil {
            report(.suspendSite, DiagnosticText("E6-011_d52", ["a0": String(describing: resultType.display)]), at: location)
        }
        let handleSlotType = frameSlotTypes[handleVar]
        if handleSlotType == nil {
            report(.suspendSite, DiagnosticText("E6-011_d53", ["a0": String(describing: handleVar)]), at: location)
        }
        if let resultSlotType = frameSlotTypes[resultVar] {
            if !resultSlotType.isAssignable(to: resultType), !resultType.isAssignable(to: resultSlotType) {
                report(
                    .suspendSite,
                    DiagnosticText("E6-011_d54", ["a0": String(describing: resultVar), "a1": String(describing: resultSlotType.display), "a2": String(describing: resultType.display)]),
                    at: location)
            }
        } else {
            report(.suspendSite, DiagnosticText("E6-011_d55", ["a0": String(describing: resultVar)]), at: location)
        }
        if let handleSlotType {
            if case .future(let ok) = handleSlotType {
                if let settled = resultType.resultOkType, !ok.isAssignable(to: settled) {
                    report(
                        .suspendSite,
                        DiagnosticText("E6-011_d56", ["a0": String(describing: handleVar), "a1": String(describing: ok.display), "a2": String(describing: settled.display)]),
                        at: location)
                }
            } else {
                report(
                    .suspendSite,
                    DiagnosticText("E6-011_d57", ["a0": String(describing: handleVar), "a1": String(describing: handleSlotType.display)]),
                    at: location)
            }
        }
        if let futureType = effectiveType(of: future) {
            if case .future(let ok) = futureType {
                if let settled = resultType.resultOkType, !ok.isAssignable(to: settled) {
                    report(
                        .suspendSite,
                        DiagnosticText("E6-011_d58", ["a0": String(describing: ok.display), "a1": String(describing: settled.display)]),
                        at: location)
                }
                if let handleSlotType, !handleSlotType.isAssignable(to: futureType),
                    !futureType.isAssignable(to: handleSlotType)
                {
                    report(
                        .suspendSite,
                        DiagnosticText("E6-011_d59", ["a0": String(describing: handleSlotType.display), "a1": String(describing: futureType.display)]),
                        at: location)
                }
            } else {
                report(.suspendSite, DiagnosticText("E6-011_d60", ["a0": String(describing: futureType.display)]), at: location)
            }
        }
    }

    /// 续跑取回的类型相容：句柄槽是任务句柄、结果槽是站点 Result，两者都在帧槽表内。
    mutating func checkResumeBind(
        handleVar: String, resultVar: String, resultType: IRType, at location: SourceLocation?
    ) {
        if resultType.resultOkType == nil {
            report(.resumeEntry, DiagnosticText("E6-011_d61", ["a0": String(describing: resultType.display)]), at: location)
        }
        if let handleSlotType = frameSlotTypes[handleVar] {
            if case .future = handleSlotType {} else {
                report(
                    .resumeEntry,
                    DiagnosticText("E6-011_d62", ["a0": String(describing: handleVar), "a1": String(describing: handleSlotType.display)]),
                    at: location)
            }
        } else {
            report(.resumeEntry, DiagnosticText("E6-011_d63", ["a0": String(describing: handleVar)]), at: location)
        }
        if let resultSlotType = frameSlotTypes[resultVar] {
            if !resultSlotType.isAssignable(to: resultType), !resultType.isAssignable(to: resultSlotType) {
                report(
                    .resumeEntry,
                    DiagnosticText("E6-011_d64", ["a0": String(describing: resultVar), "a1": String(describing: resultSlotType.display), "a2": String(describing: resultType.display)]),
                    at: location)
            }
        } else {
            report(.resumeEntry, DiagnosticText("E6-011_d65", ["a0": String(describing: resultVar)]), at: location)
        }
    }

    mutating func walk(pattern: [String], elementTypes: [IRType], block: IRBlock, at location: SourceLocation?) {
        scopes.append([:])
        for (index, name) in pattern.enumerated() where index < elementTypes.count {
            if name != "_" { declare(name, elementTypes[index]) }
        }
        structuredNesting += 1
        walkStatements(block, inherited: location)
        structuredNesting -= 1
        scopes.removeLast()
    }

    mutating func walk(cases: [IRMatchCase], scrutineeType: IRType, at location: SourceLocation?) {
        switch scrutineeType {
        case .enumeration(let name):
            guard let decl = enums[name] else {
                report(.unknownNominal, DiagnosticText("E6-011_d66", ["a0": String(describing: name)]), at: location)
                for matchCase in cases { walk(matchCase: matchCase, payloadTypes: [], at: location) }
                return
            }
            for matchCase in cases {
                var payloadTypes: [IRType] = []
                if matchCase.caseName != "_" {
                    guard let enumCase = decl.cases.first(where: { $0.name == matchCase.caseName }) else {
                        report(
                            .matchCase,
                            DiagnosticText("E6-011_d67", ["a0": String(describing: name), "a1": String(describing: matchCase.caseName)]),
                            at: location)
                        continue
                    }
                    payloadTypes = enumCase.payloadTypes
                }
                if matchCase.bindings.count > payloadTypes.count {
                    report(
                        .enumPayloadArity,
                        DiagnosticText("E6-011_d68", ["a0": String(describing: matchCase.caseName), "a1": String(describing: matchCase.bindings.count), "a2": String(describing: payloadTypes.count)]),
                        at: location)
                }
                walk(matchCase: matchCase, payloadTypes: payloadTypes, at: location)
            }

        case .optional(let wrapped):
            for matchCase in cases {
                if matchCase.bindings.count > 1 {
                    report(
                        .enumPayloadArity,
                        DiagnosticText("E6-011_d69", ["a0": String(describing: matchCase.caseName), "a1": String(describing: matchCase.bindings.count)]),
                        at: location)
                }
                walk(matchCase: matchCase, payloadTypes: [wrapped], at: location)
            }

        case .result(let ok, let error):
            // 分派面与发射层同规：ok 取载荷槽 1，err 取错误槽 2，两侧都按自己的类型绑定。
            for matchCase in cases {
                let bindingType: IRType?
                switch matchCase.caseName {
                case "ok": bindingType = ok
                case "err": bindingType = error
                case "_": bindingType = nil
                default:
                    report(
                        .matchCase,
                        DiagnosticText("E6-011_d70", ["a0": String(describing: matchCase.caseName)]),
                        at: location)
                    bindingType = nil
                }
                if matchCase.bindings.count > 1 {
                    report(
                        .enumPayloadArity,
                        DiagnosticText("E6-011_d71", ["a0": String(describing: matchCase.caseName), "a1": String(describing: matchCase.bindings.count)]),
                        at: location)
                }
                walk(
                    matchCase: matchCase, payloadTypes: bindingType.map { [$0] } ?? [],
                    at: location)
            }

        default:
            // 裸值分支的绑定取判别式本身的类型 —— 与降载同一条规则：分支体引用它时要看得见。
            for matchCase in cases {
                let payloadTypes = Array(repeating: scrutineeType, count: matchCase.bindings.count)
                walk(matchCase: matchCase, payloadTypes: payloadTypes, at: location)
            }
        }
    }

    mutating func walk(matchCase: IRMatchCase, payloadTypes: [IRType], at location: SourceLocation?) {
        scopes.append([:])
        for (index, name) in matchCase.bindings.enumerated() where index < payloadTypes.count {
            if let name { declare(name, payloadTypes[index]) }
        }
        structuredNesting += 1
        walkStatements(matchCase.body, inherited: location)
        structuredNesting -= 1
        scopes.removeLast()
    }

    mutating func checkIterable(kind: IRForIterableKind, _ iterable: IRExpr, at location: SourceLocation?) {
        guard let type = effectiveType(of: iterable) else { return }
        let matches: Bool
        switch kind {
        case .array: matches = type.isArray
        case .slice: matches = type.isSlice
        case .set: if case .set = type { matches = true } else { matches = false }
        case .dict: if case .dict = type { matches = true } else { matches = false }
        }
        if !matches {
            report(
                .nodeShape,
                DiagnosticText("E6-011_d72", ["a0": String(describing: type.display)]),
                at: location)
        }
    }

    mutating func checkField(base: IRExpr, slot: Int, type: IRType, at location: SourceLocation?) {
        guard let baseType = effectiveType(of: base) else { return }
        guard case .nominal(let name, _) = baseType else {
            report(.nodeShape, DiagnosticText("E6-011_d73", ["a0": String(describing: baseType.display)]), at: location)
            return
        }
        guard let decl = types[name] else {
            report(.unknownNominal, DiagnosticText("E6-011_d74", ["a0": String(describing: name)]), at: location)
            return
        }
        guard slot >= 0 && slot < decl.fields.count else {
            report(
                .unknownField,
                DiagnosticText("E6-011_d75", ["a0": String(describing: name), "a1": String(describing: decl.fields.count), "a2": String(describing: slot)]),
                at: location)
            return
        }
        let declared = decl.fields[slot]
        if !declared.type.isAssignable(to: type), !type.isAssignable(to: declared.type) {
            report(
                .typeMismatch,
                DiagnosticText("E6-011_d76", ["a0": String(describing: name), "a1": String(describing: slot), "a2": String(describing: declared.type.display), "a3": String(describing: type.display)]),
                at: location)
        }
    }

    // MARK: 表达式

    mutating func walk(_ expr: IRExpr, at location: SourceLocation?) {
        switch expr {
        case .intConst, .floatConst, .boolConst, .stringConst, .readLine:
            break

        case .load(let name, let type):
            checkName(name, declaredType: type, node: DiagnosticText.key("E6-011_t03"), at: location)

        case .addressOfVar(let name, let type):
            checkName(name, declaredType: type, node: DiagnosticText.key("E6-011_t04"), at: location)

        case .foreignDataAddress(let name, let type):
            guard let declared = foreignData[name] else {
                report(.undeclaredVariable, DiagnosticText("E6-011_d77", ["a0": String(describing: name)]), at: location)
                break
            }
            if !declared.isAssignable(to: type), !type.isAssignable(to: declared) {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d78", ["a0": String(describing: name), "a1": String(describing: declared.display), "a2": String(describing: type.display)]),
                    at: location)
            }

        case .binary(_, let lhs, let rhs, _):
            walk(lhs, at: location)
            walk(rhs, at: location)

        /// 短路节点带控制流：发射层据左值决定是否走右分支，故两侧与结果都必须是 Bool。
        /// 判据只看静态类型，不看值 —— 类型不对时发射出的 `br i1` 会拿到非 i1 值。
        case .shortCircuit(_, let lhs, let rhs, let type):
            walk(lhs, at: location)
            walk(rhs, at: location)
            if type != .boolean {
                report(.nodeShape, DiagnosticText("E6-011_d79", ["a0": String(describing: type.display)]), at: location)
            }
            for (side, operand) in [(DiagnosticText.key("E4-001_t38"), lhs), (DiagnosticText.key("E4-001_t39"), rhs)] {
                guard let operandType = effectiveType(of: operand), operandType != .boolean else { continue }
                report(.typeMismatch, DiagnosticText("E6-011_d80", ["a1": String(describing: operandType.display)], nested: ["a0": side]), at: location)
            }

        case .unary(_, let operand, _):
            walk(operand, at: location)

        case .call(_, let arguments, _):
            for argument in arguments { walk(argument, at: location) }

        case .printCall(let argument):
            walk(argument, at: location)

        case .constantEnumText(let enumName, let value):
            walk(value, at: location)
            guard let decl = enums[enumName], let underlying = decl.constantUnderlying else {
                report(.typeMismatch, DiagnosticText("E6-011_d81", ["a0": String(describing: enumName)]), at: location)
                break
            }
            if let valueType = effectiveType(of: value), valueType != underlying {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d82", ["a0": String(describing: enumName), "a1": String(describing: valueType.display), "a2": String(describing: underlying.display)]),
                    at: location)
            }

        case .printMulti(let arguments):
            for argument in arguments { walk(argument, at: location) }

        case .resultConstruct(_, let payload, let type):
            if type.resultOkType == nil {
                report(.nodeShape, DiagnosticText("E6-011_d83", ["a0": String(describing: type.display)]), at: location)
            }
            walk(payload, at: location)

        case .optionalConstruct(_, let payload, let type):
            if type.optionalWrapped == nil {
                report(.nodeShape, DiagnosticText("E6-011_d84", ["a0": String(describing: type.display)]), at: location)
            }
            if let payload { walk(payload, at: location) }

        case .arrayLiteral(let elements, let type):
            if type.arrayElementType == nil {
                report(.nodeShape, DiagnosticText("E6-011_d85", ["a0": String(describing: type.display)]), at: location)
            }
            for element in elements { walk(element, at: location) }

        case .subscriptGet(let container, let index, let type):
            if let containerType = effectiveType(of: container) {
                switch containerType {
                case .array(let element), .slice(let element):
                    if !element.isAssignable(to: type), !type.isAssignable(to: element) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d86", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                case .dict(_, let value):
                    if !value.isAssignable(to: type) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d87", ["a0": String(describing: type.display), "a1": String(describing: value.display)]),
                            at: location)
                    }
                case .string, .char:
                    // 字符串的下标单位是字素簇，取出的元素不在容器的槽里而是新建的 `Char`。
                    if type != .char, type != .string {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d88", ["a0": String(describing: type.display)]),
                            at: location)
                    }
                default:
                    report(
                        .nodeShape,
                        DiagnosticText("E6-011_d89", ["a0": String(describing: containerType.display)]),
                        at: location)
                }
            }
            walk(container, at: location)
            walk(index, at: location)

        case .lenCall(let argument):
            walk(argument, at: location)

        case .optionalGet(let container, let index, let type):
            if let containerType = effectiveType(of: container) {
                switch containerType {
                case .array(let element), .slice(let element):
                    if type.optionalWrapped.map({ !element.isAssignable(to: $0) }) ?? true {
                        report(
                            .nodeShape,
                            DiagnosticText("E6-011_d90", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                case .string, .char:
                    // 字符串的下标是字素簇，与数组同一形态，但元素不是容器里的槽。
                    if let wrapped = type.optionalWrapped, wrapped != .char, wrapped != .string {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d91", ["a0": String(describing: type.display)]),
                            at: location)
                    }
                case .dict(_, let value):
                    // 字典的宽容读与数组同形：命中得 some，缺失键得 none。`get` 走的是先问存在性再取值，
                    // 故这里与数组共用同一个节点，没有单独的字典节点。
                    if type.optionalWrapped.map({ !value.isAssignable(to: $0) }) ?? true {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d92", ["a0": String(describing: type.display), "a1": String(describing: value.display)]),
                            at: location)
                    }
                default:
                    report(
                        .nodeShape,
                        DiagnosticText("E6-011_d93", ["a0": String(describing: containerType.display)]),
                        at: location)
                }
            }
            walk(container, at: location)
            walk(index, at: location)

        case .sliceCall(let container, let start, let end, let type):
            if let containerType = effectiveType(of: container) {
                switch containerType {
                case .array(let element), .slice(let element):
                    if !type.isAssignable(to: .slice(element: element)) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d94", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                case .string, .char:
                    if type != .string { report(.typeMismatch, DiagnosticText("E6-011_d95", ["a0": String(describing: type.display)]), at: location) }
                default:
                    report(.nodeShape, DiagnosticText("E6-011_d96", ["a0": String(describing: containerType.display)]), at: location)
                }
            }
            walk(container, at: location)
            walk(start, at: location)
            walk(end, at: location)

        case .construct(let type):
            requireNominal(type, node: DiagnosticText.key("E6-011_t05"), at: location)

        case .enumConstruct(let enumName, let caseName, let tag, let payloads, let payloadTypes, let type):
            if case .enumeration(let named) = type {
                if named != enumName {
                    report(
                        .nodeShape,
                        DiagnosticText("E6-011_d97", ["a0": String(describing: type.display), "a1": String(describing: enumName)]),
                        at: location)
                }
            } else {
                report(.nodeShape, DiagnosticText("E6-011_d98", ["a0": String(describing: type.display)]), at: location)
            }
            if let decl = enums[enumName] {
                if let enumCase = decl.cases.first(where: { $0.name == caseName }) {
                    if enumCase.tag != tag {
                        report(
                            .unknownEnumCase,
                            DiagnosticText("E6-011_d99", ["a0": String(describing: enumName), "a1": String(describing: caseName), "a2": String(describing: enumCase.tag), "a3": String(describing: tag)]),
                            at: location)
                    }
                    if enumCase.payloadTypes.count != payloads.count || payloadTypes.count != payloads.count {
                        report(
                            .enumPayloadArity,
                            DiagnosticText("E6-011_d100", ["a0": String(describing: enumName), "a1": String(describing: caseName), "a2": String(describing: enumCase.payloadTypes.count), "a3": String(describing: payloads.count), "a4": String(describing: payloadTypes.count)]),
                            at: location)
                    }
                } else {
                    report(.unknownEnumCase, DiagnosticText("E6-011_d67", ["a0": String(describing: enumName), "a1": String(describing: caseName)]), at: location)
                }
            } else {
                report(.unknownNominal, DiagnosticText("E6-011_d101", ["a0": String(describing: enumName)]), at: location)
            }
            for payload in payloads { walk(payload, at: location) }

        case .enumTagGet(let value):
            if let subject = effectiveType(of: value) {
                switch subject {
                case .enumeration, .optional, .result: break
                default:
                    report(
                        .nodeShape,
                        DiagnosticText("E6-011_d102", ["a0": String(describing: subject.display)]),
                        at: location)
                }
            }
            walk(value, at: location)

        case .enumPayloadGet(let value, let caseName, let index, let type):
            if let subject = effectiveType(of: value) {
                switch subject {
                case .enumeration(let enumName):
                    if let decl = enums[enumName] {
                        if let enumCase = decl.cases.first(where: { $0.name == caseName }) {
                            if index < 0 || index >= enumCase.payloadTypes.count {
                                report(
                                    .enumPayloadArity,
                                    DiagnosticText("E6-011_d103", ["a0": String(describing: enumName), "a1": String(describing: caseName), "a2": String(describing: enumCase.payloadTypes.count), "a3": String(describing: index)]),
                                    at: location)
                            } else if !type.isAssignable(to: enumCase.payloadTypes[index]) {
                                report(
                                    .typeMismatch,
                                    DiagnosticText("E6-011_d104", ["a0": String(describing: enumName), "a1": String(describing: caseName), "a2": String(describing: index), "a3": String(describing: enumCase.payloadTypes[index].display), "a4": String(describing: type.display)]),
                                    at: location)
                            }
                        } else {
                            report(.unknownEnumCase, DiagnosticText("E6-011_d67", ["a0": String(describing: enumName), "a1": String(describing: caseName)]), at: location)
                        }
                    } else {
                        report(.unknownNominal, DiagnosticText("E6-011_d101", ["a0": String(describing: enumName)]), at: location)
                    }
                case .optional(let wrapped):
                    if caseName != "some" {
                        report(.unknownEnumCase, DiagnosticText("E6-011_d105", ["a0": String(describing: caseName)]), at: location)
                    }
                    if index != 0 {
                        report(.enumPayloadArity, DiagnosticText("E6-011_d106", ["a0": String(describing: index)]), at: location)
                    }
                    if !type.isAssignable(to: wrapped) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d107", ["a0": String(describing: wrapped.display), "a1": String(describing: type.display)]),
                            at: location)
                    }
                case .result(let ok, let error):
                    if caseName == "ok" {
                        if !type.isAssignable(to: ok) {
                            report(.typeMismatch, DiagnosticText("E6-011_d108", ["a0": String(describing: ok.display), "a1": String(describing: type.display)]), at: location)
                        }
                    } else if caseName == "err" {
                        if !type.isAssignable(to: error) {
                            report(
                                .typeMismatch,
                                DiagnosticText("E6-011_d109", ["a0": String(describing: type.display)]),
                                at: location)
                        }
                    } else {
                        report(.unknownEnumCase, DiagnosticText("E6-011_d110", ["a0": String(describing: caseName)]), at: location)
                    }
                    if index != 0 {
                        report(.enumPayloadArity, DiagnosticText("E6-011_d111", ["a0": String(describing: index)]), at: location)
                    }
                default:
                    report(
                        .nodeShape,
                        DiagnosticText("E6-011_d112", ["a0": String(describing: subject.display)]),
                        at: location)
                }
            }
            walk(value, at: location)

        case .fieldGet(let base, let slot, let type):
            checkField(base: base, slot: slot, type: type, at: location)
            walk(base, at: location)

        case .dictLiteral(let entries, let type):
            if case .dict = type {} else {
                report(.nodeShape, DiagnosticText("E6-011_d113", ["a0": String(describing: type.display)]), at: location)
            }
            for entry in entries {
                walk(entry.key, at: location)
                walk(entry.value, at: location)
            }

        case .setLiteral(let elements, let type):
            if case .set = type {} else {
                report(.nodeShape, DiagnosticText("E6-011_d114", ["a0": String(describing: type.display)]), at: location)
            }
            for element in elements { walk(element, at: location) }

        case .tupleConstruct(let labels, let elements, let type):
            if labels.count != elements.count {
                report(
                    .nodeShape,
                    DiagnosticText("E6-011_d115", ["a0": String(describing: labels.count), "a1": String(describing: elements.count)]),
                    at: location)
            }
            if case .tuple(_, let fieldTypes) = type {
                if fieldTypes.count != elements.count {
                    report(
                        .nodeShape,
                        DiagnosticText("E6-011_d116", ["a0": String(describing: fieldTypes.count), "a1": String(describing: elements.count)]),
                        at: location)
                }
            } else {
                report(.nodeShape, DiagnosticText("E6-011_d117", ["a0": String(describing: type.display)]), at: location)
            }
            for element in elements { walk(element, at: location) }

        case .tupleIndexGet(let base, let index, let type):
            if let baseType = effectiveType(of: base) {
                if case .tuple(_, let fieldTypes) = baseType {
                    if index < 0 || index >= fieldTypes.count {
                        report(
                            .nodeShape,
                            DiagnosticText("E6-011_d118", ["a0": String(describing: index), "a1": String(describing: fieldTypes.count)]),
                            at: location)
                    } else if !fieldTypes[index].isAssignable(to: type), !type.isAssignable(to: fieldTypes[index]) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d119", ["a0": String(describing: type.display), "a1": String(describing: index), "a2": String(describing: fieldTypes[index].display)]),
                            at: location)
                    }
                } else {
                    report(.nodeShape, DiagnosticText("E6-011_d120", ["a0": String(describing: baseType.display)]), at: location)
                }
            }
            walk(base, at: location)

        case .closureLiteral(_, let paramNames, let paramTypes, let closureReturn, let captures, let body, let type):
            walkClosure(
                paramNames: paramNames, paramTypes: paramTypes, returnType: closureReturn,
                captures: captures, body: body, type: type, at: location)

        case .functionValue(let name, _):
            if !functionNames.contains(name) {
                report(.closureShape, DiagnosticText("E6-011_d121", ["a0": String(describing: name)]), at: location)
            }

        case .cFunctionAddress(let name, let type):
            // 地址必须是本模块里真的存在的函数：外部声明没有 Pini 函数体，取它的地址应当走
            // 外部数据符号那条路，不该在这里冒充一个回调。
            if !functionNames.contains(name) {
                report(.closureShape, DiagnosticText("E6-011_d122", ["a0": String(describing: name)]), at: location)
            }
            if case .cFunction = type {} else {
                report(.closureShape, DiagnosticText("E6-011_d123", ["a0": String(describing: type.describe())]), at: location)
            }

        case .indirectCall(let callee, let arguments, _):
            if let calleeType = effectiveType(of: callee), case .function = calleeType {} else {
                report(
                    .closureShape,
                    DiagnosticText("E6-011_d124", nested: ["a0": effectiveType(of: callee).map { .raw($0.display) } ?? DiagnosticText.key("E6-011_t01")]),
                    at: location)
            }
            walk(callee, at: location)
            for argument in arguments { walk(argument, at: location) }

        case .pointerLoad(let pointer, let type):
            if let pointerType = effectiveType(of: pointer) {
                if case .pointer(let element) = pointerType {
                    if element != type {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d125", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                } else {
                    report(.nodeShape, DiagnosticText("E6-011_d126", ["a0": String(describing: pointerType.display)]), at: location)
                }
            }
            walk(pointer, at: location)

        case .pointerStore(let pointer, let value, let type):
            if let pointerType = effectiveType(of: pointer) {
                if case .pointer(let element) = pointerType {
                    if element != type {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d127", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                } else {
                    report(.nodeShape, DiagnosticText("E6-011_d128", ["a0": String(describing: pointerType.display)]), at: location)
                }
            }
            if let valueType = effectiveType(of: value), !valueType.isAssignable(to: type) {
                report(
                    .typeMismatch,
                    DiagnosticText("E6-011_d129", ["a0": String(describing: valueType.display), "a1": String(describing: type.display)]),
                    at: location)
            }
            walk(pointer, at: location)
            walk(value, at: location)

        case .assertCall(let condition, let message):
            walk(condition, at: location)
            if let message { walk(message, at: location) }
        case .panicCall(let message):
            walk(message, at: location)

        case .fileWrite(let path, let content), .fileAppend(let path, let content),
            .fileTryWrite(let path, let content), .fileTryAppend(let path, let content):
            walk(path, at: location)
            walk(content, at: location)

        case .fileRead(let path), .fileTryRead(let path):
            walk(path, at: location)

        case .isAsciiDigit(let argument):
            walk(argument, at: location)

        case .stringCase(_, let receiver), .stringTrimLeft(let receiver), .stringTrimRight(let receiver):
            walk(receiver, at: location)

        case .stringContains(let receiver, let needle), .stringIndexOf(let receiver, let needle):
            walk(receiver, at: location)
            walk(needle, at: location)

        case .stringSubstring(let receiver, let start, let length):
            walk(receiver, at: location)
            walk(start, at: location)
            walk(length, at: location)

        case .stringSplit(let receiver, let delim, let type):
            if type.arrayElementType != .string {
                report(.nodeShape, DiagnosticText("E6-011_d130", ["a0": String(describing: type.display)]), at: location)
            }
            walk(receiver, at: location)
            walk(delim, at: location)

        case .arrayJoin(let receiver, let separator):
            walk(receiver, at: location)
            walk(separator, at: location)

        case .stringConcat(let lhs, let rhs):
            walk(lhs, at: location)
            walk(rhs, at: location)

        case .interpString(let parts):
            for part in parts { walk(part, at: location) }

        case .lazyRefConstruct(let closure, let type):
            if case .lazyRef = type {} else {
                report(.nodeShape, DiagnosticText("E6-011_d131", ["a0": String(describing: type.display)]), at: location)
            }
            if let closureType = effectiveType(of: closure), case .function = closureType {} else {
                report(
                    .closureShape,
                    DiagnosticText("E6-011_d132", nested: ["a0": effectiveType(of: closure).map { .raw($0.display) } ?? DiagnosticText.key("E6-011_t01")]),
                    at: location)
            }
            walk(closure, at: location)

        case .lazyRefValue(let handle, let type):
            if let handleType = effectiveType(of: handle) {
                if case .lazyRef(let element) = handleType {
                    if !element.isAssignable(to: type) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d133", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                } else {
                    report(.nodeShape, DiagnosticText("E6-011_d134", ["a0": String(describing: handleType.display)]), at: location)
                }
            }
            walk(handle, at: location)

        case .weakRefConstruct(let target, let type):
            if case .weakRef(let element) = type {
                if let targetType = effectiveType(of: target) {
                    if !targetType.isAssignable(to: element) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d135", ["a0": String(describing: targetType.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                    if case .nominal(_, let isObject) = targetType, !isObject {
                        report(.nodeShape, DiagnosticText("E6-011_d136", ["a0": String(describing: targetType.display)]), at: location)
                    }
                }
            } else {
                report(.nodeShape, DiagnosticText("E6-011_d137", ["a0": String(describing: type.display)]), at: location)
            }
            walk(target, at: location)

        case .weakRefValue(let handle, let type):
            if let handleType = effectiveType(of: handle) {
                if case .weakRef(let element) = handleType {
                    if case .optional(let wrapped) = type {
                        if !wrapped.isAssignable(to: element) {
                            report(
                                .typeMismatch,
                                DiagnosticText("E6-011_d138", ["a0": String(describing: wrapped.display), "a1": String(describing: element.display)]),
                                at: location)
                        }
                    } else {
                        report(.nodeShape, DiagnosticText("E6-011_d139", ["a0": String(describing: type.display)]), at: location)
                    }
                } else {
                    report(.nodeShape, DiagnosticText("E6-011_d140", ["a0": String(describing: handleType.display)]), at: location)
                }
            }
            walk(handle, at: location)

        case .unownedRefConstruct(let target, let type):
            if case .unownedRef(let element) = type {
                if let targetType = effectiveType(of: target) {
                    if !targetType.isAssignable(to: element) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d141", ["a0": String(describing: targetType.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                    if case .nominal(_, let isObject) = targetType, !isObject {
                        report(.nodeShape, DiagnosticText("E6-011_d142", ["a0": String(describing: targetType.display)]), at: location)
                    }
                }
            } else {
                report(.nodeShape, DiagnosticText("E6-011_d143", ["a0": String(describing: type.display)]), at: location)
            }
            walk(target, at: location)

        case .unownedRefValue(let handle, let type):
            if let handleType = effectiveType(of: handle) {
                if case .unownedRef(let element) = handleType {
                    if !element.isAssignable(to: type) {
                        report(
                            .typeMismatch,
                            DiagnosticText("E6-011_d144", ["a0": String(describing: type.display), "a1": String(describing: element.display)]),
                            at: location)
                    }
                } else {
                    report(.nodeShape, DiagnosticText("E6-011_d145", ["a0": String(describing: handleType.display)]), at: location)
                }
            }
            walk(handle, at: location)

        case .join(let future, let type, let form):
            if type.resultOkType == nil {
                report(.nodeShape, DiagnosticText("E6-011_d146", ["a0": String(describing: type.display)]), at: location)
            }
            if let operandType = effectiveType(of: future) {
                switch operandType {
                case .future(let ok):
                    if let settled = type.resultOkType, !ok.isAssignable(to: settled) {
                        report(
                            .joinShape,
                            DiagnosticText("E6-011_d147", ["a0": String(describing: settled.display), "a1": String(describing: ok.display)]),
                            at: location)
                    }
                default:
                    report(
                        .joinShape,
                        DiagnosticText("E6-011_d148", ["a0": String(describing: operandType.display)]),
                        at: location)
                }
            }
            walk(future, at: location)
            if formedAsync {
                report(
                    .asyncForm,
                    form == .awaits
                        ? DiagnosticText.key("E6-011_d158")
                        : DiagnosticText.key("E6-011_d159"),
                    at: location)
            }

        case .taskCancelled:
            if !formedAsync || structuredNesting > 0 {
                report(.asyncForm, DiagnosticText.key("E6-011_d149"), at: location)
            }

        case .givenInstance(let type):
            requireNominal(type, node: DiagnosticText.key("E6-011_t06"), at: location)
        }
    }

    mutating func checkName(_ name: String, declaredType: IRType, node: DiagnosticText, at location: SourceLocation?) {
        guard let declared = lookup(name) else {
            report(.undeclaredVariable, DiagnosticText("E6-011_d150", ["a1": String(describing: name)], nested: ["a0": node]), at: location)
            return
        }
        if !declared.isAssignable(to: declaredType), !declaredType.isAssignable(to: declared) {
            report(
                .typeMismatch,
                DiagnosticText("E6-011_d151", ["a1": String(describing: name), "a2": String(describing: declaredType.display), "a3": String(describing: declared.display)], nested: ["a0": node]),
                at: location)
        }
    }

    mutating func requireNominal(_ type: IRType, node: DiagnosticText, at location: SourceLocation?) {
        guard case .nominal(let name, _) = type else {
            report(.nodeShape, DiagnosticText("E6-011_d152", ["a1": String(describing: type.display)], nested: ["a0": node]), at: location)
            return
        }
        if types[name] == nil {
            report(.unknownNominal, DiagnosticText("E6-011_d153", ["a1": String(describing: name)], nested: ["a0": node]), at: location)
        }
    }

    /// 闭包体是**自己的函数**：作用域、控制流深度与返回类型全部重来，只有捕获与形参可见。
    mutating func walkClosure(
        paramNames: [String], paramTypes: [IRType], returnType closureReturn: IRType?,
        captures: [IRCapture], body: IRBlock, type: IRType, at location: SourceLocation?
    ) {
        if paramNames.count != paramTypes.count {
            report(
                .closureShape,
                DiagnosticText("E6-011_d154", ["a0": String(describing: paramTypes.count), "a1": String(describing: paramNames.count)]),
                at: location)
        }
        if case .function = type {} else {
            report(.nodeShape, DiagnosticText("E6-011_d155", ["a0": String(describing: type.display)]), at: location)
        }
        for capture in captures {
            if let declared = lookup(capture.name) {
                if !declared.isAssignable(to: capture.type), !capture.type.isAssignable(to: declared) {
                    report(
                        .typeMismatch,
                        DiagnosticText("E6-011_d156", ["a0": String(describing: capture.name), "a1": String(describing: capture.type.display), "a2": String(describing: declared.display)]),
                        at: location)
                }
            } else {
                report(.captureVisibility, DiagnosticText("E6-011_d157", ["a0": String(describing: capture.name)]), at: location)
            }
        }
        let savedScopes = scopes
        let savedBreakable = breakableFrames
        let savedLoops = loopFrames
        let savedReturn = returnType
        let savedFormed = formedAsync
        let savedNesting = structuredNesting
        formedAsync = false
        structuredNesting = 0
        scopes = [[:]]
        breakableFrames = 0
        loopFrames = 0
        returnType = closureReturn
        for (index, name) in paramNames.enumerated() where index < paramTypes.count {
            scopes[0][name] = paramTypes[index]
        }
        for capture in captures { scopes[0][capture.name] = capture.type }
        walkStatements(body, inherited: location)
        scopes = savedScopes
        breakableFrames = savedBreakable
        loopFrames = savedLoops
        returnType = savedReturn
        formedAsync = savedFormed
        structuredNesting = savedNesting
    }
}

extension IRType {
    /// 诊断文本里的紧凑拼写：`Array<I32>` / `Result<String>`；容器递归，标量取源码名。
    var display: String {
        switch self {
        case .i8: return "I8"
        case .u8: return "U8"
        case .i32: return "I32"
        case .i64: return "I64"
        case .u64: return "U64"
        case .f64: return "F64"
        case .boolean: return "Boolean"
        case .string: return "String"
        case .char: return "Char"
        case .result(let ok, let error): return "Result<\(ok.display), \(error.display)>"
        case .future(let ok): return "Future<\(ok.display)>"
        case .array(let element): return "Array<\(element.display)>"
        case .slice(let element): return "Slice<\(element.display)>"
        case .optional(let wrapped): return "Optional<\(wrapped.display)>"
        case .nominal(let name, _): return name
        case .enumeration(let name): return name
        case .dict(let key, let value): return "Dict<\(key.display), \(value.display)>"
        case .set(let element): return "Set<\(element.display)>"
        case .lazyRef(let element): return "LazyRef<\(element.display)>"
        case .weakRef(let element): return "WeakRef<\(element.display)>"
        case .unownedRef(let element): return "UnownedRef<\(element.display)>"
        case .tuple(let labels, let fieldTypes):
            let fields = zip(labels, fieldTypes).map { pair in
                pair.0.map { "\($0): \(pair.1.display)" } ?? pair.1.display
            }
            return "(" + fields.joined(separator: ", ") + ")"
        case .function(let params, let returnType, _):
            let inputs = params.map(\.display).joined(separator: ", ")
            return "(\(inputs)) -> \(returnType?.display ?? "()")"
        case .cFunction(let params, let returnType):
            let inputs = params.map(\.display).joined(separator: ", ")
            return "(\(inputs)) -> \(returnType?.display ?? "()") [C]"
        case .pointer(let element): return "*\(element.display)"
        case .stringHandle: return "StringHandle"
        case .mutex: return "Mutex"
        case .atomicI32: return "AtomicI32"
        case .atomicI64: return "AtomicI64"
        case .atomicBool: return "AtomicBool"
        case .chan(let element): return "Chan<\(element.display)>"
        case .condvar: return "Condvar"
        }
    }
}
