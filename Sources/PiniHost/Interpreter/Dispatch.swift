import Foundation
import PiniIR
import PiniSyntax

/// 解释通道的让出观测：与运行时同环境变量、同汇总行口径，只在真从执行循环退出时计数。
private let 解释让出报告开启: Bool = {
    guard let raw = ProcessInfo.processInfo.environment["PINI_YIELD_REPORT"] else { return false }
    return !(raw.isEmpty || raw == "0")
}()
nonisolated(unsafe) private var 解释让出计数 = 0
private let 解释让出锁 = NSLock()

private func 记一次解释让出() {
    guard 解释让出报告开启 else { return }
    解释让出锁.lock()
    解释让出计数 += 1
    解释让出锁.unlock()
}

private func 报解释让出汇总() {
    guard 解释让出报告开启 else { return }
    解释让出锁.lock()
    let n = 解释让出计数
    解释让出锁.unlock()
    if let data = "pini-yield-report: bodies-suspended=\(n)\n".data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private let 解释让出钩子: Int32 = atexit(报解释让出汇总)
private func 确保解释让出钩子() { _ = 解释让出钩子 }

/// 一次挂起等待的交接门：回调线程投结局，任务线程决定是当场续跑还是真正挂起。
/// 两条路径只允许赢一次；已决立即回环在任务线程内完成，避免同一任务被两条线程同时推进。
private final class AwaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Value, RuntimeError>?
    private var armed = false
    private var scheduled = false

    func deliver(_ result: Result<Value, RuntimeError>) -> Bool {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return false }
        outcome = result
        let shouldSchedule = armed && !scheduled
        if shouldSchedule { scheduled = true }
        lock.unlock()
        return shouldSchedule
    }

    /// 挂起退出循环时调用：已有结局则交回任务线程直线续跑，否则置武装等回调安排续跑。
    func arm() -> (immediate: Result<Value, RuntimeError>?, armed: Bool) {
        lock.lock()
        if let ready = outcome {
            outcome = nil
            lock.unlock()
            return (ready, true)
        }
        armed = true
        lock.unlock()
        return (nil, false)
    }

    func take() -> Result<Value, RuntimeError>? {
        lock.lock()
        let ready = outcome
        outcome = nil
        lock.unlock()
        return ready
    }
}

/// 执行机：翻译产物、槽表、帧栈与输出口。
/// 循环只有四步 —— 取指、拆字段、分派、写回；不设兜底分支：
/// 遇到未实现的指令即报缺口并中止，不静默返回空值。
final class Dispatch {
    private let module: IRModule
    private let program: [FunctionCode]
    private let outputSink: (String) -> Void

    private var slots = SlotTable()
    private var frames: [Frame] = []
    private var halted = false
    private var result: Value = .null
    private var suspendedForAwait = false
    private var pendingAwaitGate: AwaitGate?
    private var pendingAwaitSite = 0
    private var pendingAwaitValue: Value?
    private var pendingAwaitCancelId = 0

    /// 值表：计数族的下标、份额与析构队列都在这里。一次运行一份，任务之间共用。
    private let tables: ValueTables

    /// 任务派发：有界池；任务体用自己的槽表与帧栈，值表与本机共用。
    private let scheduler: TaskScheduler

    /// 本帧所属任务；同步顶层为 nil。嵌套派发据此挂到父任务上。
    private var currentFuture: FutureValue?

    /// 程序基准：无前缀的相对路径按它解析，与运行时段同一口径。
    private let programBase: String?

    /// 外来面：声明表、thunk 缓存与符号地址；装配期已解析完，调用点只查表。
    private let foreign: ForeignRuntime

    /// 类型名到析构函数下标：语句边界排空时按它起帧。
    var deinitFunctions: [String: Int] = [:]
    /// 调试回调：语句起点询问一次；没有挂调试器时这里为 nil，执行循环不做任何额外工作。
    var debugHook: ((DebugContext) throws -> DebugAction)? = nil
    /// 排队等执行的析构：语句边界投递，循环取指前起帧。
    private var pendingDeinit: [(function: Int, record: Value)] = []
    /// 新鲜账：本语句里新造、还没被接走的份额，按槽址记。语句边界与函数出口销账。
    private var freshShares: [(address: Int, value: Value)] = []
    /// 嵌套回调帧的返回值：C 回调没有调用方槽，结果先落到这里再交回桥。
    private var nestedResults: [Value] = []
    /// 嵌套回调帧的返回槽号；与 -1（顶层）、-2（析构帧）分开，不互相覆盖。
    static let nestedReturnSlot = -3
    /// 顶层函数交给 C 的地址：按函数下标缓存，同一函数只绑一次桩。
    private var functionPointers: [Int: RawPointerValue] = [:]
    /// 已占的常驻槽位：执行结束整套归还，下一次执行从空表起算。
    private var permanentSlots: [(slot: Int, convention: CallbackBridge.Convention)] = []

    init(
        module: IRModule, program: [FunctionCode], foreign: ForeignRuntime,
        tables: ValueTables, scheduler: TaskScheduler = .shared,
        outputSink: @escaping (String) -> Void, currentFuture: FutureValue? = nil,
        programBase: String? = nil
    ) {
        self.module = module
        self.program = program
        self.foreign = foreign
        self.tables = tables
        self.scheduler = scheduler
        self.outputSink = outputSink
        self.currentFuture = currentFuture
        self.programBase = programBase
    }

    /// 归还常驻槽位：C 手里的地址随之失效，故只在本次执行收尾时做。
    deinit {
        for entry in permanentSlots {
            CallbackBridge.unbind(slot: entry.slot, convention: entry.convention)
        }
    }

    /// 从指定函数起跑，跑到帧栈清空为止。
    func runCall(index: Int, args: [Value]) throws -> Value {
        slots.reset()
        frames.removeAll()
        freshShares.removeAll()
        nestedResults.removeAll()
        halted = false
        result = .null
        try pushFrame(function: index, args: args, returnSlot: -1)
        try loop()
        return result
    }

    // MARK: - 帧

    private func pushFrame(
        function: Int, args: [Value], returnSlot: Int, captures: [Int] = [], lazyIndex: Int = -1
    ) throws {
        guard frames.count < FrameLimits.frames else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r03", ["a0": String(describing: FrameLimits.frames)]),
                location: IRExecutor.noLocation)
        }
        let code = program[function]
        if let gap = code.gapMessage {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r04", nested: ["a0": gap]), location: IRExecutor.noLocation)
        }
        // 槽表按预算封顶：帧数上限由同一个预算推出，两处不各拍一个数。
        guard slots.top + code.frameSize <= FrameLimits.slots else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r05", ["a0": String(describing: code.frameSize), "a1": String(describing: FrameLimits.slots - slots.top)]),
                location: IRExecutor.noLocation)
        }
        let base = slots.pushFrame(size: code.frameSize)
        for (offset, argument) in args.enumerated() where offset < code.frameSize {
            slots.write(base + offset, argument)
        }
        frames.append(
            Frame(
                function: function, pc: 0, returnSlot: returnSlot, slotBase: base,
                captures: captures, lazyIndex: lazyIndex, freshBase: freshShares.count))
    }

    /// 返回：先按 `adopt` 定下交给调用方的那一份，再截槽，最后写回调用方。
    /// 顺序不能换：截槽之后被调帧的槽已不在逻辑长度内，而槽里的份额正是帧要归还的那份。
    /// `retain` / `copyStruct` 是「返回值借自帧内某槽」，那份在这里补；`take` 是新鲜值，直接交出。
    private func doReturn(value: Value, adopt: IRAdopt = .none, from: Int = -1) throws {
        guard let done = frames.popLast() else { return }
        // 移交的返回值已被调用方接走：源槽的账当场销掉，出口不再归还它。
        if adopt == .take, from >= 0 { voidFresh(at: from) }
        let outgoing: Value
        switch adopt {
        case .retain: outgoing = tables.adopt(.retain, on: value)
        case .copyStruct: outgoing = tables.adopt(.copyStruct, on: value)
        case .take, .none: outgoing = value
        }
        releaseFresh(from: done.freshBase)
        releaseSlots(of: done)
        // 出口归还的份额可能就地把计数减到零：这里补一次排空，析构体才不会丢。
        drainDeinitQueue()
        slots.popFrame(base: done.slotBase)
        // 惰性初始化帧：结果进缓存，读取点另接一份 —— 缓存与读取点各持一份份额。
        if done.lazyIndex >= 0 {
            if done.returnSlot >= 0 {
                slots.write(done.returnSlot, tables.adopt(.retain, on: outgoing))
            }
            tables.storeLazy(done.lazyIndex, outgoing)
            return
        }
        guard !frames.isEmpty else {
            if done.returnSlot == -1 { result = outgoing }
            halted = true
            return
        }
        // 嵌套回调帧：结果交给 `nestedResults`，不写调用方槽，也不改顶层返回值。
        if done.returnSlot == Dispatch.nestedReturnSlot {
            nestedResults.append(outgoing)
            return
        }
        if done.returnSlot >= 0 {
            slots.write(done.returnSlot, outgoing)
            registerReturned(outgoing, at: done.returnSlot)
        }
    }

    /// 任务体：在自己的槽表与帧栈上跑到底，或在 await 挂起处交出工作线程，结局写进 future。
    func runAsync(function: Int, args: [Value], future: FutureValue) {
        do {
            try RuntimeOps.checkCancellation(future)
            slots.reset()
            frames.removeAll()
            freshShares.removeAll()
            nestedResults.removeAll()
            halted = false
            result = .null
            try pushFrame(function: function, args: args, returnSlot: -1)
            try loop()
            if suspendedForAwait { return }
            finishAsync(future)
        } catch let error as RuntimeError {
            finishReject(future, error)
        } catch {
            finishReject(
                future,
                RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r06", ["a0": String(describing: error)]), location: IRExecutor.noLocation))
        }
    }

    private func finishAsync(_ future: FutureValue) {
        future.cancelUnjoinedChildren()
        future.resolve(result)
    }

    private func finishReject(_ future: FutureValue, _ error: RuntimeError) {
        future.cancelUnjoinedChildren()
        future.reject(error)
    }

    /// 续跑入口：把挂起等待的结局写进结果槽并跳到续跑块首条，重入主循环。
    private func resumeAwaitTask(gate: AwaitGate) {
        guard let outcome = gate.take() else { return }
        do {
            let value = RuntimeOps.joinOutcome(outcome, tables: tables)
            suspendedForAwait = false
            applyAwaitResume(value: value)
            try loop()
            if suspendedForAwait { return }
            if let future = currentFuture { finishAsync(future) }
        } catch let error as RuntimeError {
            if let future = currentFuture { finishReject(future, error) }
        } catch {
            if let future = currentFuture {
                finishReject(
                    future,
                    RuntimeError.invalidOperation(
                        reason: DiagnosticText("E5-006_r06", ["a0": String(describing: error)]), location: IRExecutor.noLocation))
            }
        }
    }

    private func applyAwaitResume(value: Value) {
        if pendingAwaitCancelId != 0, let future = currentFuture {
            future.removeCancelHandler(pendingAwaitCancelId)
        }
        pendingAwaitCancelId = 0
        pendingAwaitValue = value
        guard let frame = frames.last, let target = program[frame.function].resumeTargets[pendingAwaitSite] else {
            return
        }
        frames[frames.count - 1].pc = target
    }

    /// err 字的消息：解释器把错误建模成值 —— 串直接用，记录读 `message`，其余按展示文本兜底。
    static func errorMessage(_ value: Value, tables: ValueTables) -> Value {        switch value {
        case .string(let text):
            return .string(text)
        case .record:
            if let message = tables.fields(of: value)?["message"] { return message }
            return .string(RuntimeOps.stringifyValue(value, tables: tables))
        // 两来源同一条消息面：运行时自产的错误装箱成带标签值，用户构造的是标准库枚举，都取首个载荷。
        case .tagged(_, let payloads, _), .enumValue(_, _, let payloads):
            guard let payload = payloads.first else { return .string("") }
            return errorMessage(payload, tables: tables)
        default:
            return .string(RuntimeOps.stringifyValue(value, tables: tables))
        }
    }

    /// `cancel(句柄)`：标记取消并唤醒等待者，子任务随之向下传播。
    static func builtinCancel(_ args: [Value]) throws -> Value {
        guard let first = args.first, case .future(let fut) = first else {
            throw RuntimeError.typeMismatch(
                expected: "Future<T, Error>",
                got: .raw(args.first.map { RuntimeOps.describeValueKind($0) } ?? "no argument"),
                location: RuntimeOps.taskLocation)
        }
        fut.cancel()
        return .null
    }

    /// `joinWithin(句柄, 毫秒)`：限时等待；超时取消该任务并交 `err(CancelError)`。
    func builtinJoinWithin(_ args: [Value]) throws -> Value {
        guard args.count == 2, case .future(let fut) = args[0], case .int(let ms) = args[1] else {
            throw RuntimeError.typeMismatch(
                expected: "(Future<T, Error>, I64)", got: DiagnosticText("E4-001_t25", ["a0": String(describing: args.count)]),
                location: RuntimeOps.taskLocation)
        }
        defer { fut.detachFromParent() }
        do {
            guard let value = try fut.wait(timeout: Double(max(0, ms)) / 1000.0) else {
                fut.cancel()
                return RuntimeOps.errValue(
                    typeName: "CancelError", message: "任务超时: \(ms)ms", tables: tables)
            }
            if RuntimeOps.isResultValue(value) { return value }
            return .tagged(tag: 0, payloads: [value], name: "ok")
        } catch let error as RuntimeError {
            return RuntimeOps.errValue(
                typeName: "ErrorValue", message: error.message, tables: tables)
        } catch {
            return RuntimeOps.errValue(typeName: "ErrorValue", message: "\(error)", tables: tables)
        }
    }

    /// `joinAll(数组)`：同步聚合已结算结果，返回 `Result<Array<T>, ErrorValue>`；
    /// 成功按实参次序收载荷，首个失败即返回该 err 并取消余下未决成员，空数组答 `ok([])`。
    func builtinJoinAll(_ args: [Value]) throws -> Value {
        guard args.count == 1, case .collection = args[0], let items = tables.items(of: args[0])
        else {
            throw RuntimeError.typeMismatch(
                expected: "Array<Future<T, Error>>",
                got: .raw(args.first.map { RuntimeOps.describeValueKind($0) } ?? "no argument"),
                location: RuntimeOps.taskLocation)
        }
        var members: [FutureValue] = []
        for item in items {
            guard case .future(let fut) = item else {
                throw RuntimeError.typeMismatch(
                    expected: "Future<T, Error>", got: .raw(RuntimeOps.describeValueKind(item)),
                    location: RuntimeOps.taskLocation)
            }
            members.append(fut)
        }
        var values: [Value] = []
        var index = 0
        while index < members.count {
            let joined = RuntimeOps.joinFuture(members[index], tables: tables)
            if case .tagged(let tag, _, _) = joined, tag == 1 {
                var rest = index + 1
                while rest < members.count {
                    members[rest].cancel()
                    rest = rest + 1
                }
                return joined
            }
            if case .tagged(_, let payloads, _) = joined, let payload = payloads.first {
                values.append(payload)
            }
            index = index + 1
        }
        let collected = tables.makeContainer(kind: ValueTables.kindList, items: values)
        return .tagged(tag: 0, payloads: [collected], name: "ok")
    }

    /// 输出口：任务并发打印时按行串行，两行不会拼在一起。
    private static let outputLock = NSLock()
    private func emitLine(_ line: String) {
        Dispatch.outputLock.lock()
        defer { Dispatch.outputLock.unlock() }
        outputSink(line)
    }

    /// 变量槽指针：占位分配只让地址非空，读写一律经闭包回到槽。
    /// 帧退出后槽被复用，读到的可能已是别的帧的值 —— 这是槽指针的已知边界。
    private func slotPointer(base: Int, address: Int) -> Value {
        let target = base + address
        let current = slots.read(target)
        let placeholder = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
        return .rawPointer(
            RawPointerValue(
                pointer: placeholder,
                elemType: RawPointerValue.elemType(for: current),
                freesMemory: true,
                slot: PointerSlot(
                    read: { [weak self] in
                        guard let self else {
                            throw RuntimeError.invalidOperation(
                                reason: DiagnosticText.key("E5-006_r07"), location: IRExecutor.noLocation)
                        }
                        return self.slots.read(target)
                    },
                    write: { [weak self] value in
                        guard let self else {
                            throw RuntimeError.invalidOperation(
                                reason: DiagnosticText.key("E5-006_r07"), location: IRExecutor.noLocation)
                        }
                        self.slots.write(target, value)
                    },
                    identity: "slot:\(target)")))
    }

    /// 默认实例的构造：在现有帧栈上起一帧跑完，结果取 `nestedResults`。
    /// 构造体没有形参，故这一条只要下标；构造期抛错照常上浮，不缓存半成品。
    private func callNestedFunction(_ index: Int) throws -> Value {
        let depth = frames.count
        try pushFrame(function: index, args: [], returnSlot: Dispatch.nestedReturnSlot)
        try loop(stopDepth: depth)
        return nestedResults.popLast() ?? .null
    }

    /// 嵌套调用：C 在一条外来调用里同步回调 Pini 函数。
    /// 复用现有帧栈另起一帧，跑到它返回为止 —— 不走 `runCall`，那会清掉外层帧。
    func callNested(closure index: Int, args: [Value]) throws -> Value {        guard let function = tables.closureFunction(index) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r08", ["a0": String(describing: index)]), location: IRExecutor.noLocation)
        }
        let depth = frames.count
        try pushFrame(
            function: function, args: args, returnSlot: Dispatch.nestedReturnSlot,
            captures: tables.closureCells(index))
        do {
            try loop(stopDepth: depth)
        } catch {
            // 回调里抛错：把没跑完的嵌套帧截掉，错误交回外层调用点。
            while frames.count > depth {
                let abandoned = frames.removeLast()
                slots.popFrame(base: abandoned.slotBase)
            }
            throw error
        }
        return nestedResults.popLast() ?? .null
    }

    /// 嵌套调用：C 经函数地址回调 Pini 顶层函数。与闭包那条同形，只是不带捕获表。
    func callNested(function index: Int, args: [Value]) throws -> Value {
        let depth = frames.count
        try pushFrame(function: index, args: args, returnSlot: Dispatch.nestedReturnSlot)
        do {
            try loop(stopDepth: depth)
        } catch {
            while frames.count > depth {
                let abandoned = frames.removeLast()
                slots.popFrame(base: abandoned.slotBase)
            }
            throw error
        }
        return nestedResults.popLast() ?? .null
    }

    /// 顶层函数的 C 地址：桩按签名只绑一次，地址随本次执行存活。
    /// 签名取自节点上的 `cFunction` 类型 —— 声明面已核过它与 C 原型逐位相同。
    private func functionAddress(function index: Int, type: IRType) throws -> RawPointerValue {
        if let cached = functionPointers[index] { return cached }
        guard case .cFunction(let params, let returnType) = type else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r09"), location: IRExecutor.noLocation)
        }
        guard let convention = CallbackBridge.convention(params: params, returnType: returnType)
        else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r10", ["a0": String(describing: module.functions[index].name)]),
                location: IRExecutor.noLocation)
        }
        guard
            let bound = CallbackBridge.bind(
                params: params, returnType: returnType, convention: convention,
                body: { [weak self] values in
                    guard let self else {
                        throw RuntimeError.invalidOperation(
                            reason: DiagnosticText.key("E5-006_r11"), location: IRExecutor.noLocation)
                    }
                    return try self.callNested(function: index, args: values)
                })
        else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r12", ["a0": String(describing: CallbackBridge.slotCount), "a1": String(describing: module.functions[index].name)]),
                location: IRExecutor.noLocation)
        }
        permanentSlots.append((slot: bound.slot, convention: convention))
        let address = RawPointerValue(pointer: bound.address, elemType: nil, freesMemory: false)
        functionPointers[index] = address
        return address
    }

    // MARK: - 循环

    /// 执行循环：跑到帧栈不高于 `stopDepth` 为止，顶层为 0。
    /// 回调桥的嵌套调用把 `stopDepth` 定在调用前的栈深，循环因此在嵌套帧返回处停下。
    private func loop(stopDepth: Int = 0) throws {
        while !pendingDeinit.isEmpty || (!halted && frames.count > stopDepth) {
            if let job = pendingDeinit.first {
                pendingDeinit.removeFirst()
                // 析构帧用 -2 的返回槽：它没有调用方，结果也不覆盖顶层返回值。
                halted = false
                try pushFrame(function: job.function, args: [job.record], returnSlot: -2)
                continue
            }
            let top = frames.count - 1
            var frame = frames[top]
            let code = program[frame.function]
            if frame.pc < 0 || frame.pc >= code.instructions.count {
                // 体跑完即隐式返回：语言面允许省略末句 return。
                try doReturn(value: .null)
                continue
            }
            let instruction = code.instructions[frame.pc]
            let at = frame.pc
            frame.pc += 1
            frames[top] = frame
            do {
                try step(instruction, frame: frame)
                registerFresh(instruction, frame: frame)
            } catch let error as RuntimeError {
                // 位置在翻页之前取：语句内的指令都继承该语句的位置，越界与断言据此报行。
                guard let location = code.position(at: at) else { throw error }
                throw error.fillingLocation(location)
            }
            if suspendedForAwait {
                if let gate = pendingAwaitGate, let immediate = gate.arm().immediate {
                    suspendedForAwait = false
                    let value = RuntimeOps.joinOutcome(immediate, tables: tables)
                    applyAwaitResume(value: value)
                    continue
                }
                确保解释让出钩子()
                记一次解释让出()
                return
            }
        }
    }

    private func step(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .intConst, .floatConst, .boolConst, .stringConst,
            .nullConst, .move, .binary, .handleIdentity,
            .unary, .jump, .jumpIfFalse, .jumpIfTrue,
            .call, .spawn, .join:
            try stepBasicFlow(instruction, frame: frame)
        case .suspend, .resumeBind, .taskCancelled, .detach,
            .foreignCall, .foreignData, .cFunctionAddress, .given,
            .fileWrite, .fileAppend, .fileRead, .readLine,
            .fileTryRead:
            try stepTasksAndIO(instruction, frame: frame)
        case .fileTryWrite, .fileTryAppend, .addressOf, .pointerLoad,
            .pointerStore, .print, .constantEnumText, .printMulti,
            .assertCall, .panicCall, .returnValue, .stmtStart,
            .stmtEnd, .makeArray:
            try stepRuntimeOps(instruction, frame: frame)
        case .makeTuple, .subscriptGet, .subscriptSet, .pathSet,
            .length, .tupleItem, .makeDict, .makeSet,
            .makeClosure, .boxCell, .boxSlot, .emptyCell,
            .cellDeref:
            try stepAggregatesAndCells(instruction, frame: frame)
        case .cellWrite, .releaseSlot, .cellGet, .cellSet,
            .callClosure, .makeLazy, .lazyValue, .slice,
            .arrayLast, .arrayPop:
            try stepCellsAndArrays(instruction, frame: frame)
        case .arrayAppendInPlace, .arrayAppend, .stringCase, .stringChars,
            .containerToArray, .stringContains, .stringIndexOf, .stringSubstring:
            try stepArrayAndString(instruction, frame: frame)
        case .stringSplit, .stringTrim, .arrayJoin, .asciiDigit,
            .interp, .makeWeak, .weakValue, .mutexLock,
            .mutexUnlock:
            try stepStringAndSync(instruction, frame: frame)
        case .builtinCall, .makeRecord, .fieldRead, .fieldWrite,
            .makeTagged:
            try stepBuiltinsAndRecords(instruction, frame: frame)
        case .makeOptional, .makeEnum, .lenientGet, .tagOf,
            .payloadOf, .forInStep, .panic, .gap:
            try stepEnumAndIteration(instruction, frame: frame)
        }
    }
    private func stepBasicFlow(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .intConst(let slot, let value):
            slots.write(base + slot, .int(value))
        case .floatConst(let slot, let value):
            slots.write(base + slot, .float(value))
        case .boolConst(let slot, let value):
            slots.write(base + slot, .bool(value))
        case .stringConst(let slot, let value):
            slots.write(base + slot, .string(value))
        case .nullConst(let slot):
            slots.write(base + slot, .null)
        case .move(let slot, let source, let adopt, let releaseOld):
            let incoming = adoptFrom(adopt, at: base + source)
            if releaseOld { tables.release(slots.read(base + slot)) }
            slots.write(base + slot, incoming)
        case .binary(let op, let slot, let lhs, let rhs):
            let left = slots.read(base + lhs)
            let right = slots.read(base + rhs)
            slots.write(base + slot, try Dispatch.applyBinary(op, left, right))
        case .handleIdentity(let slot, let lhs, let rhs, let negate):
            // 无主引用比的是目标：两只句柄指向同一记录即相等，不同记录不等；不读目标内容。
            guard case .record(let left) = slots.read(base + lhs),
                case .record(let right) = slots.read(base + rhs)
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r13"), location: IRExecutor.noLocation)
            }
            slots.write(base + slot, .bool(negate ? left != right : left == right))
        case .unary(let op, let slot, let operand, let type):
            slots.write(base + slot, try Dispatch.applyUnary(op, slots.read(base + operand), type))
        case .jump(let target):
            frames[frames.count - 1].pc = target
        case .jumpIfFalse(let slot, let target):
            if try !Dispatch.truth(of: slots.read(base + slot)) {
                frames[frames.count - 1].pc = target
            }
        case .jumpIfTrue(let slot, let target):
            if try Dispatch.truth(of: slots.read(base + slot)) {
                frames[frames.count - 1].pc = target
            }
        case .call(let function, let slot, let argBase, let count):
            let target = slot < 0 ? -1 : base + slot
            var args: [Value] = []
            args.reserveCapacity(count)
            for offset in 0..<count {
                args.append(slots.read(base + argBase + offset))
            }
            try pushFrame(function: function, args: args, returnSlot: target)
        case .spawn(let function, let slot, let argBase, let count):
            var args: [Value] = []
            args.reserveCapacity(count)
            for offset in 0..<count {
                args.append(slots.read(base + argBase + offset))
            }
            let future = FutureValue()
            currentFuture?.addChild(future)
            // 任务体用自己的槽表与帧栈，值表与本机共用 —— 共享的对象因此跨任务可见。
            let child = Dispatch(
                module: module, program: program, foreign: foreign, tables: tables,
                scheduler: scheduler, outputSink: outputSink, currentFuture: future,
                programBase: programBase)
            child.deinitFunctions = deinitFunctions
            let handoff = TaskHandoff { child.runAsync(function: function, args: args, future: future) }
            scheduler.spawn { handoff.run() }
            slots.write(base + slot, .future(future))
        case .join(let slot, let future):
            let operand = slots.read(base + future)
            guard case .future(let fut) = operand else {
                throw RuntimeError.typeMismatch(
                    expected: "Future<T, Error>", got: .raw(RuntimeOps.describeValueKind(operand)),
                    location: IRExecutor.noLocation)
            }
            slots.write(base + slot, RuntimeOps.joinFuture(fut, tables: tables))
        default:
            invariantFailure("Dispatch: stepBasicFlow received instruction outside its bucket")
        }
    }

    private func stepTasksAndIO(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .suspend(let site, let futureSlot, let resultSlot):
            let operand = slots.read(base + futureSlot)
            guard case .future(let fut) = operand else {
                throw RuntimeError.typeMismatch(
                    expected: "Future<T, Error>", got: .raw(RuntimeOps.describeValueKind(operand)),
                    location: IRExecutor.noLocation)
            }
            if let owner = currentFuture, !fut.isFinished, !fut.isCancelled {
                let gate = AwaitGate()
                pendingAwaitGate = gate
                pendingAwaitSite = site
                suspendedForAwait = true
                pendingAwaitCancelId = owner.onCancel { [weak self] in
                    guard let self else { return }
                    if gate.deliver(.failure(FutureValue.cancelError())) {
                        let handoff = TaskHandoff { self.resumeAwaitTask(gate: gate) }
                        self.scheduler.spawn { handoff.run() }
                    }
                }
                fut.whenResolved { [weak self] outcome in
                    guard let self else { return }
                    if gate.deliver(outcome) {
                        let handoff = TaskHandoff { self.resumeAwaitTask(gate: gate) }
                        self.scheduler.spawn { handoff.run() }
                    }
                }
            } else {
                slots.write(base + resultSlot, RuntimeOps.joinFuture(fut, tables: tables))
            }
        case .resumeBind(_, let slot):
            if let value = pendingAwaitValue {
                slots.write(base + slot, value)
                pendingAwaitValue = nil
            }
        case .taskCancelled(let slot):
            slots.write(base + slot, .bool(currentFuture?.isCancelled ?? false))
        case .detach(let slot):
            if case .future(let fut) = slots.read(base + slot) { fut.detachFromParent() }
        case .foreignCall(let slot, let name, let argBase, let count):
            var args: [Value] = []
            args.reserveCapacity(count)
            for offset in 0..<count {
                args.append(slots.read(base + argBase + offset))
            }
            let value = try foreign.call(
                name: name, arguments: args, location: IRExecutor.noLocation,
                invokeCallback: { [unowned self] index, values in
                    try self.callNested(closure: index, args: values)
                })
            if slot >= 0 { slots.write(base + slot, value) }
        case .foreignData(let slot, let name, _):
            let address = try foreign.dataAddress(name: name, location: IRExecutor.noLocation)
            slots.write(base + slot, .rawPointer(address))
        case .cFunctionAddress(let slot, let function, let type):
            let address = try functionAddress(function: function, type: type)
            slots.write(base + slot, .rawPointer(address))
        case .given(let slot, let function, let typeName):
            if let cached = tables.cachedGiven(named: typeName) {
                slots.write(base + slot, tables.given(at: cached))
            } else {
                let instance = try callNestedFunction(function)
                let index = tables.rememberGiven(named: typeName, value: instance)
                slots.write(base + slot, tables.given(at: index))
            }
        case .fileWrite(let path, let content):
            let target = try stringText(slots.read(base + path))
            let text = try stringText(slots.read(base + content))
            try RuntimeOps.writeFile(
                target, content: text, programBase: programBase, location: IRExecutor.noLocation)
        case .fileAppend(let path, let content):
            let target = try stringText(slots.read(base + path))
            let text = try stringText(slots.read(base + content))
            try RuntimeOps.appendFile(
                target, content: text, programBase: programBase, location: IRExecutor.noLocation)
        case .fileRead(let slot, let path):
            let target = try stringText(slots.read(base + path))
            let text = try RuntimeOps.readFile(
                target, programBase: programBase, location: IRExecutor.noLocation)
            slots.write(base + slot, .string(text))
        case .readLine(let slot):
            slots.write(base + slot, .string(RuntimeOps.readLine()))
        case .fileTryRead(let slot, let path):
            let target = try stringText(slots.read(base + path))
            switch RuntimeOps.tryReadFile(target, programBase: programBase) {
            case .success(let text):
                slots.write(base + slot, .tagged(tag: 0, payloads: [.string(text)], name: "ok"))
            case .failure(let failure):
                slots.write(
                    base + slot,
                    RuntimeOps.errValue(
                        typeName: "ErrorValue", message: failure.message, tables: tables))
            }
        default:
            invariantFailure("Dispatch: stepTasksAndIO received instruction outside its bucket")
        }
    }

    private func stepRuntimeOps(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .fileTryWrite(let slot, let path, let content):
            let target = try stringText(slots.read(base + path))
            let text = try stringText(slots.read(base + content))
            writeTryOutcome(
                slot: slot, base: base,
                outcome: RuntimeOps.tryWriteFile(target, content: text, programBase: programBase))
        case .fileTryAppend(let slot, let path, let content):
            let target = try stringText(slots.read(base + path))
            let text = try stringText(slots.read(base + content))
            writeTryOutcome(
                slot: slot, base: base,
                outcome: RuntimeOps.tryAppendFile(target, content: text, programBase: programBase))
        case .addressOf(let slot, let address):
            slots.write(base + slot, slotPointer(base: base, address: address))
        case .pointerLoad(let slot, let pointer, _):
            guard case .rawPointer(let raw) = slots.read(base + pointer) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r14"), location: IRExecutor.noLocation)
            }
            if let access = raw.slot {
                slots.write(base + slot, try access.read())
            } else {
                slots.write(base + slot, try RuntimeOps.loadThrough(raw))
            }
        case .pointerStore(let slot, let pointer, let value, _):
            guard case .rawPointer(let raw) = slots.read(base + pointer) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r15"), location: IRExecutor.noLocation)
            }
            let incoming = slots.read(base + value)
            if let access = raw.slot {
                try access.write(incoming)
            } else {
                try RuntimeOps.storeThrough(raw, value: incoming)
            }
            if slot >= 0 { slots.write(base + slot, .null) }
        case .print(let slot):
            emitLine(RuntimeOps.stringifyValue(slots.read(base + slot), tables: tables))
        case .constantEnumText(let slot, let value, let enumName):
            guard let decl = module.enums.first(where: { $0.name == enumName && $0.isConstant }),
                let underlying = decl.constantUnderlying, let constants = decl.constantValues
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r16", ["a0": String(describing: enumName)]), location: IRExecutor.noLocation)
            }
            let raw = slots.read(base + value)
            var matched: String? = nil
            for (index, item) in decl.cases.enumerated() where constants.indices.contains(index) {
                let hit: Bool
                switch (constants[index], raw) {
                case (.integer(let v), .int(let got)): hit = v == Int64(got)
                case (.unsigned(let v), .int(let got)): hit = v == UInt64(bitPattern: Int64(got))
                case (.float(let v), .float(let got)): hit = v == got
                case (.boolean(let v), .bool(let got)): hit = v == got
                default: hit = false
                }
                if hit { matched = item.name; break }
            }
            _ = underlying
            slots.write(base + slot, .string(matched ?? "<unknown>"))
        case .printMulti(let argBase, let count):
            var parts: [String] = []
            parts.reserveCapacity(count)
            for offset in 0..<count {
                parts.append(
                    RuntimeOps.stringifyValue(slots.read(base + argBase + offset), tables: tables))
            }
            emitLine(parts.joined(separator: " "))
        case .assertCall(let condition, let message):
            if try !Dispatch.truth(of: slots.read(base + condition)) {
                let text = RuntimeOps.stringifyValue(slots.read(base + message), tables: tables)
                throw RuntimeError.assertionFailed(
                    message: text, location: IRExecutor.noLocation)
            }
        case .panicCall(let message):
            let text = RuntimeOps.stringifyValue(slots.read(base + message), tables: tables)
            throw RuntimeError.panic(message: text, location: IRExecutor.noLocation)
        case .returnValue(let slot, let adopt):
            try doReturn(
                value: slot < 0 ? .null : slots.read(base + slot), adopt: adopt,
                from: slot < 0 ? -1 : base + slot)
        case .stmtStart(let ordinal):
            frames[frames.count - 1].freshBase = freshShares.count
            try consultDebugger(ordinal: ordinal, frame: frame, base: base, at: frame.pc - 1)
        case .stmtEnd:
            releaseFresh(from: frame.freshBase)
            drainDeinitQueue()
        case .makeArray(let slot, let elementBase, let count, let adopts):
            var items: [Value] = []
            items.reserveCapacity(count)
            for offset in 0..<count {
                items.append(
                    adoptFrom(adoptAt(adopts, offset), at: base + elementBase + offset))
            }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: items))
        default:
            invariantFailure("Dispatch: stepRuntimeOps received instruction outside its bucket")
        }
    }

    private func stepAggregatesAndCells(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .makeTuple(let slot, let labels, let elementBase, let count, let adopts):
            var elements: [Value] = []
            elements.reserveCapacity(count)
            for offset in 0..<count {
                elements.append(
                    adoptFrom(adoptAt(adopts, offset), at: base + elementBase + offset))
            }
            slots.write(base + slot, .tuple(labels: labels, elements: elements))
        case .subscriptGet(let slot, let container, let index):
            let element = try readElement(at: slots.read(base + index), of: slots.read(base + container))
            slots.write(base + slot, element)
        case .subscriptSet(let slot, let fromCell, let index, let value, let adopt):
            try writeElement(
                at: slots.read(base + index), intoSlot: base + slot, fromCell: fromCell,
                value: adoptFrom(adopt, at: base + value))
        case .pathSet(let slot, let fromCell, let indices, let value, let adopt):
            let root = fromCell ? (cellHeld(in: base + slot) ?? .null) : slots.read(base + slot)
            var keys: [Value] = []
            keys.reserveCapacity(indices.count)
            for offset in indices { keys.append(slots.read(base + offset)) }
            let updated = try updatePath(
                root, keys, value: adoptFrom(adopt, at: base + value))
            tables.release(root)
            if fromCell {
                storeIntoCell(updated, at: base + slot)
            } else {
                slots.write(base + slot, updated)
            }
        case .length(let slot, let source):
            slots.write(base + slot, .int(try count(of: slots.read(base + source))))
        case .tupleItem(let slot, let source, let index):
            guard case .tuple(_, let elements) = slots.read(base + source),
                elements.indices.contains(index)
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r17", ["a0": String(describing: index)]), location: IRExecutor.noLocation)
            }
            slots.write(base + slot, elements[index])
        case .makeDict(let slot, let elementBase, let count, let adopts):
            var items: [Value] = []
            items.reserveCapacity(count * 2)
            for offset in 0..<(count * 2) {
                items.append(
                    adoptFrom(adoptAt(adopts, offset), at: base + elementBase + offset))
            }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindDict, items: items))
        case .makeSet(let slot, let elementBase, let count, let adopts):
            var items: [Value] = []
            for offset in 0..<count {
                let element = slots.read(base + elementBase + offset)
                if items.contains(element) { continue }
                items.append(adoptFrom(adoptAt(adopts, offset), at: base + elementBase + offset))
            }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindSet, items: items))
        case .makeClosure(let slot, let function, let sources):
            var captured: [Int] = []
            captured.reserveCapacity(sources.count)
            for source in sources {
                switch source {
                case .slot(let address):
                    // 普通局部量：值搬进新盒，闭包与创建点此后各自看见自己那份。
                    captured.append(tables.makeCell(slots.read(base + address), count: 0))
                case .cell(let ordinal):
                    // 外层闭包已捕获过：共用同一只盒。
                    guard ordinal < frame.captures.count else {
                        throw RuntimeError.invalidOperation(
                            reason: DiagnosticText("E5-006_r18", ["a0": String(describing: ordinal)]),
                            location: IRExecutor.noLocation)
                    }
                    captured.append(frame.captures[ordinal])
                case .holder(let address):
                    // 本帧的局部量已装盒：共用槽里那只，创建点与闭包看见同一份。
                    guard case .cell(let cell) = slots.read(base + address) else {
                        throw RuntimeError.invalidOperation(
                            reason: DiagnosticText.key("E5-006_r19"), location: IRExecutor.noLocation)
                    }
                    captured.append(cell)
                }
            }
            slots.write(base + slot, tables.makeClosure(function: function, cells: captured))
        case .boxCell(let slot, let value, let adopt):
            let cell = tables.makeCell(adoptFrom(adopt, at: base + value))
            slots.write(base + slot, .cell(cell))
        case .boxSlot(let slot, let adopt):
            let boxed = tables.makeCell(adoptFrom(adopt, at: base + slot))
            slots.write(base + slot, .cell(boxed))
        case .emptyCell(let slot):
            slots.write(base + slot, .cell(tables.makeCell(.null)))
        case .cellDeref(let slot, let holder):
            guard let value = cellHeld(in: base + holder) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r20"), location: IRExecutor.noLocation)
            }
            slots.write(base + slot, value)
        default:
            invariantFailure("Dispatch: stepAggregatesAndCells received instruction outside its bucket")
        }
    }

    private func stepCellsAndArrays(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .cellWrite(let holder, let value, let adopt, let releaseOld):
            guard case .cell(let cell) = slots.read(base + holder) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r21"), location: IRExecutor.noLocation)
            }
            if releaseOld, let old = tables.cellValue(cell) { tables.release(old) }
            tables.setCellValue(cell, adoptFrom(adopt, at: base + value))
        case .releaseSlot(let slot):
            tables.release(slots.read(base + slot))
            slots.write(base + slot, .null)
        case .cellGet(let slot, let ordinal):
            guard ordinal < frame.captures.count, let value = tables.cellValue(frame.captures[ordinal])
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r22", ["a0": String(describing: ordinal)]),
                    location: IRExecutor.noLocation)
            }
            slots.write(base + slot, value)
        case .cellSet(let ordinal, let value, let adopt, let releaseOld):
            guard ordinal < frame.captures.count else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r23", ["a0": String(describing: ordinal)]),
                    location: IRExecutor.noLocation)
            }
            let cell = frame.captures[ordinal]
            if releaseOld, let old = tables.cellValue(cell) { tables.release(old) }
            tables.setCellValue(cell, adoptFrom(adopt, at: base + value))
        case .callClosure(let callee, let slot, let argumentBase, let count):
            guard case .closure(let index) = slots.read(base + callee),
                let function = tables.closureFunction(index)
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r24"), location: IRExecutor.noLocation)
            }
            var arguments: [Value] = []
            arguments.reserveCapacity(count)
            for offset in 0..<count {
                arguments.append(slots.read(base + argumentBase + offset))
            }
            try pushFrame(
                function: function, args: arguments, returnSlot: base + slot,
                captures: tables.closureCells(index))
        case .makeLazy(let slot, let initializer):
            guard case .closure(let index) = slots.read(base + initializer) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r25"), location: IRExecutor.noLocation)
            }
            slots.write(base + slot, tables.makeLazy(initializer: index))
        case .lazyValue(let slot, let source):
            guard case .lazyRef(let index) = slots.read(base + source) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r26"), location: IRExecutor.noLocation)
            }
            if let cached = tables.lazyCached(index) {
                slots.write(base + slot, tables.adopt(.retain, on: cached))
                break
            }
            guard let closure = tables.lazyInitializer(index),
                let function = tables.closureFunction(closure)
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r27"), location: IRExecutor.noLocation)
            }
            try pushFrame(
                function: function, args: [], returnSlot: base + slot,
                captures: tables.closureCells(closure), lazyIndex: index)
        case .slice(let slot, let container, let start, let end):
            let picked = try sliceValue(
                of: slots.read(base + container), from: slots.read(base + start),
                to: slots.read(base + end))
            slots.write(base + slot, picked)
        case .arrayLast(let slot, let receiver):
            let items = try arrayItems(slots.read(base + receiver))
            guard let last = items.last else { throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation) }
            slots.write(base + slot, tables.adopt(.retain, on: last))
        case .arrayPop(let slot, let receiver):
            let items = try arrayItems(slots.read(base + receiver))
            guard let last = items.last else { throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation) }
            var kept: [Value] = []
            kept.reserveCapacity(items.count - 1)
            for item in items.dropLast() { kept.append(tables.adopt(.retain, on: item)) }
            let rest = tables.makeContainer(kind: ValueTables.kindList, items: kept)
            slots.write(
                base + slot,
                .tuple(labels: [nil, nil], elements: [rest, tables.adopt(.retain, on: last)]))
        default:
            invariantFailure("Dispatch: stepCellsAndArrays received instruction outside its bucket")
        }
    }

    private func stepArrayAndString(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .arrayAppendInPlace(let slot, let element, let adopt):
            let box = slots.read(base + slot)
            let added = adoptFrom(adopt, at: base + element)
            if tables.containerAppendInPlace(box, element: added) { break }
            // 盒被别名共享（或不是列表）：复制一份再接，结果写回同一槽，旧盒归还一份。
            let shared = try arrayItems(box)
            var grown: [Value] = []
            grown.reserveCapacity(shared.count + 1)
            for item in shared { grown.append(tables.adopt(.retain, on: item)) }
            grown.append(added)
            tables.release(box)
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: grown))
        case .arrayAppend(let slot, let receiver, let element, let adopt):
            let items = try arrayItems(slots.read(base + receiver))
            var grown: [Value] = []
            grown.reserveCapacity(items.count + 1)
            for item in items { grown.append(tables.adopt(.retain, on: item)) }
            grown.append(adoptFrom(adopt, at: base + element))
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: grown))
        case .stringCase(let slot, let source, let isUpper):
            let text = try stringText(slots.read(base + source))
            slots.write(base + slot, .string(isUpper ? text.uppercased() : text.lowercased()))
        case .stringChars(let slot, let source):
            let text = try stringText(slots.read(base + source))
            var items: [Value] = []
            for char in text { items.append(.char(String(char))) }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: items))
        case .containerToArray(let slot, let receiver, let isDict):
            let value = slots.read(base + receiver)
            guard case .collection = value, let items = tables.items(of: value) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r28"), location: IRExecutor.noLocation)
            }
            var out: [Value] = []
            if isDict {
                var index = 0
                while index + 1 < items.count {
                    out.append(
                        .tuple(
                            labels: [],
                            elements: [
                                tables.adopt(.retain, on: items[index]),
                                tables.adopt(.retain, on: items[index + 1]),
                            ]))
                    index += 2
                }
            } else {
                for item in items { out.append(tables.adopt(.retain, on: item)) }
            }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: out))
        case .stringContains(let slot, let receiver, let needle):
            let haystack = Array(try stringText(slots.read(base + receiver)).utf8)
            let pin = Array(try stringText(slots.read(base + needle)).utf8)
            slots.write(base + slot, .bool(Dispatch.byteFind(haystack, pin) != nil))
        case .stringIndexOf(let slot, let receiver, let needle):
            let haystack = Array(try stringText(slots.read(base + receiver)).utf8)
            let pin = Array(try stringText(slots.read(base + needle)).utf8)
            guard !pin.isEmpty else {
                slots.write(base + slot, .int(0))
                break
            }
            guard let offset = Dispatch.byteFind(haystack, pin) else {
                slots.write(base + slot, .int(-1))
                break
            }
            // 字节偏移折成字素下标：与运行时段同一条换算，纯 ASCII 时两者相等。
            let prefix = String(decoding: haystack[0..<offset], as: UTF8.self)
            slots.write(base + slot, .int(prefix.count))
        case .stringSubstring(let slot, let receiver, let start, let length):
            let haystack = Array(try stringText(slots.read(base + receiver)).utf8)
            guard case .int(let from) = slots.read(base + start),
                case .int(let count) = slots.read(base + length)
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r29"), location: IRExecutor.noLocation)
            }
            guard from >= 0, count >= 0, from + count <= haystack.count else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
            slots.write(
                base + slot,
                .string(String(decoding: haystack[from..<(from + count)], as: UTF8.self)))
        default:
            invariantFailure("Dispatch: stepArrayAndString received instruction outside its bucket")
        }
    }

    private func stepStringAndSync(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .stringSplit(let slot, let receiver, let delimiter):
            let text = try stringText(slots.read(base + receiver))
            let delimiter = try stringText(slots.read(base + delimiter))
            var parts: [Value] = []
            if delimiter.isEmpty {
                for character in text { parts.append(.string(String(character))) }
            } else {
                let haystack = Array(text.utf8)
                let pin = Array(delimiter.utf8)
                var cursor = 0
                while let hit = Dispatch.byteFind(Array(haystack[cursor...]), pin) {
                    let segment = haystack[cursor..<(cursor + hit)]
                    if !segment.isEmpty {
                        parts.append(.string(String(decoding: segment, as: UTF8.self)))
                    }
                    cursor += hit + pin.count
                }
                if cursor < haystack.count {
                    parts.append(.string(String(decoding: haystack[cursor...], as: UTF8.self)))
                }
            }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: parts))
        case .stringTrim(let slot, let source, let fromLeft):
            let text = try stringText(slots.read(base + source))
            let spaces = Character(" ")
            let trimmed = fromLeft ? String(text.drop(while: { $0 == spaces }))
                : String(text.reversed().drop(while: { $0 == spaces }).reversed())
            slots.write(base + slot, .string(trimmed))
        case .arrayJoin(let slot, let receiver, let separator):
            let items = try arrayItems(slots.read(base + receiver))
            let separator = try stringText(slots.read(base + separator))
            var pieces: [String] = []
            pieces.reserveCapacity(items.count)
            for item in items { pieces.append(try stringText(item)) }
            slots.write(base + slot, .string(pieces.joined(separator: separator)))
        case .asciiDigit(let slot, let source):
            let text = try stringText(slots.read(base + source))
            let first = text.utf8.first ?? 0
            slots.write(base + slot, .bool(first >= 0x30 && first <= 0x39))
        case .interp(let slot, let partBase, let count):
            var text = ""
            for offset in 0..<count {
                text += RuntimeOps.stringifyValue(slots.read(base + partBase + offset), tables: tables)
            }
            slots.write(base + slot, .string(text))
        case .makeWeak(let slot, let target):
            slots.write(base + slot, tables.makeWeak(target: slots.read(base + target)))
        case .weakValue(let slot, let source):
            guard case .weakRef(let index) = slots.read(base + source) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r30"), location: IRExecutor.noLocation)
            }
            if let target = tables.weakTarget(index) {
                slots.write(
                    base + slot, .tagged(tag: 0, payloads: [.record(target)], name: "some"))
            } else {
                slots.write(base + slot, .tagged(tag: 1, payloads: [], name: "none"))
            }
        case .mutexLock(let slot):
            guard case .mutex(let handle) = slots.read(base + slot) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r31"), location: IRExecutor.noLocation)
            }
            handle.lock()
        case .mutexUnlock(let slot):
            guard case .mutex(let handle) = slots.read(base + slot) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r32"), location: IRExecutor.noLocation)
            }
            handle.unlock()
        default:
            invariantFailure("Dispatch: stepStringAndSync received instruction outside its bucket")
        }
    }

    private func stepBuiltinsAndRecords(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .builtinCall(let slot, let name, let argumentBase, let count):
            let builtin: ([Value]) throws -> Value
            if let registered = RuntimeOps.namedBuiltins[name] {
                builtin = registered
            } else if let atomicBuiltin = RuntimeOps.atomicBuiltins[name] {
                builtin = atomicBuiltin
            } else if let syncBuiltin = RuntimeOps.syncBuiltins[name] {
                builtin = syncBuiltin
            } else if RuntimeOps.chanCallNames.contains(name) {
                builtin = { [unowned self] args in try self.chanBuiltin(name: name, args: args) }
            } else if let taskBuiltin = RuntimeOps.concurrencyBuiltins[name] {
                builtin = taskBuiltin
            } else if name == "renameFile" {
                builtin = { [programBase] args in
                    guard args.count == 2, case .string(let source) = args[0],
                        case .string(let target) = args[1]
                    else {
                        throw RuntimeError.typeMismatch(
                            expected: "renameFile(String, String)", got: DiagnosticText("E4-001_t25", ["a0": String(describing: args.count)]),
                            location: IRExecutor.noLocation)
                    }
                    try RuntimeOps.renameFile(
                        source, newPath: target, programBase: programBase,
                        location: IRExecutor.noLocation)
                    return .null
                }
            } else if name == "fromCString" {
                builtin = { args in try RuntimeOps.stringFromCString(args[0]) }
            } else if name == "moduleRoot" {
                // 模块根即注入的程序基准；未注入时不伪造，如实回落到进程目录。
                builtin = { [programBase] args in
                    guard args.isEmpty else {
                        throw RuntimeError.invalidOperation(
                            reason: DiagnosticText.key("E5-006_r33"), location: IRExecutor.noLocation)
                    }
                    return .string(programBase ?? FileManager.default.currentDirectoryPath)
                }
            } else if name == "pini.err.message" {
                builtin = { [tables] args in
                    Dispatch.errorMessage(args.first ?? .null, tables: tables)
                }
            } else if name == "cancel" {
                builtin = { args in try Dispatch.builtinCancel(args) }
            } else if name == "joinWithin" {
                builtin = { [unowned self] args in try self.builtinJoinWithin(args) }
            } else if name == "joinAll" {
                builtin = { [unowned self] args in try self.builtinJoinAll(args) }
            } else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r34", ["a0": String(describing: name)]), location: IRExecutor.noLocation)
            }
            var arguments: [Value] = []
            arguments.reserveCapacity(count)
            for offset in 0..<count { arguments.append(slots.read(base + argumentBase + offset)) }
            slots.write(base + slot, try builtin(arguments))
        case .makeRecord(
            let slot, let typeName, let isObject, let fieldNames, let valueBase, let count,
            let adopts, let hasDeinit
        ):
            var fields: [String: Value] = [:]
            for (index, name) in fieldNames.prefix(count).enumerated() {
                fields[name] = adoptFrom(adoptAt(adopts, index), at: base + valueBase + index)
            }
            slots.write(
                base + slot,
                tables.makeRecord(
                    typeName: typeName, isObject: isObject, fields: fields,
                    fieldNames: fieldNames, hasDeinit: hasDeinit))
        case .fieldRead(let slot, let subject, let name):
            guard case .record(let index) = slots.read(base + subject),
                let value = tables.fields(of: .record(index))?[name]
            else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r35", ["a0": String(describing: name)]), location: IRExecutor.noLocation)
            }
            slots.write(base + slot, value)
        case .fieldWrite(let slot, let fromCell, let name, let value, let adopt, let releaseOld):
            let record = fromCell ? (cellHeld(in: base + slot) ?? .null) : slots.read(base + slot)
            guard case .record = record else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r36"), location: IRExecutor.noLocation)
            }
            if releaseOld, let old = tables.fields(of: record)?[name] {
                tables.release(old)
            }
            let incoming = adoptFrom(adopt, at: base + value)
            tables.setField(name, to: incoming, of: record)
        case .makeTagged(let slot, let payload, let tag, let name, let adopt):
            let value = adoptFrom(adopt, at: base + payload)
            slots.write(base + slot, .tagged(tag: tag, payloads: [value], name: name))
        default:
            invariantFailure("Dispatch: stepBuiltinsAndRecords received instruction outside its bucket")
        }
    }

    private func stepEnumAndIteration(_ instruction: Instruction, frame: Frame) throws {
        let base = frame.slotBase
        switch instruction {
        case .makeOptional(let slot, let payload, let isSome):
            if isSome {
                slots.write(base + slot, .tagged(tag: 0, payloads: [slots.read(base + payload)], name: "some"))
            } else {
                slots.write(base + slot, .tagged(tag: 1, payloads: [], name: "none"))
            }
        case .makeEnum(let slot, let caseName, let tag, let elementBase, let count, let adopts):
            var payloads: [Value] = []
            payloads.reserveCapacity(count)
            for offset in 0..<count {
                payloads.append(
                    adoptFrom(adoptAt(adopts, offset), at: base + elementBase + offset))
            }
            slots.write(
                base + slot, .enumValue(caseName: caseName, tag: tag, payloads: payloads))
        case .lenientGet(let slot, let container, let index):
            let element = try lenientElement(
                at: slots.read(base + index), of: slots.read(base + container))
            slots.write(base + slot, element)
        case .tagOf(let slot, let source):
            switch slots.read(base + source) {
            case .tagged(let tag, _, _): slots.write(base + slot, .int(tag))
            case .enumValue(_, let tag, _): slots.write(base + slot, .int(tag))
            default:
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r37"), location: IRExecutor.noLocation)
            }
        case .payloadOf(let slot, let source, let index):
            let payloads: [Value]
            switch slots.read(base + source) {
            case .tagged(_, let list, _): payloads = list
            case .enumValue(_, _, let list): payloads = list
            default:
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r38"), location: IRExecutor.noLocation)
            }
            guard payloads.indices.contains(index) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r39", ["a0": String(describing: index)]), location: IRExecutor.noLocation)
            }
            slots.write(base + slot, payloads[index])
        case .forInStep(let iter, let cursor, let patterns, let kind, let done):
            let value = slots.read(base + iter)
            let items = tables.items(of: value) ?? []
            let flat = tables.containerLength(of: value) ?? 0
            let total = kind == .dict ? flat / 2 : flat
            guard case .int(let position) = slots.read(base + cursor), position < total else {
                frames[frames.count - 1].pc = done
                break
            }
            if kind == .dict {
                slots.write(base + patterns[0], items[position * 2])
                slots.write(base + patterns[1], items[position * 2 + 1])
            } else {
                slots.write(base + patterns[0], items[position])
            }
        case .panic(let message):
            throw RuntimeError.panic(message: message, location: IRExecutor.noLocation)
        case .gap(let message):
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r04", nested: ["a0": message]), location: IRExecutor.noLocation)
        default:
            invariantFailure("Dispatch: stepEnumAndIteration received instruction outside its bucket")
        }
    }


    /// 排空析构队列：有析构体的记录转成待办帧，其余当场放字段。
    private func drainDeinitQueue() {
        tables.drain { record in
            guard case .record = record,
                let name = tables.typeName(of: record),
                let function = deinitFunctions[name]
            else { return false }
            pendingDeinit.append((function, record))
            return true
        }
    }

    /// 帧出口归还声明槽：移交出去的返回槽跳过，其余逐个归还。
    private func releaseSlots(of frame: Frame) {
        let code = program[frame.function]
        for offset in code.paramCount..<code.declCount {
            tables.release(slots.read(frame.slotBase + offset))
        }
        // 装过盒的形参：盒由本帧持有，这里连盒归还；未装盒的形参仍是借来的，不碰。
        for offset in code.boxedParams {
            tables.release(slots.read(frame.slotBase + offset))
        }
    }

    /// 构造类的接收动作：按下标取，缺位按移交算（成员不多时只有零值）。
    private func adoptAt(_ adopts: [IRAdopt], _ index: Int) -> IRAdopt {
        adopts.indices.contains(index) ? adopts[index] : .take
    }

    /// 取字符串载荷：`Char` 与 `String` 同表示，两条都认。
    private func stringText(_ value: Value) throws -> String {
        switch value {
        case .string(let text), .char(let text): return text
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r40"), location: IRExecutor.noLocation)
        }
    }

    /// 试写类结局：成功落 `ok(())`，失败落 `err(错误值)`；两种结局都写槽，进程继续。
    private func writeTryOutcome(slot: Int, base: Int, outcome: Result<Void, RuntimeOps.IOFailure>) {
        switch outcome {
        case .success:
            slots.write(
                base + slot,
                .tagged(tag: 0, payloads: [.tuple(labels: [], elements: [])], name: "ok"))
        case .failure(let failure):
            slots.write(
                base + slot,
                RuntimeOps.errValue(
                    typeName: "ErrorValue", message: failure.message, tables: tables))
        }
    }

    /// 字节子串查找：命中答起点偏移，未命中答空。
    static func byteFind(_ haystack: [UInt8], _ needle: [UInt8]) -> Int? {
        guard !needle.isEmpty else { return 0 }
        guard needle.count <= haystack.count else { return nil }
        for start in 0...(haystack.count - needle.count)
        where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return start
        }
        return nil
    }

    /// 沿下标链更新到底：每条链上的容器都换成一个新盒，元素各接一份 —— 语义上等价于逐层写时分裂。
    private func updatePath(_ container: Value, _ keys: [Value], value: Value) throws -> Value {
        guard case .collection(let box) = container, let items = tables.items(of: container) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r41"), location: IRExecutor.noLocation)
        }
        guard let key = keys.first else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r42"), location: IRExecutor.noLocation)
        }
        let kind = tables.containerKind(box)
        let rest = Array(keys.dropFirst())
        if kind == ValueTables.kindDict {
            var updated: [Value] = []
            updated.reserveCapacity(items.count + 2)
            var replaced = false
            var index = 0
            while index + 1 < items.count {
                let pairKey = items[index]
                if pairKey == key {
                    let inner = rest.isEmpty
                        ? value
                        : try updatePath(items[index + 1], rest, value: value)
                    updated.append(tables.adopt(.retain, on: pairKey))
                    updated.append(inner)
                    replaced = true
                } else {
                    updated.append(tables.adopt(.retain, on: pairKey))
                    updated.append(tables.adopt(.retain, on: items[index + 1]))
                }
                index += 2
            }
            if !replaced {
                guard rest.isEmpty else {
                    throw RuntimeError.invalidOperation(
                        reason: DiagnosticText("E5-006_r43", ["a0": String(describing: key)]), location: IRExecutor.noLocation)
                }
                updated.append(tables.adopt(.take, on: key))
                updated.append(value)
            }
            return tables.makeContainer(kind: kind, items: updated)
        }
        guard case .int(let raw) = key else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r44"), location: IRExecutor.noLocation)
        }
        let at = raw < 0 ? items.count + raw : raw
        guard at >= 0, at < items.count else {
            throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
        }
        var updated: [Value] = []
        updated.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            if index == at {
                updated.append(
                    rest.isEmpty
                        ? value
                        : try updatePath(item, rest, value: value))
            } else {
                updated.append(tables.adopt(.retain, on: item))
            }
        }
        return tables.makeContainer(kind: kind, items: updated)
    }

    /// 数组元素：接收者必须是数组，其余种类报错。
    private func arrayItems(_ value: Value) throws -> [Value] {
        guard case .collection(let box) = value, tables.containerKind(box) == ValueTables.kindList,
            let items = tables.items(of: value)
        else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r45"), location: IRExecutor.noLocation)
        }
        return items
    }

    /// 切片边界：显式下标是裸整数，开界是 `none`（取兜底值），也接受 `some(n)`。
    /// 负值从尾部数，折完夹到 [0, total]。
    private func sliceBound(_ value: Value, total: Int, fallback: Int) -> Int {
        var bound: Int?
        switch value {
        case .int(let raw): bound = raw
        case .tagged(let tag, let payloads, _):
            if tag == 0, let first = payloads.first, case .int(let raw) = first { bound = raw }
        default: break
        }
        guard let raw = bound else { return fallback }
        let folded = raw < 0 ? total + raw : raw
        return min(max(folded, 0), total)
    }

    /// 切片：数组与切片得共享视图（O(1)），字符串按字素取子串；`hi <= lo` 得独立空视图。
    private func sliceValue(of container: Value, from start: Value, to end: Value) throws -> Value {
        if case .collection = container {
            let total = tables.containerLength(of: container) ?? 0
            let lo = sliceBound(start, total: total, fallback: 0)
            let hi = sliceBound(end, total: total, fallback: total)
            guard let view = tables.makeSliceView(of: container, lo: lo, hi: hi) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r46"), location: IRExecutor.noLocation)
            }
            return view
        }
        if case .string(let text) = container {
            let characters = Array(text)
            let lo = sliceBound(start, total: characters.count, fallback: 0)
            let hi = sliceBound(end, total: characters.count, fallback: characters.count)
            guard hi > lo else { return .string("") }
            return .string(String(characters[lo..<hi]))
        }
        throw RuntimeError.invalidOperation(
            reason: DiagnosticText.key("E5-006_r46"), location: IRExecutor.noLocation)
    }

    /// 账上只记按份额计数的值。函数值在 IR 里是聚合但不握份额（胖指针），宿主按槽持有即释放，
    /// 账若记它，语句边界那份释放会把闭包的捕获盒一起收掉。
    private func ledgerHolds(_ value: Value) -> Bool {
        if case .closure = value { return false }
        return tables.strongCount(value) > 0
    }

    /// 语句起点询问调试器：位置、深度、调用栈与可见变量都从当前帧现取。
    private func consultDebugger(ordinal: Int, frame: Frame, base: Int, at: Int) throws {
        guard let debugHook else { return }
        let code = program[frame.function]
        let bindings =
            code.visibleBindings.indices.contains(ordinal) ? code.visibleBindings[ordinal] : []
        var variables: [(name: String, value: String)] = []
        variables.reserveCapacity(bindings.count)
        for binding in bindings {
            var value = slots.read(base + binding.slot)
            // 被捕获的局部量在槽里放的是盒，视图要的是盒里的值。
            if case .cell(let index) = value, let inner = tables.cellValue(index) { value = inner }
            variables.append((binding.name, RuntimeOps.stringifyValue(value, tables: tables)))
        }
        var stack: [String] = []
        stack.reserveCapacity(frames.count)
        for active in frames.reversed() { stack.append(program[active.function].name) }
        let context = DebugContext(
            location: code.position(at: at) ?? IRExecutor.noLocation,
            depth: frames.count, callStack: stack, variables: variables)
        if try debugHook(context) == .quit { throw DebuggerError.quit }
    }

    /// 存储点接收：移交要销账（那份已被接走），其余照抄。
    private func adoptFrom(_ action: IRAdopt, at address: Int) -> Value {
        if action == .take { voidFresh(at: address) }
        return tables.adopt(action, on: slots.read(address))
    }

    /// 指令把新造的份额写进哪个槽：语句边界按它销账；不在此列的按借用处理。
    private func freshSlot(of instruction: Instruction) -> Int? {
        switch instruction {
        case .makeArray(let slot, _, _, _), .makeDict(let slot, _, _, _),
            .makeSet(let slot, _, _, _), .makeTuple(let slot, _, _, _, _),
            .makeEnum(let slot, _, _, _, _, _), .makeRecord(let slot, _, _, _, _, _, _, _),
            .makeOptional(let slot, _, _), .makeTagged(let slot, _, _, _, _),
            .makeClosure(let slot, _, _), .makeLazy(let slot, _), .makeWeak(let slot, _),
            .slice(let slot, _, _, _), .arrayLast(let slot, _), .arrayPop(let slot, _),
            .arrayAppend(let slot, _, _, _), .lazyValue(let slot, _),
            .lenientGet(let slot, _, _), .given(let slot, _, _):
            return slot
        default:
            return nil
        }
    }

    /// 指令执行完把新造的计数份额记进账：只记临时槽，声明槽的份额由帧出口归还。
    private func registerFresh(_ instruction: Instruction, frame: Frame) {
        guard let slot = freshSlot(of: instruction) else { return }
        guard slot >= program[frame.function].declCount else { return }
        let value = slots.read(frame.slotBase + slot)
        guard ledgerHolds(value) else { return }
        freshShares.append((frame.slotBase + slot, value))
    }

    /// 调用返回：结果落在调用方的临时槽时同样入账。
    private func registerReturned(_ value: Value, at address: Int) {
        guard let caller = frames.last else { return }
        guard address - caller.slotBase >= program[caller.function].declCount else { return }
        guard ledgerHolds(value) else { return }
        freshShares.append((address, value))
    }

    /// 销账并归还：槽里仍是账上那个值才算没被接走。
    /// 槽已被覆写 ⇒ 旧账作废、不归还 —— 那条份额归产生它的指令，按旧账还只会多还一次。
    private func releaseFresh(from index: Int) {
        guard index < freshShares.count else { return }
        for entry in freshShares[index...] where slots.read(entry.address) == entry.value {
            tables.release(entry.value)
        }
        freshShares.removeSubrange(index...)
    }

    /// 同址新账入账前先销旧账：一条写槽动作只留最新一条。
    private func voidFresh(at address: Int) {
        freshShares.removeAll { $0.address == address }
    }

    /// 盒里的值：槽里必须是盒，否则答空 —— 调用方据此报错，不猜。
    private func cellHeld(in address: Int) -> Value? {
        guard case .cell(let index) = slots.read(address) else { return nil }
        return tables.cellValue(index)
    }

    /// 把值写回槽里那只盒：盒寻址的写回点用它，槽本身不动。
    private func storeIntoCell(_ value: Value, at address: Int) {
        guard case .cell(let index) = slots.read(address) else { return }
        tables.setCellValue(index, value)
    }

    // MARK: - 聚合

    /// 字典按键等值找值：键只认按值可比的那些，聚合键按身份比。
    static func pair(in items: [Value], key: Value) -> Value? {
        guard let at = pairIndex(in: items, key: key) else { return nil }
        return items[at + 1]
    }

    static func pairIndex(in items: [Value], key: Value) -> Int? {
        var index = 0
        while index + 1 < items.count {
            if items[index] == key { return index }
            index += 2
        }
        return nil
    }

    /// 下标读：数组按序号取元素、字符串按字素取字符；负下标与越界都报越界，不夹界。
    private func readElement(at index: Value, of container: Value) throws -> Value {
        if case .collection(let box) = container {
            let items = tables.items(of: container) ?? []
            if tables.containerKind(box) == ValueTables.kindDict {
                guard let entry = Dispatch.pair(in: items, key: index) else {
                    throw RuntimeError.invalidOperation(
                        reason: DiagnosticText("E5-006_r47", ["a0": String(describing: index)]), location: IRExecutor.noLocation)
                }
                return entry
            }
            guard case .int(let raw) = index else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r44"), location: IRExecutor.noLocation)
            }
            // 负下标从尾部数；折完仍在界外即越界 —— 直接下标不答 `none`，那是 `.get` 的事。
            let at = raw < 0 ? items.count + raw : raw
            guard at >= 0, at < items.count else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
            return items[at]
        }
        if case .string(let text) = container {
            guard case .int(let raw) = index else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r44"), location: IRExecutor.noLocation)
            }
            let total = GraphemeCursor.count(of: text)
            let at = raw < 0 ? total + raw : raw
            guard at >= 0, at < total else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
            return .char(String(GraphemeCursor.character(in: text, at: at)))
        }
        throw RuntimeError.invalidOperation(
            reason: DiagnosticText.key("E5-006_r48"),
            location: IRExecutor.noLocation)
    }

    /// 下标写：视图、共享存储与别名盒先分离（按活跃区间换独立存储），再改目标槽。
    private func writeElement(
        at index: Value, intoSlot address: Int, fromCell: Bool, value: Value
    ) throws {
        var container = fromCell ? (cellHeld(in: address) ?? .null) : slots.read(address)
        guard case .collection(let box) = container, let current = tables.items(of: container) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r49"), location: IRExecutor.noLocation)
        }
        if tables.containerKind(box) != ValueTables.kindDict {
            guard case .int(let raw) = index else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r44"), location: IRExecutor.noLocation)
            }
            let at = raw < 0 ? current.count + raw : raw
            guard at >= 0, at < current.count else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
        }
        var items = current
        let detached = tables.detachContainer(container)
        if detached != container {
            if fromCell {
                storeIntoCell(detached, at: address)
            } else {
                slots.write(address, detached)
            }
            container = detached
        }
        if case .collection(let box) = container, tables.containerKind(box) == ValueTables.kindDict {
            if let at = Dispatch.pairIndex(in: items, key: index) {
                tables.release(items[at + 1])
                items[at + 1] = value
            } else {
                items.append(tables.adopt(.take, on: index))
                items.append(value)
            }
        } else {
            guard case .int(let raw) = index else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r44"), location: IRExecutor.noLocation)
            }
            let at = raw < 0 ? items.count + raw : raw
            tables.release(items[at])
            items[at] = value
        }
        tables.replaceItems(of: container, with: items)
    }

    /// 宽容读：负下标先折尾（不夹界），折后仍在界外或空容器答 `none`，命中把元素接进载荷。
    private func lenientElement(at index: Value, of container: Value) throws -> Value {
        guard case .int(let raw) = index else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText.key("E5-006_r44"), location: IRExecutor.noLocation)
        }
        if case .collection(let box) = container, tables.containerKind(box) != ValueTables.kindDict {
            let items = tables.items(of: container) ?? []
            let at = raw < 0 ? items.count + raw : raw
            guard at >= 0, at < items.count else { return .tagged(tag: 1, payloads: [], name: "none") }
            return .tagged(tag: 0, payloads: [items[at]], name: "some")
        }
        if case .string(let text) = container {
            let total = GraphemeCursor.count(of: text)
            let at = raw < 0 ? total + raw : raw
            guard at >= 0, at < total else { return .tagged(tag: 1, payloads: [], name: "none") }
            let character = String(GraphemeCursor.character(in: text, at: at))
            return .tagged(tag: 0, payloads: [.char(character)], name: "some")
        }
        throw RuntimeError.invalidOperation(
            reason: DiagnosticText.key("E5-006_r50"), location: IRExecutor.noLocation)
    }

    private func count(of value: Value) throws -> Int {
        switch value {
        case .collection(let box):
            let total = tables.containerLength(of: value) ?? 0
            return tables.containerKind(box) == ValueTables.kindDict ? total / 2 : total
        case .tuple(_, let elements): return elements.count
        case .string(let text): return GraphemeCursor.count(of: text)
        default:
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r51", ["a0": String(describing: value)]), location: IRExecutor.noLocation)
        }
    }

    // MARK: - 运算符

    /// 条件位：语言要求 `Bool`；其余形态是降载缺陷，报缺口而不是按真值折算。
    static func truth(of value: Value) throws -> Bool {
        if case .bool(let flag) = value { return flag }
        throw RuntimeError.invalidOperation(
            reason: DiagnosticText("E5-006_r52", ["a0": String(describing: value)]), location: IRExecutor.noLocation)
    }

    /// 二元运算：`min`/`max` 在 IR 里是运算符、在解释通道上是内建调用，故单独接。
    static func applyBinary(_ op: IRBinaryOp, _ left: Value, _ right: Value) throws -> Value {
        switch op {
        case .minOf: return try RuntimeOps.builtinMin(left, right)
        case .maxOf: return try RuntimeOps.builtinMax(left, right)
        default:
            guard let mapped = IRExecutor.operatorFor(op) else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText("E5-006_r53", ["a0": String(describing: op)]), location: IRExecutor.noLocation)
            }
            return try RuntimeOps.binaryValue(left, mapped, right)
        }
    }

    /// 一元运算：`cast` 与 `abs` 走各自的入口，其余交共享表。
    static func applyUnary(_ op: IRUnaryOp, _ value: Value, _ type: IRType) throws -> Value {
        if case .cast = op { return IRExecutor.castValue(value, to: type) }
        if case .abs = op { return try RuntimeOps.builtinAbs(value) }
        guard let mapped = IRExecutor.operatorFor(op) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r54", ["a0": String(describing: op)]), location: IRExecutor.noLocation)
        }
        return try RuntimeOps.unaryValue(mapped, value)
    }
}


extension Dispatch {
    /// 通道与条件变量内建的应答：构造、成员与 `select`。
    /// 错误值走任务族同一份 `errValue`（取消类带 `CancelError` 类型名，与 `isCancel` 判定同源）。
    private func chanBuiltin(name: String, args: [Value]) throws -> Value {
        func chanOf(_ value: Value) throws -> ChanValue {
            guard case .chan(let handle) = value else {
                throw RuntimeError.typeMismatch(
                    expected: "Chan<T>", got: .raw(RuntimeOps.describeValueKind(value)),
                    location: IRExecutor.noLocation)
            }
            return handle
        }
        func okResult(_ payload: Value?) -> Value {
            return .tagged(
                tag: 0, payloads: [payload ?? .tuple(labels: [], elements: [])], name: "ok")
        }
        func errResult(cancel: Bool, message: String) -> Value {
            let box: Value = .tagged(
                tag: cancel ? 1 : 0, payloads: [.string(message)],
                name: cancel ? "cancelled" : "normal")
            return .tagged(tag: 1, payloads: [box], name: "err")
        }
        guard let call = ChannelBuiltinName(rawValue: name) else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r34", ["a0": String(describing: name)]), location: IRExecutor.noLocation)
        }
        switch call {
        case .chan:
            if args.count == 1, case .int(let capacity) = args[0] {
                guard capacity > 0 else {
                    throw RuntimeError.invalidOperation(
                        reason: DiagnosticText("E5-006_r55", ["a0": String(describing: capacity)]),
                        location: IRExecutor.noLocation)
                }
                return .chan(ChanValue(capacity: capacity))
            }
            guard args.isEmpty else {
                throw RuntimeError.argumentCountMismatch(
                    name: "Chan", expected: 1, got: args.count, location: IRExecutor.noLocation)
            }
            return .chan(ChanValue(capacity: 0))
        case .condvar:
            return .condvar(CondvarValue())
        case .chanSend, .chanTrySend, .chanSendWithin:
            let chan = try chanOf(args[0])
            let value = args[1]
            let isTry = call == .chanTrySend
            var timeout: Int32 = -1
            if call == .chanSendWithin {
                guard args.count == 3, case .int(let ms) = args[2] else {
                    throw RuntimeError.invalidOperation(
                        reason: DiagnosticText.key("E5-006_r56"), location: IRExecutor.noLocation)
                }
                timeout = Int32(clamping: ms)
            }
            let status = chan.send(
                value, future: currentFuture, timeoutMs: isTry ? 0 : timeout,
                blocking: !isTry)
            if status == .sent { tables.retainShare(value) }
            if isTry { return .bool(status == .sent) }
            switch status {
            case .sent:
                return okResult(nil)
            case .closed:
                return errResult(cancel: false, message: "通道已关闭")
            case .cancelled:
                if currentFuture?.isCancelled != true {
                    return errResult(cancel: true, message: "等待发送超时: \(timeout)ms")
                }
                return errResult(cancel: true, message: "任务已取消")
            case .full:
                return errResult(cancel: true, message: "等待发送超时: \(timeout)ms")
            }
        case .chanRecv, .chanTryRecv, .chanRecvWithin:
            let chan = try chanOf(args[0])
            let isTry = call == .chanTryRecv
            var timeout: Int32 = -1
            if call == .chanRecvWithin {
                guard args.count == 2, case .int(let ms) = args[1] else {
                    throw RuntimeError.invalidOperation(
                        reason: DiagnosticText.key("E5-006_r57"), location: IRExecutor.noLocation)
                }
                timeout = Int32(clamping: ms)
            }
            let status = chan.recv(
                future: currentFuture, timeoutMs: isTry ? 0 : timeout, blocking: !isTry)
            switch status {
            case .received(let value):
                if isTry {
                    return .tagged(tag: 0, payloads: [value], name: "some")
                }
                return okResult(value)
            case .closed:
                if isTry { return .tagged(tag: 1, payloads: [], name: "none") }
                return errResult(cancel: false, message: "通道已关闭")
            case .empty:
                return .tagged(tag: 1, payloads: [], name: "none")
            case .cancelled:
                if isTry { return .tagged(tag: 1, payloads: [], name: "none") }
                if currentFuture?.isCancelled != true {
                    return errResult(cancel: true, message: "等待接收超时: \(timeout)ms")
                }
                return errResult(cancel: true, message: "任务已取消")
            }
        case .chanClose:
            try chanOf(args[0]).close()
            return .null
        case .chanIsClosed:
            return .bool(try chanOf(args[0]).isClosed)
        case .chanLen:
            return .int(try chanOf(args[0]).count)
        case .condvarWait, .condvarWaitWithin:
            guard args.count >= 2, case .condvar(let condvar) = args[0],
                case .mutex(let mutex) = args[1]
            else {
                throw RuntimeError.typeMismatch(
                    expected: "Condvar.wait(Mutex)", got: DiagnosticText.key("E5-003_t01"), location: IRExecutor.noLocation)
            }
            if call == .condvarWait {
                condvar.wait(mutex: mutex)
                return .null
            }
            guard args.count == 3, case .int(let ms) = args[2] else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r58"), location: IRExecutor.noLocation)
            }
            let clampedMs = Int32(clamping: ms)
            if clampedMs <= 0 { return .bool(false) }
            let timedOut = condvar.waitWithin(mutex: mutex, ms: clampedMs)
            return .bool(!timedOut)
        case .condvarNotify, .condvarNotifyAll:
            guard args.count == 1, case .condvar(let condvar) = args[0] else {
                throw RuntimeError.typeMismatch(
                    expected: "Condvar", got: DiagnosticText.key("E5-003_t01"), location: IRExecutor.noLocation)
            }
            if call == .condvarNotify {
                condvar.notify()
            } else {
                condvar.notifyAll()
            }
            return .null
        case .select:
            guard args.count == 2, case .int(let timeoutMs) = args[1] else {
                throw RuntimeError.invalidOperation(
                    reason: DiagnosticText.key("E5-006_r59"), location: IRExecutor.noLocation)
            }
            guard case .collection(let index) = args[0],
                let items = tables.items(of: .collection(index))
            else {
                throw RuntimeError.typeMismatch(
                    expected: "Array<Chan<T>>", got: .raw(RuntimeOps.describeValueKind(args[0])),
                    location: IRExecutor.noLocation)
            }
            var channels: [ChanValue] = []
            for item in items { channels.append(try chanOf(item)) }
            guard !channels.isEmpty else {
                // 空通道表不进入等待：与运行时 `pini_chan_select` 同答非取消 err。
                return errResult(cancel: false, message: "select 没有通道")
            }
            let outcome = ChanValue.select(
                channels, timeoutMs: Int32(clamping: timeoutMs), future: currentFuture)
            switch outcome {
            case .ready(let index, let value):
                let optional: Value
                if let value {
                    optional = .tagged(tag: 0, payloads: [value], name: "some")
                } else {
                    optional = .tagged(tag: 1, payloads: [], name: "none")
                }
                return okResult(.tuple(labels: [nil, nil], elements: [.int(index), optional]))
            case .cancelled:
                return errResult(cancel: true, message: "任务已取消")
            case .timeout:
                return errResult(cancel: true, message: "等待通道超时: \(timeoutMs)ms")
            }
        }
    }
}
