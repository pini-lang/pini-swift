import Foundation
import PiniIR
import PiniSyntax

/// 闭包捕获的来源：局部槽搬进新盒、捕获表里已有的盒、或本帧槽里那个盒。
enum CaptureSource {
    case slot(Int)
    case cell(Int)
    case holder(Int)
}

/// 一条指令：语句树翻译后的最小执行单位。
/// 每条对应 `ir` 的一个类别，或一条纯控制流；指令层不做任何变换 ——
/// 常量折叠、死代码消除都不在此层，真需要第二层时先改契约再动代码。
enum Instruction {
    case intConst(slot: Int, value: Int)
    case floatConst(slot: Int, value: Double)
    case boolConst(slot: Int, value: Bool)
    case stringConst(slot: Int, value: String)
    /// 空值常量：字段零值与无默认值的位置用它填。
    case nullConst(slot: Int)
    /// 槽到槽的搬运：读变量与写变量都落到这一条。
    /// 存储点带接收动作与旧值归还：`adopt` 决定新值怎么进来，`releaseOld` 决定覆盖前是否归还旧值。
    case move(slot: Int, source: Int, adopt: IRAdopt, releaseOld: Bool)
    case binary(op: IRBinaryOp, slot: Int, lhs: Int, rhs: Int)
    /// 无主引用比较：两份句柄按目标身份比，不读目标内容；`negate` 承接 `!=`。
    case handleIdentity(slot: Int, lhs: Int, rhs: Int, negate: Bool)
    case unary(op: IRUnaryOp, slot: Int, operand: Int, type: IRType)
    case jump(target: Int)
    /// 条件跳转是「假才跳」：成立支直落，不成立才跳到目标。
    case jumpIfFalse(slot: Int, target: Int)
    case jumpIfTrue(slot: Int, target: Int)
    /// 具名调用：实参连续落在 base..<base+count，结果写 slot；slot 为 -1 表示不接返回值。
    case call(function: Int, slot: Int, base: Int, count: Int)
    /// 外来调用：名字在 `[名称::foreign]` 声明面里，实参排布同具名调用。
    case foreignCall(slot: Int, name: String, base: Int, count: Int)
    /// 异步调用：急切派发，返回 Future 句柄；实参排布同具名调用。
    case spawn(function: Int, slot: Int, base: Int, count: Int)
    /// 等待任务落定：结果归一成 `Result` 写回槽，错误变成数据。
    case join(slot: Int, future: Int)
    /// 脱离父任务：只解除父子关系，不等结果、不取消。
    /// 脱离父任务：只解除父子关系，不等结果、不取消。
    case detach(slot: Int)
    /// 外部数据符号的地址：结果是 `*T`，不是值的快照。
    case foreignData(slot: Int, name: String, type: IRType)
    /// 顶层函数的 C 地址：结果是 `*T` 形态的裸地址，C 侧可直接调用。
    /// 桩按函数签名只绑一次，绑定在本次执行内不解 —— C 把地址留到后续调用里用也成立。
    case cFunctionAddress(slot: Int, function: Int, type: IRType)
    /// 默认实例取用：类型名与构造体下标；首次跑构造体，之后按名取副本。
    case given(slot: Int, function: Int, typeName: String)
    /// 写文件：路径与内容各一槽，整份截断写；失败即陷阱，无返回值。
    case fileWrite(path: Int, content: Int)
    /// 追加：与写分成两条，目标已存在时语义相反。
    case fileAppend(path: Int, content: Int)
    /// 整份读：结果写槽，读不到即陷阱。
    case fileRead(slot: Int, path: Int)
    /// 行读：从标准输入取一行写槽；保留行终止符，读到末尾给空串。
    case readLine(slot: Int)
    /// 可接住的读：成功落 `ok(内容)`，失败落 `err(错误值)`，两种结局都写槽。
    case fileTryRead(slot: Int, path: Int)
    /// 可接住的写：成功落 `ok(())`，失败落 `err`；截断与追加各一条，语义同陷阱版。
    case fileTryWrite(slot: Int, path: Int, content: Int)
    case fileTryAppend(slot: Int, path: Int, content: Int)
    /// 取址：指向本帧的变量槽，元素宽度取自槽里的当前值。
    case addressOf(slot: Int, address: Int)
    /// 经指针读：槽指针走槽，裸地址按元素类型解码。
    case pointerLoad(slot: Int, pointer: Int, type: IRType)
    /// 经指针写：与读对称，目标槽只落空值。
    case pointerStore(slot: Int, pointer: Int, value: Int, type: IRType)
    case print(slot: Int)
    /// 常量枚举值 → 用例名文本（未知值回落 `<unknown>`）。
    case constantEnumText(slot: Int, value: Int, enumName: String)
    case printMulti(base: Int, count: Int)
    case assertCall(condition: Int, message: Int)
    /// 无条件陷阱：消息槽即 panic 的正文；测试运行器逐用例捕获。
    case panicCall(message: Int)
    /// 数组字面量：元素连续落在 base..<base+count，结果写 slot。
    case makeArray(slot: Int, base: Int, count: Int, adopts: [IRAdopt])
    /// 元组构造：成员连续落在 base..<base+count，标签随构造带走。
    case makeTuple(slot: Int, labels: [String?], base: Int, count: Int, adopts: [IRAdopt])
    /// 下标读：容器与下标各一槽；数组与字符串共用一条，按值的形态分派。
    case subscriptGet(slot: Int, container: Int, index: Int)
    /// 下标写：容器所在变量槽、下标槽与值槽；共享时先分裂再写回该槽。
    case subscriptSet(slot: Int, fromCell: Bool, index: Int, value: Int, adopt: IRAdopt)
    /// 嵌套下标写：沿 `indices` 逐层下钻，内层更新后逐层换盒，最后写回变量槽。
    case pathSet(slot: Int, fromCell: Bool, indices: [Int], value: Int, adopt: IRAdopt)
    /// 长度：数组、字典、集合、元组与字符串（按字素计）。
    case length(slot: Int, source: Int)
    /// 元组成员读：序号来自降载。
    case tupleItem(slot: Int, source: Int, index: Int)
    /// 字典字面量：键值成对连续落在 base..<base+count*2。
    case makeDict(slot: Int, base: Int, count: Int, adopts: [IRAdopt])
    /// 集合字面量：元素连续落在 base..<base+count，构造时按值去重。
    case makeSet(slot: Int, base: Int, count: Int, adopts: [IRAdopt])
    /// 遍历一步：越界跳 done，否则把元素（字典为键值两支）搬到 pattern 槽。
    case forInStep(iter: Int, cursor: Int, patterns: [Int], kind: IRForIterableKind, done: Int)
    /// 可选构造：`some` 带载荷，`none` 不带；标签零为一、一为零，与结果同规。
    case makeOptional(slot: Int, payload: Int, isSome: Bool)
    /// 结果构造：标签零为 `ok`、一为 `err`，用例名只服务展示。
    case makeTagged(slot: Int, payload: Int, tag: Int, name: String?, adopt: IRAdopt)
    /// 枚举用例构造：载荷连续落在 base..<base+count，标签取自声明序。
    case makeEnum(slot: Int, caseName: String, tag: Int, elementBase: Int, count: Int, adopts: [IRAdopt])
    /// 闭包构造：函数下标与捕获来源，来源按闭包的捕获序排。
    case makeClosure(slot: Int, function: Int, captures: [CaptureSource])
    /// 声明被捕获的局部量：槽里放一只新盒，值按 `adopt` 进盒。
    case boxCell(slot: Int, value: Int, adopt: IRAdopt)
    /// 就地装盒：槽里那个借来的值先按 `adopt` 接一份，再换成持它的盒。
    case boxSlot(slot: Int, adopt: IRAdopt)
    /// 声明被捕获的局部量而不带初值：槽里放一只空盒。
    case emptyCell(slot: Int)
    /// 读盒：`holder` 槽持盒下标，盒里的值搬到 `slot`。
    case cellDeref(slot: Int, holder: Int)
    /// 写盒：盒在 `holder` 槽里，旧值按 `releaseOld` 归还。
    case cellWrite(holder: Int, value: Int, adopt: IRAdopt, releaseOld: Bool)
    /// 释放一个变量槽并把它置空：`releaseVar` 的落点。
    case releaseSlot(slot: Int)
    /// 捕获盒读：`ordinal` 是本帧捕获表的位次，不是盒下标。
    case cellGet(slot: Int, ordinal: Int)
    /// 捕获盒写：旧值按 `releaseOld` 归还，新值按 `adopt` 接份额。
    case cellSet(ordinal: Int, value: Int, adopt: IRAdopt, releaseOld: Bool)
    /// 切片：`start` 与 `end` 各持一个可选（`none` 为开界）；数组得新容器，字符串按字素取子串。
    case slice(slot: Int, container: Int, start: Int, end: Int)
    /// 末元素：空数组即越界。
    case arrayLast(slot: Int, receiver: Int)
    /// 去末：结果二元组（去掉末元素的数组, 末元素）。
    case arrayPop(slot: Int, receiver: Int)
    /// 追加：结果新数组，接收者不动 —— 语句形态丢弃结果即无副作用，与发射通道一致。
    case arrayAppend(slot: Int, receiver: Int, element: Int, adopt: IRAdopt)
    /// `a = a.append(x)` 的就地形：接收者正是被覆盖的槽，份额不外借，故不必每轮造新容器。
    case arrayAppendInPlace(slot: Int, element: Int, adopt: IRAdopt)
    /// 字符串大小写：整串折一遍，原串不动。
    case stringCase(slot: Int, source: Int, isUpper: Bool)
    /// 子串查找：按 UTF-8 字节序列，空针为真。
    case stringContains(slot: Int, receiver: Int, needle: Int)
    /// 首次位置：字节命中后折成字素下标，不存在为 -1。
    case stringIndexOf(slot: Int, receiver: Int, needle: Int)
    /// 按字节取段：`start` 是字节偏移，`length` 是字节数。
    case stringSubstring(slot: Int, receiver: Int, start: Int, length: Int)
    /// 切分：空定界符逐字素，其余按字节序列切并略去空段。
    case stringSplit(slot: Int, receiver: Int, delimiter: Int)
    /// 剥空格：只认 U+0020。
    case stringTrim(slot: Int, source: Int, fromLeft: Bool)
    /// 字符串数组拼接：元素逐个接分隔符。
    case arrayJoin(slot: Int, receiver: Int, separator: Int)
    /// 按字素切分字符串成 Char 数组。
    case stringChars(slot: Int, source: Int)
    /// 字典/集合物化成数组：字典每项是 (键, 值) 二元组。
    case containerToArray(slot: Int, receiver: Int, isDict: Bool)
    /// 首字节落在 ASCII [0-9]。
    case asciiDigit(slot: Int, source: Int)
    /// 插值：各段连续落在 base..<base+count，按展示形态拼接。
    case interp(slot: Int, base: Int, count: Int)
    /// 间接调用：`callee` 槽持闭包值，实参连续落在 base..<base+count。
    case callClosure(callee: Int, slot: Int, base: Int, count: Int)
    /// 惰性引用构造：`initializer` 槽持初始化闭包。
    case makeLazy(slot: Int, initializer: Int)
    /// 惰性引用读：未求值则起一帧跑初始化闭包，已求值直接读缓存。
    case lazyValue(slot: Int, source: Int)
    /// 弱引用构造：目标必须是记录。
    case makeWeak(slot: Int, target: Int)
    /// 弱引用读：目标活着给 `some(记录)`，已释放给 `none`。
    case weakValue(slot: Int, source: Int)
    /// 具名内建：参数连续落在 base..<base+count，实参不含接收者。
    case builtinCall(slot: Int, name: String, base: Int, count: Int)
    /// 取锁：`slot` 槽持互斥锁句柄；取不到即阻塞在锁上。
    case mutexLock(slot: Int)
    /// 释锁：与取锁同一个句柄槽，`withLock` 的正常出口返回后才发这一条。
    case mutexUnlock(slot: Int)
    /// 名义构造：字段按声明序取零值，字段名与种类随记录进表。
    case makeRecord(slot: Int, typeName: String, isObject: Bool, fieldNames: [String], valueBase: Int, count: Int, adopts: [IRAdopt], hasDeinit: Bool)
    /// 字段读：`name` 是声明序里那一位的字段名。
    case fieldRead(slot: Int, base: Int, name: String)
    /// 字段写：`slot` 是记录所在变量槽；旧值按 `releaseOld` 归还，新值按 `adopt` 接份额。
    case fieldWrite(slot: Int, fromCell: Bool, name: String, value: Int, adopt: IRAdopt, releaseOld: Bool)
    /// 宽容读：负下标折尾，越界与空容器答 `none`，不陷阱。
    case lenientGet(slot: Int, container: Int, index: Int)
    /// 带标签值的标签。
    case tagOf(slot: Int, source: Int)
    /// 带标签值的第 `index` 个载荷。
    case payloadOf(slot: Int, source: Int, index: Int)
    /// 返回：slot 为 -1 表示空返回；`adopt` 为移交时该槽的份额已交给调用方，出口不再归还。
    case returnValue(slot: Int, adopt: IRAdopt)
    /// 语句起点：新鲜账在这里划段，本语句造出的份额到边界一次归还；
    /// `ordinal` 是语句序号，调试暂停时按它取可见变量表。
    case stmtStart(ordinal: Int)
    /// 语句边界：调试回调挂在这里，份额排空后续也落在这里。
    case stmtEnd
    case panic(message: String)
    /// 可恢复体挂起：站点、future 槽与结果槽；runtime 未决时退出执行循环，续跑从 resumeTargets 跳入。
    case suspend(site: Int, future: Int, result: Int)
    /// 续跑取回：把挂起等待交回的 Result 写进结果槽。
    case resumeBind(site: Int, slot: Int)
    /// 当前任务取消位：读当前 Future 的取消标志。
    case taskCancelled(slot: Int)
    /// 未覆盖的节点：翻译期记下，执行到即报缺口，不静默返回空值。
    case gap(DiagnosticText)
}

/// 一个函数翻译后的产物：指令序列、源位置与帧大小，首次调用时建、之后只读。
struct FunctionCode {
    var instructions: [Instruction] = []
    /// 帧内槽数：声明槽在前，临时槽从其后起算。
    var frameSize: Int = 0
    /// 形参个数：形参槽是借来的，出口不归还。
    var paramCount: Int = 0
    /// 声明槽总数：出口只归还这一段，临时槽持的是借来的值。
    var declCount: Int = 0
    /// 与指令同序的源位置：由语句边界带入，语句内所有指令继承它；缺口指令同样带位置。
    var positions: [SourceLocation?] = []
    /// 函数名：暂停时调用栈按它显示（方法给源码写法，顶层函数给名字）。
    var name: String = ""
    /// 语句序号到停下时可见的变量：名字与声明槽，按作用域由内向外去重。
    var visibleBindings: [[(name: String, slot: Int)]] = []
    /// 装过盒的形参槽：出口除声明槽外还要归还这几格里的盒。
    var boxedParams: [Int] = []
    /// 翻译期记下的缺口；非空即表示本函数不可执行。
    var gapMessage: DiagnosticText? = nil
    /// 挂起点编号到续跑入口指令下标（续跑块首条 resumeBind）。
    var resumeTargets: [Int: Int] = [:]

    func position(at index: Int) -> SourceLocation? {
        guard positions.indices.contains(index) else { return nil }
        return positions[index]
    }
}

/// 翻译器：`ir` 的语句树进，指令序列出。
/// 名字到槽的映射只在这里建 —— 宿主 IR 是名字寻址、没有槽表，这是与自举侧唯一的形状差异。
/// 分配规则：`allocVar` 首次出现给新槽，同名遮蔽也给新槽，槽号只增不减。
final class Translator {
    private let module: IRModule
    private var indices: [String: Int] = [:]
    /// 顶层与方法的条数：闭包的函数下标从这一段之后接续，故先翻模块函数再翻闭包体。
    private let functionCount: Int
    /// 闭包体翻出的函数码，按取号顺序追加；下标即它在表里的位置。
    private var closureCodes: [FunctionCode] = []
    /// 类型名到析构函数下标：计数归零时执行器按它起一帧。
    private(set) var deinitFunctions: [String: Int] = [:]

    /// 默认实例的构造体下标：一条给定类型一份体，取用点只带下标。
    private var givenBodies: [String: Int] = [:]
    /// 正在构造的类型名：默认值里再取用同一类型的默认实例即视为成环。
    private var givenBuilding: Set<String> = []

    init(module: IRModule) {
        self.module = module
        self.functionCount = Translator.flattened(module).count
        for (index, function) in Translator.flattened(module).enumerated() {
            indices[function.name] = index
        }
        for decl in module.types {
            for method in decl.methods where method.name.contains("deinit") {
                if let index = indices[method.name] {
                    deinitFunctions[decl.name] = index
                }
            }
        }
    }

    /// 函数表：顶层函数在前，各名义类型的方法随后 —— 方法也是函数，调用按名字落到同一张表。
    static func flattened(_ module: IRModule) -> [IRFunction] {
        module.functions + module.types.flatMap { $0.methods }
    }

    func translateAll() -> [FunctionCode] {
        let heads = Translator.flattened(module).map { translate($0) }
        return heads + closureCodes
    }

    /// 默认实例的构造体：按声明序把字段默认值算进连续临时槽，再落一条记录构造。
    /// 一条给定类型一份体，取用点只带下标 —— 与自举侧「构造入口随指令走」同一形状。
    private func givenInitializerIndex(typeName: String) -> Int? {
        if let cached = givenBodies[typeName] { return cached }
        // 默认值是任意表达式，可能又取用自己的默认实例：重入即报缺口，不递归到底。
        guard !givenBuilding.contains(typeName),
            let decl = module.types.first(where: { $0.name == typeName })
        else { return nil }
        givenBuilding.insert(typeName)
        defer { givenBuilding.remove(typeName) }
        // 字段与记录都落临时槽：构造体没有声明，出口不归还任何一槽，记录随返回值交出。
        let emitter = Emitter(
            module: module, indices: indices, deinitFunctions: deinitFunctions, firstTemp: 0)
        emitter.givenInitializer = { [weak self] name in
            self?.givenInitializerIndex(typeName: name)
        }
        let base = emitter.takeTemps(decl.fields.count)
        for (offset, field) in decl.fields.enumerated() {
            if let defaultValue = field.defaultValue {
                emitter.emitExpr(defaultValue, target: base + offset)
            } else {
                emitter.append(.nullConst(slot: base + offset))
            }
        }
        let record = emitter.takeTemps(1)
        emitter.append(
            .makeRecord(
                slot: record, typeName: decl.name, isObject: decl.isObject,
                fieldNames: decl.fields.map(\.name), valueBase: base, count: decl.fields.count,
                adopts: Array(repeating: IRAdopt.take, count: decl.fields.count),
                hasDeinit: deinitFunctions[typeName] != nil))
        emitter.append(.returnValue(slot: record, adopt: .take))
        var code = emitter.code
        code.frameSize = emitter.peakTemp
        code.declCount = 0
        code.paramCount = 0
        code.gapMessage = emitter.gapMessage
        let index = functionCount + closureCodes.count
        closureCodes.append(code)
        givenBodies[typeName] = index
        return index
    }

    /// 两遍：第一遍只为定下声明槽总数，第二遍带上临时槽起点重出指令。
    /// 延迟体在出口处会展开多次，声明槽随之多次分配；逐点预扫数不准这个量，两遍是准的。
    private func translate(_ function: IRFunction) -> FunctionCode {
        let probe = Emitter(
            module: module, indices: indices, deinitFunctions: deinitFunctions, firstTemp: 0)
        attachClosureHook(on: probe)
        probe.cellBacked = boxedNames(in: function.body, params: function.params.map { $0.name })
        bindParameters(function, on: probe)
        probe.emitBlock(function.body)

        let declSlots = max(probe.nextDecl, function.params.count)
        let emitter = Emitter(
            module: module, indices: indices, deinitFunctions: deinitFunctions,
            firstTemp: declSlots)
        attachClosureHook(on: emitter)
        emitter.cellBacked = probe.cellBacked
        bindParameters(function, on: emitter)
        emitter.emitBlock(function.body)
        emitter.append(.returnValue(slot: -1, adopt: .none))
        emitter.resolveBlockJumps()
        var code = emitter.code
        for entry in function.resumeEntries {
            if let target = emitter.blockLabels[entry.block] {
                code.resumeTargets[entry.site] = target
            }
        }
        code.name = function.displayName.isEmpty ? function.name : function.displayName
        code.frameSize = max(emitter.nextDecl, emitter.peakTemp)
        code.paramCount = function.params.count
        code.declCount = emitter.nextDecl
        code.boxedParams = emitter.boxedParams
        code.gapMessage = emitter.gapMessage
        return code
    }

    /// 给闭包体取号并翻译：先占位再翻，体内嵌套闭包才能继续往后取号。
    private func reserveClosure(
        paramNames: [String], captures: [IRCapture], body: IRBlock
    ) -> Int {
        let ordinal = closureCodes.count
        closureCodes.append(FunctionCode())
        closureCodes[ordinal] = translateClosure(
            paramNames: paramNames, captures: captures, body: body)
        return functionCount + ordinal
    }

    /// 一棵子树里被闭包捕获的变量名：捕获表与 `capture name` 标记都算。
    /// 用反射而非手写 `switch`：IR 几十种节点，漏一种的症状是「捕获槽没装盒」，只在跨帧时炸。
    static func capturedNames(in value: Any) -> Set<String> {
        var names: Set<String> = []
        collectCaptures(value, into: &names)
        return names
    }

    private static func collectCaptures(_ value: Any, into names: inout Set<String>) {
        if let expr = value as? IRExpr,
            case .closureLiteral(_, _, _, _, let captures, let body, _) = expr
        {
            for capture in captures { names.insert(capture.name) }
            collectCaptures(body, into: &names)
            return
        }
        if let statement = value as? IRStmt, case .captureMarker(let name) = statement {
            names.insert(name)
            return
        }
        for child in Mirror(reflecting: value).children {
            collectCaptures(child.value, into: &names)
        }
    }

    /// 给一个翻译器实例接上闭包取号入口：顶层函数与闭包体都走同一条。
    private func attachClosureHook(on emitter: Emitter) {
        emitter.translateClosureBody = { [weak self] names, captures, body in
            self?.reserveClosure(paramNames: names, captures: captures, body: body) ?? -1
        }
        emitter.givenInitializer = { [weak self] typeName in
            self?.givenInitializerIndex(typeName: typeName)
        }
    }

    /// 被闭包捕获的局部量：声明时装盒，读写走盒，闭包与创建帧因此看见同一份。
    /// 形参同样装盒 —— 入口那一步给借来的值补一份份额，出口连盒归还。
    private func boxedNames(in body: IRBlock, params: [String]) -> Set<String> {
        Translator.capturedNames(in: body)
    }

    /// 闭包体翻译：形参占声明槽，捕获名按位次查本帧捕获表。
    private func translateClosure(
        paramNames: [String], captures: [IRCapture], body: IRBlock
    ) -> FunctionCode {
        func makeEmitter(firstTemp: Int) -> Emitter {
            let emitter = Emitter(
                module: module, indices: indices, deinitFunctions: deinitFunctions,
                firstTemp: firstTemp)
            for (ordinal, capture) in captures.enumerated() {
                emitter.captureOrdinals[capture.name] = ordinal
            }
            attachClosureHook(on: emitter)
            emitter.cellBacked = boxedNames(in: body, params: paramNames)
            for name in paramNames {
                emitter.bind(name, slot: emitter.allocDecl())
            }
            emitter.emitBlock(body)
            return emitter
        }
        let probe = makeEmitter(firstTemp: 0)
        let declSlots = max(probe.nextDecl, paramNames.count)
        let emitter = makeEmitter(firstTemp: declSlots)
        emitter.append(.returnValue(slot: -1, adopt: .none))
        var code = emitter.code
        code.name = "func@\(closureCodes.count + functionCount)"
        code.frameSize = max(emitter.nextDecl, emitter.peakTemp)
        code.paramCount = paramNames.count
        code.declCount = emitter.nextDecl
        code.gapMessage = emitter.gapMessage
        return code
    }

    private func bindParameters(_ function: IRFunction, on emitter: Emitter) {
        for param in function.params {
            let slot = emitter.allocDecl()
            emitter.bind(param.name, slot: slot)
            // 被闭包捕获的形参在入口就地装盒：槽里借来的那份先接一份，闭包与帧才看见同一只盒。
            if emitter.cellBacked.contains(param.name) {
                emitter.append(.boxSlot(slot: slot, adopt: .retain))
                emitter.boxedParams.append(slot)
            }
        }
    }
}

/// 单函数的翻译状态：槽号、作用域、跳转待回填位置。
/// 随函数走，不跨函数复用 —— 循环栈因此不必带函数标识。
private final class Emitter {
    let module: IRModule
    let indices: [String: Int]
    var code = FunctionCode()
    var gapMessage: DiagnosticText? = nil
    /// 当前语句的源位置：块级位置随语句带入，语句内所有指令继承它。
    var currentPosition: SourceLocation? = nil

    /// 声明槽分配器：0 起，按 `allocVar` 与形参的出现序。
    var nextDecl: Int = 0
    /// 临时槽分配器：从声明槽之后起，按水位回退复用。
    var nextTemp: Int
    /// 临时槽的历史峰值，即帧大小的一部分。
    var peakTemp: Int

    /// 类型名到析构函数下标：构造时据此标记记录要不要投递析构。
    let deinitFunctions: [String: Int]

    /// 外来声明面：调用点认完模块函数与内建之后再看这一层，认出即发外来调用。
    let foreignNames: Set<String>

    /// 异步函数名：调用点据此发派发而不是同步调用。
    let asyncNames: Set<String>

    /// 被闭包捕获的局部量：声明时装盒，读写走盒。
    var cellBacked: Set<String> = []
    /// 装过盒的形参槽：形参槽本来由调用方持有，这几格里的盒要由本帧出口归还。
    var boxedParams: [Int] = []
    /// 捕获名的位次：闭包体里读写的不是本帧槽，而是本帧捕获表的第几位。
    var captureOrdinals: [String: Int] = [:]
    /// 闭包体取号与翻译：由翻译器注入，体内嵌套闭包据此继续取号。
    var translateClosureBody: (([String], [IRCapture], IRBlock) -> Int)? = nil
    /// 默认实例构造体的取号：由翻译器注入，Emitter 只负责发指令。
    var givenInitializer: ((String) -> Int?)? = nil

    var blockLabels: [Int: Int] = [:]
    var pendingBlockPatches: [(index: Int, block: Int)] = []
    private var scopes: [[String: Int]] = [[:]]
    private var loops: [LoopContext] = []
    /// 每层块的延迟体：块入口登记，出口按登记逆序展开；跳出与继续只展开不截断。
    private var defers: [[IRBlock]] = []
    /// 正在展开的体：层号到它在倒序表里的下标。延迟体内的返回据此跳过已跑过的部分。
    private var expandingDefers: [Int: Int] = [:]

    /// 循环上下文：跳出与继续的待回填位置。
    private struct LoopContext {
        var breaks: [Int] = []
        var continues: [Int] = []
        /// 继续的目标：有 step 块时指 step 入口，否则指条件复测处。
        var continueTarget: Int = 0
        /// 循环体那一层的作用域下标：跳出与继续要展开到这一层为止。
        var deferDepth: Int = 0
    }

    init(
        module: IRModule, indices: [String: Int], deinitFunctions: [String: Int], firstTemp: Int
    ) {
        self.module = module
        self.indices = indices
        self.deinitFunctions = deinitFunctions
        self.foreignNames = Set(module.foreigns.flatMap { $0.funcs.map(\.name) })
        self.asyncNames = Set(
            (module.functions + module.types.flatMap { $0.methods })
                .filter { $0.isAsync }.map(\.name))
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

    /// 停下时可见的变量：由内向外收集，同名只留最内层那一份。
    private func visibleBindings() -> [(name: String, slot: Int)] {
        var seen: Set<String> = []
        var pairs: [(name: String, slot: Int)] = []
        for scope in scopes.reversed() {
            for (name, slot) in scope.sorted(by: { $0.value < $1.value }) where !seen.contains(name) {
                seen.insert(name)
                pairs.append((name, slot))
            }
        }
        return pairs.sorted { $0.slot < $1.slot }
    }

    /// 名字落在哪：本帧的槽优先，其次才是捕获盒 —— 同名遮蔽时局部量赢。
    /// `boxed` 是本帧的槽，但槽里放的是一只盒（被闭包捕获的局部量）。
    enum Place {
        case slot(Int)
        case boxed(Int)
        case cell(Int)
    }

    func place(_ name: String) -> Place? {
        if let slot = resolve(name) {
            return cellBacked.contains(name) ? .boxed(slot) : .slot(slot)
        }
        if let ordinal = captureOrdinals[name] { return .cell(ordinal) }
        return nil
    }

    func pushScope() { scopes.append([:]) }
    func popScope() { scopes.removeLast() }

    // MARK: - 发射

    func append(_ instruction: Instruction) {
        code.instructions.append(instruction)
        code.positions.append(currentPosition)
    }

    func markGap(_ message: DiagnosticText) {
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
        case .forInStep(let iter, let cursor, let patterns, let kind, _):
            code.instructions[at] = .forInStep(
                iter: iter, cursor: cursor, patterns: patterns, kind: kind, done: target)
        default:
            break
        }
    }

    /// 回填块间跳转：目标标号可能出现在跳转之后。
    func resolveBlockJumps() {
        for (index, blockId) in pendingBlockPatches {
            if let target = blockLabels[blockId] {
                patch(index, to: target)
            } else {
                markGap(DiagnosticText("E5-006_g01", ["a0": String(describing: blockId)]))
            }
        }
        pendingBlockPatches.removeAll()
    }

    // MARK: - 语句

    /// 块：进入即开一层作用域与一张延迟体表，退出时先展开本层延迟体，再收作用域。
    /// 每条语句末尾落一条边界指令，析构排空与调试停点都挂在那里。
    func emitBlock(_ block: IRBlock) {
        pushScope()
        defers.append([])
        for (index, statement) in block.statements.enumerated() {
            let saved = currentPosition
            if block.positions.indices.contains(index) {
                currentPosition = block.positions[index]
            }
            if case .markBlock(let id) = statement {
                blockLabels[id] = here
                currentPosition = saved
                continue
            }
            emitStmt(statement)
            append(.stmtEnd)
            currentPosition = saved
        }
        emitDeferred(from: defers.count - 1)
        defers.removeLast()
        popScope()
    }

    /// 展开延迟体：从最内层起逐层按登记逆序，只展开不截断 —— 同一条登记还要留给块尾。
    /// `exit` 为真表示由跳出或返回触发：正展开的那一具身体已跑过的部分跳过，其余的照跑。
    private func emitDeferred(from lowest: Int, exit: Bool = false) {
        guard lowest < defers.count else { return }
        for scope in stride(from: defers.count - 1, through: lowest, by: -1) {
            let bodies = Array(defers[scope].reversed())
            let start = exit ? (expandingDefers[scope].map { $0 + 1 } ?? 0) : 0
            guard start < bodies.count else { continue }
            for index in start..<bodies.count {
                let saved = expandingDefers[scope]
                expandingDefers[scope] = index
                emitBlock(bodies[index])
                if let saved {
                    expandingDefers[scope] = saved
                } else {
                    expandingDefers.removeValue(forKey: scope)
                }
            }
        }
    }

    func emitStmt(_ statement: IRStmt) {
        let ordinal = code.visibleBindings.count
        code.visibleBindings.append(visibleBindings())
        append(.stmtStart(ordinal: ordinal))
        switch statement {
        case .allocVar(let name, _, _, let initializer, let adopt):
            let slot = allocDecl()
            bind(name, slot: slot)
            if let initializer {
                let temp = takeTemps(1)
                emitExpr(initializer, target: temp)
                if cellBacked.contains(name) {
                    append(.boxCell(slot: slot, value: temp, adopt: adopt))
                } else {
                    append(.move(slot: slot, source: temp, adopt: adopt, releaseOld: false))
                }
                releaseTemps(to: temp)
            } else if cellBacked.contains(name) {
                append(.emptyCell(slot: slot))
            }

        case .storeVar(let name, _, let value, let adopt, let releaseOld):
            let destination = place(name)
            // 自赋值式追加：接收者就是目标槽，旧值不必留、新值不必另起一份。
            if releaseOld, case .call(let callee, let args, _) = value, callee == "Array.append",
                args.count == 2, case .load(let source, _) = args[0], source == name,
                case .slot(let slot)? = destination
            {
                let element = takeTemps(1)
                emitExpr(args[1], target: element)
                let adopt: IRAdopt = args[1].shareEffect == .fresh ? .take : .retain
                append(.arrayAppendInPlace(slot: slot, element: element, adopt: adopt))
                releaseTemps(to: element)
                break
            }
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            switch destination {
            case .slot(let slot):
                append(.move(slot: slot, source: temp, adopt: adopt, releaseOld: releaseOld))
            case .boxed(let holder):
                append(
                    .cellWrite(
                        holder: holder, value: temp, adopt: adopt, releaseOld: releaseOld))
            case .cell(let ordinal):
                append(
                    .cellSet(
                        ordinal: ordinal, value: temp, adopt: adopt, releaseOld: releaseOld))
            case nil:
                markGap(DiagnosticText("E5-006_g02", ["a0": String(describing: name)]))
            }
            releaseTemps(to: temp)

        case .captureMarker:
            // 捕获在闭包字面量的创建点解析；标记语句本身什么也不做。
            break

        case .markBlock(let id):
            blockLabels[id] = here

        case .jumpBlock(let id):
            append(.jump(target: 0))
            pendingBlockPatches.append((here - 1, id))

        case .branchBlock(let condition, let thenBlock, let elseBlock):
            let slot = takeTemps(1)
            emitExpr(condition, target: slot)
            append(.jumpIfFalse(slot: slot, target: 0))
            pendingBlockPatches.append((here - 1, elseBlock))
            append(.jump(target: 0))
            pendingBlockPatches.append((here - 1, thenBlock))
            releaseTemps(to: slot)

        case .suspend(let site, let future, _, let resultVar, _):
            guard case .slot(let resultSlot)? = place(resultVar) else {
                markGap(DiagnosticText("E5-006_g03", ["a0": String(describing: resultVar)]))
                return
            }
            let temp = takeTemps(1)
            emitExpr(future, target: temp)
            append(.suspend(site: site, future: temp, result: resultSlot))
            releaseTemps(to: temp)

        case .resumeBind(let site, _, let resultVar, _):
            guard case .slot(let resultSlot)? = place(resultVar) else {
                markGap(DiagnosticText("E5-006_g04", ["a0": String(describing: resultVar)]))
                return
            }
            append(.resumeBind(site: site, slot: resultSlot))

        case .releaseVar(let name, _):
            switch place(name) {
            case .slot(let slot), .boxed(let slot):
                append(.releaseSlot(slot: slot))
            case .cell:
                markGap(DiagnosticText.key("E5-006_g05"))
            case nil:
                markGap(DiagnosticText("E5-006_g06", ["a0": String(describing: name)]))
            }

        case .exprStmt(let expr):
            let temp = takeTemps(1)
            emitExpr(expr, target: temp)
            releaseTemps(to: temp)

        // 脱离：操作数是一次异步调用，派发照常发生，随后解除父子关系，不等结局。
        case .detachStmt(let inner):
            let temp = takeTemps(1)
            emitExpr(inner, target: temp)
            append(.detach(slot: temp))
            releaseTemps(to: temp)

        case .markBlock, .jumpBlock, .branchBlock, .suspend, .resumeBind:
            markGap(DiagnosticText.key("E5-006_g07"))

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
            loops[loops.count - 1].deferDepth = defers.count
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
                append(.gap(DiagnosticText("E5-006_g32", ["a0": String(describing: depth)])))
                return
            }
            emitDeferred(from: loops[index].deferDepth, exit: true)
            let pending = here
            append(.jump(target: 0))
            loops[index].breaks.append(pending)

        case .continueStmt(let depth):
            guard let index = loops.indices.last.map({ $0 - (depth - 1) }), index >= 0, index < loops.count else {
                append(.gap(DiagnosticText("E5-006_g33", ["a0": String(describing: depth)])))
                return
            }
            emitDeferred(from: loops[index].deferDepth, exit: true)
            let pending = here
            append(.jump(target: 0))
            loops[index].continues.append(pending)

        case .deferStmt(let body):
            // 延迟体不在原位发射：登记到本层，出口处按逆序展开。
            defers[defers.count - 1].append(body)

        case .returnStmt(let value, let adopt):
            if let value {
                let temp = takeTemps(1)
                emitExpr(value, target: temp)
                // 先求值再展开延迟体：返回值占着水位，延迟体的临时槽不会落到它上面。
                emitDeferred(from: 0, exit: true)
                append(.returnValue(slot: temp, adopt: adopt))
                releaseTemps(to: temp)
            } else {
                emitDeferred(from: 0, exit: true)
                append(.returnValue(slot: -1, adopt: .none))
            }

        case .fieldStore(let subject, let slot, let value, _, let adopt, let releaseOld):
            guard let root = storageRoot(of: subject), case .load(let variable, _) = root,
                let name = fieldName(of: subject, at: slot)
            else {
                markGap(DiagnosticText.key("E5-006_g08"))
                return
            }
            let destination = place(variable)
            var address = 0
            var fromCell = false
            switch destination {
            case .slot(let slot), .boxed(let slot): address = slot
            case .cell:
                markGap(DiagnosticText.key("E5-006_g09"))
                return
            case nil:
                markGap(DiagnosticText("E5-006_g10", ["a0": String(describing: variable)]))
                return
            }
            if case .boxed = destination { fromCell = true }
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            append(
                .fieldWrite(
                    slot: address, fromCell: fromCell, name: name, value: temp, adopt: adopt,
                    releaseOld: releaseOld))
            releaseTemps(to: temp)

        case .subscriptStore(let container, let index, let value, _, let adopt)
        where isNestedSubscript(container):
            guard let step = nestedSubscript(container: container, index: index) else { return }
            let destination = place(step.root)
            var address = 0
            var fromCell = false
            switch destination {
            case .slot(let slot), .boxed(let slot): address = slot
            case .cell:
                markGap(DiagnosticText.key("E5-006_g11"))
                return
            case nil:
                markGap(DiagnosticText("E5-006_g12", ["a0": String(describing: step.root)]))
                return
            }
            if case .boxed = destination { fromCell = true }
            let indexBase = takeTemps(step.indices.count)
            for (offset, element) in step.indices.enumerated() {
                emitExpr(element, target: indexBase + offset)
            }
            let val = takeTemps(1)
            emitExpr(value, target: val)
            append(
                .pathSet(
                    slot: address, fromCell: fromCell,
                    indices: Array(indexBase..<(indexBase + step.indices.count)),
                    value: val, adopt: adopt))
            releaseTemps(to: indexBase)

        case .subscriptStore(let container, let index, let value, _, let adopt):
            guard let root = storageRoot(of: container), case .load(let name, _) = root else {
                markGap(DiagnosticText.key("E5-006_g13"))
                return
            }
            let destination = place(name)
            var base = 0
            var fromCell = false
            switch destination {
            case .slot(let slot), .boxed(let slot): base = slot
            case .cell:
                markGap(DiagnosticText.key("E5-006_g14"))
                return
            case nil:
                markGap(DiagnosticText("E5-006_g15", ["a0": String(describing: name)]))
                return
            }
            if case .boxed = destination { fromCell = true }
            let idx = takeTemps(1)
            emitExpr(index, target: idx)
            let val = takeTemps(1)
            emitExpr(value, target: val)
            append(
                .subscriptSet(slot: base, fromCell: fromCell, index: idx, value: val, adopt: adopt))
            releaseTemps(to: idx)

        case .forInStmt(let pattern, _, let kind, let iterable, let body, let step):
            guard pattern.count == (kind == .dict ? 2 : 1) else {
                markGap(DiagnosticText.key("E5-006_g16"))
                return
            }
            let iterSlot = takeTemps(1)
            emitExpr(iterable, target: iterSlot)
            let cursor = takeTemps(1)
            append(.intConst(slot: cursor, value: 0))
            let one = takeTemps(1)
            append(.intConst(slot: one, value: 1))
            var patternSlots: [Int] = []
            for _ in pattern { patternSlots.append(allocDecl()) }
            let loopAt = here
            let stepJump = here
            append(.forInStep(iter: iterSlot, cursor: cursor, patterns: patternSlots, kind: kind, done: 0))
            pushScope()
            for (index, name) in pattern.enumerated() where name != "_" {
                bind(name, slot: patternSlots[index])
            }
            loops.append(LoopContext())
            loops[loops.count - 1].deferDepth = defers.count
            emitBlock(body)
            let stepAt = here
            if let step { emitBlock(step) }
            append(.binary(op: .add, slot: cursor, lhs: cursor, rhs: one))
            append(.jump(target: loopAt))
            let endAt = here
            let context = loops.removeLast()
            popScope()
            patch(stepJump, to: endAt)
            for pending in context.breaks { patch(pending, to: endAt) }
            for pending in context.continues { patch(pending, to: stepAt) }
            releaseTemps(to: iterSlot)

        case .matchStmt(let scrutinee, let cases, let scrutineeType):
            let subject = takeTemps(1)
            emitExpr(scrutinee, target: subject)
            let tagSlot = takeTemps(1)
            var endJumps: [Int] = []
            for matchCase in cases {
                var jumpToNext: Int? = nil
                if let literal = matchCase.literal {
                    let constant = takeTemps(1)
                    emitLiteral(literal, into: constant)
                    let condition = takeTemps(1)
                    append(.binary(op: .equal, slot: condition, lhs: subject, rhs: constant))
                    jumpToNext = here
                    append(.jumpIfFalse(slot: condition, target: 0))
                } else if matchCase.caseName != "_" {
                    guard let wanted = tagNumber(of: matchCase.caseName, in: scrutineeType) else {
                        markGap(DiagnosticText("E5-006_g17", ["a0": String(describing: matchCase.caseName), "a1": String(describing: scrutineeType)]))
                        return
                    }
                    append(.tagOf(slot: tagSlot, source: subject))
                    let constant = takeTemps(1)
                    append(.intConst(slot: constant, value: wanted))
                    let condition = takeTemps(1)
                    append(.binary(op: .equal, slot: condition, lhs: tagSlot, rhs: constant))
                    jumpToNext = here
                    append(.jumpIfFalse(slot: condition, target: 0))
                }
                pushScope()
                for (index, name) in matchCase.bindings.enumerated() {
                    guard let name, name != "_" else { continue }
                    let slot = allocDecl()
                    bind(name, slot: slot)
                    append(.payloadOf(slot: slot, source: subject, index: index))
                }
                emitBlock(matchCase.body)
                popScope()
                endJumps.append(here)
                append(.jump(target: 0))
                if let jump = jumpToNext {
                    patch(jump, to: here)
                }
            }
            append(.panic(message: "match 未穷尽"))
            let matchEnd = here
            for pending in endJumps { patch(pending, to: matchEnd) }
            releaseTemps(to: subject)

        case .tryStmt(let operand, let errorVar, let handler, let okTarget, _):
            // 操作数求值一次，按标签分两支：ok 直落，err 绑错误值后跑处理块。
            let subject = takeTemps(1)
            emitExpr(operand, target: subject)
            let tagSlot = takeTemps(1)
            append(.tagOf(slot: tagSlot, source: subject))
            let zero = takeTemps(1)
            append(.intConst(slot: zero, value: 0))
            let condition = takeTemps(1)
            append(.binary(op: .notEqual, slot: condition, lhs: tagSlot, rhs: zero))
            let errorJump = here
            append(.jumpIfTrue(slot: condition, target: 0))
            // ok 路径：表达式位把载荷交给已声明的目标变量，语句位丢弃。
            if let okTarget {
                switch place(okTarget) {
                case .slot(let slot):
                    append(.payloadOf(slot: slot, source: subject, index: 0))
                case .boxed(let holder):
                    let temp = takeTemps(1)
                    append(.payloadOf(slot: temp, source: subject, index: 0))
                    append(.cellWrite(holder: holder, value: temp, adopt: .take, releaseOld: true))
                    releaseTemps(to: temp)
                case .cell, nil:
                    markGap(DiagnosticText.key("E5-006_g18"))
                    return
                }
            }
            let okJump = here
            append(.jump(target: 0))
            patch(errorJump, to: here)
            // 错误路径：错误值绑在错误变量上，作用域随处理块。
            let errorSlot = allocDecl()
            bind(errorVar, slot: errorSlot)
            append(.payloadOf(slot: errorSlot, source: subject, index: 0))
            emitBlock(handler)
            patch(okJump, to: here)
            releaseTemps(to: subject)

        case .panicStmt(let message):
            append(.panic(message: message))

        default:
            markGap(DiagnosticText("E5-006_g19", ["a0": String(describing: statement)]))
        }
    }

    // MARK: - 标签

    /// 用例名到标签：可选与结果按固定约定，枚举查降载给定的类型表。
    private func tagNumber(of caseName: String, in type: IRType) -> Int? {
        switch type {
        case .optional:
            if caseName == "some" { return 0 }
            return caseName == "none" ? 1 : nil
        case .result:
            if caseName == "ok" { return 0 }
            return caseName == "err" ? 1 : nil
        case .enumeration(let name):
            guard let decl = module.enums.first(where: { $0.name == name }) else { return nil }
            return decl.cases.first(where: { $0.name == caseName })?.tag
        default:
            return nil
        }
    }

    /// 容器是不是下标读：嵌套写只有这种链才走 `pathSet`。
    private func isNestedSubscript(_ container: IRExpr) -> Bool {
        if case .subscriptGet = container { return true }
        return false
    }

    /// 拆出下标链：`m[0][1] = v` 拆成根变量 `m` 与下标 `[0, 1]`。
    private func nestedSubscript(
        container: IRExpr, index: IRExpr
    ) -> (root: String, indices: [IRExpr])? {
        var indices: [IRExpr] = [index]
        var current = container
        while case .subscriptGet(let inner, let step, _) = current {
            indices.insert(step, at: 0)
            current = inner
        }
        guard case .load(let name, _) = current else { return nil }
        return (name, indices)
    }

    /// 存储点接收动作：本次求值新造的份额移交，借来的补一份。
    private func adoptFor(_ expr: IRExpr) -> IRAdopt {
        expr.shareEffect == .fresh ? .take : .retain
    }

    /// 数组三个成员：`append`、`last`、`pop` 以具名调用到达，返回新值，接收者不动。
    private func emitArrayMember(_ name: String, _ arguments: [IRExpr], into target: Int) -> Bool {
        switch name {
        case "Array.last", "Array.pop":
            guard arguments.count == 1 else { return false }
            let receiver = takeTemps(1)
            emitExpr(arguments[0], target: receiver)
            if name == "Array.last" {
                append(.arrayLast(slot: target, receiver: receiver))
            } else {
                append(.arrayPop(slot: target, receiver: receiver))
            }
            releaseTemps(to: receiver)
            return true
        case "Array.append":
            guard arguments.count == 2 else { return false }
            let receiver = takeTemps(1)
            emitExpr(arguments[0], target: receiver)
            let element = takeTemps(1)
            emitExpr(arguments[1], target: element)
            // 元素是新鲜值就移交，借来的就补一份 —— 与存储点同一条判据。
            let adopt: IRAdopt = arguments[1].shareEffect == .fresh ? .take : .retain
            append(
                .arrayAppend(
                    slot: target, receiver: receiver, element: element, adopt: adopt))
            releaseTemps(to: receiver)
            return true
        default:
            return false
        }
    }

    /// 无主引用在运行期就是目标记录本身：句柄只活在静态类型里，比较按记录身份比，不读内容。
    private func isUnownedHandle(_ expr: IRExpr) -> Bool {
        if case .unownedRef = expr.staticType { return true }
        return false
    }

    /// 存储点的变量根：无主引用这层逐层剥掉再认变量；句柄不是变量，剥完还不是就交回 nil。
    private func storageRoot(of expr: IRExpr) -> IRExpr? {
        var current = expr
        while case .unownedRefValue(let inner, _) = current { current = inner }
        if case .load = current { return current }
        return nil
    }

    /// 字段名：按声明序取，类型由表达式自身的静态类型定。
    private func fieldName(of subject: IRExpr, at slot: Int) -> String? {
        guard case .nominal(let typeName, _) = subject.staticType,
            let decl = module.types.first(where: { $0.name == typeName }),
            decl.fields.indices.contains(slot)
        else { return nil }
        return decl.fields[slot].name
    }

    /// 常量落槽：按值形态分门，零值填充与字面量模式的常量都走这里。
    private func emitConst(_ value: Value, into slot: Int) {
        switch value {
        case .int(let raw): append(.intConst(slot: slot, value: raw))
        case .float(let raw): append(.floatConst(slot: slot, value: raw))
        case .string(let raw): append(.stringConst(slot: slot, value: raw))
        case .char(let raw): append(.stringConst(slot: slot, value: raw))
        case .bool(let raw): append(.boolConst(slot: slot, value: raw))
        default: append(.nullConst(slot: slot))
        }
    }

    /// 字段零值：标量与文本给空值，其余给 `null`（构造实参由后续写入补齐）。
    private func zeroValue(for type: IRType) -> Value {
        switch type {
        case .i8, .u8, .i32, .i64, .u64: return .int(0)
        case .f64: return .float(0)
        case .boolean: return .bool(false)
        case .string: return .string("")
        case .char: return .char("")
        default: return .null
        }
    }

    /// 字面量模式：常量落一个槽，供按值比较。
    private func emitLiteral(_ literal: IRMatchLiteral, into slot: Int) {
        switch literal {
        case .int(let value): append(.intConst(slot: slot, value: value))
        case .float(let value): append(.floatConst(slot: slot, value: value))
        case .string(let value): append(.stringConst(slot: slot, value: value))
        case .boolean(let value): append(.boolConst(slot: slot, value: value))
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
            switch place(name) {
            case .slot(let slot):
                // 读槽只搬指针，不接份额：份额归存储点，由 `adopt` 在那一次写入时接手。
                append(.move(slot: target, source: slot, adopt: .none, releaseOld: false))
            case .boxed(let holder):
                append(.cellDeref(slot: target, holder: holder))
            case .cell(let ordinal):
                append(.cellGet(slot: target, ordinal: ordinal))
            case nil:
                markGap(DiagnosticText("E5-006_g20", ["a0": String(describing: name)]))
            }

        case .binary(let op, let lhs, let rhs, _):
            if (op == .equal || op == .notEqual), isUnownedHandle(lhs) || isUnownedHandle(rhs) {
                let base = takeTemps(2)
                emitExpr(lhs, target: base)
                emitExpr(rhs, target: base + 1)
                append(
                    .handleIdentity(
                        slot: target, lhs: base, rhs: base + 1, negate: op == .notEqual))
                releaseTemps(to: base)
                return
            }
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

        // 取址只认本帧的直接槽：盒里的局部量与捕获量没有可解的槽地址，就地报缺口。
        case .addressOfVar(let name, _):
            if case .slot(let address)? = place(name) {
                append(.addressOf(slot: target, address: address))
            } else {
                markGap(DiagnosticText("E5-006_g21", ["a0": String(describing: name)]))
            }

        case .pointerLoad(let pointer, let type):
            let temp = takeTemps(1)
            emitExpr(pointer, target: temp)
            append(.pointerLoad(slot: target, pointer: temp, type: type))
            releaseTemps(to: temp)

        case .pointerStore(let pointer, let value, let type):
            let base = takeTemps(2)
            emitExpr(pointer, target: base)
            emitExpr(value, target: base + 1)
            append(.pointerStore(slot: target, pointer: base, value: base + 1, type: type))
            releaseTemps(to: base)

        case .foreignDataAddress(let name, let type):
            append(.foreignData(slot: target, name: name, type: type))

        // 文件三条：路径与内容各自算进临时槽，路径解析与失败形态在执行器一侧。
        case .fileWrite(let path, let content):
            let base = takeTemps(2)
            emitExpr(path, target: base)
            emitExpr(content, target: base + 1)
            append(.fileWrite(path: base, content: base + 1))
            releaseTemps(to: base)

        case .fileAppend(let path, let content):
            let base = takeTemps(2)
            emitExpr(path, target: base)
            emitExpr(content, target: base + 1)
            append(.fileAppend(path: base, content: base + 1))
            releaseTemps(to: base)

        case .fileRead(let path):
            let temp = takeTemps(1)
            emitExpr(path, target: temp)
            append(.fileRead(slot: target, path: temp))
            releaseTemps(to: temp)

        case .readLine:
            append(.readLine(slot: target))

        case .fileTryRead(let path):
            let temp = takeTemps(1)
            emitExpr(path, target: temp)
            append(.fileTryRead(slot: target, path: temp))
            releaseTemps(to: temp)

        case .fileTryWrite(let path, let content):
            let base = takeTemps(2)
            emitExpr(path, target: base)
            emitExpr(content, target: base + 1)
            append(.fileTryWrite(slot: target, path: base, content: base + 1))
            releaseTemps(to: base)

        case .fileTryAppend(let path, let content):
            let base = takeTemps(2)
            emitExpr(path, target: base)
            emitExpr(content, target: base + 1)
            append(.fileTryAppend(slot: target, path: base, content: base + 1))
            releaseTemps(to: base)

        // 默认实例：取用点只带类型与构造体下标，惰性与恰一次由执行器按名缓存负责。
        case .givenInstance(let type):
            guard case .nominal(let typeName, _) = type else {
                markGap(DiagnosticText.key("E5-006_g22"))
                return
            }
            guard let function = givenInitializer?(typeName) else {
                markGap(DiagnosticText("E5-006_g23", ["a0": String(describing: typeName)]))
                return
            }
            append(.given(slot: target, function: function, typeName: typeName))

        // 等待任务：本后端把两种形式都兑现成阻塞，`await` 的让出留给帧序列化那一批。
        case .join(let future, _, _):
            let temp = takeTemps(1)
            emitExpr(future, target: temp)
            append(.join(slot: target, future: temp))
            releaseTemps(to: temp)

        case .taskCancelled:
            append(.taskCancelled(slot: target))

        case .call(let name, let arguments, _):
            // 带锁调用：取锁、调闭包、释锁三段；闭包正常出口回到这里后才释锁。
            if name == "withLock", arguments.count == 2, arguments[0].staticType == .mutex {
                let lockSlot = takeTemps(1)
                emitExpr(arguments[0], target: lockSlot)
                append(.mutexLock(slot: lockSlot))
                let closureSlot = takeTemps(1)
                emitExpr(arguments[1], target: closureSlot)
                append(.callClosure(callee: closureSlot, slot: target, base: 0, count: 0))
                append(.mutexUnlock(slot: lockSlot))
                releaseTemps(to: lockSlot)
                return
            }
            if indices[name] == nil, emitArrayMember(name, arguments, into: target) { return }
            if indices[name] == nil, name == "chars", arguments.count == 1 {
                let temp = takeTemps(1)
                emitExpr(arguments[0], target: temp)
                append(.stringChars(slot: target, source: temp))
                releaseTemps(to: temp)
                return
            }
            if indices[name] == nil,
                (name == "Dictionary.toArray" || name == "Set.toArray" || name == "Slice.toArray"),
                arguments.count == 1
            {
                let temp = takeTemps(1)
                emitExpr(arguments[0], target: temp)
                append(
                    .containerToArray(
                        slot: target, receiver: temp, isDict: name == "Dictionary.toArray"))
                releaseTemps(to: temp)
                return
            }
            // 声明过的外来符号优先于同名内建：声明是显式的，垫片只是省一次动态查找。
            if indices[name] == nil, foreignNames.contains(name) {
                let base = takeTemps(arguments.count)
                for (offset, argument) in arguments.enumerated() {
                    emitExpr(argument, target: base + offset)
                }
                append(.foreignCall(slot: target, name: name, base: base, count: arguments.count))
                releaseTemps(to: base)
                return
            }
            if indices[name] == nil,
                RuntimeOps.namedBuiltins[name] != nil || RuntimeOps.atomicBuiltins[name] != nil
                    || RuntimeOps.syncBuiltins[name] != nil
                    || RuntimeOps.chanCallNames.contains(name)
            {
                let base = takeTemps(arguments.count)
                for (offset, argument) in arguments.enumerated() {
                    emitExpr(argument, target: base + offset)
                }
                append(
                    .builtinCall(slot: target, name: name, base: base, count: arguments.count))
                releaseTemps(to: base)
                return
            }
            // 重命名：与 writeFile 同为陷阱式自由函数，执行器按注入的程序基准解析两条路径。
            if indices[name] == nil, name == "renameFile" {
                let base = takeTemps(arguments.count)
                for (offset, argument) in arguments.enumerated() {
                    emitExpr(argument, target: base + offset)
                }
                append(
                    .builtinCall(slot: target, name: name, base: base, count: arguments.count))
                releaseTemps(to: base)
                return
            }
            // 模块根：执行器按注入的程序基准应答，取用点没有对应函数体，故在此按名放行。
            if indices[name] == nil, name == "moduleRoot", arguments.isEmpty {
                append(.builtinCall(slot: target, name: name, base: 0, count: 0))
                return
            }
            // 取回：`*U8 → String`。降载给它一个具名调用，执行器按同一名字应答。
            if indices[name] == nil, name == "fromCString" {
                let base = takeTemps(arguments.count)
                for (offset, argument) in arguments.enumerated() {
                    emitExpr(argument, target: base + offset)
                }
                append(
                    .builtinCall(slot: target, name: name, base: base, count: arguments.count))
                releaseTemps(to: base)
                return
            }
            // err 字取消息：`print(e)` 与 `e.message` 都降成这一条，解释器把它当值读。
            if indices[name] == nil, name == "pini.err.message" {
                let base = takeTemps(arguments.count)
                for (offset, argument) in arguments.enumerated() {
                    emitExpr(argument, target: base + offset)
                }
                append(
                    .builtinCall(slot: target, name: name, base: base, count: arguments.count))
                releaseTemps(to: base)
                return
            }
            // 并发内建：`sleep` 这类不持有任务句柄的同步调用，按名应答。
            if indices[name] == nil,
                RuntimeOps.concurrencyBuiltins[name] != nil || RuntimeOps.taskCallNames.contains(name)
            {
                let base = takeTemps(arguments.count)
                for (offset, argument) in arguments.enumerated() {
                    emitExpr(argument, target: base + offset)
                }
                append(
                    .builtinCall(slot: target, name: name, base: base, count: arguments.count))
                releaseTemps(to: base)
                return
            }
            guard let index = indices[name] else {
                markGap(DiagnosticText("E5-006_g24", ["a0": String(describing: name)]))
                return
            }
            let base = takeTemps(arguments.count)
            for (offset, argument) in arguments.enumerated() {
                emitExpr(argument, target: base + offset)
            }
            // 异步体调用即派发：句柄先返回，函数体在池里跑。
            if asyncNames.contains(name) {
                append(.spawn(function: index, slot: target, base: base, count: arguments.count))
            } else {
                append(.call(function: index, slot: target, base: base, count: arguments.count))
            }
            releaseTemps(to: base)

        case .stringConcat(let lhs, let rhs):
            // 拼接在运行时段就是 `+`：两个临时槽求值后走二元运算，字素语义与发射通道同一条。
            let base = takeTemps(2)
            emitExpr(lhs, target: base)
            emitExpr(rhs, target: base + 1)
            append(.binary(op: .add, slot: target, lhs: base, rhs: base + 1))
            releaseTemps(to: base)

        case .arrayLiteral(let elements, _):
            let base = takeTemps(elements.count)
            for (offset, element) in elements.enumerated() {
                emitExpr(element, target: base + offset)
            }
            append(
                .makeArray(
                    slot: target, base: base, count: elements.count,
                    adopts: elements.map { adoptFor($0) }))
            releaseTemps(to: base)

        case .dictLiteral(let entries, _):
            let base = takeTemps(entries.count * 2)
            for (offset, entry) in entries.enumerated() {
                emitExpr(entry.key, target: base + offset * 2)
                emitExpr(entry.value, target: base + offset * 2 + 1)
            }
            append(
                .makeDict(
                    slot: target, base: base, count: entries.count,
                    adopts: entries.flatMap { [adoptFor($0.key), adoptFor($0.value)] }))
            releaseTemps(to: base)

        case .setLiteral(let elements, _):
            let base = takeTemps(elements.count)
            for (offset, element) in elements.enumerated() {
                emitExpr(element, target: base + offset)
            }
            append(
                .makeSet(
                    slot: target, base: base, count: elements.count,
                    adopts: elements.map { adoptFor($0) }))
            releaseTemps(to: base)

        case .closureLiteral(_, let paramNames, _, _, let captures, let body, _):
            var sources: [CaptureSource] = []
            for capture in captures {
                switch place(capture.name) {
                case .slot(let slot): sources.append(.slot(slot))
                case .boxed(let holder): sources.append(.holder(holder))
                case .cell(let ordinal): sources.append(.cell(ordinal))
                case nil:
                    markGap(DiagnosticText("E5-006_g25", ["a0": String(describing: capture.name)]))
                    return
                }
            }
            guard let translateClosureBody else {
                markGap(DiagnosticText.key("E5-006_g26"))
                return
            }
            let function = translateClosureBody(paramNames, captures, body)
            append(.makeClosure(slot: target, function: function, captures: sources))

        // 函数值走闭包：`{code, env}` 胖指针，供 Pini 侧间接调用。
        case .functionValue(let name, _):
            guard let index = indices[name] else {
                markGap(DiagnosticText("E5-006_g27", ["a0": String(describing: name)]))
                return
            }
            append(.makeClosure(slot: target, function: index, captures: []))

        // 函数地址给 C：桩由回调桥按签名提供，C 拿到的必须是能直接调的裸地址。
        // 与函数值分开：那条路的闭包是 Pini 自己调的，C 不认它的形态。
        case .cFunctionAddress(let name, let type):
            guard let index = indices[name] else {
                markGap(DiagnosticText("E5-006_g28", ["a0": String(describing: name)]))
                return
            }
            append(.cFunctionAddress(slot: target, function: index, type: type))

        case .indirectCall(let callee, let arguments, _):
            let calleeSlot = takeTemps(1)
            emitExpr(callee, target: calleeSlot)
            let base = takeTemps(arguments.count)
            for (offset, argument) in arguments.enumerated() {
                emitExpr(argument, target: base + offset)
            }
            append(
                .callClosure(
                    callee: calleeSlot, slot: target, base: base, count: arguments.count))
            releaseTemps(to: calleeSlot)

        case .lazyRefConstruct(let closure, _):
            let temp = takeTemps(1)
            emitExpr(closure, target: temp)
            append(.makeLazy(slot: target, initializer: temp))
            releaseTemps(to: temp)

        case .lazyRefValue(let handle, _):
            let temp = takeTemps(1)
            emitExpr(handle, target: temp)
            append(.lazyValue(slot: target, source: temp))
            releaseTemps(to: temp)

        case .sliceCall(let container, let start, let end, _):
            let base = takeTemps(3)
            emitExpr(container, target: base)
            emitExpr(start, target: base + 1)
            emitExpr(end, target: base + 2)
            append(.slice(slot: target, container: base, start: base + 1, end: base + 2))
            releaseTemps(to: base)

        case .stringCase(let isUpper, let receiver):
            let temp = takeTemps(1)
            emitExpr(receiver, target: temp)
            append(.stringCase(slot: target, source: temp, isUpper: isUpper))
            releaseTemps(to: temp)

        case .stringContains(let receiver, let needle):
            let base = takeTemps(2)
            emitExpr(receiver, target: base)
            emitExpr(needle, target: base + 1)
            append(.stringContains(slot: target, receiver: base, needle: base + 1))
            releaseTemps(to: base)

        case .stringIndexOf(let receiver, let needle):
            let base = takeTemps(2)
            emitExpr(receiver, target: base)
            emitExpr(needle, target: base + 1)
            append(.stringIndexOf(slot: target, receiver: base, needle: base + 1))
            releaseTemps(to: base)

        case .stringSubstring(let receiver, let start, let length):
            let base = takeTemps(3)
            emitExpr(receiver, target: base)
            emitExpr(start, target: base + 1)
            emitExpr(length, target: base + 2)
            append(
                .stringSubstring(
                    slot: target, receiver: base, start: base + 1, length: base + 2))
            releaseTemps(to: base)

        case .stringSplit(let receiver, let delimiter, _):
            let base = takeTemps(2)
            emitExpr(receiver, target: base)
            emitExpr(delimiter, target: base + 1)
            append(.stringSplit(slot: target, receiver: base, delimiter: base + 1))
            releaseTemps(to: base)

        case .stringTrimLeft(let receiver):
            let temp = takeTemps(1)
            emitExpr(receiver, target: temp)
            append(.stringTrim(slot: target, source: temp, fromLeft: true))
            releaseTemps(to: temp)

        case .stringTrimRight(let receiver):
            let temp = takeTemps(1)
            emitExpr(receiver, target: temp)
            append(.stringTrim(slot: target, source: temp, fromLeft: false))
            releaseTemps(to: temp)

        case .arrayJoin(let receiver, let separator):
            let base = takeTemps(2)
            emitExpr(receiver, target: base)
            emitExpr(separator, target: base + 1)
            append(.arrayJoin(slot: target, receiver: base, separator: base + 1))
            releaseTemps(to: base)

        case .isAsciiDigit(let argument):
            let temp = takeTemps(1)
            emitExpr(argument, target: temp)
            append(.asciiDigit(slot: target, source: temp))
            releaseTemps(to: temp)

        case .interpString(let parts):
            let base = takeTemps(parts.count)
            for (offset, part) in parts.enumerated() {
                emitExpr(part, target: base + offset)
            }
            append(.interp(slot: target, base: base, count: parts.count))
            releaseTemps(to: base)

        case .weakRefConstruct(let operand, _):
            let temp = takeTemps(1)
            emitExpr(operand, target: temp)
            append(.makeWeak(slot: target, target: temp))
            releaseTemps(to: temp)

        case .weakRefValue(let value, _):
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            append(.weakValue(slot: target, source: temp))
            releaseTemps(to: temp)

        case .unownedRefConstruct(let value, _):
            emitExpr(value, target: target)

        case .unownedRefValue(let value, _):
            emitExpr(value, target: target)

        case .resultConstruct(let isOk, let payload, _):
            let temp = takeTemps(1)
            emitExpr(payload, target: temp)
            append(
                .makeTagged(
                    slot: target, payload: temp, tag: isOk ? 0 : 1, name: isOk ? "ok" : "err",
                    adopt: adoptFor(payload)))
            releaseTemps(to: temp)

        case .optionalConstruct(let isSome, let payload, _):
            if isSome, let payload {
                let temp = takeTemps(1)
                emitExpr(payload, target: temp)
                append(.makeOptional(slot: target, payload: temp, isSome: true))
                releaseTemps(to: temp)
            } else {
                append(.makeOptional(slot: target, payload: -1, isSome: false))
            }

        case .construct(let type):
            guard case .nominal(let typeName, let isObject) = type,
                let decl = module.types.first(where: { $0.name == typeName })
            else {
                markGap(DiagnosticText("E5-006_g29", ["a0": String(describing: type)]))
                return
            }
            let names = decl.fields.map { $0.name }
            let base = takeTemps(decl.fields.count)
            for (offset, field) in decl.fields.enumerated() {
                if let defaultValue = field.defaultValue {
                    emitExpr(defaultValue, target: base + offset)
                } else {
                    emitConst(zeroValue(for: field.type), into: base + offset)
                }
            }
            append(
                .makeRecord(
                    slot: target, typeName: typeName, isObject: isObject, fieldNames: names,
                    valueBase: base, count: decl.fields.count,
                    adopts: decl.fields.map { field in
                        field.defaultValue.map { adoptFor($0) } ?? .take
                    },
                    hasDeinit: deinitFunctions[typeName] != nil))
            releaseTemps(to: base)

        case .fieldGet(let subject, let slot, _):
            guard let name = fieldName(of: subject, at: slot) else {
                markGap(DiagnosticText("E5-006_g30", ["a0": String(describing: subject.staticType), "a1": String(describing: slot)]))
                return
            }
            let temp = takeTemps(1)
            emitExpr(subject, target: temp)
            append(.fieldRead(slot: target, base: temp, name: name))
            releaseTemps(to: temp)

        case .enumConstruct(_, let caseName, let tag, let payloads, _, _):
            let base = takeTemps(payloads.count)
            for (offset, payload) in payloads.enumerated() {
                emitExpr(payload, target: base + offset)
            }
            append(
                .makeEnum(
                    slot: target, caseName: caseName, tag: tag, elementBase: base,
                    count: payloads.count, adopts: payloads.map { adoptFor($0) }))
            releaseTemps(to: base)

        case .enumTagGet(let value):
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            append(.tagOf(slot: target, source: temp))
            releaseTemps(to: temp)

        case .enumPayloadGet(let value, _, let index, _):
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            append(.payloadOf(slot: target, source: temp, index: index))
            releaseTemps(to: temp)

        case .optionalGet(let container, let index, _):
            let holder = takeTemps(1)
            let position = takeTemps(1)
            emitExpr(container, target: holder)
            emitExpr(index, target: position)
            append(.lenientGet(slot: target, container: holder, index: position))
            releaseTemps(to: holder)

        case .subscriptGet(let container, let index, _):
            let holder = takeTemps(1)
            let position = takeTemps(1)
            emitExpr(container, target: holder)
            emitExpr(index, target: position)
            append(.subscriptGet(slot: target, container: holder, index: position))
            releaseTemps(to: holder)

        case .lenCall(let argument):
            let temp = takeTemps(1)
            emitExpr(argument, target: temp)
            append(.length(slot: target, source: temp))
            releaseTemps(to: temp)

        case .tupleConstruct(let labels, let elements, _):
            let base = takeTemps(elements.count)
            for (offset, element) in elements.enumerated() {
                emitExpr(element, target: base + offset)
            }
            append(
                .makeTuple(
                    slot: target, labels: labels, base: base, count: elements.count,
                    adopts: elements.map { adoptFor($0) }))
            releaseTemps(to: base)

        case .tupleIndexGet(let holder, let index, _):
            let temp = takeTemps(1)
            emitExpr(holder, target: temp)
            append(.tupleItem(slot: target, source: temp, index: index))
            releaseTemps(to: temp)

        case .printCall(let argument):
            let temp = takeTemps(1)
            emitExpr(argument, target: temp)
            append(.print(slot: temp))
            releaseTemps(to: temp)

        case .constantEnumText(let enumName, let value):
            let temp = takeTemps(1)
            emitExpr(value, target: temp)
            append(.constantEnumText(slot: target, value: temp, enumName: enumName))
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

        case .panicCall(let message):
            let base = takeTemps(1)
            emitExpr(message, target: base)
            append(.panicCall(message: base))
            releaseTemps(to: base)

        default:
            markGap(DiagnosticText("E5-006_g31", ["a0": String(describing: expr)]))
        }
    }

}


