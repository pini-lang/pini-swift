import Foundation
import PiniIR
import PiniSyntax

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

    /// 值表：计数族的下标、份额与析构队列都在这里。每次起跑换一份。
    private var tables = ValueTables()

    /// 类型名到析构函数下标：语句边界排空时按它起帧。
    var deinitFunctions: [String: Int] = [:]
    /// 排队等执行的析构：语句边界投递，循环取指前起帧。
    private var pendingDeinit: [(function: Int, record: Value)] = []

    init(module: IRModule, program: [FunctionCode], outputSink: @escaping (String) -> Void) {
        self.module = module
        self.program = program
        self.outputSink = outputSink
    }

    /// 从指定函数起跑，跑到帧栈清空为止。
    func runCall(index: Int, args: [Value]) throws -> Value {
        slots.reset()
        frames.removeAll()
        tables = ValueTables()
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
                reason: "调用深度超过上限（\(FrameLimits.frames) 帧），疑似无限递归",
                location: IRExecutor.noLocation)
        }
        let code = program[function]
        if let gap = code.gapMessage {
            throw RuntimeError.invalidOperation(
                reason: "解释后端缺口：\(gap)", location: IRExecutor.noLocation)
        }
        // 槽表按预算封顶：帧数上限由同一个预算推出，两处不各拍一个数。
        guard slots.top + code.frameSize <= FrameLimits.slots else {
            throw RuntimeError.invalidOperation(
                reason: "槽表预算不足：本帧需 \(code.frameSize) 槽，余 \(FrameLimits.slots - slots.top) 槽",
                location: IRExecutor.noLocation)
        }
        let base = slots.pushFrame(size: code.frameSize)
        for (offset, argument) in args.enumerated() where offset < code.frameSize {
            slots.write(base + offset, argument)
        }
        frames.append(
            Frame(
                function: function, pc: 0, returnSlot: returnSlot, slotBase: base,
                captures: captures, lazyIndex: lazyIndex))
    }

    /// 返回：先按 `adopt` 定下交给调用方的那一份，再截槽，最后写回调用方。
    /// 顺序不能换：截槽之后被调帧的槽已不在逻辑长度内，而槽里的份额正是帧要归还的那份。
    /// `retain` / `copyStruct` 是「返回值借自帧内某槽」，那份在这里补；`take` 是新鲜值，直接交出。
    private func doReturn(value: Value, adopt: IRAdopt = .none) throws {
        guard let done = frames.popLast() else { return }
        let outgoing: Value
        switch adopt {
        case .retain: outgoing = tables.adopt(.retain, on: value)
        case .copyStruct: outgoing = tables.adopt(.copyStruct, on: value)
        case .take, .none: outgoing = value
        }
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
        if done.returnSlot >= 0 {
            slots.write(done.returnSlot, outgoing)
        }
    }

    // MARK: - 循环

    private func loop() throws {
        while !pendingDeinit.isEmpty || (!halted && !frames.isEmpty) {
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
            } catch let error as RuntimeError {
                // 位置在翻页之前取：语句内的指令都继承该语句的位置，越界与断言据此报行。
                guard let location = code.position(at: at) else { throw error }
                throw error.fillingLocation(location)
            }
        }
    }

    private func step(_ instruction: Instruction, frame: Frame) throws {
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
            let incoming = tables.adopt(adopt, on: slots.read(base + source))
            if releaseOld { tables.release(slots.read(base + slot)) }
            slots.write(base + slot, incoming)
        case .binary(let op, let slot, let lhs, let rhs):
            let left = slots.read(base + lhs)
            let right = slots.read(base + rhs)
            slots.write(base + slot, try Dispatch.applyBinary(op, left, right))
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
        case .print(let slot):
            outputSink(RuntimeOps.stringifyValue(slots.read(base + slot), tables: tables))
        case .printMulti(let argBase, let count):
            var parts: [String] = []
            parts.reserveCapacity(count)
            for offset in 0..<count {
                parts.append(
                    RuntimeOps.stringifyValue(slots.read(base + argBase + offset), tables: tables))
            }
            outputSink(parts.joined(separator: " "))
        case .assertCall(let condition, let message):
            if try !Dispatch.truth(of: slots.read(base + condition)) {
                let text = RuntimeOps.stringifyValue(slots.read(base + message), tables: tables)
                throw RuntimeError.assertionFailed(
                    message: text, location: IRExecutor.noLocation)
            }
        case .returnValue(let slot, let adopt):
            try doReturn(value: slot < 0 ? .null : slots.read(base + slot), adopt: adopt)
        case .stmtEnd:
            drainDeinitQueue()
        case .makeArray(let slot, let elementBase, let count):
            var items: [Value] = []
            items.reserveCapacity(count)
            for offset in 0..<count { items.append(slots.read(base + elementBase + offset)) }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindList, items: items))
        case .makeTuple(let slot, let labels, let elementBase, let count):
            var elements: [Value] = []
            elements.reserveCapacity(count)
            for offset in 0..<count { elements.append(slots.read(base + elementBase + offset)) }
            slots.write(base + slot, .tuple(labels: labels, elements: elements))
        case .subscriptGet(let slot, let container, let index):
            let element = try readElement(at: slots.read(base + index), of: slots.read(base + container))
            slots.write(base + slot, element)
        case .subscriptSet(let slot, let fromCell, let index, let value, let adopt):
            try writeElement(
                at: slots.read(base + index), intoSlot: base + slot, fromCell: fromCell,
                value: slots.read(base + value), adopt: adopt)
        case .length(let slot, let source):
            slots.write(base + slot, .int(try count(of: slots.read(base + source))))
        case .tupleItem(let slot, let source, let index):
            guard case .tuple(_, let elements) = slots.read(base + source),
                elements.indices.contains(index)
            else {
                throw RuntimeError.invalidOperation(
                    reason: "元组成员读：序号 \(index) 越界", location: IRExecutor.noLocation)
            }
            slots.write(base + slot, elements[index])
        case .makeDict(let slot, let elementBase, let count):
            var items: [Value] = []
            items.reserveCapacity(count * 2)
            for offset in 0..<(count * 2) { items.append(slots.read(base + elementBase + offset)) }
            slots.write(base + slot, tables.makeContainer(kind: ValueTables.kindDict, items: items))
        case .makeSet(let slot, let elementBase, let count):
            var items: [Value] = []
            for offset in 0..<count {
                let element = slots.read(base + elementBase + offset)
                if !items.contains(element) { items.append(element) }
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
                            reason: "闭包捕获：位次 \(ordinal) 不在本帧捕获表里",
                            location: IRExecutor.noLocation)
                    }
                    captured.append(frame.captures[ordinal])
                case .holder(let address):
                    // 本帧的局部量已装盒：共用槽里那只，创建点与闭包看见同一份。
                    guard case .cell(let cell) = slots.read(base + address) else {
                        throw RuntimeError.invalidOperation(
                            reason: "闭包捕获：槽里不是盒", location: IRExecutor.noLocation)
                    }
                    captured.append(cell)
                }
            }
            slots.write(base + slot, tables.makeClosure(function: function, cells: captured))
        case .boxCell(let slot, let value, let adopt):
            let cell = tables.makeCell(tables.adopt(adopt, on: slots.read(base + value)))
            slots.write(base + slot, .cell(cell))
        case .emptyCell(let slot):
            slots.write(base + slot, .cell(tables.makeCell(.null)))
        case .cellDeref(let slot, let holder):
            guard let value = cellHeld(in: base + holder) else {
                throw RuntimeError.invalidOperation(
                    reason: "读盒：槽里不是盒", location: IRExecutor.noLocation)
            }
            slots.write(base + slot, value)
        case .cellWrite(let holder, let value, let adopt, let releaseOld):
            guard case .cell(let cell) = slots.read(base + holder) else {
                throw RuntimeError.invalidOperation(
                    reason: "写盒：槽里不是盒", location: IRExecutor.noLocation)
            }
            if releaseOld, let old = tables.cellValue(cell) { tables.release(old) }
            tables.setCellValue(cell, tables.adopt(adopt, on: slots.read(base + value)))
        case .releaseSlot(let slot):
            tables.release(slots.read(base + slot))
            slots.write(base + slot, .null)
        case .cellGet(let slot, let ordinal):
            guard ordinal < frame.captures.count, let value = tables.cellValue(frame.captures[ordinal])
            else {
                throw RuntimeError.invalidOperation(
                    reason: "捕获盒读：位次 \(ordinal) 不在本帧捕获表里",
                    location: IRExecutor.noLocation)
            }
            slots.write(base + slot, value)
        case .cellSet(let ordinal, let value, let adopt, let releaseOld):
            guard ordinal < frame.captures.count else {
                throw RuntimeError.invalidOperation(
                    reason: "捕获盒写：位次 \(ordinal) 不在本帧捕获表里",
                    location: IRExecutor.noLocation)
            }
            let cell = frame.captures[ordinal]
            if releaseOld, let old = tables.cellValue(cell) { tables.release(old) }
            tables.setCellValue(cell, tables.adopt(adopt, on: slots.read(base + value)))
        case .callClosure(let callee, let slot, let argumentBase, let count):
            guard case .closure(let index) = slots.read(base + callee),
                let function = tables.closureFunction(index)
            else {
                throw RuntimeError.invalidOperation(
                    reason: "间接调用：被调值不是闭包", location: IRExecutor.noLocation)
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
                    reason: "惰性引用：初始化器不是闭包", location: IRExecutor.noLocation)
            }
            slots.write(base + slot, tables.makeLazy(initializer: index))
        case .lazyValue(let slot, let source):
            guard case .lazyRef(let index) = slots.read(base + source) else {
                throw RuntimeError.invalidOperation(
                    reason: "惰性引用读：值不是惰性引用", location: IRExecutor.noLocation)
            }
            if let cached = tables.lazyCached(index) {
                slots.write(base + slot, tables.adopt(.retain, on: cached))
                break
            }
            guard let closure = tables.lazyInitializer(index),
                let function = tables.closureFunction(closure)
            else {
                throw RuntimeError.invalidOperation(
                    reason: "惰性引用读：初始化闭包缺失", location: IRExecutor.noLocation)
            }
            try pushFrame(
                function: function, args: [], returnSlot: base + slot,
                captures: tables.closureCells(closure), lazyIndex: index)
        case .makeWeak(let slot, let target):
            slots.write(base + slot, tables.makeWeak(target: slots.read(base + target)))
        case .weakValue(let slot, let source):
            guard case .weakRef(let index) = slots.read(base + source) else {
                throw RuntimeError.invalidOperation(
                    reason: "弱引用读：值不是弱引用", location: IRExecutor.noLocation)
            }
            if let target = tables.weakTarget(index) {
                slots.write(
                    base + slot, .tagged(tag: 0, payloads: [.record(target)], name: "some"))
            } else {
                slots.write(base + slot, .tagged(tag: 1, payloads: [], name: "none"))
            }
        case .builtinCall(let slot, let name, let argumentBase, let count):
            guard let builtin = RuntimeOps.namedBuiltins[name] else {
                throw RuntimeError.invalidOperation(
                    reason: "内建未登记：\(name)", location: IRExecutor.noLocation)
            }
            var arguments: [Value] = []
            arguments.reserveCapacity(count)
            for offset in 0..<count { arguments.append(slots.read(base + argumentBase + offset)) }
            slots.write(base + slot, try builtin(arguments))
        case .makeRecord(
            let slot, let typeName, let isObject, let fieldNames, let valueBase, let count,
            let hasDeinit
        ):
            var fields: [String: Value] = [:]
            for (index, name) in fieldNames.prefix(count).enumerated() {
                fields[name] = slots.read(base + valueBase + index)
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
                    reason: "字段读：\(name) 不在记录里", location: IRExecutor.noLocation)
            }
            slots.write(base + slot, value)
        case .fieldWrite(let slot, let fromCell, let name, let value, let adopt, let releaseOld):
            let record = fromCell ? (cellHeld(in: base + slot) ?? .null) : slots.read(base + slot)
            guard case .record = record else {
                throw RuntimeError.invalidOperation(
                    reason: "字段写：接收者不是记录", location: IRExecutor.noLocation)
            }
            if releaseOld, let old = tables.fields(of: record)?[name] {
                tables.release(old)
            }
            let incoming = tables.adopt(adopt, on: slots.read(base + value))
            tables.setField(name, to: incoming, of: record)
        case .makeOptional(let slot, let payload, let isSome):
            if isSome {
                slots.write(base + slot, .tagged(tag: 0, payloads: [slots.read(base + payload)], name: "some"))
            } else {
                slots.write(base + slot, .tagged(tag: 1, payloads: [], name: "none"))
            }
        case .makeEnum(let slot, let caseName, let tag, let elementBase, let count):
            var payloads: [Value] = []
            payloads.reserveCapacity(count)
            for offset in 0..<count { payloads.append(slots.read(base + elementBase + offset)) }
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
                    reason: "标签读：值不是带标签值", location: IRExecutor.noLocation)
            }
        case .payloadOf(let slot, let source, let index):
            let payloads: [Value]
            switch slots.read(base + source) {
            case .tagged(_, let list, _): payloads = list
            case .enumValue(_, _, let list): payloads = list
            default:
                throw RuntimeError.invalidOperation(
                    reason: "载荷读：值不是带标签值", location: IRExecutor.noLocation)
            }
            guard payloads.indices.contains(index) else {
                throw RuntimeError.invalidOperation(
                    reason: "载荷读：序号 \(index) 越界", location: IRExecutor.noLocation)
            }
            slots.write(base + slot, payloads[index])
        case .forInStep(let iter, let cursor, let patterns, let kind, let done):
            let value = slots.read(base + iter)
            let items = tables.items(of: value) ?? []
            let total = kind == .dict ? items.count / 2 : items.count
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
            throw RuntimeError.invalidOperation(
                reason: message, location: IRExecutor.noLocation)
        case .gap(let message):
            throw RuntimeError.invalidOperation(
                reason: "解释后端缺口：\(message)", location: IRExecutor.noLocation)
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
                        reason: "字典缺键：\(index)", location: IRExecutor.noLocation)
                }
                return entry
            }
            guard case .int(let raw) = index, raw >= 0, raw < items.count else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
            return items[raw]
        }
        if case .string(let text) = container {
            guard case .int(let raw) = index else {
                throw RuntimeError.invalidOperation(
                    reason: "下标必须是整数", location: IRExecutor.noLocation)
            }
            let total = GraphemeCursor.count(of: text)
            guard raw >= 0, raw < total else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
            return .char(String(GraphemeCursor.character(in: text, at: raw)))
        }
        throw RuntimeError.invalidOperation(
            reason: "下标读的接收者必须是数组、字典、集合或字符串",
            location: IRExecutor.noLocation)
    }

    /// 下标写：共享的容器先分裂再改，槽改指新盒；旧元素归还，新元素按 `adopt` 接份额。
    private func writeElement(
        at index: Value, intoSlot address: Int, fromCell: Bool, value: Value, adopt: IRAdopt
    ) throws {
        var container = fromCell ? (cellHeld(in: address) ?? .null) : slots.read(address)
        guard case .collection(let box) = container, let current = tables.items(of: container) else {
            throw RuntimeError.invalidOperation(
                reason: "下标写的接收者必须是数组", location: IRExecutor.noLocation)
        }
        if tables.containerKind(box) != ValueTables.kindDict {
            guard case .int(let raw) = index, raw >= 0, raw < current.count else {
                throw RuntimeError.indexOutOfRange(location: IRExecutor.noLocation)
            }
        }
        var items = current
        if tables.strongCount(container) > 1 {
            let forked = tables.makeContainer(kind: tables.containerKind(box), items: [])
            for item in items { _ = tables.adopt(.retain, on: item) }
            tables.replaceItems(of: forked, with: items)
            tables.release(container)
            if fromCell {
                storeIntoCell(forked, at: address)
            } else {
                slots.write(address, forked)
            }
            container = forked
        }
        if case .collection(let box) = container, tables.containerKind(box) == ValueTables.kindDict {
            if let at = Dispatch.pairIndex(in: items, key: index) {
                tables.release(items[at + 1])
                items[at + 1] = tables.adopt(adopt, on: value)
            } else {
                items.append(tables.adopt(.take, on: index))
                items.append(tables.adopt(adopt, on: value))
            }
        } else {
            guard case .int(let raw) = index else {
                throw RuntimeError.invalidOperation(
                    reason: "下标必须是整数", location: IRExecutor.noLocation)
            }
            tables.release(items[raw])
            items[raw] = tables.adopt(adopt, on: value)
        }
        tables.replaceItems(of: container, with: items)
    }

    /// 宽容读：负下标先折尾（不夹界），折后仍在界外或空容器答 `none`，命中把元素接进载荷。
    private func lenientElement(at index: Value, of container: Value) throws -> Value {
        guard case .int(let raw) = index else {
            throw RuntimeError.invalidOperation(
                reason: "下标必须是整数", location: IRExecutor.noLocation)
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
            reason: "宽容读的接收者必须是数组或字符串", location: IRExecutor.noLocation)
    }

    private func count(of value: Value) throws -> Int {
        switch value {
        case .collection(let box):
            let total = tables.items(of: .collection(box))?.count ?? 0
            return tables.containerKind(box) == ValueTables.kindDict ? total / 2 : total
        case .tuple(_, let elements): return elements.count
        case .string(let text): return GraphemeCursor.count(of: text)
        default:
            throw RuntimeError.invalidOperation(
                reason: "len 不支持的类型：\(value)", location: IRExecutor.noLocation)
        }
    }

    // MARK: - 运算符

    /// 条件位：语言要求 `Bool`；其余形态是降载缺陷，报缺口而不是按真值折算。
    static func truth(of value: Value) throws -> Bool {
        if case .bool(let flag) = value { return flag }
        throw RuntimeError.invalidOperation(
            reason: "条件位不是 Bool：\(value)", location: IRExecutor.noLocation)
    }

    /// 二元运算：`min`/`max` 在 IR 里是运算符、在解释通道上是内建调用，故单独接。
    static func applyBinary(_ op: IRBinaryOp, _ left: Value, _ right: Value) throws -> Value {
        switch op {
        case .minOf: return try RuntimeOps.builtinMin(left, right)
        case .maxOf: return try RuntimeOps.builtinMax(left, right)
        default:
            guard let mapped = IRExecutor.operatorFor(op) else {
                throw RuntimeError.invalidOperation(
                    reason: "二元运算符无解释器对应：\(op)", location: IRExecutor.noLocation)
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
                reason: "一元运算符无解释器对应：\(op)", location: IRExecutor.noLocation)
        }
        return try RuntimeOps.unaryValue(mapped, value)
    }
}
