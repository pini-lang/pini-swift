import Foundation
import PiniIR

/// 一条指令：语句树翻译后的最小执行单位。
/// 每条对应 `ir` 的一个类别，或一条纯控制流；指令层不做任何变换 ——
/// 常量折叠、死代码消除都不在此层，真需要第二层时先改契约再动代码。
enum Instruction {
    case intConst(slot: Int, value: Int)
    case floatConst(slot: Int, value: Double)
    case boolConst(slot: Int, value: Bool)
    case stringConst(slot: Int, value: String)
    /// 槽到槽的搬运：读变量与写变量都落到这一条。
    /// 存储点带接收动作与旧值归还：`adopt` 决定新值怎么进来，`releaseOld` 决定覆盖前是否归还旧值。
    case move(slot: Int, source: Int, adopt: IRAdopt, releaseOld: Bool)
    case binary(op: IRBinaryOp, slot: Int, lhs: Int, rhs: Int)
    case unary(op: IRUnaryOp, slot: Int, operand: Int, type: IRType)
    case jump(target: Int)
    /// 条件跳转是「假才跳」：成立支直落，不成立才跳到目标。
    case jumpIfFalse(slot: Int, target: Int)
    case jumpIfTrue(slot: Int, target: Int)
    /// 具名调用：实参连续落在 base..<base+count，结果写 slot；slot 为 -1 表示不接返回值。
    case call(function: Int, slot: Int, base: Int, count: Int)
    case print(slot: Int)
    case printMulti(base: Int, count: Int)
    case assertCall(condition: Int, message: Int)
    /// 返回：slot 为 -1 表示空返回。
    case returnValue(slot: Int)
    /// 语句边界：调试回调挂在这里，份额排空后续也落在这里。
    case stmtEnd
    case panic(message: String)
    /// 未覆盖的节点：翻译期记下，执行到即报缺口，不静默返回空值。
    case gap(String)
}

/// 一个函数翻译后的产物：指令序列与帧大小，首次调用时建、之后只读。
struct FunctionCode {
    var instructions: [Instruction] = []
    /// 帧内槽数：声明槽在前，临时槽从其后起算。
    var frameSize: Int = 0
    /// 语句起点：指令下标与来源节点号同序，停点查精确、位置报区间。
    var starts: [Int] = []
    var startNodes: [Int] = []
    /// 翻译期记下的缺口；非空即表示本函数不可执行。
    var gapMessage: String? = nil
}

/// 翻译器：`ir` 的语句树进，指令序列出。
/// 名字到槽的映射只在这里建 —— 宿主 IR 是名字寻址、没有槽表，这是与自举侧唯一的形状差异。
/// 分配规则：`allocVar` 首次出现给新槽，同名遮蔽也给新槽，槽号只增不减。
final class Translator {
    private let module: IRModule
    private var indices: [String: Int] = [:]

    init(module: IRModule) {
        self.module = module
        for (index, function) in module.functions.enumerated() {
            indices[function.name] = index
        }
    }

    func translateAll() -> [FunctionCode] {
        module.functions.map { translate($0) }
    }

    private func translate(_ function: IRFunction) -> FunctionCode {
        let declSlots = function.params.count + countDeclarationSlots(function.body)
        let emitter = Emitter(module: module, indices: indices, firstTemp: declSlots)
        for param in function.params {
            let slot = emitter.allocDecl()
            emitter.bind(param.name, slot: slot)
        }
        emitter.emitBlock(function.body)
        emitter.append(.returnValue(slot: -1))
        var code = emitter.code
        code.frameSize = max(emitter.nextDecl, emitter.peakTemp)
        code.gapMessage = emitter.gapMessage
        return code
    }
}

/// 单函数的翻译状态：槽号、作用域、跳转待回填位置。
/// 随函数走，不跨函数复用 —— 循环栈因此不必带函数标识。
private final class Emitter {
    let module: IRModule
    let indices: [String: Int]
    var code = FunctionCode()
    var gapMessage: String? = nil

    /// 声明槽分配器：0 起，按 `allocVar` 与形参的出现序。
    var nextDecl: Int = 0
    /// 临时槽分配器：从声明槽之后起，按水位回退复用。
    var nextTemp: Int
    /// 临时槽的历史峰值，即帧大小的一部分。
    var peakTemp: Int

    private var scopes: [[String: Int]] = [[:]]
    private var loops: [LoopContext] = []

    /// 循环上下文：跳出与继续的待回填位置。
    private struct LoopContext {
        var breaks: [Int] = []
        var continues: [Int] = []
        /// 继续的目标：有 step 块时指 step 入口，否则指条件复测处。
        var continueTarget: Int = 0
    }

    init(module: IRModule, indices: [String: Int], firstTemp: Int) {
        self.module = module
        self.indices = indices
        self.nextTemp = max(firstTemp, 0)
        self.peakTemp = self.nextTemp
    }

    // MARK: - 槽与作用域

    func allocDecl() -> Int {
        let slot = nextDecl
        nextDecl += 1
        return slot
    }

    func takeTemps(_ count: Int) -> Int {
        let base = nextTemp
        nextTemp += count
        if nextTemp > peakTemp { peakTemp = nextTemp }
        return base
    }

    func releaseTemps(to base: Int) {
        nextTemp = base
    }

    func bind(_ name: String, slot: Int) {
        scopes[scopes.count - 1][name] = slot
    }

    /// 名字解析：从最内层向外找，找不到答 nil。
    func resolve(_ name: String) -> Int? {
        for scope in scopes.reversed() {
            if let slot = scope[name] { return slot }
        }
        return nil
    }

    func pushScope() { scopes.append([:]) }
    func popScope() { scopes.removeLast() }

    // MARK: - 发射

    func append(_ instruction: Instruction) {
        code.instructions.append(instruction)
    }

    func markGap(_ message: String) {
        if gapMessage == nil { gapMessage = message }
    }

    /// 当前指令下标，供跳转回填。
    var here: Int { code.instructions.count }

    func patch(_ at: Int, to target: Int) {
        switch code.instructions[at] {
        case .jump:
            code.instructions[at] = .jump(target: target)
        case .jumpIfFalse(let slot, _):
            code.instructions[at] = .jumpIfFalse(slot: slot, target: target)
        case .jumpIfTrue(let slot, _):
            code.instructions[at] = .jumpIfTrue(slot: slot, target: target)
        default:
            break
        }
    }

    // MARK: - 语句

    func emitBlock(_ block: IRBlock) {
        pushScope()
        for statement in block {
            emitStmt(statement)
        }
        popScope()
    }

    func emitStmt(_ statement: IRStmt) {
        code.starts.append(here)
        code.startNodes.append(code.startNodes.count)
        switch statement {
        case .allocVar(let name, _, _, let initializer, let adopt):
            let slot = allocDecl()
            bind(name, slot: slot)
            if let initializer {
                let temp = takeTemps(1)
                emitExpr(initializer, target: temp)
                append(.move(slot: slot, source: temp, adopt: adopt, releaseOld: false))
                releaseTemps(to: temp)
            }

        case .storeVar(let name, _, let value, let adopt, let releaseOld):
            guard let slot = resolve(name) else {
                markGap("写变量：未找到 \(name)")
                return
            }
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            append(.move(slot: slot, source: temp, adopt: adopt, releaseOld: releaseOld))
            releaseTemps(to: temp)

        case .exprStmt(let expr):
            let temp = takeTemps(1)
            emitExpr(expr, target: temp)
            releaseTemps(to: temp)

        case .ifStmt(_, let condition, let thenBody, let elseBody):
            let slot = takeTemps(1)
            emitExpr(condition, target: slot)
            let jumpToElse = here
            append(.jumpIfFalse(slot: slot, target: 0))
            releaseTemps(to: slot)
            emitBlock(thenBody)
            if let elseBody {
                let jumpToEnd = here
                append(.jump(target: 0))
                patch(jumpToElse, to: here)
                emitBlock(elseBody)
                patch(jumpToEnd, to: here)
            } else {
                patch(jumpToElse, to: here)
            }

        case .whileStmt(let condition, let body, let step):
            let condAt = here
            let slot = takeTemps(1)
            emitExpr(condition, target: slot)
            let exitJump = here
            append(.jumpIfFalse(slot: slot, target: 0))
            releaseTemps(to: slot)

            loops.append(LoopContext())
            emitBlock(body)
            let stepAt = here
            if let step { emitBlock(step) }
            append(.jump(target: condAt))

            let endAt = here
            let context = loops.removeLast()
            patch(exitJump, to: endAt)
            for pending in context.breaks { patch(pending, to: endAt) }
            for pending in context.continues { patch(pending, to: stepAt) }

        case .breakStmt(let depth):
            guard let index = loops.indices.last.map({ $0 - (depth - 1) }), index >= 0, index < loops.count else {
                append(.gap("跳出：深度 \(depth) 越界"))
                return
            }
            let pending = here
            append(.jump(target: 0))
            loops[index].breaks.append(pending)

        case .continueStmt(let depth):
            guard let index = loops.indices.last.map({ $0 - (depth - 1) }), index >= 0, index < loops.count else {
                append(.gap("继续：深度 \(depth) 越界"))
                return
            }
            let pending = here
            append(.jump(target: 0))
            loops[index].continues.append(pending)

        case .returnStmt(let value, _):
            if let value {
                let temp = takeTemps(1)
                emitExpr(value, target: temp)
                append(.returnValue(slot: temp))
                releaseTemps(to: temp)
            } else {
                append(.returnValue(slot: -1))
            }

        case .panicStmt(let message):
            append(.panic(message: message))

        default:
            markGap("语句未覆盖：\(statement)")
        }
    }

    // MARK: - 表达式

    func emitExpr(_ expr: IRExpr, target: Int) {
        switch expr {
        case .intConst(let value, _):
            append(.intConst(slot: target, value: value))

        case .floatConst(let value):
            append(.floatConst(slot: target, value: value))

        case .boolConst(let value):
            append(.boolConst(slot: target, value: value))

        case .stringConst(let value):
            append(.stringConst(slot: target, value: value))

        case .load(let name, _):
            guard let slot = resolve(name) else {
                markGap("读变量：未找到 \(name)")
                return
            }
            // 读槽只搬指针，不接份额：份额归存储点，由 `adopt` 在那一次写入时接手。
            append(.move(slot: target, source: slot, adopt: .none, releaseOld: false))

        case .binary(let op, let lhs, let rhs, _):
            let base = takeTemps(2)
            emitExpr(lhs, target: base)
            emitExpr(rhs, target: base + 1)
            append(.binary(op: op, slot: target, lhs: base, rhs: base + 1))
            releaseTemps(to: base)

        case .shortCircuit(let op, let lhs, let rhs, _):
            emitExpr(lhs, target: target)
            let shortJump = here
            switch op {
            case .and: append(.jumpIfFalse(slot: target, target: 0))
            case .or: append(.jumpIfTrue(slot: target, target: 0))
            }
            emitExpr(rhs, target: target)
            patch(shortJump, to: here)

        case .unary(let op, let operand, let type):
            let temp = takeTemps(1)
            emitExpr(operand, target: temp)
            append(.unary(op: op, slot: target, operand: temp, type: type))
            releaseTemps(to: temp)

        case .call(let name, let arguments, _):
            guard let index = indices[name] else {
                markGap("调用：未找到 \(name)")
                return
            }
            let base = takeTemps(arguments.count)
            for (offset, argument) in arguments.enumerated() {
                emitExpr(argument, target: base + offset)
            }
            append(.call(function: index, slot: target, base: base, count: arguments.count))
            releaseTemps(to: base)

        case .printCall(let argument):
            let temp = takeTemps(1)
            emitExpr(argument, target: temp)
            append(.print(slot: temp))
            releaseTemps(to: temp)

        case .printMulti(let arguments):
            let base = takeTemps(arguments.count)
            for (offset, argument) in arguments.enumerated() {
                emitExpr(argument, target: base + offset)
            }
            append(.printMulti(base: base, count: arguments.count))
            releaseTemps(to: base)

        case .assertCall(let condition, let message):
            let base = takeTemps(2)
            emitExpr(condition, target: base)
            if let message {
                emitExpr(message, target: base + 1)
            } else {
                append(.stringConst(slot: base + 1, value: ""))
            }
            append(.assertCall(condition: base, message: base + 1))
            releaseTemps(to: base)

        default:
            markGap("表达式未覆盖：\(expr)")
        }
    }

}

/// 数出一个块里 `allocVar` 的总数：声明槽只增不减，故出现次数即槽数。
/// 递归必须覆盖所有能装语句的子块 —— 漏一种，临时槽起点就会落进声明槽区间。
func countDeclarationSlots(_ block: IRBlock) -> Int {
    block.reduce(0) { $0 + countDeclarationSlots($1) }
}

func countDeclarationSlots(_ statement: IRStmt) -> Int {
    switch statement {
    case .allocVar:
        return 1
    case .ifStmt(_, _, let thenBody, let elseBody):
        return countDeclarationSlots(thenBody) + (elseBody.map(countDeclarationSlots) ?? 0)
    case .whileStmt(_, let body, let step):
        return countDeclarationSlots(body) + (step.map(countDeclarationSlots) ?? 0)
    case .forInStmt(_, _, _, _, let body, let step):
        return countDeclarationSlots(body) + (step.map(countDeclarationSlots) ?? 0)
    case .matchStmt(_, let cases, _):
        return cases.reduce(0) { $0 + countDeclarationSlots($1.body) }
    case .deferStmt(let body):
        return countDeclarationSlots(body)
    case .tryStmt(_, _, let handler, _, _):
        return countDeclarationSlots(handler)
    default:
        return 0
    }
}
