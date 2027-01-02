import Foundation
import PiniSyntax

/// 异步成形道次：把 `isAsync` 的函数体改写为可恢复体（帧槽表、续跑表、块与跳转、挂起点）。
/// 按需展开：只把跨挂起点（或含 return/break/continue）的语句链展开为块；其余结构化语句原样保留。
public enum AsyncStateMachine {

    /// 已成形判据：体首条是块标号 0；再调一次成形不再改写。
    static func isFormed(_ function: IRFunction) -> Bool {
        if case .markBlock(let id)? = function.body.statements.first { return id == 0 }
        return false
    }

    public static func form(module: IRModule) -> IRModule {
        let formedFunctions = module.functions.map { function -> IRFunction in
            guard function.isAsync, !Self.isFormed(function) else { return function }
            return Former(module: module, function: function).form()
        }
        let formedTypes = module.types.map { decl -> IRTypeDecl in
            guard decl.methods.contains(where: { $0.isAsync }) else { return decl }
            return IRTypeDecl(
                name: decl.name, isObject: decl.isObject, fields: decl.fields,
                methods: decl.methods.map { method -> IRFunction in
                    guard method.isAsync, !Self.isFormed(method) else { return method }
                    return Former(module: module, function: method).form()
                })
        }
        let formedSurface = IRModuleSurface(
            types: formedTypes, enums: module.enums, foreigns: module.foreigns,
            export: module.export, layout: module.layout)
        let formedSegments = formedFunctions.map { IRFunctionSegment(function: $0) }
        return IRModule.assemble(
            surface: formedSurface, segments: formedSegments,
            givenReferences: module.givenReferences, callReferences: module.callReferences)
    }
}

private final class Former {

    struct Scope {
        var names: [String: String] = [:]
    }

    enum CleanupAction {
        case release(String, IRType)
        case deferBody(IRBlock, [String: String], SourceLocation)
    }

    struct ControlFrame {
        let breakTarget: Int
        let headerTarget: Int
        let continueTarget: Int
        let entryCleanupDepth: Int
        let continueCleanupDepth: Int
        let isLoop: Bool
    }

    let module: IRModule
    let function: IRFunction
    let fallbackLocation: SourceLocation

    var frameSlots: [IRFrameSlot] = []
    var slotByName: [String: Int] = [:]
    var resumeEntries: [IRResumeEntry] = []
    var nextSite = 0
    var nextBlock = 0
    var nextTemp = 0
    var flat: [IRStmt] = []
    var positions: [SourceLocation] = []
    var scopes: [Scope] = []
    var cleanups: [[CleanupAction]] = []
    var control: [ControlFrame] = []
    var terminated = false
    var freshEscapes: Set<String> = []

    init(module: IRModule, function: IRFunction) {
        self.module = module
        self.function = function
        self.fallbackLocation = SourceLocation(
            line: 0, column: 0, fileName: function.sourceFile)
    }

    // MARK: 入口

    func form() -> IRFunction {
        scopes = [Scope()]
        cleanups = [[]]
        // 形参先入帧槽表：槽号按形参声明序自 1 起。
        for parameter in function.params {
            let name = declareLocal(parameter.name, type: parameter.type)
            scopes[0].names[parameter.name] = name
        }
        let entry = reserveBlock()
        beginBlock(entry)
        translateFlatStatements(function.body.statements, positions: function.body.positions)
        if !terminated {
            emit(.panicStmt(message: "async body fell through"), at: fallbackLocation)
        }
        let body = IRBlock(flat, positions: positions)
        return IRFunction(
            name: function.name, params: function.params, returnType: function.returnType,
            body: body, isAsync: function.isAsync, isTest: function.isTest,
            sourceFile: function.sourceFile, givenReferenceNames: function.givenReferenceNames,
            calledFunctionNames: function.calledFunctionNames, displayName: function.displayName,
            frameSlots: frameSlots, resumeEntries: resumeEntries)
    }

    // MARK: 帧槽与作用域

    @discardableResult
    func declareLocal(_ source: String, type: IRType) -> String {
        var name = source
        if slotByName[name] != nil {
            var suffix = 2
            while slotByName["\(source)#\(suffix)"] != nil { suffix += 1 }
            name = "\(source)#\(suffix)"
        }
        let slot = frameSlots.count + 1
        frameSlots.append(IRFrameSlot(slot: slot, name: name, type: type))
        slotByName[name] = slot
        return name
    }

    func resolve(_ source: String) -> String {
        for scope in scopes.reversed() {
            if let mapped = scope.names[source] { return mapped }
        }
        return source
    }

    func lookupType(_ source: String) -> IRType? {
        for frame in scopes.reversed() {
            if let mapped = frame.names[source], let slot = slotByName[mapped],
                slot <= frameSlots.count
            {
                return frameSlots[slot - 1].type
            }
        }
        return nil
    }

    func declareInCurrentScope(_ source: String, type: IRType) -> String {
        let name = declareLocal(source, type: type)
        scopes[scopes.count - 1].names[source] = name
        return name
    }

    func pushScope(names: [String: String]? = nil) {
        scopes.append(Scope(names: names ?? [:]))
        cleanups.append([])
    }

    func popScope() {
        scopes.removeLast()
        cleanups.removeLast()
    }

    func registerCleanup(_ action: CleanupAction) {
        cleanups[cleanups.count - 1].append(action)
    }

    // MARK: 发射

    func emit(_ statement: IRStmt, at location: SourceLocation) {
        flat.append(statement)
        positions.append(location)
        switch statement {
        case .returnStmt, .panicStmt, .jumpBlock, .branchBlock:
            terminated = true
        default:
            break
        }
    }

    func reserveBlock() -> Int {
        let id = nextBlock
        nextBlock += 1
        return id
    }

    func beginBlock(_ id: Int) {
        flat.append(.markBlock(id: id))
        positions.append(fallbackLocation)
        terminated = false
    }

    func jump(_ id: Int, at location: SourceLocation) {
        if !terminated { emit(.jumpBlock(id: id), at: location) }
    }

    func emitCleanup(downTo depth: Int, at location: SourceLocation) {
        guard depth < cleanups.count else { return }
        var index = cleanups.count - 1
        while index >= depth {
            emitCleanupActions(cleanups[index], at: location)
            index -= 1
        }
    }

    func emitCleanupActions(_ actions: [CleanupAction], at location: SourceLocation) {
        for action in actions.reversed() {
            switch action {
            case .release(let name, let type):
                emit(.releaseVar(name: name, type: type), at: location)
            case .deferBody(let body, let names, let loc):
                pushScope(names: names)
                translateFlatStatements(body.statements, positions: body.positions, inDeferBody: true)
                emitCleanup(downTo: cleanups.count - 1, at: loc)
                popScope()
            }
        }
    }

    // MARK: 挂起与续跑骨架

    func formAwait(future: IRExpr, resultType: IRType, at location: SourceLocation) -> IRExpr {
        let (futureExpr, _) = normalizeExpr(renameExpr(future), at: location)
        let handleType = IRType.future(ok: resultType.resultOkType ?? .i32)
        let handle = declareLocal("__h", type: handleType)
        emit(
            .allocVar(name: handle, type: handleType, mutable: true, initializer: futureExpr, adopt: .none),
            at: location)
        let result = declareLocal("__r", type: resultType)
        emit(
            .allocVar(name: result, type: resultType, mutable: true, initializer: nil, adopt: .none),
            at: location)
        registerCleanup(.release(result, resultType))
        nextSite += 1
        let site = nextSite
        let contBlock = reserveBlock()
        let resumeBlock = reserveBlock()
        let leaveBlock = reserveBlock()
        resumeEntries.append(IRResumeEntry(site: site, block: resumeBlock))
        emit(
            .suspend(
                site: site, future: .load(name: handle, type: handleType),
                handleVar: handle, resultVar: result, resultType: resultType),
            at: location)
        emit(.jumpBlock(id: contBlock), at: location)
        beginBlock(resumeBlock)
        emit(
            .resumeBind(
                site: site, handleVar: handle, resultVar: result, resultType: resultType),
            at: location)
        emit(
            .branchBlock(condition: .taskCancelled, thenBlock: leaveBlock, elseBlock: contBlock),
            at: location)
        beginBlock(leaveBlock)
        emitCleanup(downTo: 0, at: location)
        emit(setupLeaveReturn(at: location), at: location)
        beginBlock(contBlock)
        return .load(name: result, type: resultType)
    }

    /// 取消离场块的收束：合成的 `err(CancelError)` 返回。
    func setupLeaveReturn(at location: SourceLocation) -> IRStmt {
        let errorType = IRType.enumeration(name: "ErrorValue")
        let payload = IRExpr.stringConst(value: "任务已取消")
        let errorValue = IRExpr.enumConstruct(
            enumName: "ErrorValue", caseName: "cancelled", tag: 1,
            payloads: [payload], payloadTypes: [.string], type: errorType)
        let returnType = function.returnType ?? IRType.result(ok: .i32, error: errorType)
        let value = IRExpr.resultConstruct(isOk: false, payload: errorValue, type: returnType)
        return .returnStmt(value: value, adopt: returnType.adoption(of: value))
    }

    // MARK: 展开判定

    func containsAwait(_ statement: IRStmt) -> Bool {
        switch statement {
        case .allocVar(_, _, _, let initializer, _):
            return initializer.map(containsAwait) ?? false
        case .storeVar(_, _, let value, _, _):
            return containsAwait(value)
        case .ifStmt(_, let condition, let thenBody, let elseBody):
            return containsAwait(condition) || containsAwait(thenBody)
                || (elseBody.map(containsAwait) ?? false)
        case .whileStmt(let condition, let body, let step):
            return containsAwait(condition) || containsAwait(body)
                || (step.map(containsAwait) ?? false)
        case .forInStmt(_, _, _, let iterable, let body, let step):
            return containsAwait(iterable) || containsAwait(body)
                || (step.map(containsAwait) ?? false)
        case .returnStmt(let value, _):
            return value.map(containsAwait) ?? false
        case .exprStmt(let expr):
            return containsAwait(expr)
        case .deferStmt(let body):
            return containsAwait(body)
        case .tryStmt(let operand, _, let handler, _, _):
            return containsAwait(operand) || containsAwait(handler)
        case .subscriptStore(let container, let index, let value, _, _):
            return containsAwait(container) || containsAwait(index) || containsAwait(value)
        case .breakStmt, .continueStmt, .panicStmt, .captureMarker:
            return false
        case .matchStmt(let scrutinee, let cases, _):
            return containsAwait(scrutinee) || cases.contains(where: { containsAwait($0.body) })
        case .fieldStore(let base, _, let value, _, _, _):
            return containsAwait(base) || containsAwait(value)
        case .detachStmt(let inner):
            return containsAwait(inner)
        case .releaseVar, .markBlock, .jumpBlock, .branchBlock, .suspend, .resumeBind:
            return false
        }
    }

    func containsAwait(_ block: IRBlock) -> Bool {
        block.statements.contains(where: containsAwait)
    }

    func containsAwait(_ expression: IRExpr) -> Bool {
        switch expression {
        case .intConst, .floatConst, .boolConst, .stringConst, .readLine, .taskCancelled,
            .functionValue, .cFunctionAddress, .foreignDataAddress, .addressOfVar, .givenInstance,
            .closureLiteral, .construct:
            return false
        case .load:
            return false
        case .unary(_, let operand, _):
            return containsAwait(operand)
        case .binary(_, let lhs, let rhs, _):
            return containsAwait(lhs) || containsAwait(rhs)
        case .shortCircuit(_, let lhs, let rhs, _):
            return containsAwait(lhs) || containsAwait(rhs)
        case .call(_, let args, _), .indirectCall(_, let args, _), .printMulti(let args),
            .arrayLiteral(let args, _), .setLiteral(let args, _), .interpString(let args):
            return args.contains(where: containsAwait)
        case .printCall(let arg), .constantEnumText(_, let arg), .resultConstruct(_, let arg, _),
            .lenCall(let arg), .enumTagGet(let arg), .pointerLoad(let arg, _), .lazyRefValue(let arg, _),
            .weakRefValue(let arg, _), .unownedRefValue(let arg, _), .isAsciiDigit(let arg),
            .stringCase(_, let arg), .stringTrimLeft(let arg), .stringTrimRight(let arg),
            .fileRead(let arg), .fileTryRead(let arg), .panicCall(let arg):
            return containsAwait(arg)
        case .optionalGet(let container, let index, _), .subscriptGet(let container, let index, _),
            .pointerStore(let container, let index, _), .fileWrite(let container, let index),
            .fileAppend(let container, let index), .fileTryWrite(let container, let index),
            .fileTryAppend(let container, let index), .stringContains(let container, let index),
            .stringIndexOf(let container, let index), .stringConcat(let container, let index),
            .arrayJoin(let container, let index):
            return containsAwait(container) || containsAwait(index)
        case .enumPayloadGet(let container, _, _, _), .fieldGet(let container, _, _),
            .tupleIndexGet(let container, _, _), .weakRefConstruct(let container, _),
            .unownedRefConstruct(let container, _), .lazyRefConstruct(let container, _):
            return containsAwait(container)
        case .optionalConstruct(_, let payload, _):
            return payload.map(containsAwait) ?? false
        case .sliceCall(let container, let start, let end, _),
            .stringSubstring(let container, let start, let end):
            return containsAwait(container) || containsAwait(start) || containsAwait(end)
        case .stringSplit(let receiver, let delim, _):
            return containsAwait(receiver) || containsAwait(delim)
        case .dictLiteral(let entries, _):
            return entries.contains { containsAwait($0.key) || containsAwait($0.value) }
        case .tupleConstruct(_, let elements, _), .enumConstruct(_, _, _, let elements, _, _):
            return elements.contains(where: containsAwait)
        case .assertCall(let condition, let message):
            return containsAwait(condition) || (message.map(containsAwait) ?? false)
        case .join(let future, _, let form):
            return form == .awaits || containsAwait(future)
        }
    }

    func needsFlatten(_ statement: IRStmt) -> Bool {
        if containsAwait(statement) { return true }
        switch statement {
        case .returnStmt, .breakStmt, .continueStmt:
            return true
        case .allocVar(_, _, _, let initializer, _):
            return initializer.map(needsFlatten) ?? false
        case .storeVar(_, _, let value, _, _):
            return needsFlatten(value)
        case .ifStmt(_, let condition, let thenBody, let elseBody):
            return needsFlatten(condition) || needsFlatten(thenBody)
                || (elseBody.map(needsFlatten) ?? false)
        case .whileStmt(let condition, let body, let step):
            return needsFlatten(condition) || needsFlatten(body)
                || (step.map(needsFlatten) ?? false)
        case .forInStmt(_, _, _, let iterable, let body, let step):
            return needsFlatten(iterable) || needsFlatten(body)
                || (step.map(needsFlatten) ?? false)
        case .exprStmt(let expr):
            return needsFlatten(expr)
        case .deferStmt(let body):
            return needsFlatten(body)
        case .tryStmt(let operand, _, let handler, _, _):
            return needsFlatten(operand) || needsFlatten(handler)
        case .subscriptStore(let container, let index, let value, _, _):
            return needsFlatten(container) || needsFlatten(index) || needsFlatten(value)
        case .panicStmt, .captureMarker, .releaseVar, .markBlock, .jumpBlock, .branchBlock,
            .suspend, .resumeBind:
            return false
        case .matchStmt(let scrutinee, let cases, _):
            return needsFlatten(scrutinee) || cases.contains(where: { needsFlatten($0.body) })
        case .fieldStore(let base, _, let value, _, _, _):
            return needsFlatten(base) || needsFlatten(value)
        case .detachStmt(let inner):
            return needsFlatten(inner)
        }
    }

    func needsFlatten(_ block: IRBlock) -> Bool {
        block.statements.contains(where: needsFlatten)
    }

    func needsFlatten(_ expression: IRExpr) -> Bool {
        switch expression {
        case .intConst, .floatConst, .boolConst, .stringConst, .readLine, .taskCancelled,
            .functionValue, .cFunctionAddress, .foreignDataAddress, .addressOfVar, .givenInstance,
            .closureLiteral, .construct, .load:
            return false
        case .unary(_, let operand, _):
            return needsFlatten(operand)
        case .binary(_, let lhs, let rhs, _), .shortCircuit(_, let lhs, let rhs, _):
            return needsFlatten(lhs) || needsFlatten(rhs)
        case .call(_, let args, _), .indirectCall(_, let args, _), .printMulti(let args),
            .arrayLiteral(let args, _), .setLiteral(let args, _), .interpString(let args):
            return args.contains(where: needsFlatten)
        case .printCall(let arg), .constantEnumText(_, let arg), .resultConstruct(_, let arg, _),
            .lenCall(let arg), .enumTagGet(let arg), .pointerLoad(let arg, _), .lazyRefValue(let arg, _),
            .weakRefValue(let arg, _), .unownedRefValue(let arg, _), .isAsciiDigit(let arg),
            .stringCase(_, let arg), .stringTrimLeft(let arg), .stringTrimRight(let arg),
            .fileRead(let arg), .fileTryRead(let arg), .panicCall(let arg),
            .lazyRefConstruct(let arg, _), .weakRefConstruct(let arg, _),
            .unownedRefConstruct(let arg, _):
            return needsFlatten(arg)
        case .optionalConstruct(_, let payload, _):
            return payload.map(needsFlatten) ?? false
        case .optionalGet(let container, let index, _), .subscriptGet(let container, let index, _),
            .pointerStore(let container, let index, _), .fileWrite(let container, let index),
            .fileAppend(let container, let index), .fileTryWrite(let container, let index),
            .fileTryAppend(let container, let index), .stringContains(let container, let index),
            .stringIndexOf(let container, let index), .stringConcat(let container, let index),
            .arrayJoin(let container, let index):
            return needsFlatten(container) || needsFlatten(index)
        case .enumPayloadGet(let container, _, _, _), .fieldGet(let container, _, _),
            .tupleIndexGet(let container, _, _):
            return needsFlatten(container)
        case .sliceCall(let container, let start, let end, _),
            .stringSubstring(let container, let start, let end):
            return needsFlatten(container) || needsFlatten(start) || needsFlatten(end)
        case .stringSplit(let receiver, let delim, _):
            return needsFlatten(receiver) || needsFlatten(delim)
        case .dictLiteral(let entries, _):
            return entries.contains { needsFlatten($0.key) || needsFlatten($0.value) }
        case .tupleConstruct(_, let elements, _), .enumConstruct(_, _, _, let elements, _, _):
            return elements.contains(where: needsFlatten)
        case .assertCall(let condition, let message):
            return needsFlatten(condition) || (message.map(needsFlatten) ?? false)
        case .join(let future, _, let form):
            return form == .awaits || needsFlatten(future)
        }
    }

    // MARK: 名称改写

    func renameExpr(_ expression: IRExpr) -> IRExpr {
        switch expression {
        case .intConst, .floatConst, .boolConst, .stringConst, .readLine, .taskCancelled,
            .functionValue, .cFunctionAddress, .foreignDataAddress, .givenInstance:
            return expression
        case .load(let name, let type):
            return .load(name: resolve(name), type: type)
        case .addressOfVar(let name, let type):
            return .addressOfVar(name: resolve(name), type: type)
        case .unary(let op, let operand, let type):
            return .unary(op: op, operand: renameExpr(operand), type: type)
        case .binary(let op, let lhs, let rhs, let type):
            return .binary(op: op, lhs: renameExpr(lhs), rhs: renameExpr(rhs), type: type)
        case .shortCircuit(let op, let lhs, let rhs, let type):
            return .shortCircuit(op: op, lhs: renameExpr(lhs), rhs: renameExpr(rhs), type: type)
        case .call(let name, let args, let ret):
            return .call(function: name, arguments: args.map(renameExpr), returnType: ret)
        case .printCall(let arg):
            return .printCall(argument: renameExpr(arg))
        case .constantEnumText(let name, let value):
            return .constantEnumText(enumName: name, value: renameExpr(value))
        case .resultConstruct(let isOk, let payload, let type):
            return .resultConstruct(isOk: isOk, payload: renameExpr(payload), type: type)
        case .arrayLiteral(let elements, let type):
            return .arrayLiteral(elements: elements.map(renameExpr), type: type)
        case .subscriptGet(let container, let index, let type):
            return .subscriptGet(
                container: renameExpr(container), index: renameExpr(index), type: type)
        case .lenCall(let arg):
            return .lenCall(argument: renameExpr(arg))
        case .optionalGet(let container, let index, let type):
            return .optionalGet(container: renameExpr(container), index: renameExpr(index), type: type)
        case .optionalConstruct(let isSome, let payload, let type):
            return .optionalConstruct(
                isSome: isSome, payload: payload.map(renameExpr), type: type)
        case .sliceCall(let container, let start, let end, let type):
            return .sliceCall(
                container: renameExpr(container), start: renameExpr(start), end: renameExpr(end),
                type: type)
        case .construct(let type):
            return .construct(type: type)
        case .enumConstruct(let enumName, let caseName, let tag, let payloads, let payloadTypes, let type):
            return .enumConstruct(
                enumName: enumName, caseName: caseName, tag: tag, payloads: payloads.map(renameExpr),
                payloadTypes: payloadTypes, type: type)
        case .enumTagGet(let value):
            return .enumTagGet(value: renameExpr(value))
        case .enumPayloadGet(let value, let caseName, let index, let type):
            return .enumPayloadGet(
                value: renameExpr(value), caseName: caseName, index: index, type: type)
        case .fieldGet(let base, let slot, let type):
            return .fieldGet(base: renameExpr(base), slot: slot, type: type)
        case .dictLiteral(let entries, let type):
            return .dictLiteral(
                entries: entries.map {
                    IRDictEntry(key: renameExpr($0.key), value: renameExpr($0.value))
                }, type: type)
        case .setLiteral(let elements, let type):
            return .setLiteral(elements: elements.map(renameExpr), type: type)
        case .tupleConstruct(let labels, let elements, let type):
            return .tupleConstruct(labels: labels, elements: elements.map(renameExpr), type: type)
        case .tupleIndexGet(let base, let index, let type):
            return .tupleIndexGet(base: renameExpr(base), index: index, type: type)
        case .closureLiteral(let id, let paramNames, let paramTypes, let returnType, let captures, let body, let type):
            let mappedCaptures = captures.map {
                IRCapture(name: resolve($0.name), type: $0.type)
            }
            return .closureLiteral(
                id: id, paramNames: paramNames, paramTypes: paramTypes, returnType: returnType,
                captures: mappedCaptures, body: body, type: type)
        case .indirectCall(let callee, let args, let ret):
            return .indirectCall(
                callee: renameExpr(callee), arguments: args.map(renameExpr), returnType: ret)
        case .pointerLoad(let pointer, let type):
            return .pointerLoad(pointer: renameExpr(pointer), type: type)
        case .pointerStore(let pointer, let value, let type):
            return .pointerStore(pointer: renameExpr(pointer), value: renameExpr(value), type: type)
        case .printMulti(let args):
            return .printMulti(arguments: args.map(renameExpr))
        case .assertCall(let condition, let message):
            return .assertCall(
                condition: renameExpr(condition), message: message.map(renameExpr))
        case .panicCall(let message):
            return .panicCall(message: renameExpr(message))
        case .fileWrite(let path, let content):
            return .fileWrite(path: renameExpr(path), content: renameExpr(content))
        case .fileAppend(let path, let content):
            return .fileAppend(path: renameExpr(path), content: renameExpr(content))
        case .fileRead(let path):
            return .fileRead(path: renameExpr(path))
        case .fileTryWrite(let path, let content):
            return .fileTryWrite(path: renameExpr(path), content: renameExpr(content))
        case .fileTryAppend(let path, let content):
            return .fileTryAppend(path: renameExpr(path), content: renameExpr(content))
        case .fileTryRead(let path):
            return .fileTryRead(path: renameExpr(path))
        case .isAsciiDigit(let arg):
            return .isAsciiDigit(argument: renameExpr(arg))
        case .stringCase(let isUpper, let receiver):
            return .stringCase(isUpper: isUpper, receiver: renameExpr(receiver))
        case .stringContains(let receiver, let needle):
            return .stringContains(receiver: renameExpr(receiver), needle: renameExpr(needle))
        case .stringSubstring(let receiver, let start, let length):
            return .stringSubstring(
                receiver: renameExpr(receiver), start: renameExpr(start), length: renameExpr(length))
        case .stringSplit(let receiver, let delim, let type):
            return .stringSplit(receiver: renameExpr(receiver), delim: renameExpr(delim), type: type)
        case .stringTrimLeft(let receiver):
            return .stringTrimLeft(receiver: renameExpr(receiver))
        case .stringTrimRight(let receiver):
            return .stringTrimRight(receiver: renameExpr(receiver))
        case .stringIndexOf(let receiver, let needle):
            return .stringIndexOf(receiver: renameExpr(receiver), needle: renameExpr(needle))
        case .arrayJoin(let receiver, let separator):
            return .arrayJoin(receiver: renameExpr(receiver), separator: renameExpr(separator))
        case .stringConcat(let lhs, let rhs):
            return .stringConcat(lhs: renameExpr(lhs), rhs: renameExpr(rhs))
        case .interpString(let parts):
            return .interpString(parts: parts.map(renameExpr))
        case .lazyRefConstruct(let closure, let type):
            return .lazyRefConstruct(closure: renameExpr(closure), type: type)
        case .lazyRefValue(let handle, let type):
            return .lazyRefValue(handle: renameExpr(handle), type: type)
        case .weakRefConstruct(let target, let type):
            return .weakRefConstruct(target: renameExpr(target), type: type)
        case .weakRefValue(let handle, let type):
            return .weakRefValue(handle: renameExpr(handle), type: type)
        case .unownedRefConstruct(let target, let type):
            return .unownedRefConstruct(target: renameExpr(target), type: type)
        case .unownedRefValue(let handle, let type):
            return .unownedRefValue(handle: renameExpr(handle), type: type)
        case .join(let future, let type, let form):
            return .join(future: renameExpr(future), type: type, form: form)
        }
    }

    // MARK: 表达式归一（A-normal 化）

    func isTrivial(_ expression: IRExpr) -> Bool {
        switch expression {
        case .intConst, .floatConst, .boolConst, .stringConst, .load, .functionValue,
            .cFunctionAddress, .addressOfVar, .givenInstance:
            return true
        default:
            return false
        }
    }

    func liftValue(_ expression: IRExpr, type: IRType, at location: SourceLocation) -> IRExpr {
        let name = declareLocal("__t", type: type)
        let adopt = type.adoption(of: expression)
        emit(
            .allocVar(name: name, type: type, mutable: true, initializer: expression, adopt: adopt),
            at: location)
        if type.holdsAShare { registerCleanup(.release(name, type)) }
        return .load(name: name, type: type)
    }

    /// 归一列表：先归一各自，再在「后面还有挂起」时把前面非平凡的已归一值落进临时量，保住求值序。
    func normalizeList(_ children: [IRExpr], at location: SourceLocation) -> ([IRExpr], Bool) {
        var out: [IRExpr] = []
        var liftedAny = false
        for index in children.indices {
            let laterHasAwait = children[(index + 1)...].contains(where: containsAwait)
            var (normalized, lifted) = normalizeExpr(renameExpr(children[index]), at: location)
            if lifted { liftedAny = true }
            if laterHasAwait && !lifted && !isTrivial(normalized) {
                if let type = normalized.staticType {
                    normalized = liftValue(normalized, type: type, at: location)
                    liftedAny = true
                }
            }
            out.append(normalized)
        }
        return (out, liftedAny)
    }

    func normalizeExpr(_ expression: IRExpr, at location: SourceLocation) -> (IRExpr, Bool) {
        if !containsAwait(expression) {
            return (renameExpr(expression), false)
        }
        switch expression {
        case .join(let future, let type, let form):
            if form == .awaits {
                return (formAwait(future: future, resultType: type, at: location), true)
            }
            let (normalized, _) = normalizeExpr(renameExpr(future), at: location)
            return (.join(future: normalized, type: type, form: form), true)
        case .shortCircuit(let op, let lhs, let rhs, let type):
            let (leftRaw, _) = normalizeExpr(renameExpr(lhs), at: location)
            let leftValue: IRExpr
            if leftRaw.staticType == .boolean && (isTrivial(leftRaw) || !containsAwait(lhs)) {
                leftValue = leftRaw
            } else {
                leftValue = liftValue(leftRaw, type: .boolean, at: location)
            }
            let shortBlock = reserveBlock()
            let rhsBlock = reserveBlock()
            let joinBlock = reserveBlock()
            let resultName = declareLocal("__sc", type: .boolean)
            emit(
                .branchBlock(
                    condition: leftValue,
                    thenBlock: op == .and ? rhsBlock : shortBlock,
                    elseBlock: op == .and ? shortBlock : rhsBlock),
                at: location)
            beginBlock(shortBlock)
            emit(
                .allocVar(
                    name: resultName, type: .boolean, mutable: true,
                    initializer: .boolConst(value: op != .and), adopt: .none),
                at: location)
            jump(joinBlock, at: location)
            beginBlock(rhsBlock)
            let (rightValue, _) = normalizeExpr(renameExpr(rhs), at: location)
            emit(
                .allocVar(
                    name: resultName, type: .boolean, mutable: true,
                    initializer: rightValue, adopt: .none),
                at: location)
            jump(joinBlock, at: location)
            beginBlock(joinBlock)
            return (.load(name: resultName, type: type), true)
        case .unary(let op, let operand, let type):
            let (items, lifted) = normalizeList([operand], at: location)
            return (.unary(op: op, operand: items[0], type: type), lifted)
        case .binary(let op, let lhs, let rhs, let type):
            let (items, lifted) = normalizeList([lhs, rhs], at: location)
            return (.binary(op: op, lhs: items[0], rhs: items[1], type: type), lifted)
        case .call(let name, let args, let ret):
            let (items, lifted) = normalizeList(args, at: location)
            return (.call(function: name, arguments: items, returnType: ret), lifted)
        case .indirectCall(let callee, let args, let ret):
            let (items, lifted) = normalizeList([callee] + args, at: location)
            return (.indirectCall(callee: items[0], arguments: Array(items.dropFirst()), returnType: ret), lifted)
        case .printCall(let arg):
            let (items, lifted) = normalizeList([arg], at: location)
            return (.printCall(argument: items[0]), lifted)
        case .constantEnumText(let name, let value):
            let (items, lifted) = normalizeList([value], at: location)
            return (.constantEnumText(enumName: name, value: items[0]), lifted)
        case .resultConstruct(let isOk, let payload, let type):
            let (items, lifted) = normalizeList([payload], at: location)
            return (.resultConstruct(isOk: isOk, payload: items[0], type: type), lifted)
        case .arrayLiteral(let elements, let type):
            let (items, lifted) = normalizeList(elements, at: location)
            return (.arrayLiteral(elements: items, type: type), lifted)
        case .subscriptGet(let container, let index, let type):
            let (items, lifted) = normalizeList([container, index], at: location)
            return (.subscriptGet(container: items[0], index: items[1], type: type), lifted)
        case .lenCall(let arg):
            let (items, lifted) = normalizeList([arg], at: location)
            return (.lenCall(argument: items[0]), lifted)
        case .optionalGet(let container, let index, let type):
            let (items, lifted) = normalizeList([container, index], at: location)
            return (.optionalGet(container: items[0], index: items[1], type: type), lifted)
        case .optionalConstruct(let isSome, let payload, let type):
            guard let payload else { return (.optionalConstruct(isSome: isSome, payload: nil, type: type), false) }
            let (items, lifted) = normalizeList([payload], at: location)
            return (.optionalConstruct(isSome: isSome, payload: items[0], type: type), lifted)
        case .sliceCall(let container, let start, let end, let type):
            let (items, lifted) = normalizeList([container, start, end], at: location)
            return (.sliceCall(container: items[0], start: items[1], end: items[2], type: type), lifted)
        case .enumConstruct(let enumName, let caseName, let tag, let payloads, let payloadTypes, let type):
            let (items, lifted) = normalizeList(payloads, at: location)
            return (.enumConstruct(
                enumName: enumName, caseName: caseName, tag: tag, payloads: items,
                payloadTypes: payloadTypes, type: type), lifted)
        case .enumTagGet(let value):
            let (items, lifted) = normalizeList([value], at: location)
            return (.enumTagGet(value: items[0]), lifted)
        case .enumPayloadGet(let value, let caseName, let index, let type):
            let (items, lifted) = normalizeList([value], at: location)
            return (.enumPayloadGet(value: items[0], caseName: caseName, index: index, type: type), lifted)
        case .fieldGet(let base, let slot, let type):
            let (items, lifted) = normalizeList([base], at: location)
            return (.fieldGet(base: items[0], slot: slot, type: type), lifted)
        case .dictLiteral(let entries, let type):
            var flatChildren: [IRExpr] = []
            for entry in entries { flatChildren.append(entry.key); flatChildren.append(entry.value) }
            let (items, lifted) = normalizeList(flatChildren, at: location)
            var rebuilt: [IRDictEntry] = []
            var cursor = 0
            while cursor + 1 < items.count {
                rebuilt.append(IRDictEntry(key: items[cursor], value: items[cursor + 1]))
                cursor += 2
            }
            return (.dictLiteral(entries: rebuilt, type: type), lifted)
        case .setLiteral(let elements, let type):
            let (items, lifted) = normalizeList(elements, at: location)
            return (.setLiteral(elements: items, type: type), lifted)
        case .tupleConstruct(let labels, let elements, let type):
            let (items, lifted) = normalizeList(elements, at: location)
            return (.tupleConstruct(labels: labels, elements: items, type: type), lifted)
        case .tupleIndexGet(let base, let index, let type):
            let (items, lifted) = normalizeList([base], at: location)
            return (.tupleIndexGet(base: items[0], index: index, type: type), lifted)
        case .pointerLoad(let pointer, let type):
            let (items, lifted) = normalizeList([pointer], at: location)
            return (.pointerLoad(pointer: items[0], type: type), lifted)
        case .pointerStore(let pointer, let value, let type):
            let (items, lifted) = normalizeList([pointer, value], at: location)
            return (.pointerStore(pointer: items[0], value: items[1], type: type), lifted)
        case .printMulti(let args):
            let (items, lifted) = normalizeList(args, at: location)
            return (.printMulti(arguments: items), lifted)
        case .assertCall(let condition, let message):
            let children = [condition] + (message.map { [$0] } ?? [])
            let (items, lifted) = normalizeList(children, at: location)
            return (.assertCall(condition: items[0], message: items.count > 1 ? items[1] : nil), lifted)
        case .panicCall(let message):
            let (items, lifted) = normalizeList([message], at: location)
            return (.panicCall(message: items[0]), lifted)
        case .fileWrite(let path, let content):
            let (items, lifted) = normalizeList([path, content], at: location)
            return (.fileWrite(path: items[0], content: items[1]), lifted)
        case .fileAppend(let path, let content):
            let (items, lifted) = normalizeList([path, content], at: location)
            return (.fileAppend(path: items[0], content: items[1]), lifted)
        case .fileRead(let path):
            let (items, lifted) = normalizeList([path], at: location)
            return (.fileRead(path: items[0]), lifted)
        case .fileTryWrite(let path, let content):
            let (items, lifted) = normalizeList([path, content], at: location)
            return (.fileTryWrite(path: items[0], content: items[1]), lifted)
        case .fileTryAppend(let path, let content):
            let (items, lifted) = normalizeList([path, content], at: location)
            return (.fileTryAppend(path: items[0], content: items[1]), lifted)
        case .fileTryRead(let path):
            let (items, lifted) = normalizeList([path], at: location)
            return (.fileTryRead(path: items[0]), lifted)
        case .isAsciiDigit(let arg):
            let (items, lifted) = normalizeList([arg], at: location)
            return (.isAsciiDigit(argument: items[0]), lifted)
        case .stringCase(let isUpper, let receiver):
            let (items, lifted) = normalizeList([receiver], at: location)
            return (.stringCase(isUpper: isUpper, receiver: items[0]), lifted)
        case .stringContains(let receiver, let needle):
            let (items, lifted) = normalizeList([receiver, needle], at: location)
            return (.stringContains(receiver: items[0], needle: items[1]), lifted)
        case .stringSubstring(let receiver, let start, let length):
            let (items, lifted) = normalizeList([receiver, start, length], at: location)
            return (.stringSubstring(receiver: items[0], start: items[1], length: items[2]), lifted)
        case .stringSplit(let receiver, let delim, let type):
            let (items, lifted) = normalizeList([receiver, delim], at: location)
            return (.stringSplit(receiver: items[0], delim: items[1], type: type), lifted)
        case .stringTrimLeft(let receiver):
            let (items, lifted) = normalizeList([receiver], at: location)
            return (.stringTrimLeft(receiver: items[0]), lifted)
        case .stringTrimRight(let receiver):
            let (items, lifted) = normalizeList([receiver], at: location)
            return (.stringTrimRight(receiver: items[0]), lifted)
        case .stringIndexOf(let receiver, let needle):
            let (items, lifted) = normalizeList([receiver, needle], at: location)
            return (.stringIndexOf(receiver: items[0], needle: items[1]), lifted)
        case .arrayJoin(let receiver, let separator):
            let (items, lifted) = normalizeList([receiver, separator], at: location)
            return (.arrayJoin(receiver: items[0], separator: items[1]), lifted)
        case .stringConcat(let lhs, let rhs):
            let (items, lifted) = normalizeList([lhs, rhs], at: location)
            return (.stringConcat(lhs: items[0], rhs: items[1]), lifted)
        case .interpString(let parts):
            let (items, lifted) = normalizeList(parts, at: location)
            return (.interpString(parts: items), lifted)
        case .lazyRefConstruct(let closure, let type):
            let (items, lifted) = normalizeList([closure], at: location)
            return (.lazyRefConstruct(closure: items[0], type: type), lifted)
        case .lazyRefValue(let handle, let type):
            let (items, lifted) = normalizeList([handle], at: location)
            return (.lazyRefValue(handle: items[0], type: type), lifted)
        case .weakRefConstruct(let target, let type):
            let (items, lifted) = normalizeList([target], at: location)
            return (.weakRefConstruct(target: items[0], type: type), lifted)
        case .weakRefValue(let handle, let type):
            let (items, lifted) = normalizeList([handle], at: location)
            return (.weakRefValue(handle: items[0], type: type), lifted)
        case .unownedRefConstruct(let target, let type):
            let (items, lifted) = normalizeList([target], at: location)
            return (.unownedRefConstruct(target: items[0], type: type), lifted)
        case .unownedRefValue(let handle, let type):
            let (items, lifted) = normalizeList([handle], at: location)
            return (.unownedRefValue(handle: items[0], type: type), lifted)
        default:
            return (renameExpr(expression), false)
        }
    }

    func adjustedAdopt(_ original: IRAdopt, lifted: Bool, type: IRType) -> IRAdopt {
        guard lifted else { return original }
        if original == .none { return .none }
        return type.holdsAShare ? .retain : original
    }

    // MARK: 语句翻译（展开区）

    func translateFlatStatements(
        _ statements: [IRStmt], positions sourcePositions: [SourceLocation],
        inDeferBody: Bool = false
    ) {
        for (index, statement) in statements.enumerated() {
            let location = index < sourcePositions.count ? sourcePositions[index] : fallbackLocation
            translateFlatStatement(statement, at: location, inDeferBody: inDeferBody)
        }
    }

    func translateFlatStatement(_ statement: IRStmt, at location: SourceLocation, inDeferBody: Bool) {
        if !needsFlatten(statement) {
            emit(untouched(statement), at: location)
            return
        }
        switch statement {
        case .allocVar(let sourceName, let type, let mutable, let initializer, let adopt):
            let name = declareInCurrentScope(sourceName, type: type)
            let value = initializer.map { normalizeExpr(renameExpr($0), at: location) }
            let adjusted: IRAdopt
            if let value {
                adjusted = adjustedAdopt(adopt, lifted: value.1, type: type)
                emit(
                    .allocVar(name: name, type: type, mutable: mutable, initializer: value.0, adopt: adjusted),
                    at: location)
            } else {
                emit(
                    .allocVar(name: name, type: type, mutable: mutable, initializer: nil, adopt: adopt),
                    at: location)
            }
            if type.holdsAShare && inDeferBody { registerCleanup(.release(name, type)) }
            if type.holdsAShare && !inDeferBody { registerCleanup(.release(name, type)) }

        case .storeVar(let sourceName, let type, let value, let adopt, let releaseOld):
            let name = resolve(sourceName)
            let normalized = normalizeExpr(renameExpr(value), at: location)
            emit(
                .storeVar(
                    name: name, type: type, value: normalized.0,
                    adopt: adjustedAdopt(adopt, lifted: normalized.1, type: type),
                    releaseOld: releaseOld),
                at: location)

        case .releaseVar(let sourceName, let type):
            let name = resolve(sourceName)
            emit(.releaseVar(name: name, type: type), at: location)
            removeCleanupRelease(name)

        case .exprStmt(let expression):
            let normalized = normalizeExpr(renameExpr(expression), at: location)
            emit(.exprStmt(normalized.0), at: location)

        case .fieldStore(let base, let slot, let value, let fieldType, let adopt, let releaseOld):
            let (items, lifted) = normalizeList([base, value], at: location)
            emit(
                .fieldStore(
                    base: items[0], slot: slot, value: items[1], fieldType: fieldType,
                    adopt: adjustedAdopt(adopt, lifted: lifted, type: fieldType),
                    releaseOld: releaseOld),
                at: location)

        case .subscriptStore(let container, let index, let value, let elementType, let adopt):
            let (items, lifted) = normalizeList([container, index, value], at: location)
            emit(
                .subscriptStore(
                    container: items[0], index: items[1], value: items[2],
                    elementType: elementType, adopt: adjustedAdopt(adopt, lifted: lifted, type: elementType)),
                at: location)

        case .detachStmt(let inner):
            let normalized = normalizeExpr(renameExpr(inner), at: location)
            emit(.detachStmt(inner: normalized.0), at: location)

        case .panicStmt(let message):
            emit(.panicStmt(message: message), at: location)

        case .captureMarker(let name):
            emit(.captureMarker(name: name), at: location)

        case .returnStmt(let value, let adopt):
            let returnType = function.returnType
            var securedName: String?
            var pureValue: IRExpr?
            if let value {
                let normalized = normalizeExpr(renameExpr(value), at: location)
                let type = normalized.0.staticType ?? returnType ?? .i32
                if adopt != .none, type.holdsAShare {
                    let name = declareLocal("__ret", type: type)
                    emit(
                        .allocVar(
                            name: name, type: type, mutable: true, initializer: normalized.0,
                            adopt: normalized.1 ? .retain : adopt),
                        at: location)
                    freshEscapes.insert(name)
                    securedName = name
                } else if normalized.1, adopt == .none, type.holdsAShare {
                    let name = declareLocal("__ret", type: type)
                    emit(
                        .allocVar(
                            name: name, type: type, mutable: true, initializer: normalized.0,
                            adopt: .retain),
                        at: location)
                    freshEscapes.insert(name)
                    securedName = name
                } else {
                    pureValue = normalized.0
                }
            }
            emitCleanup(downTo: 0, at: location)
            if let securedName {
                let type = lookupType(securedName) ?? returnType ?? .i32
                emit(
                    .returnStmt(value: .load(name: securedName, type: type), adopt: .take),
                    at: location)
            } else {
                emit(.returnStmt(value: pureValue, adopt: pureValue == nil ? adopt : .none), at: location)
            }

        case .ifStmt(let label, let condition, let thenBody, let elseBody):
            let (condRaw, _) = normalizeExpr(renameExpr(condition), at: location)
            let thenBlock = reserveBlock()
            let elseBlock = elseBody != nil ? reserveBlock() : nil
            let joinBlock = reserveBlock()
            if label != nil {
                control.append(
                    ControlFrame(
                        breakTarget: joinBlock, headerTarget: joinBlock, continueTarget: joinBlock,
                        entryCleanupDepth: cleanups.count, continueCleanupDepth: cleanups.count,
                        isLoop: false))
            }
            emit(
                .branchBlock(
                    condition: condRaw, thenBlock: thenBlock, elseBlock: elseBlock ?? joinBlock),
                at: location)
            beginBlock(thenBlock)
            pushScope()
            translateFlatStatements(thenBody.statements, positions: thenBody.positions)
            if !terminated {
                emitCleanup(downTo: cleanups.count - 1, at: location)
                jump(joinBlock, at: location)
            }
            popScope()
            if let elseBody, let elseBlock {
                beginBlock(elseBlock)
                pushScope()
                translateFlatStatements(elseBody.statements, positions: elseBody.positions)
                if !terminated {
                    emitCleanup(downTo: cleanups.count - 1, at: location)
                    jump(joinBlock, at: location)
                }
                popScope()
            }
            if label != nil { control.removeLast() }
            beginBlock(joinBlock)

        case .whileStmt(let condition, let body, let step):
            let condBlock = reserveBlock()
            let bodyBlock = reserveBlock()
            let stepBlock = step != nil ? reserveBlock() : nil
            let endBlock = reserveBlock()
            jump(condBlock, at: location)
            beginBlock(condBlock)
            pushScope()
            let (condRaw, _) = normalizeExpr(renameExpr(condition), at: location)
            emitCleanup(downTo: cleanups.count - 1, at: location)
            popScope()
            emit(.branchBlock(condition: condRaw, thenBlock: bodyBlock, elseBlock: endBlock), at: location)
            let continueTarget = stepBlock ?? condBlock
            control.append(
                ControlFrame(
                    breakTarget: endBlock, headerTarget: condBlock, continueTarget: continueTarget,
                    entryCleanupDepth: cleanups.count, continueCleanupDepth: cleanups.count,
                    isLoop: true))
            beginBlock(bodyBlock)
            pushScope()
            translateFlatStatements(body.statements, positions: body.positions)
            if !terminated {
                emitCleanup(downTo: cleanups.count - 1, at: location)
                jump(continueTarget, at: location)
            }
            popScope()
            if let step, let stepBlock {
                beginBlock(stepBlock)
                pushScope()
                translateFlatStatements(step.statements, positions: step.positions)
                if !terminated {
                    emitCleanup(downTo: cleanups.count - 1, at: location)
                    jump(condBlock, at: location)
                }
                popScope()
            }
            control.removeLast()
            beginBlock(endBlock)

        case .forInStmt(let pattern, let elementTypes, let kind, let iterable, let body, let step):
            emitForInFlat(
                pattern: pattern, elementTypes: elementTypes, kind: kind, iterable: iterable,
                body: body, step: step, at: location)

        case .matchStmt(let scrutinee, let cases, let scrutineeType):
            emitMatchFlat(
                scrutinee: scrutinee, cases: cases, scrutineeType: scrutineeType, at: location)

        case .tryStmt(let operand, let errorVar, let handler, let okTarget, let type):
            let (operandRaw, operandLifted) = normalizeExpr(renameExpr(operand), at: location)
            let subject = declareLocal("__try", type: type)
            let subjectAdopt = adjustedAdopt(type.adoption(of: operandRaw), lifted: operandLifted, type: type)
            emit(
                .allocVar(
                    name: subject, type: type, mutable: true, initializer: operandRaw,
                    adopt: subjectAdopt),
                at: location)
            if type.holdsAShare { registerCleanup(.release(subject, type)) }
            let okType = type.resultOkType ?? .i32
            let errType = type.resultErrorType ?? .i64
            let okBlock = reserveBlock()
            let errBlock = reserveBlock()
            let joinBlock = reserveBlock()
            let tagExpr = IRExpr.enumTagGet(value: .load(name: subject, type: type))
            let isOk = IRExpr.binary(
                op: .equal, lhs: tagExpr, rhs: .intConst(value: 0, type: .i32), type: .boolean)
            emit(.branchBlock(condition: isOk, thenBlock: okBlock, elseBlock: errBlock), at: location)
            beginBlock(okBlock)
            if let okTarget {
                let targetName = resolve(okTarget)
                let payload = IRExpr.enumPayloadGet(
                    value: .load(name: subject, type: type), caseName: "ok", index: 0, type: okType)
                emit(
                    .storeVar(
                        name: targetName, type: okType, value: payload,
                        adopt: okType.adoption(of: payload), releaseOld: true),
                    at: location)
            }
            jump(joinBlock, at: location)
            beginBlock(errBlock)
            pushScope()
            let boundError = declareInCurrentScope(errorVar, type: errType)
            let errPayload = IRExpr.enumPayloadGet(
                value: .load(name: subject, type: type), caseName: "err", index: 0, type: errType)
            emit(
                .allocVar(
                    name: boundError, type: errType, mutable: true, initializer: errPayload,
                    adopt: errType.adoption(of: errPayload)),
                at: location)
            if errType.holdsAShare { registerCleanup(.release(boundError, errType)) }
            translateFlatStatements(handler.statements, positions: handler.positions)
            if !terminated {
                emitCleanup(downTo: cleanups.count - 1, at: location)
                jump(joinBlock, at: location)
            }
            popScope()
            beginBlock(joinBlock)

        case .deferStmt(let body):
            if body.statements.contains(where: needsFlatten) {
                emit(.deferStmt(body: body), at: location)
            } else {
                var snapshot: [String: String] = [:]
                for scope in scopes { for (source, mapped) in scope.names { snapshot[source] = mapped } }
                registerCleanup(.deferBody(body, snapshot, location))
            }

        case .breakStmt(let depth):
            guard depth >= 1, depth <= control.count else {
                emit(.panicStmt(message: "break 目标丢失"), at: location)
                return
            }
            let frame = control[control.count - depth]
            emitCleanup(downTo: frame.entryCleanupDepth, at: location)
            jump(frame.breakTarget, at: location)

        case .continueStmt(let depth):
            guard depth >= 1, depth <= control.count else {
                emit(.panicStmt(message: "continue 目标丢失"), at: location)
                return
            }
            let frame = control[control.count - depth]
            guard frame.isLoop else {
                emit(.panicStmt(message: "continue 目标不是循环"), at: location)
                return
            }
            if depth == 1 {
                emitCleanup(downTo: frame.continueCleanupDepth, at: location)
                jump(frame.continueTarget, at: location)
            } else {
                emitCleanup(downTo: frame.entryCleanupDepth, at: location)
                jump(frame.headerTarget, at: location)
            }

        default:
            emit(untouched(statement), at: location)
        }
    }

    func removeCleanupRelease(_ name: String) {
        for scopeIndex in cleanups.indices.reversed() {
            if let at = cleanups[scopeIndex].lastIndex(where: {
                if case .release(let target, _) = $0 { return target == name }
                return false
            }) {
                cleanups[scopeIndex].remove(at: at)
                return
            }
        }
    }

    func emitForInFlat(
        pattern: [String], elementTypes: [IRType], kind: IRForIterableKind, iterable: IRExpr,
        body: IRBlock, step: IRBlock?, at location: SourceLocation
    ) {
        let (iterRaw, iterLifted) = normalizeExpr(renameExpr(iterable), at: location)
        let elementType = elementTypes[0]
        let sequenceType: IRType
        let sequenceExpr: IRExpr
        var tupleKind = false
        switch kind {
        case .array, .slice:
            sequenceType = iterRaw.staticType ?? .array(element: elementType)
            sequenceExpr = iterRaw
        case .set:
            sequenceType = .array(element: elementType)
            sequenceExpr = .call(
                function: "Set.toArray", arguments: [iterRaw], returnType: sequenceType)
        case .dict:
            let tupleType = IRType.tuple(labels: [nil, nil], fieldTypes: elementTypes)
            sequenceType = .array(element: tupleType)
            tupleKind = true
            sequenceExpr = .call(
                function: "Dictionary.toArray", arguments: [iterRaw], returnType: sequenceType)
        }
        let seq = declareLocal("__seq", type: sequenceType)
        emit(
            .allocVar(
                name: seq, type: sequenceType, mutable: true, initializer: sequenceExpr,
                adopt: adjustedAdopt(sequenceType.adoption(of: sequenceExpr), lifted: iterLifted, type: sequenceType)),
            at: location)
        if sequenceType.holdsAShare { registerCleanup(.release(seq, sequenceType)) }
        let indexName = declareLocal("__idx", type: .i32)
        emit(
            .allocVar(
                name: indexName, type: .i32, mutable: true,
                initializer: .intConst(value: 0, type: .i32), adopt: .none),
            at: location)
        let condBlock = reserveBlock()
        let bodyBlock = reserveBlock()
        let stepBlock = step != nil ? reserveBlock() : nil
        let incBlock = reserveBlock()
        let endBlock = reserveBlock()
        jump(condBlock, at: location)
        beginBlock(condBlock)
        let inBounds = IRExpr.binary(
            op: .lessThan, lhs: .load(name: indexName, type: .i32),
            rhs: .lenCall(argument: .load(name: seq, type: sequenceType)), type: .boolean)
        emit(.branchBlock(condition: inBounds, thenBlock: bodyBlock, elseBlock: endBlock), at: location)

        let entryCleanupDepth = cleanups.count
        let continueTarget = stepBlock ?? incBlock
        control.append(
            ControlFrame(
                breakTarget: endBlock, headerTarget: condBlock, continueTarget: continueTarget,
                entryCleanupDepth: entryCleanupDepth, continueCleanupDepth: entryCleanupDepth + 1,
                isLoop: true))
        beginBlock(bodyBlock)
        // 循环变量的绑定作用域跨 body 与 step；下一块入口增量处释放。
        pushScope()
        let patternScopeDepth = cleanups.count - 1
        let sequenceLoad = IRExpr.load(name: seq, type: sequenceType)
        let indexLoad = IRExpr.load(name: indexName, type: .i32)
        if tupleKind {
            let pairType = IRType.tuple(labels: [nil, nil], fieldTypes: elementTypes)
            let pair = IRExpr.subscriptGet(
                container: sequenceLoad, index: indexLoad, type: pairType)
            var bindings: [IRType] = []
            var kinds: [IRExpr] = []
            for (position, sourceName) in pattern.enumerated() {
                guard position < elementTypes.count else { continue }
                if sourceName == "_" { continue }
                let member = IRExpr.tupleIndexGet(
                    base: pair, index: position, type: elementTypes[position])
                let binding = declareInCurrentScope(sourceName, type: elementTypes[position])
                emit(
                    .allocVar(
                        name: binding, type: elementTypes[position], mutable: true,
                        initializer: member, adopt: elementTypes[position].adoption(of: member)),
                    at: location)
                if elementTypes[position].holdsAShare {
                    registerCleanup(.release(binding, elementTypes[position]))
                }
                bindings.append(elementTypes[position])
                kinds.append(member)
            }
            _ = bindings
            _ = kinds
        } else {
            let element = IRExpr.subscriptGet(
                container: sequenceLoad, index: indexLoad, type: elementType)
            if let sourceName = pattern.first, sourceName != "_" {
                let binding = declareInCurrentScope(sourceName, type: elementType)
                emit(
                    .allocVar(
                        name: binding, type: elementType, mutable: true,
                        initializer: element, adopt: elementType.adoption(of: element)),
                    at: location)
                if elementType.holdsAShare { registerCleanup(.release(binding, elementType)) }
            }
        }
        translateFlatStatements(body.statements, positions: body.positions)
        if !terminated {
            emitCleanup(downTo: patternScopeDepth + 1, at: location)
            jump(continueTarget, at: location)
        }
        if let step, let stepBlock {
            beginBlock(stepBlock)
            pushScope()
            translateFlatStatements(step.statements, positions: step.positions)
            if !terminated {
                emitCleanup(downTo: cleanups.count - 1, at: location)
                jump(incBlock, at: location)
            }
            popScope()
        }
        beginBlock(incBlock)
        emitCleanup(downTo: patternScopeDepth, at: location)
        let incremented = IRExpr.binary(
            op: .add, lhs: .load(name: indexName, type: .i32),
            rhs: .intConst(value: 1, type: .i32), type: .i32)
        emit(
            .storeVar(
                name: indexName, type: .i32, value: incremented, adopt: .none, releaseOld: false),
            at: location)
        jump(condBlock, at: location)
        popScope()
        control.removeLast()
        beginBlock(endBlock)
    }

    func emitMatchFlat(
        scrutinee: IRExpr, cases: [IRMatchCase], scrutineeType: IRType, at location: SourceLocation
    ) {
        let (subjectRaw, subjectLifted) = normalizeExpr(renameExpr(scrutinee), at: location)
        let subject = declareLocal("__match", type: scrutineeType)
        emit(
            .allocVar(
                name: subject, type: scrutineeType, mutable: true, initializer: subjectRaw,
                adopt: adjustedAdopt(
                    scrutineeType.adoption(of: subjectRaw), lifted: subjectLifted, type: scrutineeType)),
            at: location)
        if scrutineeType.holdsAShare { registerCleanup(.release(subject, scrutineeType)) }
        let joinBlock = reserveBlock()
        var caseBlocks: [Int] = []
        for _ in cases { caseBlocks.append(reserveBlock()) }
        let unmatchedBlock = reserveBlock()
        let isTagged: Bool
        switch scrutineeType {
        case .enumeration, .optional, .result: isTagged = true
        default: isTagged = false
        }
        let subjectLoad = IRExpr.load(name: subject, type: scrutineeType)
        let subjectTag: IRExpr? = isTagged ? .enumTagGet(value: subjectLoad) : nil

        var testIndex = 0
        var previousTestBlock: Int?
        while testIndex < cases.count {
            if let prev = previousTestBlock { beginBlock(prev) }
            let matchCase = cases[testIndex]
            let caseBlock = caseBlocks[testIndex]
            let nextTest = reserveBlock()
            if isTagged {
                if matchCase.caseName == "_" {
                    emit(.jumpBlock(id: caseBlock), at: location)
                } else {
                    let expectedTag = tagOf(caseName: matchCase.caseName, in: scrutineeType)
                    if let expectedTag, let subjectTag {
                        let condition = IRExpr.binary(
                            op: .equal, lhs: subjectTag,
                            rhs: .intConst(value: expectedTag, type: .i32), type: .boolean)
                        emit(
                            .branchBlock(condition: condition, thenBlock: caseBlock, elseBlock: nextTest),
                            at: location)
                        previousTestBlock = nextTest
                    } else {
                        emit(.jumpBlock(id: caseBlock), at: location)
                    }
                }
            } else if matchCase.caseName == "_" {
                emit(.jumpBlock(id: caseBlock), at: location)
            } else if let literal = matchCase.literal {
                let condition = literalCondition(literal, subject: subjectLoad, type: scrutineeType)
                emit(
                    .branchBlock(
                        condition: condition, thenBlock: caseBlock, elseBlock: nextTest),
                    at: location)
                previousTestBlock = nextTest
            } else {
                previousTestBlock = nextTest
                // 无字面量的未知臂：直接比较文本不可行，落到下一条测试。
            }
            testIndex += 1
        }
        if let prev = previousTestBlock { beginBlock(prev) }
        if isTagged {
            emit(.panicStmt(message: "match 未穷尽"), at: location)
        } else {
            emit(.jumpBlock(id: joinBlock), at: location)
        }
        _ = unmatchedBlock

        for (index, matchCase) in cases.enumerated() {
            beginBlock(caseBlocks[index])
            pushScope()
            if isTagged {
                let payloadTypes = payloadTypesOf(caseName: matchCase.caseName, in: scrutineeType)
                for (position, binding) in matchCase.bindings.enumerated() {
                    guard let binding, position < payloadTypes.count else { continue }
                    let type = payloadTypes[position]
                    let payload = IRExpr.enumPayloadGet(
                        value: .load(name: subject, type: scrutineeType),
                        caseName: matchCase.caseName, index: position, type: type)
                    let name = declareInCurrentScope(binding, type: type)
                    emit(
                        .allocVar(
                            name: name, type: type, mutable: true, initializer: payload,
                            adopt: type.adoption(of: payload)),
                        at: location)
                    if type.holdsAShare { registerCleanup(.release(name, type)) }
                }
            } else {
                for binding in matchCase.bindings {
                    guard let binding else { continue }
                    let name = declareInCurrentScope(binding, type: scrutineeType)
                    emit(
                        .allocVar(
                            name: name, type: scrutineeType, mutable: true,
                            initializer: .load(name: subject, type: scrutineeType),
                            adopt: scrutineeType.holdsAShare ? .retain : .none),
                        at: location)
                    if scrutineeType.holdsAShare { registerCleanup(.release(name, scrutineeType)) }
                }
            }
            translateFlatStatements(matchCase.body.statements, positions: matchCase.body.positions)
            if !terminated {
                emitCleanup(downTo: cleanups.count - 1, at: location)
                jump(joinBlock, at: location)
            }
            popScope()
        }
        beginBlock(joinBlock)
    }

    func tagOf(caseName: String, in type: IRType) -> Int? {
        switch type {
        case .optional:
            if caseName == "some" { return 0 }
            if caseName == "none" { return 1 }
            return nil
        case .result:
            if caseName == "ok" { return 0 }
            if caseName == "err" { return 1 }
            return nil
        case .enumeration(let name):
            guard let decl = module.enums.first(where: { $0.name == name }) else { return nil }
            return decl.cases.first(where: { $0.name == caseName })?.tag
        default:
            return nil
        }
    }

    func payloadTypesOf(caseName: String, in type: IRType) -> [IRType] {
        switch type {
        case .optional(let wrapped):
            return caseName == "some" ? [wrapped] : []
        case .result(let ok, let error):
            if caseName == "ok" { return [ok] }
            if caseName == "err" { return [error] }
            return []
        case .enumeration(let name):
            guard let decl = module.enums.first(where: { $0.name == name }) else { return [] }
            return decl.cases.first(where: { $0.name == caseName })?.payloadTypes ?? []
        default:
            return []
        }
    }

    func literalCondition(_ literal: IRMatchLiteral, subject: IRExpr, type: IRType) -> IRExpr {
        let rhs: IRExpr
        switch literal {
        case .int(let value):
            rhs = .intConst(value: value, type: type)
        case .float(let value):
            rhs = .floatConst(value: value)
        case .boolean(let value):
            rhs = .boolConst(value: value)
        case .string(let value):
            rhs = .stringConst(value: value)
        }
        return .binary(op: .equal, lhs: subject, rhs: rhs, type: .boolean)
    }

    // MARK: 未展开语句（无挂起、无 return/break/continue 的子树）

    func untouched(_ statement: IRStmt) -> IRStmt {
        switch statement {
        case .allocVar(let sourceName, let type, let mutable, let initializer, let adopt):
            let name = declareInCurrentScope(sourceName, type: type)
            return .allocVar(
                name: name, type: type, mutable: mutable,
                initializer: initializer.map(renameExpr), adopt: adopt)
        case .storeVar(let sourceName, let type, let value, let adopt, let releaseOld):
            return .storeVar(
                name: resolve(sourceName), type: type, value: renameExpr(value), adopt: adopt,
                releaseOld: releaseOld)
        case .exprStmt(let expr):
            return .exprStmt(renameExpr(expr))
        case .deferStmt(let body):
            return .deferStmt(body: untouchedBlock(body))
        case .ifStmt(let label, let condition, let thenBody, let elseBody):
            let renamedCondition = renameExpr(condition)
            pushScope()
            let thenOut = untouchedBlock(thenBody)
            popScope()
            var elseOut: IRBlock?
            if let elseBody {
                pushScope()
                elseOut = untouchedBlock(elseBody)
                popScope()
            }
            return .ifStmt(
                label: label, condition: renamedCondition, thenBody: thenOut, elseBody: elseOut)
        case .whileStmt(let condition, let body, let step):
            let renamedCondition = renameExpr(condition)
            pushScope()
            let bodyOut = untouchedBlock(body)
            let stepOut = step.map { untouchedBlock($0) }
            popScope()
            return .whileStmt(condition: renamedCondition, body: bodyOut, step: stepOut)
        case .forInStmt(let pattern, let elementTypes, let kind, let iterable, let body, let step):
            return untouchedForIn(
                pattern: pattern, elementTypes: elementTypes, kind: kind, iterable: iterable,
                body: body, step: step)
        case .matchStmt(let scrutinee, let cases, let scrutineeType):
            let renamedScrutinee = renameExpr(scrutinee)
            var renamedCases: [IRMatchCase] = []
            for matchCase in cases {
                pushScope()
                var newBindings: [String?] = []
                if case .enumeration = scrutineeType {
                    let payloadTypes = payloadTypesOf(caseName: matchCase.caseName, in: scrutineeType)
                    for (index, binding) in matchCase.bindings.enumerated() {
                        if let binding, index < payloadTypes.count {
                            newBindings.append(declareInCurrentScope(binding, type: payloadTypes[index]))
                        } else {
                            newBindings.append(binding)
                        }
                    }
                } else if case .optional(let wrapped) = scrutineeType {
                    if case .some(let binding)? = matchCase.bindings.first,
                        matchCase.caseName != "none"
                    {
                        newBindings.append(declareInCurrentScope(binding, type: wrapped))
                    } else {
                        newBindings.append(nil)
                    }
                } else if case .result = scrutineeType {
                    let payloadTypes = payloadTypesOf(caseName: matchCase.caseName, in: scrutineeType)
                    for (index, binding) in matchCase.bindings.enumerated() {
                        if let binding, index < payloadTypes.count {
                            newBindings.append(declareInCurrentScope(binding, type: payloadTypes[index]))
                        } else {
                            newBindings.append(binding)
                        }
                    }
                } else {
                    for binding in matchCase.bindings {
                        if let binding {
                            newBindings.append(declareInCurrentScope(binding, type: scrutineeType))
                        } else { newBindings.append(nil) }
                    }
                }
                let newBody = untouchedBlock(matchCase.body)
                popScope()
                renamedCases.append(
                    IRMatchCase(
                        caseName: matchCase.caseName, literal: matchCase.literal,
                        bindings: newBindings, body: newBody))
            }
            return .matchStmt(
                scrutinee: renamedScrutinee, cases: renamedCases, scrutineeType: scrutineeType)
        case .tryStmt(let operand, let errorVar, let handler, let okTarget, let type):
            let renamedOperand = renameExpr(operand)
            let errType = type.resultErrorType ?? .i64
            pushScope()
            let newError = declareInCurrentScope(errorVar, type: errType)
            let newHandler = untouchedBlock(handler)
            popScope()
            return .tryStmt(
                operand: renamedOperand, errorVar: newError, handler: newHandler,
                okTarget: okTarget.map { resolve($0) }, type: type)
        case .fieldStore(let base, let slot, let value, let fieldType, let adopt, let releaseOld):
            return .fieldStore(
                base: renameExpr(base), slot: slot, value: renameExpr(value), fieldType: fieldType,
                adopt: adopt, releaseOld: releaseOld)
        case .subscriptStore(let container, let index, let value, let elementType, let adopt):
            return .subscriptStore(
                container: renameExpr(container), index: renameExpr(index), value: renameExpr(value),
                elementType: elementType, adopt: adopt)
        case .detachStmt(let inner):
            return .detachStmt(inner: renameExpr(inner))
        case .panicStmt(let message):
            return .panicStmt(message: message)
        case .captureMarker(let name):
            return .captureMarker(name: name)
        case .releaseVar(let sourceName, let type):
            return .releaseVar(name: resolve(sourceName), type: type)
        case .returnStmt, .breakStmt, .continueStmt, .markBlock, .jumpBlock, .branchBlock,
            .suspend, .resumeBind:
            return statement
        }
    }

    func untouchedBlock(_ block: IRBlock) -> IRBlock {
        IRBlock(
            block.statements.map { untouched($0) }, positions: block.positions)
    }

    func untouchedForIn(
        pattern: [String], elementTypes: [IRType], kind: IRForIterableKind, iterable: IRExpr,
        body: IRBlock, step: IRBlock?
    ) -> IRStmt {
        let renamedIterable = renameExpr(iterable)
        pushScope()
        var newPattern: [String] = []
        for (index, name) in pattern.enumerated() {
            if name == "_" {
                newPattern.append("_")
            } else {
                let type = index < elementTypes.count ? elementTypes[index] : .i32
                newPattern.append(declareInCurrentScope(name, type: type))
            }
        }
        let bodyOut = untouchedBlock(body)
        let stepOut = step.map { untouchedBlock($0) }
        popScope()
        return .forInStmt(
            pattern: newPattern, elementTypes: elementTypes, kind: kind, iterable: renamedIterable,
            body: bodyOut, step: stepOut)
    }
}
