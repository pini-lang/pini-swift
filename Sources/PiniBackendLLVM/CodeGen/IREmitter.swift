import Foundation
import PiniBackendKit
import PiniSyntax
import PiniSemantics
import PiniIR

/// 当前函数（或闭包）有没有可恢复帧：决定局部槽落栈还是落帧、让出点能否发射。
/// 无帧的体（同步函数、闭包）保持原发射形状；让出只发生在异步体里。
private enum FunctionFrameMode {
    /// 普通体：局部槽落栈（今天的形状）。
    case none
    /// 旧的可恢复体：发射期自成的帧与让出点。成形后的可恢复体不再走这条。
    case resumable
    /// 成形后的可恢复体：局部槽按 IR 帧槽表落帧，控制流按 IR 块与跳转发射。
    case formed
}

/// 把已定型的 IR 翻译成 LLVM IR 文本：类型决策全由 `IRLowerer` 做完，此处不做推断、
/// 不维护影子类型表、无未支持分支，每次发射新建一个实例。输出可直接由 `lli`/`clang` 执行，
/// stdout 语义与解释器一致（print 带换行、布尔为 true/false、double 走 %f）。
public final class IREmitter {

    // MARK: - 名义箱头布局

    /// 头四格的 LLVM 拼写，顺序同 `PiniHeader`：强计数 · 弱计数 · 类型标识 · 弱引用旁表指针。
    private static let nominalHeaderSpellings = ["i32", "i32", "i32", "ptr"]
    /// 当前模块的布局事实，`emit` 入口处取自 `module.layout`；槽位一律问它，发射器不再自己推。
    private var layout: IRLayout = .standard

    // MARK: - 函数内状态

    /// 块嵌套的变量槽：`scopes.last` 是最内层块。
    /// 表随 IR 树同层嵌套，故发射期被遮蔽的声明按最内层优先解析。
    private var scopes: [[String: String]] = []

    /// 每函数的槽名计数：同名声明被遮蔽时据此取新名，
    /// 各得一个独立 `alloca`，不与外层槽撞名。
    private var slotCounters: [String: Int] = [:]

    /// 当前块已由 `ret` 终止。块内后续语句不可达、不得再发射 ——
    /// 终止指令之后还有指令就是非法 IR。
    private var terminated = false

    /// 可中断帧栈，最内层在末尾。`break` 指向 `exit`，`continue` 指向 `continueTarget`
    /// （有 step 块时为 step 入口，否则为 header）；带标签的形式指向第 depth 帧的 `header`。
    /// 带标签的 `if` 也是帧，其两个续跑标签都设为 merge 块（同时也是 `exit`）。
    private struct ControlFrame {
        let exit: String
        let header: String
        let continueTarget: String
        /// 带标签的 `if` 块为 `false`：帧内的 `break` 可离开，
        /// 但 `continue` 不得以它为落点。
        let isLoop: Bool
        /// 本帧在清理栈中的起始下标。跳出时由内向外执行到该下标（含两端），
        /// 与解释器沿 `executeBlock` 弹出作用域等价。
        let cleanupBase: Int
    }

    private var controlStack: [ControlFrame] = []

    /// 被 `break` 跳到的 merge 块。`emitIf` 按两支是否各自终止决定是否发射 merge 标签，
    /// 而离开 `if` 的 `break` 本身是终止指令却仍落该标签，故必须发射。只有非循环帧记录。
    private var breakMergeLabels: Set<String> = []

    /// 当前函数（或闭包）在清理栈中的起点。`return` 只冲刷到此处，
    /// 故闭包内的 return 不执行外层函数的清理。
    private var cleanupScopeBase = 0

    private var currentIsMain = false
    private var currentReturnType: IRType? = nil

    /// 当前函数是 `|test` 且本模块正按测试驱动器发射——「此刻是否按测试口径发射」，
    /// 两个条件缺一不可；「是不是测试函数」这一事实在 `IRFunction.isTest` 上。
    private var currentIsTest = false
    /// 诊断用：当前正在发射的函数名，只在断言消息里出现。
    private var currentFunctionDescription = ""

    /// 本函数的测试出口标签：测试模式下失败断言跳到它。解释器里失败断言是 panic 信号，
    /// 中止本测试剩余语句后在调用边界收成一条失败结果；陷阱做不到「交回控制权」，故设此落点。
    private var currentTestExitLabel: String? = nil

    /// 本测试用例的声明文件，仅在测试模式下非空：断言落点没有语句位置时用它当位置。
    private var currentTestSourceFile: String? = nil

    /// 正在发射的语句的源码位置。语句表带位置（`IRBlock.positions`），但表达式节点不带，
    /// 故失败断言的落点只能从这里取；嵌套块进出时按栈式保存还原。
    private var currentStatementLocation: SourceLocation? = nil

    private var builder = IRBuilder()
    private var bodyIR = ""
    /// 本函数局部槽的 `alloca`：统一收在入口块。发在声明点会让循环体内的槽每轮叠栈，
    /// 长循环因此按迭代次数吃栈（栈上不收，函数返回才还）。
    private var slotAllocas = ""

    /// 本模块的名义类型声明：构造与字段访问的 GEP 从这里读字段布局。
    private var moduleTypes: [IRTypeDecl] = []

    /// 本模块的枚举声明：构造与 match 分派从这里读用例 tag 与载荷类型。
    private var moduleEnums: [IREnumDecl] = []

    // MARK: - 模块级收集片段

    /// 名义类型 → 模块内类型标识。0 保留给「未知」，故编号从 1 起；结构体与枚举共用一段连续编号。
    private var structTypeIDs: [String: Int32] = [:]
    private var enumTypeIDs: [String: Int32] = [:]

    private var stringConstantDefs: [String] = []
    private var stringConstants: [String: (name: String, length: Int)] = [:]
    /// 稳定码类型的码表：按用例 tag 索引，作为模块级常量发一次，构造点只传指针。
    /// 键是码的拼接串（`[Int32]` 不是 `Hashable`），值是全局符号名。
    private var errorCodeConstantDefs: [String] = []
    private var errorCodeTableNames: [String: String] = [:]
    /// 匿名常量（`@.str<序号>`）已发出几个 —— 具名常量不计入，故不影响它们的编号。
    private var anonymousStringConstantCount = 0
    private var usesStrCmp = false
    /// 是否发过「先比长度再 `memcmp`」的等值比较：`==` / `!=` 走这条路，声明随之条件出现。
    private var usesMemCmp = false
    /// 是否发过 `pini_str_concat` / `pini_str_append_cstr`：拼接与插值都走这两个入口，声明随之条件出现。
    private var usesStringBuilders = false

    // MARK: - 闭包与高阶值状态

    /// 延迟发射的闭包 `define` 体：发射函数时先缓冲，模块末尾统一追加，
    /// 好让主函数体的 SSA 命名空间保持干净。
    private var closureDefs: [String] = []
    /// 延迟发射的环境结构体类型声明：创建点的 GEP 早于闭包体引用它们，
    /// 文本 IR 允许前向引用。
    private var closureEnvTypeDecls: [String] = []
    /// 具名函数当值用时的环境忽略适配层定义（`@__adapter_<mangled>`），
    /// 按 mangle 名去重。
    private var adapterDefs: [String] = []
    private var adapterNames: Set<String> = []
    /// 正在发射的闭包体内活跃的捕获槽指针：捕获名 → 持有该变量槽指针的寄存器。
    /// 与作用域槽同表登记，故体内的 `load`/`storeVar` 一律走槽（引用捕获）。
    private var captureSlots: [String: String] = [:]
    /// 模块函数登记表，键是 mangle 后的 IR 名：适配层生成据它读原始 ABI
    /// （形参与返回类型）。
    private var moduleFunctions: [String: IRFunction] = [:]
    /// C 变参函数：符号名（已 mangle）→ 固定形参个数 + 调用点的函数类型拼写。
    /// 后者不能省：文本 IR 的调用按实参表推函数类型，推出来的 `i64 (i64, i32)` 不是声明的
    /// `i64 (i64, ...)`，后端会据此按非变参摆放实参，C 侧 `va_arg` 读到的是栈上的旧值。
    private var variadicForeignFunctions: [String: (fixedCount: Int, callType: String)] = [:]
    /// 是否用到 `%pini_lazyref` 句柄类型与 `pini_lazyref_*` 这组 C ABI：头声明按需追加，
    /// 从不触碰 LazyRef 的模块其 IR 保持逐字节不变。
    private var usesLazyRef = false
    /// 是否用到 `%pini_weakref` 句柄与 `pini_weak_*` 这组 C ABI；按需追加，未触碰的模块文本不变。
    private var usesWeakRef = false
    /// `writeFile` / `readFile` 会拉进 stdio 的 declare 与模式串常量；
    /// 与其他可选头一样按需追加，不碰它们的模块 IR 逐字节不变。
    private var usesFileWrite = false
    /// `appendFile` 会拉进追加 shim 的 declare。与 `usesFileWrite` 分开：
    /// 从不追加的模块不得多出一行 declare，金样 IR 保持不变。
    private var usesFileAppend = false
    /// 是否用到 `readFile`：整文件读取走运行时 `pini_read_file` 而非发射的 stdio——
    /// 固定栈缓冲装不下整文件，且 LLI 的 JIT 下读取前无法得知大小。头声明同样按需追加。
    private var usesFileRead = false
    /// 可接住的 IO：`tryReadFile` / `tryWriteFile` / `tryAppendFile` 各拉一条 declare。
    /// 三个分开而不是一个 flag —— 同一份「从不接错误的模块不得多出 declare 行」的
    /// 金样契约（与上面三条同规）。
    private var usesFileTryRead = false
    private var usesFileTryWrite = false
    private var usesFileTryAppend = false
    /// `readLine` 会拉进 `fgets` 的 declare 与 stdin 流全局；
    /// 与其他可选头一样按需追加。
    private var usesReadLine = false
    /// 按元素类型特化的 `@__lazyref_wrapper_<T>` define 缓冲，
    /// 按元素 IR 拼写去重，排在适配层定义之后。
    private var lazyrefWrappers: [String] = []
    private var lazyrefWrapperNames: Set<String> = []

    /// 本模块是否发射过并发面（派发 / 等待 / 剪枝）。三个 `pini_task_*` 的 declare 随之
    /// 条件出现 —— 与 LazyRef / 文件 IO / readLine 同一条契约：**不碰并发面的程序 IR 不变**。
    private var usesTaskRuntime = false
    /// 整除检查：只在发过除法 / 取模的模块里声明那两个入口。
    private var usesDivisorCheck = false
    /// 是否发射过容器形参的**份额**保留 —— 只有真要还回时才声明对应的运行时符号。
    private var usesTaskArgRelease = false
    /// 是否调用过 `sleep` —— 它在原语层（按片睡、每片查取消），故落点是运行时符号
    /// 而不是 libc 的睡眠，声明也随之条件出现。
    private var usesSleepShim = false
    /// 是否调用过字符内建（`chars` / `chr` / `ord` / `is_letter` / `is_number`）——
    /// 它们的运行时段在 `PiniRuntime`（`pini_<名字>`），declare 随之条件出现。
    private var usesCharacterShims = false
    /// 是否调用过宿主环境查询内建（`argv` / `listDir`）—— 同上，落点是 `pini_argv` / `pini_list_dir`。
    private var usesProcessShims = false
    /// 是否调用过 `moduleRoot` —— 落点是 `pini_module_root`。
    ///  行不通  不并入 `usesProcessShims`：那一族的声明是整批固定输出的，共用的代价是只调 `argv`
    /// 或 `listDir` 的程序凭空多出本符号的声明，而它们的产物必须逐字节不变。
    private var usesModuleRootShim = false
    /// 是否在进程入口注入了程序基准（`pini_set_program_base`）—— declare 随之条件出现。
    ///  行不通  它**不**复用 `usesProcessShims`：注入发生在入口，而入口可能早于任何 IO 调用点发射。
    private var usesProgramBase = false
    /// 是否发射过错误载荷族调用（`pini_error_create` / `pini_cancel_error_create` /
    /// `pini_error_is_cancel` / `pini_error_message`）。四者同开关：构造与读取成对出现，
    /// 拆成四个布尔只会同时翻转；未被调用的声明不改变产物语义。
    private var usesErrorShims = false
    /// 是否发射过字符串字素簇族调用（`pini_substring` / `pini_string_count` / `pini_string_char_at` /
    /// `pini_string_slice` / `pini_string_upper` / `pini_string_lower` / `pini_string_contains`）。
    /// 字素簇边界是 Unicode 分段算法，发射器发不出，故整族落在运行时段，与解释器同一模型。
    private var usesStringShims = false

    /// 是否发射过名义箱分配（`pini_nominal_alloc`）：结构体/对象/枚举的箱走运行时堆分配，
    /// 三族统一带引用计数头。只有真正构造名义值的模块才带这条 declare。
    private var usesNominalBoxes = false

    /// 是否发射过字符串引用计数调用（`pini_str_retain` / `pini_str_release`）。累积形态
    /// `self.buf = self.buf + line` 每次丢弃旧串，没人回收的话峰值等于各次结果长度之和；
    /// 本条即为此而开。不涉计数字符串的模块 IR 逐字节不变。
    private var usesStringRefcount = false

    /// 本层当前持有 +1 引用的字符串 SSA 名（发射器侧账本）。入账：本层分配的堆串；
    /// 出账：交出份额（存槽/return/存元素/存字段）或就地消费（打印/运算/传内建）。
    /// 中间串既不落槽也非最终值，没有这本账就无人释放，正是二次方项的来源。
    private var heldStrings: Set<String> = []

    /// `heldStrings` 需要跨函数隔离：函数体发射前保存、发射后恢复。
    private var heldStringsStack: [Set<String>] = []

    /// 本层新分配、尚无持有者的名义箱 / 容器句柄：SSA 名 → 类型。与 `heldStrings` 同一本账的另一半
    /// （字符串族固定走 `pini_str_release`，故那边只记名字）。入账：构造点；出账：被持有位置接管，或就地还。
    /// 未出账的条目最多是泄漏（现状）， 行不通  不会被二次释放 —— 键是双端唯一的 SSA 名。
    private var heldBoxes: [String: IRType] = [:]

    /// 与 `heldStringsStack` 同规：函数体 / 闭包体 / 给定初始化器各持一份，`IRBuilder` 重新编号 ⇒ 不能串。
    private var heldBoxesStack: [[String: IRType]] = []

    /// 本层新造、尚无持有者的聚合值：SSA 名 → 聚合类型。退出 / 消费时逐成员归还。
    /// 聚合是寄存器值，不能像箱那样整块减一个头，故与 `heldBoxes` 分账。
    private var heldAggregates: [String: IRType] = [:]

    /// 与 `heldBoxesStack` 同规：聚合的 SSA 名同样按函数重新编号。
    private var heldAggregatesStack: [[String: IRType]] = []

    /// 自赋值追加的待用目标：`s = s + …` 的最左叶是本槽时记下变量名，那一次读槽可以把份额直接交给拼接。
    /// 只在本条赋值求值期间有效；一旦被某个拼接取走就清空，并由 `selfAppendTaken` 告诉覆盖点别再释放旧值。
    private var pendingSelfAppend: String?

    /// 本层最近一条赋值是否真的把旧份额交给了拼接（`pendingSelfAppend` 被取走）。
    private var selfAppendTaken = false

    /// 本函数（或闭包体）中被闭包捕获的变量名。必须在进体前算出：捕获槽要在分配那一刻
    /// 就知道会被带走，而 `allocVar` 总在闭包字面量之前，事后补不了。
    private var capturedNamesInFunction: Set<String> = []

    /// 是否发射过**捕获槽的堆分配**（`pini_slot_alloc`）—— 条件 declare。
    private var usesCapturedSlots = false

    /// 逐类型合成的**释放胶水**（`__release_*`）缓冲与去重名集 —— 照 `givenInitializerDefs` 那套。
    private var releaseFunctionDefs: [String] = []
    private var releaseFunctionNames: Set<String> = []

    /// 聚合元素的成员钩子（`__pini_agg_<n>_retain` / `_release`）：数组按字节内联存聚合，
    /// 深拷与销毁时的成员动作只有发射层知道布局 ⇒ 合成一对函数交给运行时登记。
    private var aggregateHookDefs: [String] = []
    private var aggregateHooks: [IRType: (retain: String, release: String)] = [:]

    /// 逐类型合成的**值语义拷贝胶水**（`__copy_struct_*`，只为结构体存在）—— 同上。
    private var copyFunctionDefs: [String] = []
    private var copyFunctionNames: Set<String> = []

    /// 任务体 wrapper 的 `define` 缓冲与去重名集（照 `@__adapter_` 那套）。
    private var taskBodyDefs: [String] = []
    private var taskBodyNames: Set<String> = []

    // MARK: - 可恢复帧

    /// 当前正在发射的函数/闭包有没有可恢复帧。它是闸而非优化开关：同时决定局部槽落栈
    /// 还是落帧、让出点能否发射、无帧时是否响亮拒绝。闭包体一律 `.none`。
    private var frameMode: FunctionFrameMode = .none

    /// 块嵌套深度：函数体那一层是 1，顶层语句的让出点只允许出现在这一层。
    /// 续跑靠入口 `switch` 直接跳回让出点所在块；嵌套在 `if` / `match` / 循环里的让出点，
    /// 其块依赖外层先算出的条件或被匹配主题，而那条路径续跑时被跳过 ⇒ 不支配续跑块。
    private var blockDepth = 0

    /// 本函数帧里要取的槽，**按声明顺序**。顺序即重放顺序 —— `pini_task_slot` 的游标按同一顺序
    /// 命中上次发过的那一块（见 `declareLocalSlot`）。
    private var frameSlotDecls: [(name: String, spelling: String)] = []

    /// 已发射的让出点个数（`de6b.resume.<k>` 的 `k` 从 1 数起；入口的 `switch` 按它生成）。
    private var yieldPointCount = 0

    /// 是否发射过帧的取用 —— `pini_task_frame` / `pini_task_slot` 的 declare 随之条件出现。
    private var usesTaskFrame = false

    /// 成形后的可恢复体帧类型与槽指针名：槽名来自 IR 帧槽表，指针名 `%fs_<槽号>`。
    private var formedFrameType: String? = nil
    private var frameSlotPointers: [String: String] = [:]
    /// 是否发出过类型化任务结果协议（新声明的条件开关）。
    private var usesTypedTaskRuntime = false

    /// 是否发射过 `cancel` —— 落点是运行时的取消入口，声明与派发族分开：不取消的模块不多一行。
    private var usesTaskCancel = false

    /// 是否发射过 `joinWithin` —— 三槽装配与 `wait` 同形，只是多一个时限参数，声明也分开。
    private var usesTaskJoinWithin = false

    /// 是否发射过 `joinAll` —— 聚合 join 另走一条入口，声明同样只在用时出现。
    private var usesTaskJoinAll = false

    /// 是否发射过变量数组形态的 `joinAll` —— 它让运行时逐槽取句柄，符号与上一条不同。
    private var usesTaskJoinAllBox = false

    /// 同步原语族（锁与原子）的逐符号开关：不碰同步原语的模块不带这些 declare，IR 逐字节不变。
    private var usesMutexNew = false
    private var usesMutexLock = false
    private var usesMutexUnlock = false
    private var usesAtomicNew = false
    private var usesAtomicLoad = false
    private var usesAtomicStore = false
    private var usesAtomicAdd = false
    private var usesAtomicCas = false

    /// 通道与条件变量族的逐符号声明开关：只有真发过的符号才带 declare。
    private var usedChanRuntime: Set<String> = []

    /// 是否调用过 `toCString` —— 外部 C 串转换走 `pini_cstr`，声明随它条件出现。
    private var usesCStrShim = false

    /// 是否调用过 `fromCString` —— 取回走 `pini_str_from_cstr`，声明随它条件出现。
    private var usesCStrRetrieval = false

    /// 是否在句柄形参位包过 Pini 串 —— 创建走 `pini_str_handle_new`，声明随它条件出现。
    private var usesStringHandleNew = false

    /// 导出回调的适配 thunk：按 C 签名缓存名字，定义攒到转发层之后一次写出。
    /// 同名同签名的两个导出函数共用一份 —— thunk 只搬参数，与被调方是谁无关。
    private var exportCallbackThunks: [String: String] = [:]
    private var exportCallbackThunkDefs: [String] = []
    private var exportCallbackThunkCount = 0

    /// 是否把调度器绑定交给过运行时；declare 随它条件出现，只有真发过的模块才带。
    /// 它是「派发点会取用默认调度实例」的唯一征兆，与让出族那几个开关同规。
    private var usesSchedBinding = false

    /// 默认实例的存放位（程序级槽位，每个给定块类型一个）与已发过的类型名集合。
    /// 定义处即声明所在文件，发射层按类型名只发一次；整包降载为单个 `IRModule`，
    /// 同包其它文件引用同一个定义，故不需要 `external`。
    private var givenSlotDefs: [String] = []
    private var givenSlotNames: Set<String> = []
    /// 合成的**初始化函数** `ptr @__given_init_<T>(ptr %out)` —— 把该类型的字段初值
    /// 写进运行时给的缓冲。与 LazyRef 那条 wrapper 同理：一次合成、按类型去重。
    private var givenInitializerDefs: [String] = []
    private var givenInitializerNames: Set<String> = []

    /// 入口交给运行时的程序基准：发射出的入口调一次 `pini_set_program_base`，
    /// 每条 IO 路径都在那里解析，故这里不烘焙任何路径。
    /// nil（默认）不发 setter、相对路径留给 CWD —— 这是发射器旋钮，不是 IR 数据。
    public var programBase: String?

    /// 测试模式：非 nil 时本模块按测试驱动器发射，该值即报告首行正文；默认 nil，关闭时产物逐字节不变。
    /// 打开后跳过程序入口、`|test` 内的失败断言改记标志并跳到本函数测试出口、合成驱动器与入口，
    /// 报告由驱动器自己写完 —— 解释器那条路也是「程序输出在前、报告收尾」，两腿 stdout 才逐字节同序。
    public var testReportHeader: String?

    /// 测试模式下要跑的测试（按名的有序清单）；nil = 模块里全部 `|test`。
    /// 「按路径收窄」由此兑现：驱动器只调用选中的那些，模块本身仍带全部函数 ——
    /// 收窄的是跑哪些、不是能看到什么。清单与降载结果同源，两条通道的顺序不会各自漂移。
    public var testSelection: [String]?

    private var testMode: Bool { testReportHeader != nil }

    /// 失败标志与断言消息的模块级插槽名。
    /// 刻意不用 `pini_*` 运行时段符号：驱动器与断言同在本模块，故运行时段不必改动，
    /// 也不新增跨 ABI 面（运行时段符号的增删另有纪律）。
    static let testFailedGlobal = "__pini_test_failed"
    static let testMsgGlobal = "__pini_test_msg"
    static let testLocGlobal = "__pini_test_loc"

    public init() {}

    // MARK: - 模块

    public func emit(module: IRModule) throws -> String {
        refusals.removeAll()
        // 已由 `[..|foreign]` 声明过的符号：同一模块里再 `declare` 一次，LLVM 判成重定义。
        // 条件化的运行时段声明据此让位 —— 用户显式声明运行时段入口是合法写法（如 `pini_str_handle_new`）。
        let foreignDeclaredSymbols = Set(module.foreigns.flatMap { $0.funcs.map(\.name) })
        // 用户外建声明与条件尾段可能指向同一符号：声明的文本仍只出一次，后到者让位。
        func runtimeDeclaration(for symbol: String) -> String {
            if foreignDeclaredSymbols.contains(symbol) { return "" }
            return Builtins.declaration(for: symbol)
        }
        var header = "; Pini LLVM IR\n"
        header += "declare i32 @printf(ptr, ...)\n"
        header += Builtins.declaration(for: "pini_print_lock")
        header += Builtins.declaration(for: "pini_print_unlock")
        header += Builtins.declaration(for: "pini_double_to_string")
        header += "declare void @free(ptr)\n"
        header += "declare double @sqrt(double)\n"
        header += "@fmt_int = private constant [3 x i8] c\"%d\\00\"\n"
        header += "@fmt_bool_true = private constant [6 x i8] c\"true\\00\\00\"\n"
        header += "@fmt_bool_false = private constant [7 x i8] c\"false\\00\\00\"\n"
        header += "@fmt_string = private constant [3 x i8] c\"%s\\00\"\n"
        header += "@fmt_newline = private constant [2 x i8] c\"\\0A\\00\"\n"
        // 数组族：不透明句柄类型 + 运行时 C ABI 声明。LLVM IR 模块允许前向引用，
        // 故 declare 一律无条件发射，未用到时只是无害的前向声明。
        header += "%pini_array = type { ptr }\n"
        header += Builtins.declaration(for: "pini_array_create")
        header += Builtins.declaration(for: "pini_array_len")
        header += Builtins.declaration(for: "pini_array_get")
        header += Builtins.declaration(for: "pini_array_set")
        header += Builtins.declaration(for: "pini_array_append")
        header += Builtins.declaration(for: "pini_array_slice")
        header += Builtins.declaration(for: "pini_slice_to_array")
        header += Builtins.declaration(for: "pini_array_set_element_hooks")
        header += Builtins.declaration(for: "pini_handle_retain")
        header += Builtins.declaration(for: "pini_handle_ensure_unique")
        header += Builtins.declaration(for: "pini_array_ensure_unique_at")
        header += Builtins.declaration(for: "pini_panic")
        // 默认实例取用（`slot` = 存放位地址，`init_fn` = 合成初始化函数，`bytes` = 聚合体大小）。
        // 与 `pini_array_*` 同规：无条件声明，未用到时是无害的前向声明。
        header += Builtins.declaration(for: "pini_given_get")
        // 字典 / 集合族：不透明句柄 + 运行时 C ABI 声明。
        header += "%pini_dict = type { ptr }\n"
        header += "%pini_set = type { ptr }\n"
        header += Builtins.declaration(for: "pini_dict_create")
        header += Builtins.declaration(for: "pini_dict_len")
        header += Builtins.declaration(for: "pini_dict_get")
        // 字典的宽容读靠它先问存在性：`pini_dict_get` 对缺失键 panic，不能靠「读回空再看」。
        header += Builtins.declaration(for: "pini_dict_contains")
        header += Builtins.declaration(for: "pini_dict_set")
        header += Builtins.declaration(for: "pini_dict_ensure_unique_at")
        header += Builtins.declaration(for: "pini_dict_key_at")
        header += Builtins.declaration(for: "pini_dict_val_at")
        header += Builtins.declaration(for: "pini_set_create")
        header += Builtins.declaration(for: "pini_set_len")
        header += Builtins.declaration(for: "pini_set_add")
        header += Builtins.declaration(for: "pini_set_at")
        // 容器释放：份额计数归运行时所有，销毁一个仍被别处共享的句柄
        // 只丢掉本持有者那一份。
        header += Builtins.declaration(for: "pini_array_destroy")
        header += Builtins.declaration(for: "pini_dict_destroy")
        header += Builtins.declaration(for: "pini_set_destroy")
        // libc 与 LLVM intrinsic：串操作所需的 `strlen`/`strcat` 与数学函数。
        header += "declare i64 @strlen(ptr)\n"
        header += "declare ptr @strcat(ptr, ptr)\n"
        header += "declare ptr @strcpy(ptr, ptr)\n"
        header += "declare ptr @memcpy(ptr, ptr, i64)\n"
        header += "declare ptr @strtok(ptr, ptr)\n"
        header += "declare ptr @strstr(ptr, ptr)\n"
        header += "declare i32 @toupper(i32)\n"
        header += "declare i32 @tolower(i32)\n"
        header += "declare i32 @snprintf(ptr, i64, ptr, ...)\n"
        header += "declare ptr @malloc(i64)\n"
        header += "declare double @llvm.sin.f64(double)\n"
        header += "declare double @llvm.cos.f64(double)\n"
        // 外部块在这里声明其外部签名；符号在 JIT 链接时解析（libc 走进程镜像，
        // 动态库走 `--dlopen`）。别处已声明的跳过：libc 在上面的固定头里，
        // 运行时 shim 在下面的条件尾段里。
        let predeclared: Set<String> = ["printf", "malloc", "free", "strlen", "memcpy"]
        let runtimeShims: Set<String> = ["toCString"]
        // 外部声明是文件级的，两个文件各写一遍是常态，重复 `declare` 在 clang 眼里是重定义。
        // 去重按整条声明：同名同签名只发一次，同名不同签名两条都留，交给 clang 报错 ——
        // 那是配置错，不能由「先到先得」吞掉。
        var emittedForeignDeclarations: Set<String> = []
        // FFI 签名的 LLVM 拼写。所有指针都写 `ptr`：`cString` 与调用点传的串值同形，
        // 回调与句柄也是裸指针，实参与形参因此不会因拼写不同而对不上。
        func llvmSpelling(of type: FFIType) -> String {
            switch type {
            case .i8, .u8: return "i8"
            case .i32: return "i32"
            case .i64, .u64: return "i64"
            case .f64: return "double"
            case .boolean: return "i1"
            case .pointer: return "ptr"
            case .cString: return "ptr"
            // 回调在 declare 上就是裸指针：C 的函数指针参数在 LLVM 里没有函数类型。
            case .callback: return "ptr"
            // 句柄是不透明指针：C 侧只搬它，不解读布局。
            case .stringHandle: return "ptr"
            }
        }
        for foreignBlock in module.foreigns {
            for func_ in foreignBlock.funcs
            where !predeclared.contains(func_.name) && !runtimeShims.contains(func_.name) {
                let symbol = IRName.mangle(func_.name)
                var params = func_.params.map { llvmSpelling(of: $0) }.joined(separator: ", ")
                // C 变参在 LLVM 里写成尾部 `...`：有固定前缀时前缀在前，没有前缀时只剩 `...`。
                if func_.isVariadic {
                    params += params.isEmpty ? "..." : ", ..."
                }
                let ret = func_.returnType.map { llvmSpelling(of: $0) } ?? "void"
                let declaration = "declare \(ret) @\(symbol)(\(params))"
                guard emittedForeignDeclarations.insert(declaration).inserted else { continue }
                header += declaration + "\n"
            }
            // 数据符号是全局存储本身：取址就是这个名字，读写成 load / store。
            for entry in foreignBlock.data {
                let declaration =
                    "@\(IRName.mangle(entry.name)) = external global \(entry.type.llvmSpelling)"
                guard emittedForeignDeclarations.insert(declaration).inserted else { continue }
                header += declaration + "\n"
            }
        }
        header += "\n"

        bodyIR = ""
        slotAllocas = ""
        stringConstantDefs = []
        stringConstants = [:]
        errorCodeConstantDefs = []
        errorCodeTableNames = [:]
        anonymousStringConstantCount = 0
        usesStrCmp = false
        usesMemCmp = false
        usesStringBuilders = false
        usesLazyRef = false
        usesWeakRef = false
        usesFileWrite = false
        usesFileAppend = false
        usesFileRead = false
        usesFileTryRead = false
        usesFileTryWrite = false
        usesFileTryAppend = false
        usesReadLine = false
        usesTaskRuntime = false
        usesDivisorCheck = false
        usesTaskArgRelease = false
        usesSleepShim = false
        usesCharacterShims = false
        usesProcessShims = false
        usesModuleRootShim = false
        usesProgramBase = false
        usesErrorShims = false
        usesStringShims = false
        usesTaskFrame = false
        usesTypedTaskRuntime = false
        usesSchedBinding = false
        usesMutexNew = false
        usesMutexLock = false
        usesMutexUnlock = false
        usesAtomicNew = false
        usesAtomicLoad = false
        usesAtomicStore = false
        usesAtomicAdd = false
        usesAtomicCas = false
        usedChanRuntime = []
        frameMode = .none
        blockDepth = 0
        frameSlotDecls = []
        yieldPointCount = 0
        usesNominalBoxes = false
        usesCapturedSlots = false
        capturedNamesInFunction = []
        releaseFunctionDefs = []
        releaseFunctionNames = []
        aggregateHookDefs = []
        aggregateHooks = [:]
        copyFunctionDefs = []
        copyFunctionNames = []
        taskBodyDefs = []
        taskBodyNames = []
        lazyrefWrappers = []
        lazyrefWrapperNames = []
        givenSlotDefs = []
        givenSlotNames = []
        givenInitializerDefs = []
        givenInitializerNames = []
        // 测试模式的两个**每模一次**的状态：模块级重置（ 行不通  不放在 `emitFunction` 里 ——
        // 一个发射器的实例可以连发多个模块，留在上一个模块的值会让下一个模块的第一个函数
        // 误判自己是不是测试）。
        currentIsTest = false
        currentTestExitLabel = nil
        moduleTypes = module.types
        moduleEnums = module.enums
        layout = module.layout
        precondition(
            Self.nominalHeaderSpellings.count == layout.headerSlotCount,
            "头槽数与头拼写不符：布局说 \(layout.headerSlotCount) 槽，拼写给了 \(Self.nominalHeaderSpellings.count) 个")
        // 按 mangle 后的 IR 名登记每个顶层函数的 ABI，
        // 适配层生成据此照抄原签名。
        moduleFunctions = [:]
        for function in module.functions {
            moduleFunctions[Self.mangle(function.name)] = function
        }
        variadicForeignFunctions = [:]
        for block in module.foreigns {
            for entry in block.funcs where entry.isVariadic {
                let params = entry.params.map { llvmSpelling(of: $0) }.joined(separator: ", ")
                variadicForeignFunctions[Self.mangle(entry.name)] = (
                    entry.params.count, params.isEmpty ? "(...)" : "(\(params), ...)"
                )
            }
        }
        for typeDecl in module.types {
            for method in typeDecl.methods {
                moduleFunctions[Self.mangle(method.name)] = method
            }
        }
        // 名义类型定义（`%struct.X` / `%object.X` / 标签联合 `%enum.X`）先于其取值点发射，
        // 故字段 GEP 面对的是完整类型。头四格由 `nominalHeaderSpellings` 统一给出，
        // 分配 / retain / release / 释放胶水都只认它 ⇒ 三族偏移不会各自漂移。
        structTypeIDs = [:]
        for (index, typeDecl) in module.types.enumerated() {
            let aggregate = "%\(typeDecl.isObject ? "object" : "struct").\(IRName.mangle(typeDecl.name))"
            structTypeIDs[typeDecl.name] = Int32(index + 1)
            var fieldTypes = Self.nominalHeaderSpellings
            fieldTypes.append(contentsOf: typeDecl.fields.map { $0.type.llvmSpelling })
            bodyIR += "\(aggregate) = type { \(fieldTypes.joined(separator: ", ")) }\n"
        }
        enumTypeIDs = [:]
        for (index, enumDecl) in module.enums.enumerated() {
            let aggregate = "%enum.\(IRName.mangle(enumDecl.name))"
            // 头四格之后是第 4 格的用例标签，载荷从第 5 格起 —— 与 `emitMatch` 的 enum 分支同一基准。
            enumTypeIDs[enumDecl.name] = Int32(module.types.count + index + 1)
            var fieldTypes = Self.nominalHeaderSpellings
            fieldTypes.append("i32")
            fieldTypes.append(contentsOf: enumDecl.slotTypes.map { $0.llvmSpelling })
            bodyIR += "\(aggregate) = type { \(fieldTypes.joined(separator: ", ")) }\n"
        }
        if !module.types.isEmpty || !module.enums.isEmpty {
            bodyIR += "\n"
        }
        for function in module.functions + module.types.flatMap(\.methods) where Self.isFormedBody(function) {
            bodyIR += Self.frameStructDefinition(function) + "\n"
        }
        for function in module.functions {
            // 测试模式不发射程序入口，兑现「`pini test` 不执行 main」。
            // 判据须与 `emitFunction` 里 `currentIsMain` 逐字同源：那边把测试模式下的 `|test main` 判成
            // 非入口，这边也只跳过角色是入口的那一个，否则会出现跳过了却被驱动器调用的错配。
            if testMode, function.name == "main", !function.isTest { continue }
            emitFunction(function)
        }
        for typeDecl in module.types {
            for method in typeDecl.methods {
                emitFunction(method)
            }
        }

        // export 块的 `|c` 条目：函数补同名转发，量交出盒的字段区首地址。
        // 位置在所有 Pini 函数之后：转发体只是调用，前向引用本来也成立，但这样读起来与产物同序。
        if let export = module.export {
            emitExportStubs(export)
        }

        //  重要  测试模式：合成驱动器与入口。位置**必须在下面组 `tail` 之前** ——
        // 驱动器与报告片段都经 `registerStringConstant` 登记常量，而 `tail` 正是把已登记的
        // 常量刷出去的那一刻 ⇒ 排在它之后就一个常量都刷不出来（产物里只剩裸 `@.strN` 引用）。
        if testMode {
            bodyIR += emitTestDriver(module: module)
        }

        var tail = ""
        // 进程入口的收尾钩子：`main` 的每条返回前都要调，故与函数数量无关，一律声明。
        tail += runtimeDeclaration(for: "pini_runtime_cleanup")
        // 测试模式的两个模块级插槽（ 行不通  不是运行时段符号，见 `testFailedGlobal` 那条注释）。
        // `internal` 而非 `private`：驱动器与各测试函数都在本模块内，两者都要读写它们。
        if testMode {
            tail += "@\(Self.testFailedGlobal) = internal global i32 0\n"
            tail += "@\(Self.testMsgGlobal) = internal global ptr null\n"
            tail += "@\(Self.testLocGlobal) = internal global ptr null\n"
            // 逐用例工具帧：接住陷阱、读消息、归还错误箱。别的段已声明过的符号不再重复声明 ——
            // clang 对重复 `declare` 按重定义拒绝，不按幂等接受。
            if !usesTaskRuntime {
                tail += runtimeDeclaration(for: "pini_trap_run")
            }
            if !usesErrorShims {
                tail += runtimeDeclaration(for: "pini_error_message")
            }
            usesNominalBoxes = true
            tail += "declare i32 @_pini_trap_caught()\n"
        }
        for def in stringConstantDefs {
            tail += def + "\n"
        }
        for def in errorCodeConstantDefs {
            tail += def + "\n"
        }
        if usesStrCmp {
            tail += "declare i32 @strcmp(ptr, ptr)\n"
        }
        if usesMemCmp {
            tail += "declare i32 @memcmp(ptr, ptr, i64)\n"
        }
        // LazyRef 句柄类型 + C ABI 声明：只在模块真的创建 / 读取惰性引用时才追加。
        if usesLazyRef {
            tail += "%pini_lazyref = type { ptr }\n"
            tail += runtimeDeclaration(for: "pini_lazyref_create")
            tail += runtimeDeclaration(for: "pini_lazyref_value")
            tail += runtimeDeclaration(for: "pini_lazyref_destroy")
        }
        if usesWeakRef {
            tail += "%pini_weakref = type { ptr }\n"
            tail += runtimeDeclaration(for: "pini_weak_create")
            tail += runtimeDeclaration(for: "pini_weak_value")
            tail += runtimeDeclaration(for: "pini_weak_destroy")
        }
        // `writeFile` 的 declare，只在实际写入的模块里出现。
        // 落点是运行时 shim 的一次调用 —— 路径解析与写语义都在那一侧，此处不发 libc 写调用。
        if usesFileWrite {
            tail += runtimeDeclaration(for: "pini_write_file")
        }
        if usesFileAppend {
            tail += runtimeDeclaration(for: "pini_append_file")
        }
        if usesFileRead {
            tail += runtimeDeclaration(for: "pini_read_file")
        }
        // 可接住的 IO：读的成功值走返回值、错误走 out 参数；写与追加没有成功值，
        // 错误直接是返回值（`0` = 成功）。三者都**不引线程局部隐状态** —— 那个形状
        // 在嵌套调用下会互相覆盖，而正确性不该靠发射顺序维持。
        if usesFileTryRead {
            tail += runtimeDeclaration(for: "pini_try_read_file")
        }
        if usesFileTryWrite {
            tail += runtimeDeclaration(for: "pini_try_write_file")
        }
        if usesFileTryAppend {
            tail += runtimeDeclaration(for: "pini_try_append_file")
        }
        // `readLine` 走运行时段的一条入口：平台差异（`stdin` 与 `__stdinp`）收在 Swift 侧。
        if usesReadLine {
            tail += runtimeDeclaration(for: "pini_stdin_read_line")
        }
        // 任务族的 C ABI。只有真发过派发 / 等待 / 剪枝的模块才带它们。本段接派发、阻塞等待、
        // 剪枝三个符号；`join_all` / `capabilities` 的调用点尚未接线，故这里也不声明它们。
        if usesTaskRuntime {
            tail += runtimeDeclaration(for: "pini_task_spawn")
            tail += runtimeDeclaration(for: "pini_task_join")
            tail += runtimeDeclaration(for: "pini_task_detach")
            tail += runtimeDeclaration(for: "pini_trap_run")
            if usesTaskArgRelease {
                tail += runtimeDeclaration(for: "pini_handle_release")
            }
        }
        if usesTaskJoinWithin {
            tail += runtimeDeclaration(for: "pini_task_join_within")
        }
        if usesTypedTaskRuntime {
            tail += runtimeDeclaration(for: "pini_task_spawn_typed")
            tail += runtimeDeclaration(for: "pini_task_join_typed")
            tail += runtimeDeclaration(for: "pini_task_join_within_typed")
            tail += runtimeDeclaration(for: "pini_task_await_typed")
            tail += runtimeDeclaration(for: "pini_task_join_all_typed")
            tail += runtimeDeclaration(for: "pini_task_join_all_box_typed")
            tail += runtimeDeclaration(for: "pini_task_is_cancelled")
        }
        // 整除检查：除数过这一关，零即陷阱；模块里没除法就不带这两行。
        if usesDivisorCheck {
            tail += "declare i32 @_pini_check_divisor_i32(i32)\n"
            tail += "declare i64 @_pini_check_divisor_i64(i64)\n"
        }
        if usesTaskJoinAll {
            tail += runtimeDeclaration(for: "pini_task_join_all")
        }
        if usesTaskJoinAllBox {
            tail += runtimeDeclaration(for: "pini_task_join_all_box")
        }
        // 让出族：帧的取用、帧内取槽、可让出的等待。与上面同规 —— 只有真发过的模块才带。
        if usesTaskCancel {
            tail += runtimeDeclaration(for: "pini_task_cancel")
        }
        if usesTaskFrame {
            tail += runtimeDeclaration(for: "pini_task_frame")
            tail += runtimeDeclaration(for: "pini_task_slot")
            tail += runtimeDeclaration(for: "pini_task_await")
        }
        if usesSleepShim {
            tail += runtimeDeclaration(for: "pini_sleep")
        }
        // 同步原语族（锁与原子）：声明逐符号按需出现，不碰它们的程序 IR 逐字节不变。
        if usesMutexNew {
            tail += runtimeDeclaration(for: "pini_mutex_new")
        }
        if usesMutexLock {
            tail += runtimeDeclaration(for: "pini_mutex_lock")
        }
        if usesMutexUnlock {
            tail += runtimeDeclaration(for: "pini_mutex_unlock")
        }
        if usesAtomicNew {
            tail += runtimeDeclaration(for: "pini_atomic_new")
        }
        if usesAtomicLoad {
            tail += runtimeDeclaration(for: "pini_atomic_load_i64")
        }
        if usesAtomicStore {
            tail += runtimeDeclaration(for: "pini_atomic_store_i64")
        }
        if usesAtomicAdd {
            tail += runtimeDeclaration(for: "pini_atomic_add_i64")
        }
        if usesAtomicCas {
            tail += runtimeDeclaration(for: "pini_atomic_cas_i64")
        }
        // 通道与条件变量族：逐符号按需声明，不碰它们的程序 IR 逐字节不变。
        for symbol in Self.chanRuntimeOrder where usedChanRuntime.contains(symbol) {
            tail += runtimeDeclaration(for: symbol)
        }
        // 字符内建与宿主环境查询的**运行时段落地**。
        //  注意  与上面同规：只有真调用过才带这几个 declare ⇒ 不碰它们的程序 IR 逐字节不变。
        //  行不通  谓词与 `ord` 一律 `i32` 返回（收敛到 i1 由调用点做，见 `.call` 那条注释）。
        if usesCharacterShims {
            tail += runtimeDeclaration(for: "pini_chars")
            tail += runtimeDeclaration(for: "pini_temp_utf8_bytes")
            tail += runtimeDeclaration(for: "pini_temp_byte_to_int")
            tail += runtimeDeclaration(for: "pini_temp_int_to_byte")
            tail += runtimeDeclaration(for: "pini_chr")
            tail += runtimeDeclaration(for: "pini_ord")
            tail += runtimeDeclaration(for: "pini_is_letter")
            tail += runtimeDeclaration(for: "pini_is_number")
            tail += runtimeDeclaration(for: "pini_char_to_heap_string")
            tail += runtimeDeclaration(for: "pini_char_retain")
            tail += runtimeDeclaration(for: "pini_char_release")
            tail += runtimeDeclaration(for: "pini_char_equal")
            tail += runtimeDeclaration(for: "pini_char_equal_string")
        }
        if usesProcessShims {
            tail += runtimeDeclaration(for: "pini_argv")
            tail += runtimeDeclaration(for: "pini_list_dir")
            // 探测类：`i32` 返回（0/1），收敛到 `i1` 由调用点做 —— 同谓词那条。
            tail += runtimeDeclaration(for: "pini_exists")
            tail += runtimeDeclaration(for: "pini_is_dir")
            tail += runtimeDeclaration(for: "pini_ensure_dir")
            tail += runtimeDeclaration(for: "pini_rename_file")
        }
        if usesModuleRootShim {
            tail += runtimeDeclaration(for: "pini_module_root")
        }
        if usesErrorShims {
            // `print(e)` 只读消息；消息读口保留，构造与取消判定已退标准库。
            tail += runtimeDeclaration(for: "pini_error_message")
            // `calc_strerror` 的查表入口：码表与名字表由发射层按导出面生成，运行时只负责扫。
            tail += runtimeDeclaration(for: "pini_error_lookup")
        }
        if usesProgramBase {
            tail += runtimeDeclaration(for: "pini_set_program_base")
        }
        if usesCStrShim {
            tail += runtimeDeclaration(for: "pini_cstr")
        }
        if usesCStrRetrieval {
            tail += runtimeDeclaration(for: "pini_str_from_cstr")
        }
        if usesStringHandleNew, !foreignDeclaredSymbols.contains("pini_str_handle_new") {
            tail += runtimeDeclaration(for: "pini_str_handle_new")
        }
        if usesCapturedSlots {
            tail += runtimeDeclaration(for: "pini_slot_alloc")
        }
        if usesNominalBoxes {
            tail += runtimeDeclaration(for: "pini_nominal_alloc")
            tail += runtimeDeclaration(for: "pini_nominal_retain")
            tail += runtimeDeclaration(for: "pini_nominal_release")
        }
        // 字符串的引用计数。与上一条同规 —— 只有真发过 retain / release 的模块才带，
        // 故「不碰计数字符串」的程序 IR 逐字节不变。
        if usesStringRefcount {
            tail += runtimeDeclaration(for: "pini_str_dup")
            tail += runtimeDeclaration(for: "pini_str_retain")
            tail += runtimeDeclaration(for: "pini_str_release")
        }
        if usesStringBuilders {
            tail += runtimeDeclaration(for: "pini_str_concat")
            tail += runtimeDeclaration(for: "pini_str_append_cstr")
        }
        if usesStringShims {
            tail += runtimeDeclaration(for: "pini_substring")
            tail += runtimeDeclaration(for: "pini_string_count")
            tail += runtimeDeclaration(for: "pini_string_char_at")
            tail += runtimeDeclaration(for: "pini_string_slice")
            tail += runtimeDeclaration(for: "pini_string_upper")
            tail += runtimeDeclaration(for: "pini_string_lower")
            tail += runtimeDeclaration(for: "pini_string_contains")
            tail += runtimeDeclaration(for: "pini_string_split")
            tail += runtimeDeclaration(for: "pini_string_trim_left")
            tail += runtimeDeclaration(for: "pini_string_trim_right")
            tail += runtimeDeclaration(for: "pini_string_index_of")
        }
        // 调度驱动面：派发点把调度器绑定交给运行时。与上面同规 ——
        // 只有真发过派发的模块才带。 注意  观测符号 `pini_task_state` **不在这里** ——
        // 它没有调用点（发射层从不发射它），它是给宿主与判据用的 C ABI 观测面。
        if usesSchedBinding {
            tail += runtimeDeclaration(for: "pini_task_bind_sched")
        }
        // 默认实例的存放位：模块级全局、初值 null ⇒ 首调由运行时建盒。
        for def in givenSlotDefs {
            tail += def
        }
        // 环境结构体类型声明先于其使用点：创建点的 GEP 在函数体里，
        // lli 在 GEP 处需要带尺寸的基元素类型。闭包 / 适配层的 define 排在模块末尾。
        var closureTail = ""
        for def in closureDefs {
            closureTail += def
        }
        for def in adapterDefs {
            closureTail += def
        }
        for def in lazyrefWrappers {
            closureTail += def
        }
        for def in givenInitializerDefs {
            closureTail += def
        }
        // 名义箱的释放胶水：按类型合成、按名去重，只在真用到时才有内容。
        for def in releaseFunctionDefs {
            closureTail += def
        }
        // 聚合元素的成员钩子：与释放胶水同一套「按类型合成、按名去重」。
        for def in aggregateHookDefs {
            closureTail += def
        }
        // 值语义的拷贝胶水（片 C）：同上，只为结构体合成。
        for def in copyFunctionDefs {
            closureTail += def
        }
        for def in taskBodyDefs {
            closureTail += def
        }
        var envHeader = ""
        for envDecl in closureEnvTypeDecls {
            envHeader += envDecl + "\n"
        }
        if !closureEnvTypeDecls.isEmpty {
            envHeader += "\n"
        }
        // 本通道搬不动的地方在发射期只记账：产物反正要丢，收尾一次抛出即可 ——
        // 比先走一趟预检少一棵树的遍历，判定表仍只有一份。
        if let refusal = refusals.first { throw refusal }
        return header + envHeader + tail + "\n" + bodyIR + closureTail
    }

    /// 本通道搬不动的地方。`BackendError` 是能力声明的执行面：族取契约小节，reason 说缺哪种能力。
    private var refusals: [BackendError] = []

    private func refuse(node: String, family: BackendCapabilities.Family, reason: String) {
        refusals.append(BackendError(node: node, family: family, reason: reason))
    }

    // MARK: - 函数

    private func emitFunction(_ function: IRFunction) {
        builder.reset()
        scopes = [[:]]
        formedFrameType = nil
        frameSlotPointers = [:]
        slotCounters = [:]
        controlStack = []
        breakMergeLabels = []
        cleanupScopeBase = 0
        // 字符串账本每函数一份：进体前压栈、换上空账本，函数发射结束时还原。
        // 少了这一步账本会跨函数累积 —— 上个函数未出账的 SSA 名留在本函数账上却无人释放，
        // 症状只是编译期集合变大。压栈是为了让「账本 = 本函数的持有量」这句话成立。
        heldStringsStack.append(heldStrings)
        heldStrings = []
        heldBoxesStack.append(heldBoxes)
        heldBoxes = [:]
        heldAggregatesStack.append(heldAggregates)
        heldAggregates = [:]
        // 本函数的第 0 帧就是体块，由下面的 `emitBlock` 压入；
        // 该块在尾部跑自己的清理，故 `exit_block` 无事可做。
        pendingCleanup.removeAll()
        terminated = false
        // 测试模式下「是不是入口」按角色判，不只看名字：恰好叫 `main` 的 `|test` 函数是测试。
        // 只看名字会让它拿到入口的 i32 返回口径，而驱动器仍按它声明的返回类型调用 ⇒ 签名对不上。
        currentIsMain = function.name == "main" && !(testMode && function.isTest)
        currentFunctionDescription = function.name
        currentIsTest = testMode && function.isTest
        currentTestExitLabel = currentIsTest ? "test.exit.\(builder.freshLabel())" : nil
        // 断言位置的兜底：语句没有携带位置时（手搭 IR）退回用例声明处，失败行至少指得到文件。
        currentTestSourceFile = currentIsTest && !function.sourceFile.isEmpty ? function.sourceFile : nil
        currentStatementLocation = nil
        currentReturnType = function.returnType
        blockDepth = 0
        frameSlotDecls = []
        yieldPointCount = 0
        // 只有会被派发的异步体走帧式：判据 `isAsync` 且返回 `Result`，与 `emitTaskSpawn` 的进入条件同源。
        // 若不同源，`=> ()` 的异步函数会被一起帧式，而帧式要求进体时必有当前任务 ——
        // 那条路就从静默同步执行变成响亮拒绝。
        let formed = Self.isFormedBody(function)
        frameMode = formed ? .formed : ((function.isAsync && isResultReturning(function)) ? .resumable : .none)
        if formed {
            formedFrameType = Self.frameStructName(function)
            var frameScope: [String: String] = [:]
            for slot in function.frameSlots {
                let pointer = "%fs_\(slot.slot)"
                frameSlotPointers[slot.name] = pointer
                frameScope[slot.name] = pointer
            }
            scopes = [frameScope]
        }
        // 片 D：本函数里被闭包捕获的名字 —— 捕获槽由此改走堆分配（`declareValueSlot`）。
        //  注意  收集范围是整个函数体（含嵌套闭包）⇒ **宁可宽**：同名局部会多上一次堆，
        // 无害；漏收才会让某个槽留在栈上，而那正是跨帧才炸的那一类。
        capturedNamesInFunction = capturedNames(in: function.body)

        // main 是进程入口：无论 Pini 层签名是否为 void 都按 i32 发射，
        // 裸 `return` 落成 `ret i32 0`。
        let returnSpelling =
            currentIsMain
            ? "i32"
            : (function.returnType?.llvmSpelling ?? "void")
        // 形参 SSA 名不能直接用源码名（规则见 `parameterSSANames`）：发射器自有的 `%t<数字>` 与
        // `%<名字>_slot[_<k>]` 两族若与形参名相撞，同一函数里出现两个同名局部值，clang 拒绝整段模块，
        // 而 `emit` 自身 rc=0，静默产出不可用 IR。
        let paramNames = parameterSSANames(function.params.map { $0.name })
        let params = zip(function.params, paramNames).map { "\($0.0.type.llvmSpelling) %\($0.1)" }
        let header = "define \(returnSpelling) @\(Self.mangle(function.name))(\(params.joined(separator: ", "))) {\n"

        // 体先写进 `bodyIR`（此时清空），收尾时再与 `header`、帧序拼起来。
        // 两个顺序都不能颠倒：帧序的槽顺序由体走出的声明顺序决定，只能在体之后生成却要排在体之前；
        // `bodyIR` 是模块级累积缓冲，本函数那段必须单独攒再接回，直接清空会抹掉先前已发射的函数。
        let emittedFunctions = bodyIR
        bodyIR = ""
        slotAllocas = ""

        // 程序基准的注入点：入口函数体最前，早于任何 Pini 语句。
        //  注意  判据只看 `programBase`， 行不通  不看 `usesProcessShims` —— 入口可能先于 IO 调用点发射，
        // 那时该标志尚未置位，据此决定就会漏插（症状是静默回落到进程 CWD）。
        if currentIsMain {
            bodyIR += programBaseSetterIR()
        }

        for (index, param) in function.params.enumerated() where !formed {
            let spelling = param.type.llvmSpelling
            // 形参槽走 `freshSlot` 的同一计数器，不手工拼 `%<名字>_slot`：形参与体内同名局部
            // （如 `var span = span`）各要一个槽，手工命名会让两者都取到 `%span_slot`。
            // 计数器把第二个推到 `%span_slot_1`；形参也可能被闭包捕获，故与局部同走 `declareValueSlot`。
            let slot = declareValueSlot(
                named: freshSlot(for: param.name), spelling: spelling,
                captured: capturedNamesInFunction.contains(param.name))
            bodyIR += builder.fmtStore(value: "%\(paramNames[index])", type: spelling, ptr: slot) + "\n"
            scopes[scopes.count - 1][param.name] = slot
        }

        emitBlock(function.body)

        if !terminated {
            bodyIR += builder.fmtBr(labelName: "exit_block") + "\n"
            bodyIR += "exit_block:\n"
            // 根帧的清理已在块尾执行完；`return` 也在自己的 `ret` 前发过一份副本，
            // 两条路径不会都跑。此标签只剩返回。
            if currentIsMain {
                // 收尾必须在进程还在入口函数里时做：JIT 在 `main` 返回后即销毁，
                // 那时再清会去调已失效的发射层钩子。两次调用幂等，先到的那次生效。
                bodyIR += " call void @pini_runtime_cleanup()\n"
                bodyIR += " ret i32 0\n"
            } else if let returnType = function.returnType {
                bodyIR += " ret \(returnType.llvmSpelling) undef\n"
            } else {
                bodyIR += " ret void\n"
            }
        }

        // 测试出口：失败断言的假边跳到这里，放弃本函数剩余语句，但把控制交回驱动器。
        // 它与 `exit_block` 不能合并：那条走正常落空路径并带句柄释放，而本块从体内半途跳来，
        // 归还台账停在分支点状态，故只返回一个不用的值；失败测试的局部容器因此不在本函数释放。
        if currentIsTest, let exitLabel = currentTestExitLabel {
            bodyIR += "\(exitLabel):\n"
            if let returnType = function.returnType {
                bodyIR += " ret \(returnType.llvmSpelling) undef\n"
            } else {
                bodyIR += " ret void\n"
            }
        }

        let statements = bodyIR
        if frameMode == .formed {
            bodyIR =
                emittedFunctions + header + slotAllocas + emitFormedPrologue(function) + statements + "}\n\n"
        } else if frameMode == .resumable {
            bodyIR = emittedFunctions + header + emitFramePrologue() + "de6b.body:\n" + slotAllocas + statements + "}\n\n"
        } else {
            bodyIR = emittedFunctions + header + slotAllocas + statements + "}\n\n"
        }
        frameMode = .none
        formedFrameType = nil
        frameSlotPointers = [:]
        // 还原上一个函数的字符串账本（与函数头的压栈配对）。
        heldStrings = heldStringsStack.popLast() ?? []
        heldBoxes = heldBoxesStack.popLast() ?? [:]
        heldAggregates = heldAggregatesStack.popLast() ?? [:]
    }

    /// 成形后的可恢复体判据：异步、返回 Result、体首条是块标号 0。
    static func isFormedBody(_ function: IRFunction) -> Bool {
        guard function.isAsync, let returnType = function.returnType, case .result = returnType else {
            return false
        }
        if case .markBlock(let id)? = function.body.statements.first {
            return id == 0
        }
        return false
    }

    /// 帧结构的 LLVM 命名类型：字段 0 是续跑站点字，其后按帧槽表顺序排槽。
    static func frameStructName(_ function: IRFunction) -> String {
        "%pini.frame.\(Self.mangle(function.name))"
    }

    static func frameStructDefinition(_ function: IRFunction) -> String {
        let fields = ["i64"] + function.frameSlots.map { $0.type.llvmSpelling }
        return "\(frameStructName(function)) = type { \(fields.joined(separator: ", ")) }"
    }

    /// 成形体的入口帧序：取帧、按帧槽表取槽指针、读并清续跑站点字、按续跑表分派到续跑块。
    private func emitFormedPrologue(_ function: IRFunction) -> String {
        usesTaskFrame = true
        guard let frameType = formedFrameType else { return "" }
        var ir = ""
        let frame = "%de6b.frame"
        ir += " \(frame) = call ptr @pini_task_frame(i64 0)\n"
        ir += " \(frame)_is_null = icmp eq ptr \(frame), null\n"
        ir += " br i1 \(frame)_is_null, label %de6b.frameless, label %de6b.formed.entry\n"
        ir += "de6b.frameless:\n"
        let message = registerStringConstant(
            "Pini runtime error: an async body was entered without a task — dispatch it instead of calling it")
        ir +=
            " "
            + builder.fmtGEP(
                name: "%de6b.panic.msg", aggregate: "[\(message.length) x i8]", base: message.name,
                indices: [0, Self.stringHeaderBytes]) + "\n"
        ir += " call void @pini_panic(ptr %de6b.panic.msg)\n"
        ir += " unreachable\n"
        ir += "de6b.formed.entry:\n"
        for slot in function.frameSlots {
            ir += " %fs_\(slot.slot) = getelementptr \(frameType), ptr \(frame), i64 0, i32 \(slot.slot)\n"
        }
        ir += " %de6b.resume = load i64, ptr \(frame)\n"
        ir += builder.fmtStore(value: "0", type: "i64", ptr: frame) + "\n"
        if function.resumeEntries.isEmpty {
            ir += builder.fmtBr(labelName: "formed.block.0") + "\n"
        } else {
            let cases = function.resumeEntries
                .map { "i64 \($0.site), label %formed.block.\($0.block)" }
                .joined(separator: " ")
            ir += " switch i64 %de6b.resume, label %formed.block.0 [ \(cases) ]\n"
        }
        return ir
    }

    /// 该函数会不会被 `emitTaskSpawn` 接住（`isAsync` 且返回 `Result`）。
    /// 抽成一个函数而非两处各写一遍：帧式的启用条件必须与派发点的进入条件逐字同源，
    /// 否则会出现「派发了但没有帧」或「有帧却从未被派发」这两种都很难查的错配。
    private func isResultReturning(_ function: IRFunction) -> Bool {
        guard let returnType = function.returnType else { return false }
        if case .result = returnType { return true }
        return false
    }

    /// 合成的测试驱动器与入口的符号名（`__` 前缀与 `__given_init_*` 同族：
    /// 它们不是 Pini 级名字，故不经 `mangle`，也 行不通  不进任何用户可见的名字域）。
    static let testDriverName = "__pini_test_driver"

    /// 「把程序基准交给运行时」那条调用；`programBase == nil` 时返空串 ⇒ 产物逐字节不变。
    ///  注意  常量用固定名、地址直取全局（ 行不通  不取临时名）：注入点排在所有 Pini 语句之前，
    /// 一占名字就会把同一程序其余的名字全体推后一位，注入的差异便淹没在改名里。
    private func programBaseSetterIR() -> String {
        guard let base = programBase else { return "" }
        usesProgramBase = true
        let entry = registerStringConstant(base, named: "@.pini_program_base")
        return " call void @pini_set_program_base(ptr \(Self.stringPayloadExpression(entry)))\n"
    }

    /// 合成测试驱动器与进程入口。
    /// 驱动器逐个调用 `|test`（实参按类型注入零值）、累计失败、自己把报告写完并返回失败条数，
    /// 入口把它归一成 0/1 退出码；报告与退出码都由运行中的程序产生，两腿输出才逐字节同序。
    private func emitTestDriver(module: IRModule) -> String {
        // 选中面：给了清单就按清单（**保持清单给的顺序**），否则取模块里全部 `|test`
        // （即模块声明序 —— 与解释器那边 `module.functions` 的过滤同序）。
        let tests: [IRFunction]
        if let selection = testSelection {
            var byName: [String: IRFunction] = [:]
            for function in module.functions where function.isTest {
                byName[function.name] = function
            }
            //  注意  清单里有、模块里没有的名字**静默跳过**而不是崩：清单是从同一个降载结果算的，
            // 对不上只可能是发射器被单独驱动（测试直接构造发射器）。那种情况下少跑一条，
            // 比让整段发射崩掉更容易定位。
            tests = selection.compactMap { byName[$0] }
        } else {
            tests = module.functions.filter { $0.isTest }
        }
        var d = ""

        // 把一个字符串登记为常量并就地取址（`ptr`），返回该 `ptr` 的 SSA 名。
        // 这里不写 `bodyIR`：驱动器单独成段收口（在所有函数之后、常量组之前），
        // 取址指令进本函数的局部缓冲，由调用方按顺序拼进驱动器体。
        func strPtr(_ value: String) -> String {
            let entry = registerStringConstant(value)
            let temp = builder.freshTemp()
            d += " " + builder.fmtGEP(
                name: temp, aggregate: "[\(entry.length) x i8]", base: entry.name,
                indices: [0, Self.stringHeaderBytes]) + "\n"
            return temp
        }

        func printString(_ ptr: String) {
            d += " call i32 (ptr, ...) @printf(ptr @fmt_string, ptr \(ptr))\n"
        }
        func printNewline() {
            d += " call i32 (ptr, ...) @printf(ptr @fmt_newline)\n"
        }

        // 计数器用 `alloca` 而 行不通  不用全局：驱动器是单次调用，槽只活在本帧内，
        // 于是「跨测试的状态」仅剩那两个插槽，可被逐条读清。
        let failsSlot = builder.freshTemp()
        d += "define i32 @\(Self.testDriverName)() {\n"
        d += " \(failsSlot) = alloca i32\n"
        d += " store i32 0, ptr \(failsSlot)\n"
        // 陷阱三槽：每个用例调用前清零；异常长跳后标签格被写成 1，错误箱指针落在第三格。
        let trapSlots = builder.freshTemp()
        d += " \(trapSlots) = alloca { i64, i64, i64 }, align 8\n"
        var wrappers = ""

        // 报告首行、各片段与每条测试名字的取址全排在第一个标签之前（入口块里），故支配其后每个块。
        // 挪到分支之后就成「用未支配的值」。首行正文由调用方给：它是「测试文件: <路径>」与
        // 「测试目标: 模块 …」两形之一，只有命令行知道该用哪一形，发射器不猜。
        let headerPtr = testReportHeader.map { strPtr($0) }
        let passPrefix = strPtr(" \u{2713} ")
        let failPrefix = strPtr(" \u{2717} ")
        let openParen = strPtr("（")
        let closeParen = strPtr("）")
        let colon = strPtr(": ")
        let summaryFormat = strPtr("结果: %d 通过, %d 失败")
        let namePtrs = tests.map { strPtr($0.name) }

        // 结果收集槽：每条测试一份「判定」「位置」与「消息」，用本帧 `alloca` 而非模块级数组 ——
        // 驱动器单次调用，于是跨测试的共享状态只剩那三个插槽，可被逐条读清。
        // 先收后写：测试体里的 `print` 边跑边出，报告全部跑完才打，报告行才不会插进输出中间。
        let outcomeSlots = tests.map { _ in builder.freshTemp() }
        let messageSlots = tests.map { _ in builder.freshTemp() }
        let locationSlots = tests.map { _ in builder.freshTemp() }
        for index in tests.indices {
            d += " \(outcomeSlots[index]) = alloca i32\n"
            d += " \(messageSlots[index]) = alloca ptr\n"
            d += " \(locationSlots[index]) = alloca ptr\n"
        }

        // ── 第一趟：逐个跑、只收集（本趟一条输出都不产生）──────────────────
        for (index, test) in tests.enumerated() {
            // 每条测试前把三个插槽归零。 行不通  不归零的话上一条的失败会**污染**下一条 ——
            // 驱动器问的是「本条跑完之后标志是不是 1」，不是「有没有人为它置过 1」。
            d += " store i32 0, ptr @\(Self.testFailedGlobal)\n"
            d += " store ptr null, ptr @\(Self.testMsgGlobal)\n"
            d += " store ptr null, ptr @\(Self.testLocGlobal)\n"

            // 实参：按声明类型注入零值（与解释器 `zeroValue(forTestParam:)` 同规）。
            var args: [String] = []
            for param in test.params {
                let value = testZeroArgument(for: param.type, output: &d)
                args.append("\(param.type.llvmSpelling) \(value)")
            }
            let retSpelling = test.returnType?.llvmSpelling ?? "void"
            // 逐用例工具帧：用例体放进包装函数，经 `pini_trap_run` 调；陷阱长跳回驱动器，
            // 本用例记失败，下一个用例照常开始。生产构建不生成驱动器，故也没有帧。
            let caseName = "__pini_test_case_\(index)"
            wrappers += "define internal i32 @\(caseName)() {\n"
            wrappers += "entry:\n"
            wrappers += " call \(retSpelling) @\(Self.mangle(test.name))(\(args.joined(separator: ", ")))\n"
            wrappers += " ret i32 0\n"
            wrappers += "}\n\n"
            d += " store { i64, i64, i64 } zeroinitializer, ptr \(trapSlots)\n"
            d += " call i32 @pini_trap_run(ptr @\(caseName), ptr null, ptr null, ptr \(trapSlots))\n"
            let trapTag = builder.freshTemp()
            d += " \(trapTag) = load i64, ptr \(trapSlots)\n"
            let trapped = builder.freshTemp()
            d += " \(trapped) = icmp eq i64 \(trapTag), 1\n"
            let trapLabel = "test.trap.\(builder.freshLabel())"
            let afterLabel = "test.after.\(builder.freshLabel())"
            d += " br i1 \(trapped), label %\(trapLabel), label %\(afterLabel)\n"
            d += "\(trapLabel):\n"
            let errAt = builder.freshTemp()
            d += " \(errAt) = getelementptr { i64, i64, i64 }, ptr \(trapSlots), i32 0, i32 2\n"
            let errBox = builder.freshTemp()
            d += " \(errBox) = load ptr, ptr \(errAt)\n"
            let errText = builder.freshTemp()
            d += " \(errText) = call ptr @pini_error_message(ptr \(errBox))\n"
            d += " store ptr \(errText), ptr @\(Self.testMsgGlobal)\n"
            let trapLocation = strPtr(test.sourceFile)
            d += " store ptr \(trapLocation), ptr @\(Self.testLocGlobal)\n"
            d += " store i32 1, ptr @\(Self.testFailedGlobal)\n"
            d += " call i32 @pini_nominal_release(ptr \(errBox))\n"
            d += " br label %\(afterLabel)\n"
            d += "\(afterLabel):\n"

            let flag = builder.freshTemp()
            let bad = builder.freshTemp()
            let asInt = builder.freshTemp()
            let prev = builder.freshTemp()
            let next = builder.freshTemp()
            let message = builder.freshTemp()
            let location = builder.freshTemp()
            d += " \(flag) = load i32, ptr @\(Self.testFailedGlobal)\n"
            d += " \(bad) = icmp ne i32 \(flag), 0\n"
            d += " \(asInt) = zext i1 \(bad) to i32\n"
            d += " \(prev) = load i32, ptr \(failsSlot)\n"
            d += " \(next) = add i32 \(prev), \(asInt)\n"
            d += " store i32 \(next), ptr \(failsSlot)\n"
            d += " store i32 \(asInt), ptr \(outcomeSlots[index])\n"
            d += " \(message) = load ptr, ptr @\(Self.testMsgGlobal)\n"
            d += " store ptr \(message), ptr \(messageSlots[index])\n"
            d += " \(location) = load ptr, ptr @\(Self.testLocGlobal)\n"
            d += " store ptr \(location), ptr \(locationSlots[index])\n"
        }

        // ── 第二趟：写报告（首行 → 每条 → 收尾）────────────────────────────
        if let headerPtr {
            printString(headerPtr)
            printNewline()
        }
        if tests.isEmpty {
            printString(strPtr(" （未找到 |test 测试函数）"))
            printNewline()
        }

        for (index, _) in tests.enumerated() {
            let value = builder.freshTemp()
            let isBad = builder.freshTemp()
            // 标签名一律加前缀，不能直接用 `freshLabel()` 的裸数值：那个数只是「本函数第几个标签」，
            // 而 LLVM 里裸数字标签是无名值的编号（`5:` 定义第 5 个无名值，`br label %5` 于是成了
            // 前向引用的 label，clang 拒绝整段模块）。本类一律写成 `<族名>.<数>`。
            let passLabel = "test.pass.\(builder.freshLabel())"
            let failLabel = "test.fail.\(builder.freshLabel())"
            let endLabel = "test.end.\(builder.freshLabel())"
            d += " \(value) = load i32, ptr \(outcomeSlots[index])\n"
            d += " \(isBad) = icmp ne i32 \(value), 0\n"
            d += " br i1 \(isBad), label %\(failLabel), label %\(passLabel)\n"
            d += "\(passLabel):\n"
            printString(passPrefix)
            printString(namePtrs[index])
            printNewline()
            d += " br label %\(endLabel)\n"
            d += "\(failLabel):\n"
            printString(failPrefix)
            printString(namePtrs[index])
            // 位置栏：`（文件:行:列）`。与解释器报告同一格同一个串 —— 位置在断言点存下，
            // 指向真正失败的那条语句，而不是用例声明处。
            let location = builder.freshTemp()
            d += " \(location) = load ptr, ptr \(locationSlots[index])\n"
            printString(openParen)
            printString(location)
            printString(closeParen)
            printString(colon)
            // 消息是断言点存下的那个串 —— 与解释器报告里那一格**同一个字符串**
            // （源里的消息字面量），故两腿这一格逐字节相同。
            let message = builder.freshTemp()
            d += " \(message) = load ptr, ptr \(messageSlots[index])\n"
            printString(message)
            printNewline()
            d += " br label %\(endLabel)\n"
            d += "\(endLabel):\n"
        }

        // 收尾行：通过数 = 总数 − 失败数。 注意  这里 行不通  不能用 `printString`（那会把格式当普通串打出来）。
        let totalFails = builder.freshTemp()
        let totalPass = builder.freshTemp()
        d += " \(totalFails) = load i32, ptr \(failsSlot)\n"
        d += " \(totalPass) = sub i32 \(tests.count), \(totalFails)\n"
        d += " call i32 (ptr, ...) @printf(ptr \(summaryFormat), i32 \(totalPass), i32 \(totalFails))\n"
        d += " call i32 (ptr, ...) @printf(ptr @fmt_newline)\n"
        d += " ret i32 \(totalFails)\n"
        d += "}\n\n"

        // 进程入口：把「失败条数」归一成 0/1。解释器那条路的退出码约定 =
        // 「全通过 0 · 存在失败测试 1 · 文件/解析/框架错误 2」，末一条由命令行侧处理。
        let driverResult = builder.freshTemp()
        let nonZero = builder.freshTemp()
        let code = builder.freshTemp()
        d += "define i32 @main() {\n"
        // 测试模式的进程入口同样是注入点：各 `|test` 函数里的 `moduleRoot` 读的是这里交出去的值。
        d += programBaseSetterIR()
        d += " \(driverResult) = call i32 @\(Self.testDriverName)()\n"
        d += " \(nonZero) = icmp ne i32 \(driverResult), 0\n"
        d += " \(code) = select i1 \(nonZero), i32 1, i32 0\n"
        // 测试模式的入口同样是进程收尾点：先清运行时，再把退出码交回 C。
        d += " call void @pini_runtime_cleanup()\n"
        d += " ret i32 \(code)\n"
        d += "}\n\n"
        return d + "\n" + wrappers
    }

    /// 某类型在测试参数注入下的零值文本（LLVM 常量或已取好的 SSA 名）。
    /// 与解释器 `ProgramRunner.zeroValue(forTestParam:)` 逐条同规：整数→0 · 浮点→0.0 · 布尔→false ·
    /// 字符串→空串（不是空指针）· 其它→`null`，`Char` 亦落「其它」：语言里没有空字符，两侧同规矩。
    private func testZeroArgument(for type: IRType, output: inout String) -> String {
        switch type {
        case .i8, .u8, .i32, .i64, .u64, .boolean:
            return "0"
        case .f64:
            return "0.000000e+00"
        case .string:
            let entry = registerStringConstant("")
            let temp = builder.freshTemp()
            output += " " + builder.fmtGEP(
                name: temp, aggregate: "[\(entry.length) x i8]", base: entry.name,
                indices: [0, Self.stringHeaderBytes]) + "\n"
            return temp
        default:
            let spelling = type.llvmSpelling
            return (spelling == "ptr" || spelling.hasSuffix("*")) ? "null" : "zeroinitializer"
        }
    }

    /// 声明一个 Pini 级局部槽，返回它的地址名：普通体（`.none`）发 `alloca`，
    /// 可恢复体（`.resumable`）落帧 —— 体让出等于从栈返回，栈上的槽活不过那次返回。
    /// 地址名由槽名派生而非 `freshTemp()`：取槽代码与引用它的体代码分处两个 buffer，匿名名会前向引用。
    private func declareLocalSlot(named slot: String, spelling: String) -> String {
        guard frameMode == .resumable else {
            slotAllocas += builder.fmtAlloca(name: slot, type: spelling) + "\n"
            return slot
        }
        let address = "%de6b." + slot.dropFirst()
        frameSlotDecls.append((name: address, spelling: spelling))
        return address
    }

    /// 临时缓冲的槽：普通体收在入口块，可恢复体落任务帧 —— 体让出等于从栈返回，栈上的槽活不过那次返回。
    ///  行不通  就地发：循环体里的那一格每轮向栈要一次，栈到函数返回才还，长循环按迭代数吃满栈。
    private func entryAlloca(name: String, type: String) {
        guard frameMode == .resumable else {
            slotAllocas += builder.fmtAlloca(name: name, type: type) + "\n"
            return
        }
        frameSlotDecls.append((name: name, spelling: type))
    }

    /// 声明一个值变量的槽：被闭包捕获的那一族走堆槽，其余照旧（栈 alloca / 帧槽）。
    /// 捕获必须上堆，因为闭包 env 存的就是这个槽的地址，而闭包可能比创建帧活得久 ——
    /// 栈上的槽随帧作废。上堆后帧与闭包读写同一个盒；堆槽不登记释放，寿命归闭包。
    private func declareValueSlot(named slot: String, spelling: String, captured: Bool) -> String {
        guard captured, frameMode != .resumable else {
            return declareLocalSlot(named: slot, spelling: spelling)
        }
        usesCapturedSlots = true
        let sizeEnd = builder.freshTemp()
        bodyIR += builder.fmtGEP(name: sizeEnd, aggregate: spelling, base: "null", indices: [1]) + "\n"
        let sizeTemp = builder.freshTemp()
        bodyIR += " \(sizeTemp) = ptrtoint ptr \(sizeEnd) to i64\n"
        let raw = builder.freshTemp()
        bodyIR += " \(raw) = call ptr @pini_slot_alloc(i64 \(sizeTemp))\n"
        let typed = raw
        return typed
    }

    /// 帧序：取帧 → 读续跑点并清零 → **按声明顺序**取槽 → 按续跑点分派。
    /// - Returns: 一段**完整**的 IR 文本（自带终结指令），由调用方排在函数体之前。
    private func emitFramePrologue() -> String {
        usesTaskFrame = true
        var ir = ""
        let frame = "%de6b.frame"
        ir += " \(frame) = call ptr @pini_task_frame(i64 0)\n"
        // 没有当前任务就没有帧可依，而没帧的体连一块局部变量都放不下 ⇒ 响亮拒绝，不静默降级。
        // `.result` 异步体只该经派发进入（`emitTaskSpawn`），走到这里说明有人绕过了派发；
        // `=> ()` 的直呼不在帧式之内（见 `frameMode` 的赋值处），其既有行为不受影响。
        ir += " \(frame)_is_null = icmp eq ptr \(frame), null\n"
        ir += " br i1 \(frame)_is_null, label %de6b.frameless, label %de6b.alloc\n"
        ir += "de6b.frameless:\n"
        //  注意  这里**不能**用 `emitStringConstant`：它把取串的 GEP 写进 `bodyIR`，而帧序排在体之前
        // ⇒ 那个 GEP 会落在**不支配**帧序块的另一个块里，IR 非法。故只登记常量、自己发 GEP。
        let message = registerStringConstant(
            "Pini runtime error: an async body was entered without a task — dispatch it instead of calling it")
        ir +=
            " "
            + builder.fmtGEP(
                name: "%de6b.panic.msg", aggregate: "[\(message.length) x i8]", base: message.name,
                indices: [0, Self.stringHeaderBytes]) + "\n"
        ir += " call void @pini_panic(ptr %de6b.panic.msg)\n"
        ir += " unreachable\n"
        ir += "de6b.alloc:\n"
        let resumePoint = "%de6b.resume.point"
        ir += " \(resumePoint) = load i64, ptr \(frame)\n"
        // 读完即清零 ⇒ 体在本次进入之后要么写下新的续跑点（再让出），要么让它保持 0（真跑完）。
        // wrapper 正是靠「跑完之后这个字是不是 0」区分两态 —— 不必再加一个标志字。
        ir += builder.fmtStore(value: "0", type: "i64", ptr: frame) + "\n"
        for decl in frameSlotDecls {
            ir += " \(decl.name) = call ptr @pini_task_slot(i64 \(slotSizeExpression(decl.spelling)))\n"
        }
        let resumed = "%de6b.resumed"
        ir += " \(resumed) = icmp ne i64 \(resumePoint), 0\n"
        ir += " br i1 \(resumed), label %de6b.dispatch, label %de6b.body\n"
        ir += "de6b.dispatch:\n"
        if yieldPointCount == 0 {
            ir += " br label %de6b.body\n"
        } else {
            let cases = (1...yieldPointCount).map { "i64 \($0), label %de6b.resume.\($0)" }
            ir += " switch i64 \(resumePoint), label %de6b.body [ \(cases.joined(separator: " ")) ]\n"
        }
        return ir
    }

    /// 某个 LLVM 类型的字节数，写成 IR 常量表达式。
    /// 本仓没有「类型 → 字节数」的通用能力（容器元素表只枚举有限类型、聚合一律拒绝），
    /// 在 Swift 侧另算布局一旦与 LLVM 不一致，帧里就是错位的槽：不崩溃，只是值进出错误地址。
    private func slotSizeExpression(_ spelling: String) -> String {
        "ptrtoint (ptr getelementptr (\(spelling), ptr null, i64 1) to i64)"
    }

    // MARK: - 语句

    /// 进入一个块作用域：压一层清理帧，跑完语句后按登记顺序逆序执行。
    /// `seed` 预置那些声明代码早于本块发射的条目：`for … in` 的元素绑定先于体 alloca，
    /// 故它们属于体块的帧，尽管并不是块内的语句。
    private func emitBlock(_ block: IRBlock, seeding seed: [CleanupEntry] = []) {
        let frameBase = pendingCleanup.count
        pendingCleanup.append(seed)
        blockDepth += 1
        defer { blockDepth -= 1 }
        // 语句位置按块下标取；嵌套块进出时外层语句的位置必须还原，否则内层末句的位置会留给外层。
        let outerLocation = currentStatementLocation
        defer { currentStatementLocation = outerLocation }
        for (index, statement) in block.enumerated() {
            if terminated {
                var isMarker = false
                if case .markBlock = statement { isMarker = true }
                if !isMarker { break }
            }
            if let location = block.position(at: index) { currentStatementLocation = location }
            emitStatement(statement)
        }
        // 终止路径（panic · return · break · continue）已在跳转前发过自己那一份副本，块尾不可达
        // ⇒ 弃帧。根帧（`frameBase == 0`）属于函数顶层作用域，不弹；它的清理已在这里执行完。
        if terminated {
            if frameBase > 0 { _ = pendingCleanup.removeLast() }
        } else {
            emitCleanup(downTo: frameBase)
            if frameBase > 0 { _ = pendingCleanup.removeLast() }
        }
    }

    /// 由内向外、每帧逆序执行到 `base`（含两端），不弹栈：终止路径与块尾是两条运行路径，
    /// 各发一份。`defer` 体与局部释放共用这一条栈 —— 登记顺序即源码顺序，逆序即退出次序。
    private func emitCleanup(downTo base: Int) {
        guard base < pendingCleanup.count else { return }
        let wasTerminated = terminated
        terminated = false
        for frame in pendingCleanup[base...].reversed() {
            for entry in frame.reversed() {
                if terminated { break }
                switch entry {
                case .release(let handle):
                    let loaded = builder.freshTemp()
                    bodyIR +=
                        builder.fmtLoad(
                            name: loaded, type: handle.typeSpelling, ptr: handle.slot
                        ) + "\n"
                    releaseCounted(
                        IRValue(llvmType: handle.type.llvmTag, ssaName: loaded), type: handle.type)
                case .releaseAggregate(let handle):
                    let loaded = builder.freshTemp()
                    bodyIR +=
                        builder.fmtLoad(
                            name: loaded, type: handle.typeSpelling, ptr: handle.slot
                        ) + "\n"
                    releaseAggregateMembers(
                        IRValue(llvmType: handle.type.llvmTag, ssaName: loaded), type: handle.type)
                case .deferBody(let body):
                    for statement in body {
                        if terminated { break }
                        emitStatement(statement)
                    }
                }
            }
        }
        terminated = wasTerminated
    }

    /// 一条退出时要执行的动作：还一份份额、逐成员还一个聚合，或跑一段 `defer` 体。
    private enum CleanupEntry {
        case release(ReleasedHandle)
        case releaseAggregate(ReleasedAggregate)
        case deferBody(IRBlock)
    }

    /// 每个打开的块一层，元素按登记顺序。根帧（函数体那一层）由块尾自己执行。
    private var pendingCleanup: [[CleanupEntry]] = []

    /// 持有引用计数句柄一份份额的局部量，随所在块退出而释放。
    /// `slot` 与拼写在登记时就快照下来，故之后同名的重新声明
    /// 不会经错误的槽去释放。
    private struct ReleasedHandle {
        let slot: String
        let typeSpelling: String
        let type: IRType
    }

    /// 一个持有聚合份额的槽：退出时按成员名单逐个归还，`Optional` / `Result` 只看选中那一格。
    private struct ReleasedAggregate {
        let slot: String
        let typeSpelling: String
        let type: IRType
    }

    /// 把一个新声明的本地推进当前清理帧：退出时还掉它那一份。
    ///  注意  这是翻译，不是决策 —— 「这个槽持有份额」由 `allocVar` 的类型与 `IRType.shareClass` 给出。
    /// 同帧同槽只登记一次：遮蔽后的重声明会让名字重复，双释放会多扣一份（use-after-free）。
    private func ownSlot(_ slot: String, type: IRType) {
        if frameMode == .formed && blockDepth <= 1 { return }
        guard !pendingCleanup.isEmpty else { return }
        let frame = pendingCleanup.count - 1
        guard !pendingCleanup[frame].contains(where: { entry in
            switch entry {
            case .release(let handle): return handle.slot == slot
            case .releaseAggregate(let handle): return handle.slot == slot
            case .deferBody: return false
            }
        }) else { return }
        if case .aggregate = type.shareClass, type.holdsAShare {
            pendingCleanup[frame].append(
                .releaseAggregate(
                    ReleasedAggregate(slot: slot, typeSpelling: type.llvmSpelling, type: type)))
            return
        }
        guard releaseSymbol(for: type) != nil else { return }
        pendingCleanup[frame].append(
            .release(ReleasedHandle(slot: slot, typeSpelling: type.llvmSpelling, type: type))
        )
    }

    /// 提前归还槽里那一份：与块尾清理走同一条通道，聚合一族逐成员还，句柄族调销毁符号。
    private func releaseSlotValue(address: String, type: IRType) {
        let loaded = builder.freshTemp()
        if case .aggregate = type.shareClass, type.holdsAShare {
            bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: address) + "\n"
            releaseAggregateMembers(
                IRValue(llvmType: type.llvmTag, ssaName: loaded), type: type)
            return
        }
        guard releaseSymbol(for: type) != nil else { return }
        bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: address) + "\n"
        releaseCounted(IRValue(llvmType: type.llvmTag, ssaName: loaded), type: type)
    }

    /// 把槽从所有清理帧摘掉：它已提前归还，出口再还一次就是双释放。
    private func forgetCleanupSlot(_ slot: String) {
        for frame in pendingCleanup.indices {
            pendingCleanup[frame].removeAll { entry in
                switch entry {
                case .release(let handle): return handle.slot == slot
                case .releaseAggregate(let handle): return handle.slot == slot
                case .deferBody: return false
                }
            }
        }
    }

    /// 该槽是否在本函数的清理帧里。只有登记过的槽才持有一份份额，提前归还不能碰借来的槽。
    private func ownsCleanupSlot(_ slot: String) -> Bool {
        pendingCleanup.contains { frame in
            frame.contains { entry in
                switch entry {
                case .release(let handle): return handle.slot == slot
                case .releaseAggregate(let handle): return handle.slot == slot
                case .deferBody: return false
                }
            }
        }
    }

    /// 该类型在退出 / 被覆盖时要调的销毁符号，nil = 本层不释放它。判定来自 `IRType.shareClass`：
    /// 拼写是后端的表示，换表示就会变，而变了的形态是「某族不再释放」。
    ///  注意  `LazyRef` 归在计数族，但其销毁符号尚未登记 —— 契约第 4 节记的缺口，不是它不用释放。
    private static func collectionDestroySymbol(for type: IRType) -> String? {
        switch type.shareClass {
        case .retained(.array), .retained(.slice): return "pini_array_destroy"
        case .retained(.dict): return "pini_dict_destroy"
        case .retained(.set): return "pini_set_destroy"
        case .retained(.lazyRef): return "pini_lazyref_destroy"
        case .retained(.weakRef): return "pini_weak_destroy"
        case .retained(.string), .retained(.char), .retained(.object), .retained(.enumeration),
            .valueBox, .aggregate, .inert:
            return nil
        }
    }

    /// 一个持有者槽在退出 / 被覆盖时要调的释放符号；nil = 该类型不在计数族里。
    /// 容器句柄用 `pini_*_destroy`，名义箱用合成胶水 `__release_*`，两族共用同一条登记通道。
    /// 下游只认符号名，故释放点只问「这个类型要不要释放」，改族别不会漏掉释放点。
    private func releaseSymbol(for type: IRType) -> String? {
        if nominalKindSpelling(type) != nil { return ensureReleaseFunction(for: type) }
        if isRefcountedString(type) {
            usesStringRefcount = true
            return "pini_str_release"
        }
        if case .retained(.char) = type.shareClass {
            usesCharacterShims = true
            return "pini_char_release"
        }
        return Self.collectionDestroySymbol(for: type)
    }

    /// 该类型在发射层是否按字符串参与引用计数：只有 `string`。
    /// `Char` 的指针形态虽然也指向带头串，但值宽是 `i64`、释放走自己的符号 ⇒ 不在本通道。
    private func isRefcountedString(_ type: IRType) -> Bool {
        switch type {
        case .string: return true
        default: return false
        }
    }

    private func emitStatement(_ statement: IRStmt) {
        switch statement {
        case .allocVar(let name, let type, _, let initializer, let adopt):
            if frameMode == .formed, let address = frameSlotPointers[name] {
                if let initializer = initializer {
                    let value = emitExpr(initializer)
                    let stored = applyAdopt(adopt, value, type: type)
                    bodyIR += builder.fmtStore(value: stored.ssaName, type: type.llvmSpelling, ptr: address) + "\n"
                } else if releaseSymbol(for: type) != nil {
                    bodyIR += builder.fmtStore(value: zeroConst(for: type), type: type.llvmSpelling, ptr: address) + "\n"
                }
                scopes[scopes.count - 1][name] = address
                if blockDepth > 1 { ownSlot(address, type: type) }
                return
            }
            let slot = freshSlot(for: name)
            // 片 D：被闭包捕获的变量走**堆槽**（闭包与帧共享同一个盒）。
            let address = declareValueSlot(
                named: slot, spelling: type.llvmSpelling,
                captured: capturedNamesInFunction.contains(name))
            // 绑定的登记排在初始化式求值之后（槽名与 `alloca` 仍在原处，故不相撞的程序 IR 逐字节不变）。
            // `var x = <expr>` 里的 `<expr>` 在旧作用域求值，先登记后求值会让 `var span = span` 读到
            // 自己刚分配、还没写过的槽，后续解引用未初始化指针。同族错误都是遮蔽名字时的「谁先谁后」。
            if let initializer = initializer {
                if frameMode == .resumable, blockDepth == 1, case .join(let awaited, _, .awaits) = initializer {
                    scopes[scopes.count - 1][name] = address
                    emitYieldPoint(awaited: awaited, type: type, produce: .frameSlot(address))
                } else {
                    let value = emitExpr(initializer)
                    scopes[scopes.count - 1][name] = address
                    // 接收动作由中端填（`IRType.adoption(of:)`），这里只翻译：移交 / 拷贝 / 保留，
                    // 顺序必须是「先让新值站住」再 store。
                    let stored = applyAdopt(adopt, value, type: type)
                    bodyIR += builder.fmtStore(value: stored.ssaName, type: type.llvmSpelling, ptr: address) + "\n"
                }
            } else {
                scopes[scopes.count - 1][name] = address
                // 没有初始化式的变量槽必须清零：这种槽会被登记为持有者，退出 / 被覆盖时按计数释放，
                // 而栈 `alloca` 里是垃圾 —— 释放伪指针会在代码段上写，SIGBUS。
                // 零 = `null` =「还没有箱」，释放路径对它是无操作；只对参与计数的类型发这条 store。
                if releaseSymbol(for: type) != nil {
                    bodyIR += builder.fmtStore(value: zeroConst(for: type), type: type.llvmSpelling, ptr: address) + "\n"
                }
            }
            // 新本地握着一份份额：登记进本块清理帧，退出时还掉。
            ownSlot(address, type: type)

        case .storeVar(let name, let type, let value, let adopt, let releaseOld):
            guard let slot = lookupSlot(name) else {
                fatalError("IREmitter: store to undeclared variable '\(name)' (IRLowerer guarantees declarations)")
            }
            // `s = s + a + b`：最左叶就是本槽 ⇒ 把槽里那份引用交给最内层拼接消耗。
            // 这是「循环里累加字符串」从每轮重分配掉到摊还 O(1) 的入口；释放旧值那一步由消耗代替。
            //  注意  待用目标只对本条赋值有效，求值前设、求值后恢复 —— 嵌套赋值不许互相串。
            let outerTarget = pendingSelfAppend
            let outerTaken = selfAppendTaken
            pendingSelfAppend = nil
            selfAppendTaken = false
            if releaseOld, case .string = type, Self.leftmostStringSource(of: value) == name {
                pendingSelfAppend = name
            }
            let lowered = emitExpr(value)
            let consumedOld = selfAppendTaken
            pendingSelfAppend = outerTarget
            selfAppendTaken = outerTaken
            // 三行的顺序就是语义：先让新值站住（注解说的移交 / 拷贝 / 保留），
            // 再释放旧值，最后才写槽。顺序颠倒则 `a = a` 这类自赋值先回收掉新值要读的箱，读已释放内存。
            let stored = applyAdopt(adopt, lowered, type: type)
            // 覆盖点：旧值先还掉。要不要还由中端填的 `releaseOld` 说（借来的槽不会被标成持有者）；
            // 旧份额若已被拼接消耗，这里就不能再发一次释放。
            if releaseOld, !consumedOld, type.holdsAShare {
                let old = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: old, type: type.llvmSpelling, ptr: slot) + "\n"
                releaseCounted(IRValue(llvmType: type.llvmTag, ssaName: old), type: type)
            }
            bodyIR += builder.fmtStore(value: stored.ssaName, type: type.llvmSpelling, ptr: slot) + "\n"

        case .releaseVar(let name, let type):
            guard let slot = lookupSlot(name) else {
                fatalError("IREmitter: release of undeclared variable '\(name)' (IRLowerer guarantees declarations)")
            }
            if frameMode == .formed {
                releaseSlotValue(address: slot, type: type)
                forgetCleanupSlot(slot)
                bodyIR += builder.fmtStore(value: clearedConst(for: type), type: type.llvmSpelling, ptr: slot) + "\n"
                return
            }
            // 与退出清理同一条通道：先按类型还掉当前那一份，再把槽清零，最后从清理帧摘掉。
            // 三步缺一不可 —— 少了摘除，出口会再还一次（双释放）；少了清零，槽里留着已释放的指针。
            // 借来的槽没有份额可还，只清空，否则还掉的是别人的那一份。
            if ownsCleanupSlot(slot) {
                releaseSlotValue(address: slot, type: type)
                forgetCleanupSlot(slot)
            }
            bodyIR += builder.fmtStore(value: clearedConst(for: type), type: type.llvmSpelling, ptr: slot) + "\n"

        case .ifStmt(let label, let condition, let thenBody, let elseBody):
            emitIf(label: label, condition: condition, thenBody: thenBody, elseBody: elseBody)

        case .whileStmt(let condition, let loopBody, let step):
            emitWhile(condition: condition, loopBody: loopBody, step: step)

        case .forInStmt(let pattern, let elementTypes, let kind, let iterable, let body, let step):
            emitForIn(
                pattern: pattern, elementTypes: elementTypes, kind: kind,
                iterable: iterable, body: body, step: step
            )

        case .returnStmt(let value, let adopt):
            // 清理排在返回值站住之后：先求值、留一份，再按登记逆序执行到函数基址。
            // 释放排在求值之前时，`return <局部容器>` 交出的就是已回收的悬垂句柄。
            // `var` 亦非风格：值语义会换掉交出去的值，写成 `let` 则拷贝做了、`ret` 交的仍是原件。
            var returnedValue: IRValue? = value.map { emitExpr($0) }
            if let returnedNode = value, let current = returnedValue {
                // 接收动作来自中端注解；没有声明返回类型时只剩别名点保留 —— 那条路不交值。
                if let returnType = currentReturnType {
                    returnedValue = applyAdopt(adopt, current, type: returnType)
                } else {
                    _ = applyAdopt(
                        irType(of: returnedNode).adoption(of: returnedNode),
                        current, type: irType(of: returnedNode))
                }
            }
            // 返回会放弃所有已开作用域；正常落下的清理已在块尾跑过，
            // 两条路径只有一条可达，故不会重复执行。
            emitCleanup(downTo: cleanupScopeBase)
            if let returnedValue {
                bodyIR += " ret \(builder.printed(returnedValue.llvmType)) \(returnedValue.ssaName)\n"
            } else if currentIsMain {
                // 同 `exit_block` 那条：入口内的显式 `return` 也要在 JIT 仍有效时收尾。
                bodyIR += " call void @pini_runtime_cleanup()\n"
                bodyIR += " ret i32 0\n"
            } else {
                bodyIR += " ret void\n"
            }
            terminated = true

        case .exprStmt(let expr):
            //  重要  `await f()` 独占一行 —— 让出，结果按语言语义**丢弃**。
            //  行不通  少这一支的话，这条路会落到 `emitJoin` 的 `.awaits` 拒绝上 —— 一个本该让出的
            // 位置被当成「写错了」，而它是降载层明文承诺合法的四个位置之一。
            if frameMode == .resumable, blockDepth == 1, case .join(let awaited, let type, .awaits) = expr {
                emitYieldPoint(awaited: awaited, type: type, produce: .discard)
            } else {
                // 值丢在这里，份额也丢在这里：本层新造的箱没有持有位置接管，语句尾就是它的消费点。
                // 借用值不在账上，`releaseHeldTemporary` 对它是无操作。
                releaseHeldTemporary(emitExpr(expr))
            }

        case .deferStmt(let body):
            pendingCleanup[pendingCleanup.count - 1].append(.deferBody(body))

        case .tryStmt(let operand, let errorVar, let handler, let okTarget, let type):
            emitTry(operand: operand, errorVar: errorVar, handler: handler, okTarget: okTarget, type: type)

        case .subscriptStore(let container, let index, let value, let elementType, let adopt):
            emitSubscriptStore(
                container: container, index: index, value: value, elementType: elementType,
                adopt: adopt)

        case .breakStmt(let depth):
            emitBreak(depth: depth)

        case .continueStmt(let depth):
            emitContinue(depth: depth)

        case .panicStmt(let message):
            let rendered = emitStringConstant(message)
            bodyIR += " call void @pini_panic(ptr \(rendered.ssaName))\n"
            bodyIR += " unreachable\n"
            terminated = true

        case .matchStmt(let scrutinee, let cases, let scrutineeType):
            emitMatch(scrutinee: scrutinee, cases: cases, scrutineeType: scrutineeType)

        case .fieldStore(let base, let slot, let value, let fieldType, let adopt, let releaseOld):
            let baseValue = emitExpr(base)
            let loweredValue = emitExpr(value)
            let (aggregate, fieldIndex) = fieldAggregate(of: base, slot: slot)
            let fieldPtr = builder.freshTemp()
            bodyIR += builder.fmtGEP(name: fieldPtr, aggregate: aggregate, base: baseValue.ssaName, indices: [0, fieldIndex]) + "\n"
            //  注意  顺序同 `storeVar`：新值先站住（注解给的接收动作），**再**释放字段旧值，最后写。
            let stored = applyAdopt(adopt, loweredValue, type: fieldType)
            // 字段是持有者：被覆盖前先还旧值；要不要还由 `releaseOld` 说。
            // 旧值可能是 null（无默认值字段刚构造出来）⇒ 容器一族走判空分支，名义一族不必。
            if releaseOld, let callee = releaseCallee(for: fieldType) {
                let old = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: old, type: fieldType.llvmSpelling, ptr: fieldPtr) + "\n"
                emitReleaseCall(
                    callee: callee, valueName: old, spelling: fieldType.llvmSpelling,
                    tag: "w\(builder.freshLabel())")
            }
            bodyIR += builder.fmtStore(value: stored.ssaName, type: fieldType.llvmSpelling, ptr: fieldPtr) + "\n"

        case .captureMarker:
            // 仅作占位标记 —— 捕获由闭包字面量的发射物化（环境槽指针），
            // 这里没有要发的东西。
            break

        case .detachStmt(let inner):
            // `detach` 是剪枝：从父 scope 摘掉、不再由父任务收回，是 fire-and-forget 的唯一合法出口。
            // 它与等待不同 —— 不消费结果，于是没有 `out` 缓冲，也不解构任何东西。
            usesTaskRuntime = true
            let handle = emitExpr(inner)
            guard handle.llvmType == "ptr" else {
                fatalError("IREmitter: detach operand is not a task handle (IRLowerer gates the operand)")
            }
            bodyIR += " call void @pini_task_detach(ptr \(handle.ssaName))\n"

        case .markBlock(let id):
            bodyIR += "formed.block.\(id):\n"
            terminated = false

        case .jumpBlock(let id):
            bodyIR += builder.fmtBr(labelName: "formed.block.\(id)") + "\n"
            terminated = true

        case .branchBlock(let condition, let thenBlock, let elseBlock):
            let condValue = emitExpr(condition)
            bodyIR +=
                builder.fmtCondBr(
                    cond: condValue.ssaName, thenLabelName: "formed.block.\(thenBlock)",
                    elseLabelName: "formed.block.\(elseBlock)") + "\n"
            terminated = true

        case .suspend(let site, let future, let handleVar, let resultVar, let resultType):
            usesTypedTaskRuntime = true
            usesTaskFrame = true
            guard let handleSlot = lookupSlot(handleVar), let resultSlot = lookupSlot(resultVar) else {
                fatalError("IREmitter: suspend refers to variables outside the frame slot table")
            }
            _ = resultType
            let handleValue = emitExpr(future)
            bodyIR += builder.fmtStore(value: handleValue.ssaName, type: "ptr", ptr: handleSlot) + "\n"
            let status = builder.freshTemp()
            bodyIR +=
                " \(status) = call i32 @pini_task_await_typed(ptr \(handleValue.ssaName), ptr \(resultSlot))\n"
            let yields = builder.freshTemp()
            bodyIR += " \(yields) = icmp eq i32 \(status), 2\n"
            bodyIR +=
                builder.fmtCondBr(
                    cond: yields, thenLabelName: "formed.suspend.yield.\(site)",
                    elseLabelName: "formed.suspend.go.\(site)") + "\n"
            bodyIR += "formed.suspend.yield.\(site):\n"
            bodyIR += builder.fmtStore(value: "\(site)", type: "i64", ptr: "%de6b.frame") + "\n"
            let returnSpelling = currentReturnType?.llvmSpelling ?? "void"
            bodyIR += " ret \(returnSpelling) undef\n"
            bodyIR += "formed.suspend.go.\(site):\n"

        case .resumeBind(let site, let handleVar, let resultVar, let resultType):
            usesTypedTaskRuntime = true
            guard let handleSlot = lookupSlot(handleVar), let resultSlot = lookupSlot(resultVar) else {
                fatalError("IREmitter: resumeBind refers to variables outside the frame slot table")
            }
            _ = resultType
            _ = site
            let handleValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: handleValue, type: "ptr", ptr: handleSlot) + "\n"
            let ignored = builder.freshTemp()
            bodyIR +=
                " \(ignored) = call i32 @pini_task_await_typed(ptr \(handleValue), ptr \(resultSlot))\n"
        }
    }

    /// `break`：跳到第 depth 层外帧的 `exit`（1 = 最内层）。帧数不足在运行期 panic，
    /// 与解释器的顶层 break 错误一致 —— 响亮失败，不静默跳过。体块的 defer 先跑；
    /// 带标签的 `if` 出口会记成「有跳转指向」，故其标签必须发射。
    private func emitBreak(depth: Int) {
        if controlStack.count >= depth {
            let frame = controlStack[controlStack.count - depth]
            // break 放弃体作用域（及其嵌套的所有作用域）：defer 体在此执行，
            // 句柄也在此按登记顺序释放。正常迭代在体块尾部做同样的事 ——
            // 两条运行路径，各有一份相同的清理代码。
            emitCleanup(downTo: frame.cleanupBase)
            if !frame.isLoop { breakMergeLabels.insert(frame.exit) }
            bodyIR += builder.fmtBr(labelName: frame.exit) + "\n"
        } else {
            let message = emitStringConstant("Pini runtime error: break outside loop")
            bodyIR += " call void @pini_panic(ptr \(message.ssaName))\n"
            bodyIR += " unreachable\n"
        }
        terminated = true
    }

    /// `continue`：无标签时跳到最内层的续跑目标（有 step 块则为 step 入口，否则为头部）；
    /// 带标签（depth > 1）跳到第 depth 层的头部；不在任何循环内则 panic。体块的 defer 先跑。
    ///  注意  `depth > 1` 会跳过目标循环的 step，而解释器会跑它。
    private func emitContinue(depth: Int) {
        if controlStack.count >= depth {
            let frame = controlStack[controlStack.count - depth]
            // 提前结束本轮迭代同样放弃它持有的作用域，跳转前先清理
            // （与 `emitBreak` 同一契约）。
            emitCleanup(downTo: frame.cleanupBase)
            let target = depth == 1 ? frame.continueTarget : frame.header
            bodyIR += builder.fmtBr(labelName: target) + "\n"
        } else {
            let message = emitStringConstant("Pini runtime error: continue outside loop")
            bodyIR += " call void @pini_panic(ptr \(message.ssaName))\n"
            bodyIR += " unreachable\n"
        }
        terminated = true
    }

    /// 判别式的求值：一般情形就是 `emitExpr(scrutinee)`。
    /// 判别式位是一处可让出的 `await`（可恢复体 · 顶层语句）时，走让出序列并把结果落进帧槽再读回。
    /// 不能用让出序列产出的 SSA 值：体让出等于从栈返回，续跑块由入口 switch 跳入，那个值不支配它。
    private func emitMatchSubject(_ scrutinee: IRExpr, type: IRType) -> IRValue {
        guard frameMode == .resumable, blockDepth == 1,
            case .join(let awaited, _, .awaits) = scrutinee
        else {
            return emitExpr(scrutinee)
        }
        let slot = declareLocalSlot(
            named: "%yield_scrutinee_\(yieldPointCount + 1)", spelling: type.llvmSpelling)
        emitYieldPoint(awaited: awaited, type: type, produce: .frameSlot(slot))
        let loaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: slot) + "\n"
        return IRValue(llvmType: type.llvmTag, ssaName: loaded)
    }

    private func emitMatch(scrutinee: IRExpr, cases: [IRMatchCase], scrutineeType: IRType) {
        //  重要  判别式**只在这里求值一次**（见 `emitMatchSubject`）：四个分派分支拿的都是
        // 同一个已物化的值，不存在「某条分支漏走让出」的缝。
        let subject = emitMatchSubject(scrutinee, type: scrutineeType)
        switch scrutineeType {
        case .optional(let wrapped):
            let aggregate = scrutineeType.llvmSpelling
            emitTaggedMatch(
                scrutineeValue: subject, cases: cases, aggregate: aggregate, tagType: "i64",
                tagFor: { $0.caseName == "some" ? "0" : "1" },
                payloadSpelling: { _, _ in wrapped.llvmSpelling },
                payloadType: { _, _ in wrapped },
                loadTag: { [self] base in
                    let value = builder.freshTemp()
                    bodyIR += " \(value) = extractvalue \(aggregate) \(base), 0\n"
                    return IRValue(llvmType: "i64", ssaName: value)
                },
                loadPayload: { [self] _, base, slot, spelling in
                    let value = builder.freshTemp()
                    bodyIR += " \(value) = extractvalue \(aggregate) \(base), \(slot + 1)\n"
                    return IRValue(llvmType: spelling, ssaName: value)
                }
            )
        case .enumeration(let enumName):
            guard let aggregate = scrutineeType.nominalAggregateSpelling,
                let enumDecl = moduleEnums.first(where: { $0.name == enumName })
            else {
                fatalError("IREmitter: match on unregistered enum (IRLowerer guarantees)")
            }
            emitTaggedMatch(
                scrutineeValue: subject, cases: cases, aggregate: aggregate, tagType: "i32",
                tagFor: { arm in
                    guard let enumCase = enumDecl.cases.first(where: { $0.name == arm.caseName }) else {
                        fatalError("IREmitter: match case '\(arm.caseName)' not in enum decl (IRLowerer guarantees)")
                    }
                    return String(enumCase.tag)
                },
                payloadSpelling: { (arm, slot) in
                    guard let enumCase = enumDecl.cases.first(where: { $0.name == arm.caseName }) else {
                        fatalError("IREmitter: match case '\(arm.caseName)' not in enum decl (IRLowerer guarantees)")
                    }
                    return enumCase.payloadTypes[slot].llvmSpelling
                },
                loadTag: { [self] base in
                    // 标签槽与载荷槽都问布局：标签紧随四格头，载荷从标签之后起。
                    let tagPtr = builder.freshTemp()
                    bodyIR +=
                        builder.fmtGEP(
                            name: tagPtr, aggregate: aggregate, base: base, indices: [0, layout.enumTagSlot])
                        + "\n"
                    let value = builder.freshTemp()
                    bodyIR += builder.fmtLoad(name: value, type: "i32", ptr: tagPtr) + "\n"
                    return IRValue(llvmType: "i32", ssaName: value)
                },
                loadPayload: { [self] _, base, slot, spelling in
                    let fieldPtr = builder.freshTemp()
                    bodyIR +=
                        builder.fmtGEP(
                            name: fieldPtr, aggregate: aggregate, base: base,
                            indices: [0, layout.enumPayloadSlot(of: slot)])
                        + "\n"
                    let value = builder.freshTemp()
                    bodyIR += builder.fmtLoad(name: value, type: spelling, ptr: fieldPtr) + "\n"
                    return IRValue(llvmType: spelling, ssaName: value)
                }
            )
        case .result(let okType, let errorType):
            // Result 判别式：tag 0 = ok、1 = err。ok 载荷在第 1 格、err 载荷在第 2 格，
            // 两侧各按自己的类型取；错误槽不再擦成一个机器字。
            let aggregate = scrutineeType.llvmSpelling
            emitTaggedMatch(
                scrutineeValue: subject, cases: cases, aggregate: aggregate, tagType: "i64",
                tagFor: { $0.caseName == "ok" ? "0" : "1" },
                payloadSpelling: { arm, _ in
                    arm.caseName == "ok" ? okType.llvmSpelling : errorType.llvmSpelling
                },
                payloadType: { arm, _ in arm.caseName == "ok" ? okType : errorType },
                loadTag: { [self] base in
                    let value = builder.freshTemp()
                    bodyIR += " \(value) = extractvalue \(aggregate) \(base), 0\n"
                    return IRValue(llvmType: "i64", ssaName: value)
                },
                loadPayload: { [self] arm, base, _, spelling in
                    let value = builder.freshTemp()
                    bodyIR += " \(value) = extractvalue \(aggregate) \(base), \(arm.caseName == "ok" ? 1 : 2)\n"
                    return IRValue(llvmType: spelling, ssaName: value)
                }
            )
        default:
            // 裸判别式：字面量臂按值比较；通配臂即使没有字面量臂也是活的，
            // 故触发条件是「有字面量臂或有通配臂」。两者都没有 ⇒ 死 match：只为副作用求值、
            // 跳过各臂。 行不通  绝不重复求值判别式 —— `await` 的判别式会派出一个没被 join 的任务。
            if cases.contains(where: { $0.literal != nil }) || cases.contains(where: { $0.caseName == "_" }) {
                emitScalarMatch(scrutineeValue: subject, cases: cases)
            }
        }
        // 判别式若是本层新造的聚合（`some(x)` 之类），分派结束后逐成员归还；绑定变量已各自保留一份。
        releaseHeldTemporary(subject)
    }

    /// 裸值匹配：按源码顺序逐条比值，首个命中者生效（strcmp / fcmp / icmp）；
    /// 枚举用例臂匹配不了裸值，直接跳过；没有通配臂而落空则静默无操作。
    /// `literalArms` 可以为空：只有 `case _:` 的 match 直落 default。
    private func emitScalarMatch(scrutineeValue: IRValue, cases: [IRMatchCase]) {
        let id = builder.freshLabel()
        let endLabel = "match.end.\(id)"
        let defaultLabel = "match.default.\(id)"
        func checkLabel(_ index: Int) -> String { "match.check.\(id).\(index)" }

        let literalArms = cases.enumerated().filter { $0.element.literal != nil }
        let wildcardArm = cases.first { $0.caseName == "_" }

        let entryLabel = literalArms.isEmpty ? defaultLabel : checkLabel(literalArms[0].offset)
        bodyIR += builder.fmtBr(labelName: entryLabel) + "\n"

        for (position, entry) in literalArms.enumerated() {
            let (index, matchCase) = entry
            let armLabel = "match.arm.\(id).\(index)"
            let nextLabel =
                position + 1 < literalArms.count
                ? checkLabel(literalArms[position + 1].offset)
                : defaultLabel
            bodyIR += "\(checkLabel(index)):\n"
            guard let literal = matchCase.literal,
                let comparison = emitLiteralComparison(literal, scrutinee: scrutineeValue)
            else {
                // 运算数不合判别式的值类型 —— 解释器也不会匹配这样的臂，
                // 故跳过而不是硬造一个运算数。
                bodyIR += builder.fmtBr(labelName: nextLabel) + "\n"
                continue
            }
            bodyIR += builder.fmtCondBr(cond: comparison, thenLabelName: armLabel, elseLabelName: nextLabel) + "\n"
            bodyIR += "\(armLabel):\n"
            terminated = false
            scopes.append([:])
            emitBlock(matchCase.body)
            if !terminated {
                bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
            }
            scopes.removeLast()
        }

        bodyIR += "\(defaultLabel):\n"
        terminated = false
        scopes.append([:])
        if let wildcardArm = wildcardArm {
            emitBlock(wildcardArm.body)
        }
        if !terminated {
            bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
        }
        scopes.removeLast()
        bodyIR += "\(endLabel):\n"
        terminated = false
    }

    /// 单个字面量臂与裸判别式值的比较，返回 i1 临时名；运算数不合判别式的
    /// 值类型时返回 nil，由调用方跳过该臂 —— 解释器同样不匹配它，
    /// 硬造运算数只会发出发不出的 IR。
    private func emitLiteralComparison(_ literal: IRMatchLiteral, scrutinee: IRValue) -> String? {
        switch (scrutinee.llvmType, literal) {
        case ("ptr", .string(let value)):
            // 字面量的长度编译期已知，只需读被测值头里的长度：不等即不匹配，等才 `memcmp`。
            // 语义与 `==` 同一条（长度加字节），故 `match` 与 `==` 不会给出相反答案。
            usesMemCmp = true
            let literalValue = emitStringConstant(value)
            let literalLength = Int32(value.utf8.count)
            let slot = builder.freshTemp()
            bodyIR +=
                " \(slot) = getelementptr inbounds i8, ptr \(scrutinee.ssaName), i64 \(Self.stringLenOffset)\n"
            let length = builder.freshTemp()
            bodyIR += " \(length) = load i32, ptr \(slot)\n"
            let sameLength = builder.freshTemp()
            bodyIR += " \(sameLength) = icmp eq i32 \(length), \(literalLength)\n"
            let compareLength = builder.freshTemp()
            bodyIR += " \(compareLength) = select i1 \(sameLength), i32 \(length), i32 0\n"
            let compareLength64 = builder.freshTemp()
            bodyIR += " \(compareLength64) = zext i32 \(compareLength) to i64\n"
            let ordering = builder.freshTemp()
            bodyIR +=
                " \(ordering) = call i32 @memcmp(ptr \(scrutinee.ssaName), ptr \(literalValue.ssaName), i64 \(compareLength64))\n"
            let payloadEqual = builder.freshTemp()
            bodyIR += " \(payloadEqual) = icmp eq i32 \(ordering), 0\n"
            let result = builder.freshTemp()
            bodyIR += " \(result) = and i1 \(sameLength), \(payloadEqual)\n"
            return result
        case (let spelling, .int(let value))
        where spelling == "i8" || spelling == "i32" || spelling == "i64":
            let result = builder.freshTemp()
            bodyIR += " \(result) = icmp eq \(spelling) \(scrutinee.ssaName), \(value)\n"
            return result
        case ("double", .float(let value)):
            let result = builder.freshTemp()
            bodyIR += " \(result) = fcmp oeq double \(scrutinee.ssaName), \(doubleLiteral(value))\n"
            return result
        case ("i1", .boolean(let value)):
            let result = builder.freshTemp()
            bodyIR += " \(result) = icmp eq i1 \(scrutinee.ssaName), \(value ? "true" : "false")\n"
            return result
        default:
            return nil
        }
    }

    /// Optional 与枚举判别式共用的 tag 分派骨架。
    /// 各臂按 tag 比较串成链；臂内的绑定落成带作用域的变量；
    /// 没有臂命中的判别式落到 panic 块。
    private func emitTaggedMatch(
        scrutineeValue: IRValue,
        cases: [IRMatchCase],
        aggregate: String,
        tagType: String,
        tagFor: (IRMatchCase) -> String,
        payloadSpelling: (IRMatchCase, Int) -> String,
        payloadType: (IRMatchCase, Int) -> IRType? = { _, _ in nil },
        loadTag: (String) -> IRValue,
        loadPayload: (IRMatchCase, String, Int, String) -> IRValue
    ) {
        let tag = loadTag(scrutineeValue.ssaName)
        let id = builder.freshLabel()
        let endLabel = "match.end.\(id)"
        let panicLabel = "match.fail.\(id)"
        for (caseIndex, matchCase) in cases.enumerated() {
            let armLabel = "match.arm.\(id).\(caseIndex)"
            let fallthroughLabel =
                caseIndex + 1 < cases.count
                ? "match.next.\(id).\(caseIndex)"
                : panicLabel
            if matchCase.caseName == "_" {
                // 通配臂：无条件命中（降载层保证它是最后一臂，
                // 与解释器的扫描顺序一致）。
                bodyIR += builder.fmtBr(labelName: armLabel) + "\n"
            } else {
                let comparison = builder.freshTemp()
                bodyIR += " \(comparison) = icmp eq \(tagType) \(tag.ssaName), \(tagFor(matchCase))\n"
                bodyIR += builder.fmtCondBr(cond: comparison, thenLabelName: armLabel, elseLabelName: fallthroughLabel) + "\n"
            }

            bodyIR += "\(armLabel):\n"
            scopes.append([:])
            terminated = false
            var bindingCleanup: [CleanupEntry] = []
            for (slot, bindingName) in matchCase.bindings.enumerated() {
                guard let bindingName = bindingName else { continue }
                let spelling = payloadSpelling(matchCase, slot)
                let value = loadPayload(matchCase, scrutineeValue.ssaName, slot, spelling)
                let slotName = freshSlot(for: bindingName)
                entryAlloca(name: slotName, type: spelling)
                // 绑定变量持有一份独立份额：载荷仍属于聚合，聚合（含临时值）在分派结束后归还。
                if let bindingType = payloadType(matchCase, slot), bindingType.holdsAShare {
                    _ = retainCounted(value, type: bindingType)
                    if case .aggregate = bindingType.shareClass {
                        bindingCleanup.append(
                            .releaseAggregate(
                                ReleasedAggregate(
                                    slot: slotName, typeSpelling: spelling, type: bindingType)))
                    } else if releaseSymbol(for: bindingType) != nil {
                        bindingCleanup.append(
                            .release(
                                ReleasedHandle(
                                    slot: slotName, typeSpelling: spelling, type: bindingType)))
                    }
                }
                bodyIR += builder.fmtStore(value: value.ssaName, type: spelling, ptr: slotName) + "\n"
                scopes[scopes.count - 1][bindingName] = slotName
            }
            emitBlock(matchCase.body, seeding: bindingCleanup)
            if !terminated {
                bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
            }
            scopes.removeLast()
            if caseIndex + 1 < cases.count {
                bodyIR += "match.next.\(id).\(caseIndex):\n"
                terminated = false
            }
        }
        bodyIR += "\(panicLabel):\n"
        let message = emitStringConstant("Pini runtime error: match value matched no case")
        bodyIR += " call void @pini_panic(ptr \(message.ssaName))\n"
        bodyIR += " unreachable\n"
        bodyIR += "\(endLabel):\n"
        terminated = false
    }

    /// 下标写的容器求值 + 写回目标（`c[i] = v` 里的 `c`），三种形态各对应一条回写义务。
    /// `.subscriptGet` 走自上而下的独占化链，回写已在链内完成；`.fieldGet` 返回字段指针作写回目标，
    /// 不回写则 COW 分裂出的新句柄没人接住、那次写静默丢失；其余原样 `emitExpr`。`base` 只求值一次。
    private func emitSubscriptContainer(_ container: IRExpr) -> (value: IRValue, writeBack: (ptr: String, spelling: String)?) {
        if case .subscriptGet = container {
            return (emitUniqueContainerHandle(container), nil)
        }
        if case .fieldGet(let baseExpr, let slot, let fieldType) = container {
            let baseValue = emitExpr(baseExpr)
            let (aggregate, fieldIndex) = fieldAggregate(of: baseExpr, slot: slot)
            let fieldPtr = builder.freshTemp()
            bodyIR += builder.fmtGEP(
                name: fieldPtr, aggregate: aggregate, base: baseValue.ssaName,
                indices: [0, fieldIndex]
            ) + "\n"
            let loaded = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: loaded, type: fieldType.llvmSpelling, ptr: fieldPtr) + "\n"
            return (IRValue(llvmType: fieldType.llvmTag, ssaName: loaded), (fieldPtr, fieldType.llvmSpelling))
        }
        return (emitExpr(container), nil)
    }

    /// `pini_*_set` 之后把**新句柄写回字段**（`obj.field[i] = v` 那条链的收尾）。
    ///  行不通  它是那半条链的判据所在：不写回 ⇒ COW 分裂出的新句柄没人接住 ⇒ 那次写静默丢失。
    private func emitSubscriptFieldWriteBack(_ wb: (ptr: String, spelling: String)?, newRaw: String) {
        guard let wb = wb else { return }
        let typed = newRaw
        bodyIR += builder.fmtStore(value: typed, type: wb.spelling, ptr: wb.ptr) + "\n"
    }

    /// 下标写入 `container[index] = value`（COW 契约）：先自上而下拆开嵌套容器
    /// （父独占在前、子在后）；`.load` 值在搬箱前 retain 一份；`pini_*_set` 回的分裂句柄
    /// 必须写回，否则这次写入会静默丢失。
    private func emitSubscriptStore(
        container: IRExpr, index: IRExpr, value: IRExpr, elementType: IRType, adopt: IRAdopt
    ) {
        // 字典写入：键与值各按自身类型装箱；返回的句柄写回所属槽
        // （与 COW 语义对齐）。
        if case .dict(let keyType, let valueType) = irType(of: container) {
            // 嵌套字典目标（`a["k"]["j"] = v`）与数组分支走同一条自顶向下链：
            // 光靠 `emitExpr` 拿句柄会经共享箱写入，静默改掉每一份别名。
            let (containerValue, fieldWriteBack) = emitSubscriptContainer(container)
            let indexValue = emitExpr(index)
            let loweredValue = emitExpr(value)
            let storedValue = applyAdopt(adopt, loweredValue, type: valueType)
            let (keySpelling, keyWidth, keyTag) = arrayElementABI(keyType)
            let (valueSpelling, valueWidth, valueTag) = arrayElementABI(valueType)
            let keyBox = boxValue(indexValue, spelling: keySpelling)
            let valueBox = boxValue(storedValue, spelling: valueSpelling)
            // 键与值同规：别名在这里 retain、临时值在这里销账；`pini_dict_set` 只搬字节。
            adoptElement(index, indexValue, type: keyType)
            let raw = containerValue.ssaName
            let newRaw = builder.freshTemp()
            bodyIR += " \(newRaw) = call ptr @pini_dict_set(ptr \(raw), ptr \(keyBox), i32 \(keyWidth), i32 \(keyTag), ptr \(valueBox), i32 \(valueWidth), i32 \(valueTag))\n"
            if case .load(let name, let slotType) = container, slotType.llvmTag == "%pini_dict*" {
                guard let slot = lookupSlot(name) else {
                    fatalError("IREmitter: dict store to undeclared container '\(name)' (IRLowerer guarantees)")
                }
                let typed = newRaw
                bodyIR += builder.fmtStore(value: typed, type: "%pini_dict*", ptr: slot) + "\n"
            }
            //  重要  字段容器的回写（`obj.d["k"] = v`）：同一字段指针，时序在 `pini_dict_set` 之后。
            emitSubscriptFieldWriteBack(fieldWriteBack, newRaw: newRaw)
            return
        }
        let (elemSpelling, width, elemTag) = arrayElementABI(elementType, allowAggregate: true)
        //  重要  容器求值走统一的 helper —— 它同时交出**字段容器**的写回钩子（`obj.field[i] = v`）。
        let (containerValue, fieldWriteBack) = emitSubscriptContainer(container)
        let indexValue = emitExpr(index)
        let loweredValue = emitExpr(value)
        let storedValue = applyAdopt(adopt, loweredValue, type: elementType)
        let boxPtr = builder.freshTemp()
        entryAlloca(name: boxPtr, type: elemSpelling)
        bodyIR += builder.fmtStore(value: storedValue.ssaName, type: elemSpelling, ptr: boxPtr) + "\n"
        let raw = containerValue.ssaName
        let newRaw = builder.freshTemp()
        bodyIR += " \(newRaw) = call ptr @pini_array_set(ptr \(raw), i32 \(indexValue.ssaName), ptr \(boxPtr), i32 \(width), i32 \(elemTag))\n"
        emitAggregateElementHooks(newRaw, elementType: elementType)
        if case .load(let name, let slotType) = container, slotType.llvmTag == "%pini_array*" {
            guard let slot = lookupSlot(name) else {
                fatalError("IREmitter: subscript store to undeclared container '\(name)' (IRLowerer guarantees declarations)")
            }
            let typed = newRaw
            bodyIR += builder.fmtStore(value: typed, type: "%pini_array*", ptr: slot) + "\n"
        }
        //  重要  字段容器的回写（`obj.field[i] = v`）：**同一个**字段指针，时序在 `pini_array_set` 之后。
        //     行不通  不回写 ⇒ 分裂出的新句柄没人接住 ⇒ 那次写静默丢失（与上面变量槽那条同理）。
        emitSubscriptFieldWriteBack(fieldWriteBack, newRaw: newRaw)
    }

    /// 嵌套容器写入（`m[0][1] = v`）的自顶向下 COW 分裂，返回独占的最内层句柄：
    /// 根的分裂结果写回其槽，内层由 `pini_*_ensure_unique_at` 就地改写，
    /// 每层按族定型（字典分裂还要给键装箱）。
    private func emitUniqueContainerHandle(_ container: IRExpr) -> IRValue {
        switch container {
        case .load(let name, let slotType):
            let handleSpelling = slotType.llvmSpelling
            let value = emitExpr(container)
            let raw = value.ssaName
            let newRaw = builder.freshTemp()
            bodyIR += " \(newRaw) = call ptr @pini_handle_ensure_unique(ptr \(raw))\n"
            let typed = newRaw
            if let slot = lookupSlot(name) {
                bodyIR += builder.fmtStore(value: typed, type: handleSpelling, ptr: slot) + "\n"
            }
            return IRValue(llvmType: handleSpelling, ssaName: typed)
        case .subscriptGet(let inner, let index, let resultType):
            let parent = emitUniqueContainerHandle(inner)
            let parentRaw = parent.ssaName
            let childRaw = builder.freshTemp()
            switch parent.llvmType {
            case "%pini_dict*":
                let keyValue = emitExpr(index)
                let (keySpelling, keyWidth, keyTag) = arrayElementABI(irType(of: index))
                let keyBox = boxValue(keyValue, spelling: keySpelling)
                bodyIR += " \(childRaw) = call ptr @pini_dict_ensure_unique_at(ptr \(parentRaw), ptr \(keyBox), i32 \(keyWidth), i32 \(keyTag))\n"
            default:
                let indexValue = emitExpr(index)
                bodyIR += " \(childRaw) = call ptr @pini_array_ensure_unique_at(ptr \(parentRaw), i32 \(indexValue.ssaName))\n"
            }
            let childSpelling = resultType.llvmSpelling
            let typed = childRaw
            return IRValue(llvmType: childSpelling, ssaName: typed)
        default:
            return emitExpr(container)
        }
    }

    /// `try` 操作数的求值 —— 与 `emitMatchSubject` 同一条理由、同一种做法：语句根部先求值、后分派。
    /// 可让出的操作数走让出序列，结果落帧槽再读回，因为让出点所在块的 SSA 值不支配续跑块。
    ///  行不通  不与判别式合成通用函数：两处分派形态不同（tagged match vs tag→ok/err），能共用的只有求值。
    private func emitTryOperand(_ operand: IRExpr, type: IRType) -> IRValue {
        guard frameMode == .resumable, blockDepth == 1,
            case .join(let awaited, _, .awaits) = operand
        else {
            return emitExpr(operand)
        }
        let slot = declareLocalSlot(
            named: "%yield_operand_\(yieldPointCount + 1)", spelling: type.llvmSpelling)
        emitYieldPoint(awaited: awaited, type: type, produce: .frameSlot(slot))
        let loaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: slot) + "\n"
        // 读回的聚合来自任务体的移交，没有别的持有者 ⇒ 在这里入账，`try` 收尾才还得掉它。
        if type.holdsAShare { holdAggregate(name: loaded, type: type) }
        return IRValue(llvmType: type.llvmTag, ssaName: loaded)
    }

    private func emitTry(operand: IRExpr, errorVar: String, handler: IRBlock, okTarget: String?, type: IRType) {
        guard case .result(_, let errorType) = type else {
            fatalError("IREmitter: tryStmt type is not a Result (IRLowerer guarantees)")
        }
        //  注意  错误变量的槽在让出点**之前**声明 —— 若它落在栈上，续跑路径（入口 `switch` →
        // `de6b.resume.k`）**不支配**它，续跑之后读到的就是一块悬垂地址。故与其余局部槽同规：
        // 走 `declareLocalSlot`（可恢复体里 = 帧槽；普通体里 = `alloca`，形状一字未改）。
        let errSlot = declareLocalSlot(
            named: freshSlot(for: errorVar), spelling: errorType.llvmSpelling)
        scopes[scopes.count - 1][errorVar] = errSlot

        //  重要  `try` 位若是可让出的 `await` ⇒ 走让出序列，结果落帧槽再读回。
        let resultValue = emitTryOperand(operand, type: type)
        // 聚合那份的归属在这里定死：新份额由本层还，借用的不碰。
        //  注意  账本条目要在分派前摘下 —— handler 里的 `return` 会 flush 整层账本，摘下才是各路径各还一次。
        let ownsResult = heldAggregates.removeValue(forKey: resultValue.ssaName) != nil
        let aggregate = resultValue.llvmType
        let tag = builder.freshTemp()
        bodyIR += " \(tag) = extractvalue \(aggregate) \(resultValue.ssaName), 0\n"
        let isOk = builder.freshTemp()
        bodyIR += " \(isOk) = icmp eq i64 \(tag), 0\n"
        let id = builder.freshLabel()
        let okLabel = "try.ok.\(id)"
        let errLabel = "try.err.\(id)"
        let joinLabel = "try.join.\(id)"
        bodyIR += builder.fmtCondBr(cond: isOk, thenLabelName: okLabel, elseLabelName: errLabel) + "\n"

        bodyIR += "\(errLabel):\n"
        scopes.append([:])
        terminated = false
        let errWord = builder.freshTemp()
        bodyIR += " \(errWord) = extractvalue \(aggregate) \(resultValue.ssaName), 2\n"
        // 槽持有一份独立份额：先保留再写。聚合那份由下面逐成员归还抵掉，否则槽里是悬垂指针。
        let storedErr =
            errorType.holdsAShare
            ? retainCounted(IRValue(llvmType: errorType.llvmTag, ssaName: errWord), type: errorType)
            : IRValue(llvmType: errorType.llvmTag, ssaName: errWord)
        bodyIR += builder.fmtStore(value: storedErr.ssaName, type: errorType.llvmSpelling, ptr: errSlot) + "\n"
        // 两条路径各还一次临时聚合：错误侧的 ok 槽未选中，逐成员归还时被 `select` 换成零值 ⇒ 空转。
        if ownsResult { releaseAggregateMembers(resultValue, type: type) }
        emitBlock(handler)
        if !terminated {
            bodyIR += builder.fmtBr(labelName: joinLabel) + "\n"
        }
        scopes.removeLast()

        bodyIR += "\(okLabel):\n"
        terminated = false
        if let okTarget = okTarget {
            guard let okSlot = lookupSlot(okTarget) else {
                fatalError("IREmitter: try ok target '\(okTarget)' undeclared (IRLowerer guarantees the allocation)")
            }
            guard case .result(let okType, _) = type else {
                fatalError("IREmitter: tryStmt type is not a Result (IRLowerer guarantees)")
            }
            let payload = builder.freshTemp()
            bodyIR += " \(payload) = extractvalue \(aggregate) \(resultValue.ssaName), 1\n"
            // 槽持有一份独立份额：先保留再写。借用的聚合靠这一步才有份额，fresh 的那份由下面归还抵掉。
            let stored =
                okType.holdsAShare
                ? retainCounted(
                    IRValue(llvmType: okType.llvmTag, ssaName: payload), type: okType)
                : IRValue(llvmType: okType.llvmTag, ssaName: payload)
            bodyIR +=
                builder.fmtStore(value: stored.ssaName, type: okType.llvmSpelling, ptr: okSlot) + "\n"
        }
        if ownsResult { releaseAggregateMembers(resultValue, type: type) }
        bodyIR += builder.fmtBr(labelName: joinLabel) + "\n"

        bodyIR += "\(joinLabel):\n"
        terminated = false
    }

    private func emitIf(label: String?, condition: IRExpr, thenBody: IRBlock, elseBody: IRBlock?) {
        let cond = emitExpr(condition)
        let id = builder.freshLabel()
        let thenLabel = "if.then.\(id)"
        let endLabel = "if.end.\(id)"
        let elseLabel = elseBody != nil ? "if.else.\(id)" : endLabel
        bodyIR += builder.fmtCondBr(cond: cond.ssaName, thenLabelName: thenLabel, elseLabelName: elseLabel) + "\n"

        // 带标签的 `if` 是可中断帧，故任一支内的 `break 标签` 都跳到 `endLabel`。
        // 它不是 `continue` 的目标，故其续跑标签从不会被读取，都指向 merge 块。
        // 每支各压自己的一帧，`cleanupBase` 因此指向本支。
        let isFrame = label != nil

        bodyIR += "\(thenLabel):\n"
        if isFrame {
            controlStack.append(
                ControlFrame(
                    exit: endLabel, header: endLabel, continueTarget: endLabel, isLoop: false,
                    cleanupBase: pendingCleanup.count
                ))
        }
        scopes.append([:])
        terminated = false
        emitBlock(thenBody)
        let thenTerminated = terminated
        if isFrame { controlStack.removeLast() }
        if !thenTerminated {
            bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
        }
        scopes.removeLast()

        var elseTerminated = false
        if let elseBody = elseBody {
            bodyIR += "\(elseLabel):\n"
            if isFrame {
                controlStack.append(
                    ControlFrame(
                        exit: endLabel, header: endLabel, continueTarget: endLabel, isLoop: false,
                        cleanupBase: pendingCleanup.count
                    ))
            }
            scopes.append([:])
            terminated = false
            emitBlock(elseBody)
            elseTerminated = terminated
            if isFrame { controlStack.removeLast() }
            if !elseTerminated {
                bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
            }
            scopes.removeLast()
        }

        // 只有两支都带 else 且都已 return、又没有 `break` 跳到它时，merge 块才可省：
        // `break` 本身就是终止指令，少了这个判断，标签会被跳转却从未定义。
        let endTargeted = breakMergeLabels.contains(endLabel)
        if elseBody != nil && thenTerminated && elseTerminated && !endTargeted {
            terminated = true
        } else {
            bodyIR += "\(endLabel):\n"
            terminated = false
        }
    }

    /// `while cond: body [step: block]`。step 块夹在体与回边之间，故体内未加标签的
    /// `continue` 落在 step 入口（解释器置 `shouldRunStep = true`）；
    /// 两块里任一 `break` 都直接跳到出口并跳过 step。
    private func emitWhile(condition: IRExpr, loopBody: IRBlock, step: IRBlock?) {
        let id = builder.freshLabel()
        let condLabel = "while.cond.\(id)"
        let bodyLabel = "while.body.\(id)"
        let stepLabel = "while.step.\(id)"
        let stepEndLabel = "while.step.end.\(id)"
        let exitLabel = "while.end.\(id)"

        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        bodyIR += "\(condLabel):\n"
        let cond = emitExpr(condition)
        bodyIR += builder.fmtCondBr(cond: cond.ssaName, thenLabelName: bodyLabel, elseLabelName: exitLabel) + "\n"

        bodyIR += "\(bodyLabel):\n"
        let continueTarget = step != nil ? stepLabel : condLabel
        controlStack.append(ControlFrame(exit: exitLabel, header: condLabel, continueTarget: continueTarget, isLoop: true, cleanupBase: pendingCleanup.count))
        scopes.append([:])
        terminated = false
        emitBlock(loopBody)
        controlStack.removeLast()
        if !terminated {
            bodyIR += builder.fmtBr(labelName: step != nil ? stepLabel : condLabel) + "\n"
        }
        scopes.removeLast()

        if let step = step {
            bodyIR += "\(stepLabel):\n"
            // step 块内未加标签的 continue 落到它自己的末尾
            // （解释器：step 块里的 continue → 下一轮迭代）。
            controlStack.append(ControlFrame(exit: exitLabel, header: condLabel, continueTarget: stepEndLabel, isLoop: true, cleanupBase: pendingCleanup.count))
            scopes.append([:])
            terminated = false
            emitBlock(step)
            controlStack.removeLast()
            if !terminated {
                bodyIR += builder.fmtBr(labelName: stepEndLabel) + "\n"
            }
            scopes.removeLast()
            bodyIR += "\(stepEndLabel):\n"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        }

        // 循环出口恒可达（零次迭代），故无论体是否终止，控制流都能续到这里。
        bodyIR += "\(exitLabel):\n"
        terminated = false
    }

    /// `for (pattern,) in iterable: body [step: block]`：可迭代对象只求值一次，
    /// 长度按族的访问器读出，另用一个隐藏的 i32 下标遍历。每轮重读元素、
    /// 在新的循环作用域里重绑模式；step/break/continue 与 while 同规。
    private func emitForIn(
        pattern: [String],
        elementTypes: [IRType],
        kind: IRForIterableKind,
        iterable: IRExpr,
        body: IRBlock,
        step: IRBlock?
    ) {
        let id = builder.freshLabel()
        let condLabel = "for.cond.\(id)"
        let bodyLabel = "for.body.\(id)"
        let stepLabel = "for.step.\(id)"
        let stepEndLabel = "for.step.end.\(id)"
        let incLabel = "for.inc.\(id)"
        let exitLabel = "for.end.\(id)"

        let iterableValue = emitExpr(iterable)
        let raw = iterableValue.ssaName
        let lenFn: String
        switch kind {
        case .array, .slice: lenFn = "pini_array_len"
        case .set: lenFn = "pini_set_len"
        case .dict: lenFn = "pini_dict_len"
        }
        let len = builder.freshTemp()
        bodyIR += " \(len) = call i32 @\(lenFn)(ptr \(raw))\n"

        let indexSlot = freshSlot(for: "for.index")
        entryAlloca(name: indexSlot, type: "i32")
        bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: indexSlot) + "\n"

        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        bodyIR += "\(condLabel):\n"
        let indexValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: indexValue, type: "i32", ptr: indexSlot) + "\n"
        let inBounds = builder.freshTemp()
        bodyIR += " \(inBounds) = icmp slt i32 \(indexValue), \(len)\n"
        bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: exitLabel) + "\n"

        bodyIR += "\(bodyLabel):\n"
        let continueTarget = step != nil ? stepLabel : incLabel
        controlStack.append(ControlFrame(exit: exitLabel, header: condLabel, continueTarget: continueTarget, isLoop: true, cleanupBase: pendingCleanup.count))
        scopes.append([:])
        terminated = false
        // 模式绑定：每轮一个新槽（循环作用域让上一轮的绑定不可达，
        // 与解释器的每轮 Environment 一致）。
        let indexForBind = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: indexForBind, type: "i32", ptr: indexSlot) + "\n"
        // 元素绑定若是容器句柄，本轮持有一份份额；
        // 收集起来交给体块那一层的释放帧。
        var patternReleases: [CleanupEntry] = []
        for (position, name) in pattern.enumerated() {
            guard name != "_" else { continue }
            let elementType = elementTypes[position]
            let accessor: String
            switch kind {
            case .array, .slice: accessor = "pini_array_get"
            case .set: accessor = "pini_set_at"
            case .dict: accessor = position == 0 ? "pini_dict_key_at" : "pini_dict_val_at"
            }
            let box = builder.freshTemp()
            bodyIR += " \(box) = call ptr @\(accessor)(ptr \(raw), i32 \(indexForBind))\n"
            let spelling = elementType.llvmSpelling
            let loaded = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: loaded, type: spelling, ptr: box) + "\n"
            let slot = freshSlot(for: name)
            slotAllocas += " \(slot) = alloca \(spelling)\n"
            bodyIR += builder.fmtStore(value: loaded, type: spelling, ptr: slot) + "\n"
            scopes[scopes.count - 1][name] = slot
            if Self.collectionDestroySymbol(for: elementType) != nil {
                patternReleases.append(
                    .release(ReleasedHandle(slot: slot, typeSpelling: spelling, type: elementType))
                )
            }
        }
        // 解释器里 step 块共享循环环境（`executeFor` 以 `currentEnv = loopEnv` 跑它），
        // 故模式变量在那里可见 —— `step:` 里的裸 `v` 解析到体块的槽。
        // 这里把同一组绑定交给 step 作用域。
        let patternBindings = scopes[scopes.count - 1]
        emitBlock(body, seeding: patternReleases)
        controlStack.removeLast()
        if !terminated {
            bodyIR += builder.fmtBr(labelName: step != nil ? stepLabel : incLabel) + "\n"
        }
        scopes.removeLast()

        if let step = step {
            bodyIR += "\(stepLabel):\n"
            controlStack.append(ControlFrame(exit: exitLabel, header: condLabel, continueTarget: stepEndLabel, isLoop: true, cleanupBase: pendingCleanup.count))
            scopes.append(patternBindings)
            terminated = false
            emitBlock(step)
            controlStack.removeLast()
            if !terminated {
                bodyIR += builder.fmtBr(labelName: stepEndLabel) + "\n"
            }
            scopes.removeLast()
            bodyIR += "\(stepEndLabel):\n"
            bodyIR += builder.fmtBr(labelName: incLabel) + "\n"
        }

        // 下标自增：所有回边（体尾 / continue / step 尾）都汇到这里，
        // 再回到条件测试。
        bodyIR += "\(incLabel):\n"
        let current = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: current, type: "i32", ptr: indexSlot) + "\n"
        let next = builder.freshTemp()
        bodyIR += " \(next) = add i32 \(current), 1\n"
        bodyIR += builder.fmtStore(value: next, type: "i32", ptr: indexSlot) + "\n"
        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"

        bodyIR += "\(exitLabel):\n"
        terminated = false
    }

    // MARK: - 表达式

    /// 求值的唯一出口：先求值，再按中端的表给新份额入账。入账在这里做而不是在各构造点 ——
    /// 构造点有七处，出口只有一个，而漏一处的后果是每次求值都漏一份。
    private func emitExpr(_ expr: IRExpr) -> IRValue {
        let value = emitExprValue(expr)
        if expr.shareEffect == .fresh, irType(of: expr).holdsAShare {
            adoptFreshShare(value, type: irType(of: expr))
        }
        return value
    }

    /// 记下一个刚造出来、还没有持有者的份额。它的去路只有两条：存储位接管（`applyAdopt`），
    /// 或消费位用完归还（`releaseHeldTemporary`）。两条都不走，就是漏一份。
    private func adoptFreshShare(_ value: IRValue, type: IRType) {
        switch type.shareClass {
        case .retained(.string): holdString(value.ssaName)
        case .valueBox, .retained: holdBox(name: value.ssaName, type: type)
        case .aggregate:
            if type.holdsAShare { holdAggregate(name: value.ssaName, type: type) }
        case .inert: break
        }
    }

    private func emitExprValue(_ expr: IRExpr) -> IRValue {
        switch expr {
        case .intConst(let value, let type):
            //  注意  指针类型上不能写整数字面量：`ret ptr 0` 会让**整个模块**被 lli 拒
            // （integer constant must have integer type）⇒ 指针位的零要写成 `null`。
            // 那个零的**含义**就是空指针 —— 「这个句柄没有指向任何东西」。
            if case .pointer = type, value == 0 {
                return IRValue(llvmType: type.llvmTag, ssaName: "null")
            }
            return IRValue(llvmType: type.llvmTag, ssaName: String(value))

        case .floatConst(let value):
            return IRValue(llvmType: "double", ssaName: doubleLiteral(value))

        case .boolConst(let value):
            return IRValue(llvmType: "i1", ssaName: value ? "true" : "false")

        case .stringConst(let value):
            return emitStringConstant(value)

        case .load(let name, let type):
            guard let slot = lookupSlot(name) else {
                fatalError("IREmitter: load of undeclared variable '\(name)' (IRLowerer guarantees declarations)")
            }
            let temp = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: temp, type: type.llvmSpelling, ptr: slot) + "\n"
            return IRValue(llvmType: type.llvmTag, ssaName: temp)

        case .binary(let op, let lhs, let rhs, let type):
            return emitBinary(op: op, lhs: lhs, rhs: rhs, type: type)

        case .shortCircuit(let op, let lhs, let rhs, _):
            return emitShortCircuit(op: op, lhs: lhs, rhs: rhs)

        case .unary(let op, let operand, let type):
            let lowered = emitExpr(operand)
            let temp = builder.freshTemp()
            switch op {
            case .negate:
                if lowered.llvmType == "double" {
                    bodyIR += " \(temp) = fneg double \(lowered.ssaName)\n"
                } else {
                    bodyIR += " \(temp) = sub \(builder.printed(lowered.llvmType)) 0, \(lowered.ssaName)\n"
                }
            case .logicalNot:
                bodyIR += " \(temp) = xor i1 \(lowered.ssaName), 1\n"
            case .bitwiseNot:
                // `~v` 即 `v ^ -1`；运算数是 I32（由降载层保证）。
                bodyIR += " \(temp) = xor \(builder.printed(lowered.llvmType)) \(lowered.ssaName), -1\n"
            case .abs:
                let neg = builder.freshTemp()
                bodyIR += " \(neg) = sub \(builder.printed(lowered.llvmType)) 0, \(lowered.ssaName)\n"
                let cond = builder.freshTemp()
                bodyIR += " \(cond) = icmp slt \(builder.printed(lowered.llvmType)) \(lowered.ssaName), 0\n"
                bodyIR += " \(temp) = select i1 \(cond), \(builder.printed(lowered.llvmType)) \(neg), \(builder.printed(lowered.llvmType)) \(lowered.ssaName)\n"
            case .cast:
                // 源类型取自操作数的 IR 类型，不能只比 llvmType 串：`i8` 同时是 I8 与 U8 的拼写，
                // 靠字符串分不出符号性，会让零扩展误发成符号扩展。
                let source = irType(of: operand)
                let target = type
                if source.llvmSpelling == target.llvmSpelling { return lowered }
                let opcode: String
                if source.llvmSpelling == "double" {
                    opcode = target.isUnsignedIRType ? "fptoui" : "fptosi"
                } else if target.llvmSpelling == "double" {
                    opcode = source.isUnsignedIRType ? "uitofp" : "sitofp"
                } else if target.integerBitWidth > source.integerBitWidth {
                    opcode = source.isUnsignedIRType ? "zext" : "sext"
                } else {
                    opcode = "trunc"
                }
                bodyIR +=
                    " \(temp) = \(opcode) \(source.llvmSpelling) \(lowered.ssaName) to \(target.llvmSpelling)\n"
            }
            return IRValue(llvmType: type.llvmTag, ssaName: temp)

        case .call(let function, let arguments, let returnType):
            // `joinAll([a, b, ...])` 吃的是**句柄数组**而不是一个普通实参：字面量形态直接展开，
            // 免得先建一个数组再拆回来。
            if function == "joinAll" {
                return emitJoinAll(arguments: arguments, returnType: returnType)
            }
            // 同步原语：构造与带锁调用各展开成运行时段符号；原子成员调用按接收者类型识别。
            if function == "Mutex", arguments.isEmpty, returnType == .mutex {
                return emitMutexNew()
            }
            if let returnType, arguments.count == 1,
                (function == "AtomicI32" && returnType == .atomicI32)
                    || (function == "AtomicI64" && returnType == .atomicI64)
                    || (function == "AtomicBool" && returnType == .atomicBool)
            {
                return emitAtomicNew(value: arguments[0])
            }
            if function == "withLock", arguments.count == 2,
                arguments[0].staticType == .mutex
            {
                return emitWithLock(lock: arguments[0], closure: arguments[1])
            }
            if ["load", "loadBool", "store", "add", "cas"].contains(function),
                let receiverType = arguments.first?.staticType,
                receiverType == .atomicI32 || receiverType == .atomicI64
                    || receiverType == .atomicBool
            {
                return emitAtomicMemberCall(
                    function: function, arguments: arguments, returnType: returnType)
            }
            // 通道与条件变量：构造、成员与多路等待自由函数。
            if function == "Chan", let type = returnType, case .chan(let element) = type {
                return emitChanNew(element: element, capacityArg: arguments.first)
            }
            if function == "Condvar", arguments.isEmpty, returnType == .condvar {
                return emitCondvarNew()
            }
            if function.hasPrefix("Chan."), arguments.count >= 1 {
                return emitChanMemberCall(
                    function: function, arguments: arguments, returnType: returnType)
            }
            if function.hasPrefix("Condvar."), arguments.count >= 1 {
                return emitCondvarMemberCall(function: function, arguments: arguments)
            }
            if function == "select", arguments.count == 2, let type = returnType {
                return emitChanSelect(channels: arguments[0], timeout: arguments[1], type: type)
            }
            let args = arguments.map { emitExpr($0) }
            // 异步被调者的调用点就是派发点：判据取被调者自己的 `isAsync`，不取类型。
            // 调用节点上带的是体协议（`Result`，被调方真的返回什么），句柄类型只活在签名表里 ——
            // 于是「这次调用是不是派发」只有函数自己的事实能回答。
            if let callee = moduleFunctions[Self.mangle(function)], callee.isAsync,
                let bodyReturn = callee.returnType, case .result = bodyReturn
            {
                // 派发不走借用：帧把实参整体搬走，名义箱那份 +1 就此归任务 ⇒ 调用点一条也不还。
                return emitTaskSpawn(
                    callee: callee, mangled: Self.mangle(function), args: args,
                    argEffects: arguments.map(\.shareEffect))
            }
            // `F64(x)` 是一条指令而不是符号：落到 `call @F64` 会引用未定义的值，
            // 而命令照样以 0 退出。double 原样交出，整型用 sitofp 拓宽。
            if function == "F64", args.count == 1 {
                let operand = args[0]
                if operand.llvmType == "double" { return operand }
                let temp = builder.freshTemp()
                bodyIR += " \(temp) = sitofp \(builder.printed(operand.llvmType)) \(operand.ssaName) to double\n"
                return IRValue(llvmType: "double", ssaName: temp)
            }

            // `append` 以具名调用到达发射器而非专门节点，解释器则由运行时段应答。
            // 这里接到数组族的符号上，元素 ABI 表与 `pini_array_set` 共用。
            if function == "Array.append" {
                let elementType: IRType
                if case .array(let element)? = returnType {
                    elementType = element
                } else if case .slice(let element)? = returnType {
                    elementType = element
                } else {
                    fatalError(
                        "IREmitter: the builtin array append needs a receiver plus one element and an array/slice result (IRLowerer guarantees)"
                    )
                }
                return emitArrayAppend(
                    receiver: args[0], elementNode: arguments[1], elementValue: args[1],
                    elementType: elementType)
            }

            // `last` / `pop` 同走这条命名调用通道：返回值是接收者里的元素，而运行时只有
            // `pini_array_get` 能读它 —— 空数组的终止就落在那条负下标判定上。
            // 接收者只借一次：临时数组在读完元素后当场还，元素自己那一份已由发射层留住。
            if function == "Array.last", args.count == 1, let elementType = returnType {
                defer { releaseOperand(arguments[0], args[0]) }
                return emitArrayLast(receiver: args[0], elementType: elementType)
            }
            if function == "Array.pop", args.count == 1, let resultType = returnType {
                guard case .tuple(_, let fields) = resultType, fields.count == 2 else {
                    fatalError(
                        "IREmitter: the builtin array pop needs a two-field tuple result (IRLowerer guarantees)"
                    )
                }
                defer { releaseOperand(arguments[0], args[0]) }
                return emitArrayPop(
                    receiver: args[0], elementType: fields[1], resultType: resultType)
            }

            if function == "Dictionary.toArray", args.count == 1, let resultType = returnType {
                defer { releaseOperand(arguments[0], args[0]) }
                return emitDictionaryToArray(receiver: args[0], resultType: resultType)
            }
            if function == "Set.toArray", args.count == 1, let resultType = returnType {
                defer { releaseOperand(arguments[0], args[0]) }
                return emitSetToArray(receiver: args[0], resultType: resultType)
            }
            if function == "Slice.toArray", args.count == 1, let resultType = returnType {
                defer { releaseOperand(arguments[0], args[0]) }
                let copied = builder.freshTemp()
                bodyIR += " \(copied) = call ptr @pini_slice_to_array(ptr \(args[0].ssaName))\n"
                return IRValue(llvmType: resultType.llvmTag, ssaName: copied)
            }

            // `joinWithin(future, ms)` 是三槽 join 的带时限形态：超时归约为取消在运行时做，
            // 调用点只多传一个毫秒值。
            if function == "joinWithin", args.count == 2 {
                guard let type = returnType, case .result(let okType, _) = type else {
                    fatalError(
                        "IREmitter: joinWithin needs a Result return type (IRLowerer guarantees)")
                }
                return emitJoinWithin(
                    handle: args[0], timeout: args[1], type: type, okType: okType)
            }

            // 变参尾的实参要在调用点按 C 的默认实参提升改写形状；固定前缀原样传。
            let variadic = variadicForeignFunctions[Self.mangle(function)]
            let argList: String
            if let variadic {
                argList = emitVariadicArguments(
                    arguments: arguments, values: args, fixedCount: variadic.fixedCount)
            } else {
                argList = args.map { "\(builder.printed($0.llvmType)) \($0.ssaName)" }
                    .joined(separator: ", ")
            }
            // 字符内建由解释器侧的 `RuntimeOps.characterBuiltins` 按名回答，这里接到 `pini_<名字>` 运行时段上；
            // 表即白名单，与降载侧同一条规矩 ⇒ 不存在「降下来了却没人答」的名字。
            //  行不通  谓词不用 C 的 `_Bool`（零扩展的 i8）而回 `i32`：本层 Bool 是 i1，收敛在这里显式做掉。
            if BuiltinSurface.character.contains(function) {
                usesCharacterShims = true
                // 临时入口的 C 符号保持下划线命名；其余字符内建由语言名直出 `pini_<名字>`。
                let symbol: String
                switch function {
                case "tempUtf8Bytes": symbol = "pini_temp_utf8_bytes"
                case "tempByteToInt": symbol = "pini_temp_byte_to_int"
                case "tempIntToByte": symbol = "pini_temp_int_to_byte"
                default: symbol = "pini_\(function)"
                }
                let result: IRValue
                switch function {
                case "chars", "tempUtf8Bytes":
                    let temp = builder.freshTemp()
                    bodyIR += " \(temp) = call ptr @\(symbol)(\(argList))\n"
                    result = IRValue(llvmType: "%pini_array*", ssaName: temp)
                case "tempByteToInt":
                    let temp = builder.freshTemp()
                    bodyIR += " \(temp) = call i32 @\(symbol)(\(argList))\n"
                    result = IRValue(llvmType: "i32", ssaName: temp)
                case "tempIntToByte":
                    let temp = builder.freshTemp()
                    bodyIR += " \(temp) = call i8 @\(symbol)(\(argList))\n"
                    result = IRValue(llvmType: "i8", ssaName: temp)
                case "chr":
                    let temp = builder.freshTemp()
                    bodyIR += " \(temp) = call i64 @\(symbol)(\(argList))\n"
                    result = IRValue(llvmType: "i64", ssaName: temp)
                case "ord":
                    let temp = builder.freshTemp()
                    bodyIR += " \(temp) = call i32 @\(symbol)(\(argList))\n"
                    result = IRValue(llvmType: "i32", ssaName: temp)
                default:
                    let raw = builder.freshTemp()
                    bodyIR += " \(raw) = call i32 @\(symbol)(\(argList))\n"
                    let flag = builder.freshTemp()
                    bodyIR += " \(flag) = icmp ne i32 \(raw), 0\n"
                    result = IRValue(llvmType: "i1", ssaName: flag)
                }
                releaseCallArguments(args)
                return result
            }
            // 探测类内建：符号返 `i32`（0/1），此处收敛到 `i1` —— 与谓词同规。
            if function == "exists" || function == "isDir" {
                usesProcessShims = true
                let symbol = function == "exists" ? "pini_exists" : "pini_is_dir"
                let raw = builder.freshTemp()
                bodyIR += " \(raw) = call i32 @\(symbol)(\(argList))\n"
                let flag = builder.freshTemp()
                bodyIR += " \(flag) = icmp ne i32 \(raw), 0\n"
                releaseCallArguments(args)
                return IRValue(llvmType: "i1", ssaName: flag)
            }
            // 建目录：无值，`call void` 收场。与 `writeFile` 的收口同形（那里也只有副作用），
            // 返回值给空拼写，调用点若把它当值用会由语义层先拒。
            if function == "ensureDir" {
                usesProcessShims = true
                bodyIR += " call void @pini_ensure_dir(\(argList))\n"
                releaseCallArguments(args)
                return IRValue(llvmType: "void", ssaName: "")
            }
            // 重命名/替换：同目录临时文件写完后原子改名；同样 `call void` 收场。
            if function == "renameFile" {
                usesProcessShims = true
                bodyIR += " call void @pini_rename_file(\(argList))\n"
                releaseCallArguments(args)
                return IRValue(llvmType: "void", ssaName: "")
            }
            let symbolName: String
            if function == "toCString" {
                usesCStrShim = true
                symbolName = "pini_cstr"
            } else if function == "fromCString" {
                usesCStrRetrieval = true
                symbolName = "pini_str_from_cstr"
            } else if function == IRLowerer.stringHandleMakeName {
                // 句柄位上的 Pini 串：运行时段复制一份并记 +1，指针交给 C。
                // 名字带点 ⇒ 降载层产出，不可能是用户函数。
                usesStringHandleNew = true
                symbolName = "pini_str_handle_new"
            } else if function == "sleep" {
                // `sleep` 是并发内建里**唯一**被降载成一条普通调用、却又必须由后端实现的：
                // 它按片睡、每片查一次取消 ⇒ 落点是原语层的运行时符号，不是 libc 的睡眠
                // （理由见 `PiniRuntime` 里 `pini_sleep` 的注释）。
                usesSleepShim = true
                symbolName = "pini_sleep"
            } else if function == "argv" {
                // 宿主环境查询内建：降载侧按名降成既有 `call` 节点，解释器侧由执行器按名回答，
                // LLVM 侧只差符号本身。接 `pini_argv`（无参、回字符串数组 = `%pini_array*`）。
                usesProcessShims = true
                symbolName = "pini_argv"
            } else if function == "moduleRoot" {
                // 程序基准查询：解释器的答案是 `programBase ?? 进程 CWD`，LLVM 侧由入口注入
                // 同一个值（`pini_set_program_base`），这里取回它，故两通道同一串。
                usesProcessShims = true
                usesModuleRootShim = true
                symbolName = "pini_module_root"
            } else if function == "listDir" {
                // 目录枚举，同上：降载侧在册，LLVM 侧接 `pini_list_dir`
                // （一参 String、回**条目名字**数组，排序与错误语义镜像解释器）。
                usesProcessShims = true
                symbolName = "pini_list_dir"
            } else if function == "cancel" {
                // `Future.cancel()` 降载成一条普通调用；落点是运行时的取消入口，不是同名外部符号。
                usesTaskCancel = true
                symbolName = "pini_task_cancel"
            } else if function == "pini.err.message" {
                // 只由降载层产出（`print(e)` 与 `e.message`）， 行不通  不是语言内建。
                // 名字带点 ⇒ 不可能是合法的 Pini 标识符，与用户函数无从重名。
                usesErrorShims = true
                symbolName = "pini_error_message"
            } else {
                symbolName = Self.mangle(function)
            }
            let callee = "@\(symbolName)"
            if let returnType = returnType {
                let temp = builder.freshTemp()
                let head =
                    variadic.map { "\(returnType.llvmSpelling) \($0.callType)" }
                    ?? returnType.llvmSpelling
                bodyIR += " \(temp) = call \(head) \(callee)(\(argList))\n"
                releaseCallArguments(args)
                let produced = IRValue(llvmType: returnType.llvmTag, ssaName: temp)
                holdCallResult(produced, type: returnType)
                return produced
            }
            let head = variadic.map { "void \($0.callType)" } ?? "void"
            bodyIR += " call \(head) \(callee)(\(argList))\n"
            releaseCallArguments(args)
            return IRValue(llvmType: "void", ssaName: "")

        case .printCall(let argument):
            return emitPrint(argument)

        case .constantEnumText(let enumName, let value):
            return emitConstantEnumText(enumName: enumName, value: value)

        case .closureLiteral(let id, let paramNames, let paramTypes, let returnType, let captures, let body, let type):
            return emitClosureLiteral(
                id: id, paramNames: paramNames, paramTypes: paramTypes,
                returnType: returnType, captures: captures, body: body, type: type
            )

        case .functionValue(let functionName, _):
            return emitFunctionValue(functionName: functionName)

        case .cFunctionAddress(let functionName, _):
            // C 要的是这个函数的符号本身：不包适配器，符号名就是 C 侧会拿到的地址。
            return IRValue(llvmType: "ptr", ssaName: "@\(Self.mangle(functionName))")

        case .indirectCall(let callee, let arguments, let returnType):
            return emitIndirectCall(callee: callee, arguments: arguments, returnType: returnType)

        case .resultConstruct(let isOk, let payload, let type):
            guard case .result(let okType, let errorType) = type else {
                fatalError("IREmitter: resultConstruct type is not a Result (IRLowerer guarantees)")
            }
            let p = emitExpr(payload)
            let aggregate = type.llvmSpelling
            let withTag = builder.freshTemp()
            bodyIR += " \(withTag) = insertvalue \(aggregate) undef, i64 \(isOk ? 0 : 1), 0\n"
            let filled = builder.freshTemp()
            let slotType = isOk ? okType : errorType
            if slotType.holdsAShare {
                _ = retainCounted(p, type: slotType)
                releaseHeldTemporary(p)
            }
            bodyIR +=
                " \(filled) = insertvalue \(aggregate) \(withTag),"
                + " \(slotType.llvmSpelling) \(p.ssaName), \(isOk ? 1 : 2)\n"
            return IRValue(llvmType: aggregate, ssaName: filled)

        case .arrayLiteral(let elements, let type):
            return emitArrayLiteral(elements: elements, type: type)

        case .subscriptGet(let container, let index, let type):
            return emitSubscriptGet(container: container, index: index, type: type)

        case .lenCall(let argument):
            return emitLen(argument)

        case .optionalGet(let container, let index, let type):
            return emitOptionalGet(container: container, index: index, type: type)

        case .optionalConstruct(let isSome, let payload, let type):
            guard case .optional(let wrapped) = type else {
                fatalError("IREmitter: optionalConstruct type is not Optional (IRLowerer guarantees)")
            }
            let aggregate = type.llvmSpelling
            let withTag = builder.freshTemp()
            bodyIR += " \(withTag) = insertvalue \(aggregate) undef, i64 \(isSome ? 0 : 1), 0\n"
            guard isSome, let payload = payload else {
                return IRValue(llvmType: aggregate, ssaName: withTag)
            }
            let p = emitExpr(payload)
            // 聚合持有一份独立份额：先保留，再还掉临时值那一份；借用值不在账上，净效果都是 +1。
            if wrapped.holdsAShare {
                _ = retainCounted(p, type: wrapped)
                releaseHeldTemporary(p)
            }
            let filled = builder.freshTemp()
            bodyIR += " \(filled) = insertvalue \(aggregate) \(withTag), \(builder.printed(p.llvmType)) \(p.ssaName), 1\n"
            return IRValue(llvmType: aggregate, ssaName: filled)

        case .sliceCall(let container, let start, let end, let type):
            return emitSliceCall(container: container, start: start, end: end, type: type)

        case .construct(let type):
            return emitConstruct(type: type)

        case .enumConstruct(let enumName, _, let tag, let payloads, let payloadTypes, let type):
            guard let aggregate = type.nominalAggregateSpelling else {
                fatalError("IREmitter: enumConstruct on non-enum type (IRLowerer guarantees)")
            }
            // 名义箱：分配器写四格头，标签落在头之后的第一格、载荷从下一格起 —— 槽位问布局。
            // 与 `emitMatch` 的 enum 分支同一套偏移。
            let ptr = emitNominalAllocation(aggregate: aggregate, typeID: enumTypeIDs[enumName] ?? 0)
            // 新箱起始 +1；入账由求值出口按效果表统一做。
            let tagPtr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(
                    name: tagPtr, aggregate: aggregate, base: ptr, indices: [0, layout.enumTagSlot])
                + "\n"
            bodyIR += builder.fmtStore(value: String(tag), type: "i32", ptr: tagPtr) + "\n"
            for (index, payload) in payloads.enumerated() {
                let value = emitExpr(payload)
                let fieldPtr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEP(
                        name: fieldPtr, aggregate: aggregate, base: ptr,
                        indices: [0, layout.enumPayloadSlot(of: index)])
                    + "\n"
                // 载荷槽是持有位置 ⇒ 与 `.fieldStore` 同一规：别名（`.load` 出来的名义值）在这里必须 retain，
                // 结构体则深拷贝。裸 store 会让新箱存着旧箱指针却不多一份份额，写前释放旧值便把它收回 ⇒
                // 新箱里悬垂，读出来是「match value matched no case」这类非确定性失败。
                let stored = applyAdopt(
                    payloadTypes[index].adoption(of: payload), value, type: payloadTypes[index])
                bodyIR += builder.fmtStore(value: stored.ssaName, type: payloadTypes[index].llvmSpelling, ptr: fieldPtr) + "\n"
            }
            return IRValue(llvmType: type.llvmTag, ssaName: ptr)

        case .enumTagGet(let value):
            // 判别式按值自身的类型分派：枚举是箱，标签在箱头之后；`Optional` 与 `Result` 是值聚合，
            // 标签是首成员。位宽不一，统一收成 i32 —— 标签只用于比较，取值集合远小于 32 位。
            let subject = emitExpr(value)
            if case .enumeration = value.staticType {
                guard let aggregate = value.staticType?.nominalAggregateSpelling else {
                    fatalError("IREmitter: enumTagGet on enum without aggregate spelling")
                }
                let tagPtr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEP(
                        name: tagPtr, aggregate: aggregate, base: subject.ssaName,
                        indices: [0, layout.enumTagSlot]) + "\n"
                let raw = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: raw, type: "i32", ptr: tagPtr) + "\n"
                return IRValue(llvmType: "i32", ssaName: raw)
            }
            let widened = builder.freshTemp()
            bodyIR += " \(widened) = extractvalue \(builder.printed(subject.llvmType)) \(subject.ssaName), 0\n"
            let narrowed = builder.freshTemp()
            bodyIR += " \(narrowed) = trunc i64 \(widened) to i32\n"
            return IRValue(llvmType: "i32", ssaName: narrowed)

        case .enumPayloadGet(let value, let caseName, let index, let type):
            // 载荷槽同样按族分派。`Result` 的 ok 与错误字各占一槽，故槽位取决于用例名；
            // `Optional` 只有一个载荷，落在标签之后。
            let subject = emitExpr(value)
            if case .enumeration = value.staticType {
                guard let aggregate = value.staticType?.nominalAggregateSpelling else {
                    fatalError("IREmitter: enumPayloadGet on enum without aggregate spelling")
                }
                let fieldPtr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEP(
                        name: fieldPtr, aggregate: aggregate, base: subject.ssaName,
                        indices: [0, layout.enumPayloadSlot(of: index)]) + "\n"
                let loaded = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: fieldPtr) + "\n"
                return IRValue(llvmType: type.llvmTag, ssaName: loaded)
            }
            var slot = index + 1
            if case .result = value.staticType, caseName != "ok" {
                slot = 2
            }
            let loaded = builder.freshTemp()
            bodyIR += " \(loaded) = extractvalue \(builder.printed(subject.llvmType)) \(subject.ssaName), \(slot)\n"
            return IRValue(llvmType: type.llvmTag, ssaName: loaded)

        case .dictLiteral(let entries, let type):
            return emitDictLiteral(entries: entries, type: type)

        case .setLiteral(let elements, let type):
            return emitSetLiteral(elements: elements, type: type)

        case .tupleConstruct(_, let elements, let type):
            let aggregate = type.llvmSpelling
            var assembled = "undef"
            for (index, element) in elements.enumerated() {
                let value = emitExpr(element)
                let elementType = irType(of: element)
                if elementType.holdsAShare {
                    _ = retainCounted(value, type: elementType)
                    releaseHeldTemporary(value)
                }
                let next = builder.freshTemp()
                bodyIR += " \(next) = insertvalue \(aggregate) \(assembled), \(builder.printed(value.llvmType)) \(value.ssaName), \(index)\n"
                assembled = next
            }
            return IRValue(llvmType: aggregate, ssaName: assembled)

        case .tupleIndexGet(let base, let index, let type):
            let baseValue = emitExpr(base)
            let value = builder.freshTemp()
            bodyIR += " \(value) = extractvalue \(builder.printed(baseValue.llvmType)) \(baseValue.ssaName), \(index)\n"
            let extracted = IRValue(llvmType: type.llvmTag, ssaName: value)
            // 成员读是借出：份额仍归元组，接收动作按类别保留或拷贝，这一层不另留一份。
            // 元组是本层造的临时值时先不还：成员还指着它，还掉就悬垂。借用方向宁可漏一条份额。
            if !type.holdsAShare { releaseHeldTemporary(baseValue) }
            return extracted

        case .fieldGet(let base, let slot, let type):
            let baseValue = emitExpr(base)
            let (aggregate, fieldIndex) = fieldAggregate(of: base, slot: slot)
            let fieldPtr = builder.freshTemp()
            bodyIR += builder.fmtGEP(name: fieldPtr, aggregate: aggregate, base: baseValue.ssaName, indices: [0, fieldIndex]) + "\n"
            let value = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: value, type: type.llvmSpelling, ptr: fieldPtr) + "\n"
            return IRValue(llvmType: type.llvmTag, ssaName: value)

        case .stringCase(let isUpper, let receiver):
            let receiverValue = emitExpr(receiver)
            let converted = emitStringCase(isUpper: isUpper, source: receiverValue.ssaName)
            releaseOperand(receiver, receiverValue)
            return converted

        case .stringContains(let receiver, let needle):
            // 契约 §2.9 第 37 条：**字素级**判定。 行不通  旧形状的 `strstr` 是字节查找 ——
            // 分解式 Unicode 下与字素判定分歧（`"café"` 分解式 vs 预组合）。语义在运行时段，
            // 与解释器的 `.stringContains` 同源。
            let receiverValue = emitExpr(receiver)
            let needleValue = emitExpr(needle)
            usesStringShims = true
            let hit = builder.freshTemp()
            bodyIR +=
                " \(hit) = call i32 @pini_string_contains(ptr \(receiverValue.ssaName), "
                + "ptr \(needleValue.ssaName))\n"
            releaseOperand(receiver, receiverValue)
            releaseOperand(needle, needleValue)
            let found = builder.freshTemp()
            bodyIR += " \(found) = icmp ne i32 \(hit), 0\n"
            return IRValue(llvmType: "i1", ssaName: found)

        case .stringSubstring(let receiver, let start, let end):
            // 契约与解释器都按 end（绝对下标）钉；语义（字素 · 负值尾计数 · 双端夹取 · hi≤lo 得空串）与分配
            // 一起交给运行时段，与解释器的 `IRExecutor.stringSubstring` 同源。
            // 发射层自己拼会在调用点发 `alloca i8, len+1`，而循环里的 alloca 到函数返回才回收 ⇒ 吃平方级栈。
            let receiverValue = emitExpr(receiver)
            let startValue = emitExpr(start)
            let endValue = emitExpr(end)
            usesStringShims = true
            let substringResult = builder.freshTemp()
            bodyIR +=
                " \(substringResult) = call ptr @pini_substring(ptr \(receiverValue.ssaName), "
                + "i32 \(startValue.ssaName), i32 \(endValue.ssaName))\n"
            releaseOperand(receiver, receiverValue)
            return IRValue(llvmType: "i8*", ssaName: substringResult)

        case .stringSplit(let receiver, let delim, let type):
            let receiverValue = emitExpr(receiver)
            let delimValue = emitExpr(delim)
            //  注意  本条**必须**置位：委派到运行时段之后，declare 靠这个标志出现。漏了它 ⇒
            // 产物里只有 `call`，没有 `declare` ⇒ clang 报 `use of undefined value '@pini_string_split'`。
            usesStringShims = true
            let parts = emitStringSplit(
                source: receiverValue.ssaName, delim: delimValue.ssaName, type: type)
            releaseOperand(receiver, receiverValue)
            releaseOperand(delim, delimValue)
            return parts

        case .stringTrimLeft(let receiver):
            // 委派给运行时 shim（与 `.stringSubstring` 同一立场）：
            // 只去 U+0020 的规则与分配都归 shim，解释器与本发射器因此不会分叉。
            let receiverValue = emitExpr(receiver)
            usesStringShims = true
            let trimLeftResult = builder.freshTemp()
            bodyIR +=
                " \(trimLeftResult) = call ptr @pini_string_trim_left(ptr \(receiverValue.ssaName))\n"
            releaseOperand(receiver, receiverValue)
            return IRValue(llvmType: "i8*", ssaName: trimLeftResult)

        case .stringTrimRight(let receiver):
            // 与 `.stringTrimLeft` 同一立场。
            let receiverValue = emitExpr(receiver)
            usesStringShims = true
            let trimRightResult = builder.freshTemp()
            bodyIR +=
                " \(trimRightResult) = call ptr @pini_string_trim_right(ptr \(receiverValue.ssaName))\n"
            releaseOperand(receiver, receiverValue)
            return IRValue(llvmType: "i8*", ssaName: trimRightResult)

        case .stringIndexOf(let receiver, let needle):
            // 与 `.stringContains` 同一立场：字素扫描在 shim 里做，
            // 返回首次出现的下标（空针给 0，不存在给 -1）。
            let receiverValue = emitExpr(receiver)
            let needleValue = emitExpr(needle)
            usesStringShims = true
            let indexResult = builder.freshTemp()
            bodyIR +=
                " \(indexResult) = call i32 @pini_string_index_of(ptr \(receiverValue.ssaName), "
                + "ptr \(needleValue.ssaName))\n"
            releaseOperand(receiver, receiverValue)
            releaseOperand(needle, needleValue)
            return IRValue(llvmType: "i32", ssaName: indexResult)

        case .arrayJoin(let receiver, let separator):
            let receiverValue = emitExpr(receiver)
            let separatorValue = emitExpr(separator)
            guard let elementType = irType(of: receiver).arrayElementType
                ?? irType(of: receiver).sliceElementType
            else {
                refuse(
                    node: "arrayJoin", family: .strings,
                    reason: "join 的接收者不是数组或切片，元素类型无从确定")
                return emitStringConstant("")
            }
            let joined = emitArrayJoin(
                array: receiverValue, sep: separatorValue.ssaName, elementType: elementType)
            releaseOperand(receiver, receiverValue)
            releaseOperand(separator, separatorValue)
            return joined

        case .stringConcat(let lhs, let rhs):
            // 临时值链复用：左操作数若是本层刚造出来的串（`a + b + c` 的中间串），把那份引用交给运行时，
            // 它据此就地追加 —— 链式拼接只付最后一次拷贝，中间串不再走「分配 + 整串复制」。
            let lhsRaw = emitExpr(lhs)
            let rhsRaw = emitExpr(rhs)
            // `Char` 参与拼接时先落成 C 串：它是八字节内联值，不能当指针传给 `pini_str_concat`。
            let lhsValue = irType(of: lhs) == .char ? charToCString(lhsRaw) : lhsRaw
            let rhsValue = irType(of: rhs) == .char ? charToCString(rhsRaw) : rhsRaw
            // 落成串之后，`Char` 自己那份份额就用完了：临时值当场归还，变量 / 字段的借用不动。
            if irType(of: lhs) == .char { releaseOperand(lhs, lhsRaw) }
            if irType(of: rhs) == .char { releaseOperand(rhs, rhsRaw) }
            let joined = builder.freshTemp()
            var takesLhs = lhsValue.llvmType == "i8*" && heldStrings.contains(lhsValue.ssaName)
            // 自赋值链的最左叶：`s = s + a + b` 里那次 `load s` 的份额也可以直接交出去。
            //  注意  只有最左叶能消耗 —— 右侧的读仍是借用，消耗它会把还活着的变量清空。
            if irType(of: lhs) == .string, case .load(let source, _) = lhs,
               let pending = pendingSelfAppend, pending == source
            {
                takesLhs = true
                pendingSelfAppend = nil
                selfAppendTaken = true
            }
            // 长度从两边的头里读，不再 `strlen` —— 这是 `a + b + c` 从 O(n²) 掉到 O(n) 的前提。
            //  行不通  退回 `strlen` + 精确分配：每级临时串都要重扫全长，且没有增容余量留给下次追加。
            usesStringBuilders = true
            bodyIR +=
                " \(joined) = call ptr @pini_str_concat(ptr \(lhsValue.ssaName), "
                + "ptr \(rhsValue.ssaName), i32 \(takesLhs ? 1 : 0))\n"
            // 两个操作数到此用完：左操作数是临时串时份额已随调用交出，否则就地还掉。
            if takesLhs {
                claimHeldString(lhsValue)
            } else {
                releaseHeldString(lhsValue)
            }
            releaseHeldString(rhsValue)
            return IRValue(llvmType: "i8*", ssaName: joined)

        case .interpString(let parts):
            return emitInterpString(parts: parts)

        case .lazyRefConstruct(let closure, let type):
            return emitLazyRefConstruct(closure: closure, type: type)

        case .lazyRefValue(let handle, let type):
            return emitLazyRefValue(handle: handle, element: type)

        case .weakRefConstruct(let target, let type):
            return emitWeakRefConstruct(target: target, type: type)

        case .weakRefValue(let handle, let type):
            return emitWeakRefValue(handle: handle, type: type)

        case .unownedRefConstruct(let target, _):
            // 无主引用与目标同一个指针：不装箱、不加计数，原样透传。
            return emitExpr(target)

        case .unownedRefValue(let handle, _):
            // 解引用也不产生指令：存活检查按规范不在编译通道做（对象已销毁即 UB）。
            return emitExpr(handle)

        case .pointerLoad(let pointer, let type):
            return emitPointerLoad(pointer: pointer, element: type)

        case .pointerStore(let pointer, let value, let type):
            return emitPointerStore(pointer: pointer, value: value, element: type)

        case .addressOfVar(let name, let type):
            return emitAddressOfVar(name: name, type: type)

        case .foreignDataAddress(let name, _):
            return IRValue(llvmType: "ptr", ssaName: "@\(IRName.mangle(name))")

        case .printMulti(let arguments):
            return emitPrintMulti(arguments: arguments)

        case .assertCall(let condition, let message):
            return emitAssertCall(condition: condition, message: message)

        case .panicCall(let message):
            return emitPanicCall(message: message)

        case .fileWrite(let path, let content):
            return emitFileWrite(path: path, content: content)

        case .fileAppend(let path, let content):
            return emitFileAppend(path: path, content: content)

        case .fileRead(let path):
            return emitFileRead(path: path)

        case .fileTryWrite(let path, let content):
            return emitFileTryWrite(path: path, content: content)

        case .fileTryAppend(let path, let content):
            return emitFileTryAppend(path: path, content: content)

        case .fileTryRead(let path):
            return emitFileTryRead(path: path)

        case .readLine:
            return emitReadLine()

        case .isAsciiDigit(let argument):
            return emitIsAsciiDigit(argument)

        case .join(let future, let type, let form):
            return emitJoin(future: future, type: type, form: form)

        case .taskCancelled:
            usesTypedTaskRuntime = true
            let raw = builder.freshTemp()
            bodyIR += " \(raw) = call i32 @pini_task_is_cancelled()\n"
            let flag = builder.freshTemp()
            bodyIR += " \(flag) = icmp ne i32 \(raw), 0\n"
            return IRValue(llvmType: "i1", ssaName: flag)

        case .givenInstance(let type):
            // 隐式 `using` 位交出的是默认实例本身（同一地址），不是它的副本。
            return emitGivenBoxPointer(type: type)
        }
    }

    /// libc 调用或运行时 shim 回 NULL 时在这里 panic，而不是把 NULL 往下传：
    /// 否则陷阱发生在 libc 内部，连一条消息都没有。`message` 由调用方给定、不插值 ——
    /// 有些形态折不成常量，且 `readFile` 在读的过程中就可能失败。
    private func emitNullGuard(handle: String, message: String) {
        let failed = builder.freshTemp()
        bodyIR += " \(failed) = icmp eq ptr \(handle), null\n"
        let id = builder.freshLabel()
        let failLabel = "io.fail.\(id)"
        let openLabel = "io.open.\(id)"
        bodyIR += builder.fmtCondBr(cond: failed, thenLabelName: failLabel, elseLabelName: openLabel) + "\n"
        bodyIR += "\(failLabel):\n"
        let text = emitStringConstant(message)
        bodyIR += " call void @pini_panic(ptr \(text.ssaName))\n"
        bodyIR += " unreachable\n"
        bodyIR += "\(openLabel):\n"
    }

    /// `writeFile(path, content)`：一次运行时 shim 调用，与解释器那一臂同样用
    /// Foundation 写整份内容 —— 就地截断、跟随符号链接、写不进就响亮失败。不产出值。
    private func emitFileWrite(path: IRExpr, content: IRExpr) -> IRValue {
        usesFileWrite = true
        let pathValue = emitExpr(path)
        let contentValue = emitExpr(content)
        bodyIR += " call void @pini_write_file(ptr \(pathValue.ssaName), ptr \(contentValue.ssaName))\n"
        releaseOperand(path, pathValue)
        releaseOperand(content, contentValue)
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// `appendFile(path, content)`: 追加到目标末尾；目标不存在则创建（POSIX `"a"`）。
    /// 与写路径一样只发一次运行时调用 —— 路径解析、创建语义与失败形态都在那一侧。
    private func emitFileAppend(path: IRExpr, content: IRExpr) -> IRValue {
        usesFileAppend = true
        let pathValue = emitExpr(path)
        defer { releaseOperand(path, pathValue) }
        let contentValue = emitExpr(content)
        bodyIR += " call void @pini_append_file(ptr \(pathValue.ssaName), ptr \(contentValue.ssaName))\n"
        releaseOperand(content, contentValue)
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// `readFile(path)`：运行时 shim 读整份文件，交回 NUL 结尾、malloc 分配的
    /// UTF-8 C 串，读不到时给 NULL；NULL 经 `emitNullGuard` panic，覆盖打开与读取两段。
    /// 路径按原样传递，由运行时解析。
    private func emitFileRead(path: IRExpr) -> IRValue {
        usesFileRead = true
        let pathValue = emitExpr(path)
        defer { releaseOperand(path, pathValue) }
        let content = builder.freshTemp()
        bodyIR += " \(content) = call ptr @pini_read_file(ptr \(pathValue.ssaName))\n"
        emitNullGuard(handle: content, message: "Pini runtime error: readFile could not read the file")
        // 用 `i8*` 这个标签而非裸 `ptr`：`emitScalarPrint` 按标签把值当 C 串发 %s，
        // 标签退化成 `ptr` 会落进 %d 默认支，打印出地址。
        return IRValue(llvmType: "i8*", ssaName: content)
    }

    /// `tryReadFile(path)`：读全文，失败作为值返回而不陷阱。
    /// 读的成功值占住返回值，错误只能从 out 参数出来；写与追加没有成功值，错误直接是返回值。
    /// 两边都不引线程局部隐状态 —— 那在嵌套调用下会互相覆盖。发射形态刻意线性：无分支、无 phi。
    private func emitFileTryRead(path: IRExpr) -> IRValue {
        usesFileTryRead = true
        let pathValue = emitExpr(path)
        let errSlot = freshSlot(for: "tryread.err")
        entryAlloca(name: errSlot, type: "i64")
        let content = builder.freshTemp()
        bodyIR +=
            " \(content) = call ptr @pini_try_read_file(ptr \(pathValue.ssaName), ptr \(errSlot))\n"
        let errorWord = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: errorWord, type: "i64", ptr: errSlot) + "\n"
        let spelling = IRType.result(
            ok: .string, error: .enumeration(name: "ErrorValue")).llvmSpelling
        let failed = builder.freshTemp()
        bodyIR += " \(failed) = icmp ne i64 \(errorWord), 0\n"
        let tag = builder.freshTemp()
        bodyIR += " \(tag) = select i1 \(failed), i64 1, i64 0\n"
        // 失败侧塞 null：tag 已经是 1，没有读者会去看 ok 槽 —— 但 SSA 要求每个
        // `insertvalue` 都有个操作数，而「留 undef」会让产物依赖一个未定义值的位模式。
        let okPayload = builder.freshTemp()
        bodyIR += " \(okPayload) = select i1 \(failed), ptr null, ptr \(content)\n"
        let withTag = builder.freshTemp()
        bodyIR += " \(withTag) = insertvalue \(spelling) undef, i64 \(tag), 0\n"
        let withPayload = builder.freshTemp()
        bodyIR += " \(withPayload) = insertvalue \(spelling) \(withTag), ptr \(okPayload), 1\n"
        let errPtr = builder.freshTemp()
        bodyIR += " \(errPtr) = inttoptr i64 \(errorWord) to ptr\n"
        let aggregate = builder.freshTemp()
        bodyIR +=
            " \(aggregate) = insertvalue \(spelling) \(withPayload), ptr \(errPtr), 2\n"
        return IRValue(llvmType: spelling, ssaName: aggregate)
    }

    /// `tryWriteFile(path, content)` —— 就地截断写，失败**返回** `err`。
    private func emitFileTryWrite(path: IRExpr, content: IRExpr) -> IRValue {
        usesFileTryWrite = true
        let pathValue = emitExpr(path)
        let contentValue = emitExpr(content)
        let errorWord = builder.freshTemp()
        bodyIR +=
            " \(errorWord) = call i64 @pini_try_write_file(ptr \(pathValue.ssaName), ptr \(contentValue.ssaName))\n"
        return emitUnitTryIOResult(errorWord: errorWord)
    }

    /// `tryAppendFile(path, content)` —— 追加写（目标不存在则创建），失败**返回** `err`。
    private func emitFileTryAppend(path: IRExpr, content: IRExpr) -> IRValue {
        usesFileTryAppend = true
        let pathValue = emitExpr(path)
        let contentValue = emitExpr(content)
        let errorWord = builder.freshTemp()
        bodyIR +=
            " \(errorWord) = call i64 @pini_try_append_file(ptr \(pathValue.ssaName), ptr \(contentValue.ssaName))\n"
        return emitUnitTryIOResult(errorWord: errorWord)
    }

    /// 两个「成功不产生值」的可接住写共用的收尾：`{ i64 tag, {  } ok, i64 err }`。
    /// ok 槽是零宽空结构体，填 `undef` 即可；不编一个字节数当载荷 —— 那只是入参的函数，不是新信息。
    private func emitUnitTryIOResult(errorWord: String) -> IRValue {
        let spelling = IRType.result(
            ok: .tuple(labels: [], fieldTypes: []),
            error: .enumeration(name: "ErrorValue")).llvmSpelling
        let failed = builder.freshTemp()
        bodyIR += " \(failed) = icmp ne i64 \(errorWord), 0\n"
        let tag = builder.freshTemp()
        bodyIR += " \(tag) = select i1 \(failed), i64 1, i64 0\n"
        let withTag = builder.freshTemp()
        bodyIR += " \(withTag) = insertvalue \(spelling) undef, i64 \(tag), 0\n"
        let withPayload = builder.freshTemp()
        bodyIR += " \(withPayload) = insertvalue \(spelling) \(withTag), \(emptyTupleSpelling) undef, 1\n"
        let errPtr = builder.freshTemp()
        bodyIR += " \(errPtr) = inttoptr i64 \(errorWord) to ptr\n"
        let aggregate = builder.freshTemp()
        bodyIR += " \(aggregate) = insertvalue \(spelling) \(withPayload), ptr \(errPtr), 2\n"
        return IRValue(llvmType: spelling, ssaName: aggregate)
    }

    /// 零宽空元组的 LLVM 拼写，取自类型本身而不是手写常量 ——
    /// 手写会与 `IRType.tuple` 的拼法漂移，而漂移方向是产物非法。
    private var emptyTupleSpelling: String {
        IRType.tuple(labels: [], fieldTypes: []).llvmSpelling
    }

    /// `readLine()`：调运行时段的一行读取入口，字节上限按 `IOLimits.maxLineBytes` 传入 ——
    /// 数值属语言契约，运行时段只执行。返回值是计数串（+1），份额归 `fresh`，按 `pini_str_release` 归还。
    private func emitReadLine() -> IRValue {
        usesReadLine = true
        let text = builder.freshTemp()
        bodyIR += " \(text) = call ptr @pini_stdin_read_line(i32 \(IOLimits.maxLineBytes))\n"
        // 用 `i8*` 标签的理由同 `emitFileRead`：`emitScalarPrint` 把它路由到 %s。
        return IRValue(llvmType: "i8*", ssaName: text)
    }

    /// `is_ascii_digit(s)`：取 C 串首字节与 [0x30, 0x39] 比。空串读到的是
    /// NUL 终止符，不做长度检查即为假 —— 与解释器「首字素」规则在 ASCII 域同解。
    private func emitIsAsciiDigit(_ argument: IRExpr) -> IRValue {
        let subject = emitExpr(argument)
        defer { releaseOperand(argument, subject) }
        let byte = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: byte, type: "i8", ptr: subject.ssaName) + "\n"
        let lowerBound = builder.freshTemp()
        bodyIR += " \(lowerBound) = icmp uge i8 \(byte), 48\n"
        let upperBound = builder.freshTemp()
        bodyIR += " \(upperBound) = icmp ule i8 \(byte), 57\n"
        let isDigit = builder.freshTemp()
        bodyIR += " \(isDigit) = and i1 \(lowerBound), \(upperBound)\n"
        return IRValue(llvmType: "i1", ssaName: isDigit)
    }

    /// `panic(message)`：无条件陷阱。测试降载登记本用例失败并退出该用例，下一个照常开始；
    /// 生产构建走 `pini_panic`，不返回、不跑 defer/deinit（终结指令之后的清理段不属于本块）。
    private func emitPanicCall(message: IRExpr) -> IRValue {
        let rendered = emitExpr(message)
        if let exitLabel = currentTestExitLabel {
            let position = currentStatementLocation?.reportPosition ?? currentTestSourceFile ?? ""
            let location = emitStringConstant(position)
            bodyIR += " store ptr \(location.ssaName), ptr @\(Self.testLocGlobal)\n"
            bodyIR += " store ptr \(rendered.ssaName), ptr @\(Self.testMsgGlobal)\n"
            bodyIR += " store i32 1, ptr @\(Self.testFailedGlobal)\n"
            bodyIR += builder.fmtBr(labelName: exitLabel) + "\n"
        } else {
            bodyIR += " call void @pini_panic(ptr \(rendered.ssaName))\n"
            bodyIR += " unreachable\n"
            terminated = true
        }
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// `assert(cond, msg?)`：假支打印消息（缺省用默认文案）后调 noreturn 的 panic；
    /// 断言通过则落下。测试模式把失败记进模块插槽并跳到测试出口，故一次失败不会
    /// 掩掉后续测试；非测试代码仍走陷阱那条路。
    private func emitAssertCall(condition: IRExpr, message: IRExpr?) -> IRValue {
        let cond = emitExpr(condition)
        let passLabel = "assert.pass.\(builder.freshLabel())"
        let failLabel = "assert.fail.\(builder.freshLabel())"
        let endLabel = "assert.end.\(builder.freshLabel())"
        bodyIR += builder.fmtCondBr(cond: cond.ssaName, thenLabelName: passLabel, elseLabelName: failLabel) + "\n"
        bodyIR += "\(failLabel):\n"
        let msg = message ?? .stringConst(value: "assert failed")
        let rendered = emitExpr(msg)
        if let exitLabel = currentTestExitLabel {
            // 顺序即语义：先把位置与消息存好，再置失败事实，最后才离开本函数 ——
            // 反过来的话，驱动器可能读到「已置失败、位置还没写」的中间态。
            let position = currentStatementLocation?.reportPosition ?? currentTestSourceFile ?? ""
            let location = emitStringConstant(position)
            bodyIR += " store ptr \(location.ssaName), ptr @\(Self.testLocGlobal)\n"
            bodyIR += " store ptr \(rendered.ssaName), ptr @\(Self.testMsgGlobal)\n"
            bodyIR += " store i32 1, ptr @\(Self.testFailedGlobal)\n"
            bodyIR += builder.fmtBr(labelName: exitLabel) + "\n"
        } else {
            // 陷阱去向与 `panicStmt` 同规：消息进 stderr、退出码 1、stdout 一个字节不动。
            // 先 `printf` 再 `pini_panic(null)` 会把断言消息塞进程序输出流，并给 stderr 留一个空行。
            bodyIR += " call void @pini_panic(ptr \(rendered.ssaName))\n"
            bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
        }
        bodyIR += "\(passLabel):\n"
        bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
        bodyIR += "\(endLabel):\n"
        return IRValue(llvmType: "void", ssaName: "")
    }

    // MARK: - FFI 指针原语

    /// `load(p)`：按指针类型读，再拓宽成流水线其余部分用来打印的统一整型
    /// （镜像解释器的 `decodePointer` —— U8 符号扩展，U64 读 8 字节）。
    private func emitPointerLoad(pointer: IRExpr, element: IRType) -> IRValue {
        let p = emitExpr(pointer)
        let loaded = builder.freshTemp()
        bodyIR += " \(loaded) = load \(element.llvmSpelling), ptr \(p.ssaName)\n"
        if element.llvmSpelling == "i8" {
            let widened = builder.freshTemp()
            bodyIR += " \(widened) = sext i8 \(loaded) to i64\n"
            return IRValue(llvmType: "i64", ssaName: widened)
        }
        return IRValue(llvmType: element.llvmTag, ssaName: loaded)
    }

    /// `store(p, v)`：窄元素截断写入，镜像解释器的 `encode`
    /// （`Int8(truncatingIfNeeded:)`）。窄化链由值自身的 IR 类型驱动
    /// （I32 写进 *U8 槽会截成 i8）；元素类型是 ABI 权威。
    private func emitPointerStore(pointer: IRExpr, value: IRExpr, element: IRType) -> IRValue {
        let p = emitExpr(pointer)
        var v = emitExpr(value)
        let target = element.llvmSpelling
        if v.llvmType != target {
            if v.llvmType == "i64" {
                if target == "i32" {
                    let narrowed = builder.freshTemp()
                    bodyIR += " \(narrowed) = trunc i64 \(v.ssaName) to i32\n"
                    v = IRValue(llvmType: "i32", ssaName: narrowed)
                } else if target == "i8" {
                    let narrowed = builder.freshTemp()
                    bodyIR += " \(narrowed) = trunc i64 \(v.ssaName) to i8\n"
                    v = IRValue(llvmType: "i8", ssaName: narrowed)
                }
            } else if v.llvmType == "i32" && target == "i8" {
                let narrowed = builder.freshTemp()
                bodyIR += " \(narrowed) = trunc i32 \(v.ssaName) to i8\n"
                v = IRValue(llvmType: "i8", ssaName: narrowed)
            } else {
                fatalError("IREmitter: pointerStore cannot shrink \(builder.printed(v.llvmType)) to \(target)")
            }
        }
        bodyIR += " store \(builder.printed(v.llvmType)) \(v.ssaName), ptr \(p.ssaName)\n"
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// `&x`：变量 `alloca` 槽的地址（真指针语义）。
    /// 不透明 ptr 按被指类型标注，供后续 load/store 使用。
    private func emitAddressOfVar(name: String, type: IRType) -> IRValue {
        guard let slot = lookupSlot(name) else {
            fatalError("IREmitter: addressOf of undeclared variable '\(name)' (IRLowerer guarantees declarations)")
        }
        return IRValue(llvmType: "ptr", ssaName: slot)
    }

    /// `print(a, b, ...)`：逐参渲染、以单个空格分隔、末尾一个换行 ——
    /// 与解释器 stringify-join 的字节流相同。实参走共用的递归打印器，
    /// 故混合调用与单参形态一致；渲染不出的类型落陷阱。
    private func emitPrintMulti(arguments: [IRExpr]) -> IRValue {
        if arguments.contains(where: { Self.hasNoScalarRendering(irType(of: $0)) }) {
            let message = emitStringConstant(
                "Pini runtime error: printing an aggregate value is a later grid (value formatting)"
            )
            bodyIR += " call void @pini_panic(ptr \(message.ssaName))\n"
            bodyIR += " unreachable\n"
            // 另起一块继续，保住语句流的块结构。控制流不会到这里：
            // panic 不返回。
            bodyIR += "print.multi.resume.\(builder.freshLabel()):\n"
            terminated = false
            return IRValue(llvmType: "void", ssaName: "")
        }
        // 实参先全部求值，再进独占门：门内只拼行，不跑用户代码，别人等他行的时间就是一次格式化。
        var rendered: [(value: IRValue, type: IRType)] = []
        for argument in arguments {
            rendered.append((emitExpr(argument), irType(of: argument)))
        }
        bodyIR += " call void @pini_print_lock()\n"
        for (index, item) in rendered.enumerated() {
            if index > 0 {
                let space = emitStringConstant(" ")
                bodyIR += " call i32 (ptr, ...) @printf(ptr \(space.ssaName))\n"
            }
            emitValuePrint(value: item.value, type: item.type)
            // 与单参打印同规：临时值印完即还。
            releaseHeldTemporary(item.value)
        }
        bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_newline)\n"
        bodyIR += " call void @pini_print_unlock()\n"
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// 两条打印路径都渲染不出的类型为真：标量路径会把聚合体或运行时句柄的位
    /// 直接打印出来。标量、串、裸指针与名义值除外 —— 后者走共用递归打印器。
    /// `Future` 归在句柄那一类，不按指针处理。
    private static func hasNoScalarRendering(_ type: IRType) -> Bool {
        switch type {
        case .i8, .u8, .i32, .i64, .u64, .f64, .boolean, .string, .char, .pointer,
            .nominal, .mutex, .atomicI32, .atomicI64, .atomicBool:
            return false
        case .result, .future, .array, .slice, .optional, .enumeration, .dict,
            .lazyRef, .weakRef, .unownedRef, .set, .tuple, .function, .cFunction, .stringHandle,
            .chan, .condvar:
            return true
        }
    }

    // MARK: - 同步原语（Mutex / Atomic*）

    /// `Mutex()`：`pini_mutex_new` 答 `i64` 句柄，转 `ptr` 存进语言的 `.mutex` 值。
    private func emitMutexNew() -> IRValue {
        usesMutexNew = true
        let raw = builder.freshTemp()
        bodyIR += " \(raw) = call i64 @pini_mutex_new()\n"
        let handle = builder.freshTemp()
        bodyIR += " \(handle) = inttoptr i64 \(raw) to ptr\n"
        return IRValue(llvmType: "ptr", ssaName: handle)
    }

    /// 原子格构造：初值按接收类型加宽到 `i64`，`pini_atomic_new` 答格地址再转 `ptr`。
    private func emitAtomicNew(value: IRExpr) -> IRValue {
        usesAtomicNew = true
        let lowered = emitExpr(value)
        let initial = widenAtomicOperand(lowered)
        let raw = builder.freshTemp()
        bodyIR += " \(raw) = call i64 @pini_atomic_new(i64 \(initial))\n"
        let handle = builder.freshTemp()
        bodyIR += " \(handle) = inttoptr i64 \(raw) to ptr\n"
        return IRValue(llvmType: "ptr", ssaName: handle)
    }

    /// `withLock`：取锁、调闭包、释锁三段；闭包的正常出口先回到调用点再释锁。
    private func emitWithLock(lock: IRExpr, closure: IRExpr) -> IRValue {
        let lockValue = emitExpr(lock)
        let raw: String
        if lockValue.llvmType == "i64" {
            raw = lockValue.ssaName
        } else {
            raw = builder.freshTemp()
            bodyIR += " \(raw) = ptrtoint ptr \(lockValue.ssaName) to i64\n"
        }
        usesMutexLock = true
        bodyIR += " call i32 @pini_mutex_lock(i64 \(raw))\n"
        let closureValue = emitExpr(closure)
        guard closureValue.llvmType == "{ ptr, ptr }" else {
            fatalError("IREmitter: withLock closure is not a function value (IRLowerer guarantees)")
        }
        let code = builder.freshTemp()
        bodyIR += " \(code) = extractvalue { ptr, ptr } \(closureValue.ssaName), 0\n"
        let env = builder.freshTemp()
        bodyIR += " \(env) = extractvalue { ptr, ptr } \(closureValue.ssaName), 1\n"
        bodyIR += " call void \(code)(ptr \(env))\n"
        usesMutexUnlock = true
        bodyIR += " call i32 @pini_mutex_unlock(i64 \(raw))\n"
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// 原子成员：实参加宽成 `i64` 送运行时，返回值按节点类型收窄或转布尔。
    private func emitAtomicMemberCall(
        function: String, arguments: [IRExpr], returnType: IRType?
    ) -> IRValue {
        let args = arguments.map { emitExpr($0) }
        guard let cell = args.first, cell.llvmType == "ptr" else {
            fatalError("IREmitter: atomic receiver is not a pointer (IRLowerer guarantees)")
        }
        switch function {
        case "load", "loadBool":
            usesAtomicLoad = true
            let raw = builder.freshTemp()
            bodyIR += " \(raw) = call i64 @pini_atomic_load_i64(ptr \(cell.ssaName))\n"
            releaseCallArguments(args)
            return narrowAtomicResult(raw, type: returnType ?? .i64)
        case "store":
            guard args.count == 2 else {
                fatalError("IREmitter: atomic store arity (IRLowerer guarantees)")
            }
            let value = widenAtomicOperand(args[1])
            usesAtomicStore = true
            bodyIR +=
                " call void @pini_atomic_store_i64(ptr \(cell.ssaName), i64 \(value))\n"
            releaseCallArguments(args)
            return IRValue(llvmType: "void", ssaName: "")
        case "add":
            guard args.count == 2 else {
                fatalError("IREmitter: atomic add arity (IRLowerer guarantees)")
            }
            let delta = widenAtomicOperand(args[1])
            usesAtomicAdd = true
            let raw = builder.freshTemp()
            bodyIR +=
                " \(raw) = call i64 @pini_atomic_add_i64(ptr \(cell.ssaName), i64 \(delta))\n"
            releaseCallArguments(args)
            return narrowAtomicResult(raw, type: returnType ?? .i64)
        case "cas":
            guard args.count == 3 else {
                fatalError("IREmitter: atomic cas arity (IRLowerer guarantees)")
            }
            let expected = widenAtomicOperand(args[1])
            let next = widenAtomicOperand(args[2])
            usesAtomicCas = true
            let raw = builder.freshTemp()
            bodyIR +=
                " \(raw) = call i32 @pini_atomic_cas_i64(ptr \(cell.ssaName), i64 \(expected), i64 \(next))\n"
            let flag = builder.freshTemp()
            bodyIR += " \(flag) = icmp ne i32 \(raw), 0\n"
            releaseCallArguments(args)
            return IRValue(llvmType: "i1", ssaName: flag)
        default:
            fatalError("IREmitter: unknown atomic member '\(function)' (IRLowerer guarantees)")
        }
    }

    /// 原子实参加宽到 `i64`：布尔零扩展，窄整数符号扩展，`I64` 原样。
    private func widenAtomicOperand(_ value: IRValue) -> String {
        switch value.llvmType {
        case "i64":
            return value.ssaName
        case "i1":
            let temp = builder.freshTemp()
            bodyIR += " \(temp) = zext i1 \(value.ssaName) to i64\n"
            return temp
        case "i32", "i8":
            let temp = builder.freshTemp()
            bodyIR += " \(temp) = sext \(value.llvmType) \(value.ssaName) to i64\n"
            return temp
        default:
            return value.ssaName
        }
    }

    /// 原子返回值从 `i64` 收窄回节点类型：布尔走非零比较，窄整数截断，`I64` 原样。
    private func narrowAtomicResult(_ raw: String, type: IRType) -> IRValue {
        if type == .i64 { return IRValue(llvmType: "i64", ssaName: raw) }
        let temp = builder.freshTemp()
        if type == .boolean {
            bodyIR += " \(temp) = icmp ne i64 \(raw), 0\n"
            return IRValue(llvmType: "i1", ssaName: temp)
        }
        bodyIR += " \(temp) = trunc i64 \(raw) to \(type.llvmSpelling)\n"
        return IRValue(llvmType: type.llvmSpelling, ssaName: temp)
    }

    // MARK: - 通道与条件变量（Chan / Condvar）

    /// 通道 / 条件变量运行时符号的声明次序（与 `BuiltinInventory` 登记同集，顺序固定）。
    private static let chanRuntimeOrder: [String] = [
        "pini_chan_create", "pini_chan_set_element_hooks", "pini_chan_send", "pini_chan_recv",
        "pini_chan_try_send", "pini_chan_try_recv", "pini_chan_send_within",
        "pini_chan_recv_within", "pini_chan_select", "pini_chan_close", "pini_chan_is_closed",
        "pini_chan_len", "pini_cond_new", "pini_cond_wait", "pini_cond_timedwait",
        "pini_cond_signal", "pini_cond_broadcast",
    ]

    private func markChanRuntime(_ symbol: String) {
        usedChanRuntime.insert(symbol)
    }

    /// `Chan<T>()` / `Chan<T>(capacity:)`：`pini_chan_create` 收元素宽度、标签与容量，
    /// 聚合一族随后登记成员钩子（与数组同规，首次写入前登记）。显式容量须大于零，
    /// 零与负数在运行时陷阱；无参构造才表示无界。
    private func emitChanNew(element: IRType, capacityArg: IRExpr?) -> IRValue {
        markChanRuntime("pini_chan_create")
        let (_, width, tag) = arrayElementABI(element, allowAggregate: true)
        let capacity: String
        if let capacityArg {
            let cap = emitExpr(capacityArg)
            guard cap.llvmType == "i32" else {
                fatalError("IREmitter: Chan capacity is not I32 (IRLowerer guarantees)")
            }
            emitPositiveCapacityGuard(cap.ssaName)
            capacity = cap.ssaName
        } else {
            capacity = "0"
        }
        let handle = builder.freshTemp()
        bodyIR +=
            " \(handle) = call ptr @pini_chan_create(i32 \(width), i32 \(tag), i32 \(capacity))\n"
        emitChanElementHooks(handle, element: element)
        return IRValue(llvmType: "ptr", ssaName: handle)
    }

    /// 显式容量守卫：非正值走陷阱，不能落进运行时 `0 = 无界` 的口径。
    private func emitPositiveCapacityGuard(_ capacity: String) {
        let valid = builder.freshTemp()
        let id = builder.freshLabel()
        let failLabel = "chan.capacity.fail.\(id)"
        let okLabel = "chan.capacity.ok.\(id)"
        bodyIR += " \(valid) = icmp sgt i32 \(capacity), 0\n"
        bodyIR += builder.fmtCondBr(cond: valid, thenLabelName: okLabel, elseLabelName: failLabel) + "\n"
        bodyIR += "\(failLabel):\n"
        let message = emitStringConstant("Pini runtime error: channel capacity must be positive")
        bodyIR += " call void @pini_panic(ptr \(message.ssaName))\n"
        bodyIR += " unreachable\n"
        bodyIR += "\(okLabel):\n"
    }

    /// 聚合元素的通道要在首次写入前登记成员钩子：深拷与销毁时逐成员保留与归还，与数组同规。
    private func emitChanElementHooks(_ handle: String, element: IRType) {
        let needsHooks: Bool
        switch element.shareClass {
        case .aggregate: needsHooks = element.holdsAShare
        case .valueBox: needsHooks = true
        case .retained(.enumeration), .retained(.object): needsHooks = true
        default: needsHooks = false
        }
        guard needsHooks else { return }
        let hooks = ensureAggregateHooks(for: element)
        markChanRuntime("pini_chan_set_element_hooks")
        bodyIR +=
            " call void @pini_chan_set_element_hooks(ptr \(handle), ptr @\(hooks.retain),"
            + " ptr @\(hooks.release))\n"
    }

    /// `Condvar()`：`pini_cond_new` 答 `i64` 句柄，转 `ptr` 存进语言的 `.condvar` 值。
    private func emitCondvarNew() -> IRValue {
        markChanRuntime("pini_cond_new")
        let raw = builder.freshTemp()
        bodyIR += " \(raw) = call i64 @pini_cond_new()\n"
        let handle = builder.freshTemp()
        bodyIR += " \(handle) = inttoptr i64 \(raw) to ptr\n"
        return IRValue(llvmType: "ptr", ssaName: handle)
    }

    /// 句柄值转运行时的 `i64` 句柄形参（锁 / 条件变量族签名维持 `Int64`）。
    private func chanHandleWord(_ value: IRValue) -> String {
        if value.llvmType == "i64" { return value.ssaName }
        let raw = builder.freshTemp()
        bodyIR += " \(raw) = ptrtoint \(builder.printed(value.llvmType)) \(value.ssaName) to i64\n"
        return raw
    }

    /// 发送路径共用的元素装箱：把元素份额准备成可移交状态并写入栈槽。
    /// 借来的值先保留一份、临时值直接移交；失败路径由 `releaseChanElementOnFailure` 归还。
    private func prepareChanElement(element: IRType, node: IRExpr) -> (box: String, transferred: IRValue) {
        let (spelling, _, _) = arrayElementABI(element, allowAggregate: true)
        let value = emitExpr(node)
        let transferred = applyAdopt(
            element.adoption(of: node, sharingStructs: true), value, type: element)
        let box = builder.freshTemp()
        entryAlloca(name: box, type: builder.printed(spelling))
        bodyIR += builder.fmtStore(value: transferred.ssaName, type: spelling, ptr: box) + "\n"
        return (box, transferred)
    }

    /// 发送状态非零（已关闭 / 取消 / 超时 / 未发送）时归还预先准备的那份元素份额。
    private func releaseChanElementOnFailure(status: String, element: IRType, transferred: IRValue) {
        let failed = builder.freshTemp()
        let id = builder.freshLabel()
        let rollback = "chan.rollback.\(id)"
        let join = "chan.join.\(id)"
        bodyIR += " \(failed) = icmp ne i32 \(status), 0\n"
        bodyIR += builder.fmtCondBr(cond: failed, thenLabelName: rollback, elseLabelName: join) + "\n"
        bodyIR += builder.fmtLabelDef(rollback) + "\n"
        releaseCounted(transferred, type: element)
        bodyIR += builder.fmtBr(labelName: join) + "\n"
        bodyIR += builder.fmtLabelDef(join) + "\n"
    }

    /// 通道成员调用：接收者为首参，元素搬运按「发送成功才接管份额」与「接收成功交出一份」执行。
    private func emitChanMemberCall(
        function: String, arguments: [IRExpr], returnType: IRType?
    ) -> IRValue {
        guard let receiverType = arguments[0].staticType, case .chan(let element) = receiverType else {
            fatalError("IREmitter: Chan member receiver is not a Chan (IRLowerer guarantees)")
        }
        let name = String(function.dropFirst("Chan.".count))
        let receiver = emitExpr(arguments[0])
        guard receiver.llvmType == "ptr" else {
            fatalError("IREmitter: Chan receiver is not a pointer (IRLowerer guarantees)")
        }
        let chan = receiver.ssaName
        let errorType = IRType.enumeration(name: "ErrorValue")
        let (spelling, _, tag) = arrayElementABI(element, allowAggregate: true)
        switch name {
        case "send", "sendWithin", "trySend":
            let (box, transferred) = prepareChanElement(element: element, node: arguments[1])
            if name == "trySend" {
                markChanRuntime("pini_chan_try_send")
                let raw = builder.freshTemp()
                bodyIR +=
                    " \(raw) = call i32 @pini_chan_try_send(ptr \(chan), ptr \(box), i32 \(tag))\n"
                releaseChanElementOnFailure(status: raw, element: element, transferred: transferred)
                let flag = builder.freshTemp()
                bodyIR += " \(flag) = icmp eq i32 \(raw), 0\n"
                return IRValue(llvmType: "i1", ssaName: flag)
            }
            let okType = IRType.tuple(labels: [], fieldTypes: [])
            let resultType = IRType.result(ok: okType, error: errorType)
            let out = builder.freshTemp()
            bodyIR += " \(out) = alloca { i64, i64, i64 }, align 8\n"
            let errSlot = builder.freshTemp()
            bodyIR += builder.fmtGEPByteOffset(name: errSlot, base: out, offset: "16") + "\n"
            bodyIR += " store i64 0, ptr \(errSlot)\n"
            let status = builder.freshTemp()
            if name == "send" {
                markChanRuntime("pini_chan_send")
                bodyIR +=
                    " \(status) = call i32 @pini_chan_send(ptr \(chan), ptr \(box), i32 \(tag), ptr \(errSlot))\n"
            } else {
                markChanRuntime("pini_chan_send_within")
                let ms = emitExpr(arguments[2])
                guard ms.llvmType == "i32" else {
                    fatalError("IREmitter: sendWithin timeout is not I32 (IRLowerer guarantees)")
                }
                bodyIR +=
                    " \(status) = call i32 @pini_chan_send_within(ptr \(chan), ptr \(box), i32 \(tag), i32 \(ms.ssaName), ptr \(errSlot))\n"
            }
            releaseChanElementOnFailure(status: status, element: element, transferred: transferred)
            let okFlag = builder.freshTemp()
            bodyIR += " \(okFlag) = icmp eq i32 \(status), 0\n"
            let tagWord = builder.freshTemp()
            bodyIR += " \(tagWord) = select i1 \(okFlag), i64 0, i64 1\n"
            bodyIR += builder.fmtStore(value: tagWord, type: "i64", ptr: out) + "\n"
            let okSlot = builder.freshTemp()
            bodyIR += builder.fmtGEPByteOffset(name: okSlot, base: out, offset: "8") + "\n"
            bodyIR += " store i32 0, ptr \(okSlot)\n"
            return collectResult(from: out, type: resultType, okType: okType, errorType: errorType)
        case "recv", "recvWithin", "tryRecv":
            let printed = builder.printed(spelling)
            let buffer = builder.freshTemp()
            entryAlloca(name: buffer, type: printed)
            bodyIR += builder.fmtStore(value: Self.zeroLiteral(for: element), type: spelling, ptr: buffer) + "\n"
            if name == "tryRecv" {
                markChanRuntime("pini_chan_try_recv")
                let raw = builder.freshTemp()
                bodyIR += " \(raw) = call i32 @pini_chan_try_recv(ptr \(chan), ptr \(buffer))\n"
                let got = builder.freshTemp()
                bodyIR += " \(got) = icmp eq i32 \(raw), 0\n"
                let tagWord = builder.freshTemp()
                bodyIR += " \(tagWord) = select i1 \(got), i64 0, i64 1\n"
                let loaded = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: loaded, type: spelling, ptr: buffer) + "\n"
                let optType = IRType.optional(wrapped: element)
                let optSpelling = builder.printed(optType.llvmSpelling)
                let withTag = builder.freshTemp()
                bodyIR += " \(withTag) = insertvalue \(optSpelling) undef, i64 \(tagWord), 0\n"
                let full = builder.freshTemp()
                bodyIR +=
                    " \(full) = insertvalue \(optSpelling) \(withTag), \(printed) \(loaded), 1\n"
                return IRValue(llvmType: optType.llvmSpelling, ssaName: full)
            }
            let resultType = IRType.result(ok: element, error: errorType)
            let out = builder.freshTemp()
            bodyIR += " \(out) = alloca { i64, i64, i64 }, align 8\n"
            let errSlot = builder.freshTemp()
            bodyIR += builder.fmtGEPByteOffset(name: errSlot, base: out, offset: "16") + "\n"
            bodyIR += " store i64 0, ptr \(errSlot)\n"
            let status = builder.freshTemp()
            if name == "recv" {
                markChanRuntime("pini_chan_recv")
                bodyIR +=
                    " \(status) = call i32 @pini_chan_recv(ptr \(chan), ptr \(buffer), ptr \(errSlot))\n"
            } else {
                markChanRuntime("pini_chan_recv_within")
                let ms = emitExpr(arguments[1])
                guard ms.llvmType == "i32" else {
                    fatalError("IREmitter: recvWithin timeout is not I32 (IRLowerer guarantees)")
                }
                bodyIR +=
                    " \(status) = call i32 @pini_chan_recv_within(ptr \(chan), ptr \(buffer), i32 \(ms.ssaName), ptr \(errSlot))\n"
            }
            let okFlag = builder.freshTemp()
            bodyIR += " \(okFlag) = icmp eq i32 \(status), 0\n"
            let tagWord = builder.freshTemp()
            bodyIR += " \(tagWord) = select i1 \(okFlag), i64 0, i64 1\n"
            bodyIR += builder.fmtStore(value: tagWord, type: "i64", ptr: out) + "\n"
            let okSlot = builder.freshTemp()
            bodyIR += builder.fmtGEPByteOffset(name: okSlot, base: out, offset: "8") + "\n"
            let loaded = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: loaded, type: spelling, ptr: buffer) + "\n"
            bodyIR += builder.fmtStore(value: loaded, type: spelling, ptr: okSlot) + "\n"
            return collectResult(from: out, type: resultType, okType: element, errorType: errorType)
        case "close":
            markChanRuntime("pini_chan_close")
            bodyIR += " call void @pini_chan_close(ptr \(chan))\n"
            return IRValue(llvmType: "void", ssaName: "")
        case "isClosed":
            markChanRuntime("pini_chan_is_closed")
            let raw = builder.freshTemp()
            bodyIR += " \(raw) = call i32 @pini_chan_is_closed(ptr \(chan))\n"
            let flag = builder.freshTemp()
            bodyIR += " \(flag) = icmp ne i32 \(raw), 0\n"
            return IRValue(llvmType: "i1", ssaName: flag)
        case "len":
            markChanRuntime("pini_chan_len")
            let raw = builder.freshTemp()
            bodyIR += " \(raw) = call i32 @pini_chan_len(ptr \(chan))\n"
            return IRValue(llvmType: "i32", ssaName: raw)
        default:
            fatalError("IREmitter: unknown Chan member '\(name)' (IRLowerer guarantees)")
        }
    }

    /// 条件变量成员：句柄在运行时是 `i64`，调用点做 `ptr` 与 `i64` 的转换。
    private func emitCondvarMemberCall(function: String, arguments: [IRExpr]) -> IRValue {
        let name = String(function.dropFirst("Condvar.".count))
        let receiver = emitExpr(arguments[0])
        let cond = chanHandleWord(receiver)
        switch name {
        case "wait", "waitWithin":
            let mutexValue = emitExpr(arguments[1])
            let mutex = chanHandleWord(mutexValue)
            if name == "wait" {
                markChanRuntime("pini_cond_wait")
                bodyIR += " call i32 @pini_cond_wait(i64 \(cond), i64 \(mutex))\n"
                return IRValue(llvmType: "void", ssaName: "")
            }
            markChanRuntime("pini_cond_timedwait")
            let ms = emitExpr(arguments[2])
            guard ms.llvmType == "i32" else {
                fatalError("IREmitter: waitWithin timeout is not I32 (IRLowerer guarantees)")
            }
            let raw = builder.freshTemp()
            bodyIR +=
                " \(raw) = call i32 @pini_cond_timedwait(i64 \(cond), i64 \(mutex), i32 \(ms.ssaName))\n"
            let flag = builder.freshTemp()
            bodyIR += " \(flag) = icmp eq i32 \(raw), 0\n"
            return IRValue(llvmType: "i1", ssaName: flag)
        case "notify":
            markChanRuntime("pini_cond_signal")
            bodyIR += " call void @pini_cond_signal(i64 \(cond))\n"
            return IRValue(llvmType: "void", ssaName: "")
        case "notifyAll":
            markChanRuntime("pini_cond_broadcast")
            bodyIR += " call void @pini_cond_broadcast(i64 \(cond))\n"
            return IRValue(llvmType: "void", ssaName: "")
        default:
            fatalError("IREmitter: unknown Condvar member '\(name)' (IRLowerer guarantees)")
        }
    }

    /// `select(channels, timeoutMs)`：多路等待。字面量形态就地把句柄排进连续区，
    /// 变量形态按数组长度动态开区并逐槽读句柄；结果 `Result<(I32, Optional<T>), ErrorValue>`。
    private func emitChanSelect(channels: IRExpr, timeout: IRExpr, type: IRType) -> IRValue {
        guard case .result(let okType, let errorType) = type,
            case .tuple(_, let components) = okType, components.count == 2,
            components[0] == .i32, case .optional(let element) = components[1]
        else {
            fatalError("IREmitter: select result is not Result<(I32, Optional<T>), E> (IRLowerer guarantees)")
        }
        let timeoutValue = emitExpr(timeout)
        guard timeoutValue.llvmType == "i32" else {
            fatalError("IREmitter: select timeout is not I32 (IRLowerer guarantees)")
        }
        let handles: String
        let count: String
        if case .arrayLiteral(let elements, _) = channels, !elements.isEmpty {
            let buffer = builder.freshTemp()
            entryAlloca(name: buffer, type: "[\(elements.count) x ptr]")
            for (index, elementExpr) in elements.enumerated() {
                let value = emitExpr(elementExpr)
                guard value.llvmType == "ptr" else {
                    fatalError("IREmitter: select channel element is not a Chan handle (IRLowerer guarantees)")
                }
                let slot = builder.freshTemp()
                bodyIR +=
                    " \(slot) = getelementptr inbounds [\(elements.count) x ptr], ptr \(buffer), i64 0, i64 \(index)\n"
                bodyIR += builder.fmtStore(value: value.ssaName, type: "ptr", ptr: slot) + "\n"
            }
            handles = buffer
            count = "\(elements.count)"
        } else {
            let arrayValue = emitExpr(channels)
            guard arrayValue.llvmType == "%pini_array*" || arrayValue.llvmType == "ptr" else {
                fatalError("IREmitter: select channels is not an array handle (IRLowerer guarantees)")
            }
            let raw = arrayValue.ssaName
            let n = builder.freshTemp()
            bodyIR += " \(n) = call i32 @pini_array_len(ptr \(raw))\n"
            let buffer = builder.freshTemp()
            bodyIR += " \(buffer) = alloca ptr, i32 \(n)\n"
            let indexSlot = builder.freshTemp()
            entryAlloca(name: indexSlot, type: "i32")
            bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: indexSlot) + "\n"
            let id = builder.freshLabel()
            let loopLabel = "chan.select.loop.\(id)"
            let bodyLabel = "chan.select.fill.\(id)"
            let doneLabel = "chan.select.filled.\(id)"
            bodyIR += builder.fmtBr(labelName: loopLabel) + "\n"
            bodyIR += builder.fmtLabelDef(loopLabel) + "\n"
            let index = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: index, type: "i32", ptr: indexSlot) + "\n"
            let inBounds = builder.freshTemp()
            bodyIR += " \(inBounds) = icmp slt i32 \(index), \(n)\n"
            bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: doneLabel) + "\n"
            bodyIR += builder.fmtLabelDef(bodyLabel) + "\n"
            let slotPtr = builder.freshTemp()
            bodyIR += " \(slotPtr) = call ptr @pini_array_get(ptr \(raw), i32 \(index))\n"
            let chan = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: chan, type: "ptr", ptr: slotPtr) + "\n"
            let destination = builder.freshTemp()
            bodyIR += " \(destination) = getelementptr ptr, ptr \(buffer), i32 \(index)\n"
            bodyIR += builder.fmtStore(value: chan, type: "ptr", ptr: destination) + "\n"
            let next = builder.freshTemp()
            bodyIR += " \(next) = add i32 \(index), 1\n"
            bodyIR += builder.fmtStore(value: next, type: "i32", ptr: indexSlot) + "\n"
            bodyIR += builder.fmtBr(labelName: loopLabel) + "\n"
            bodyIR += builder.fmtLabelDef(doneLabel) + "\n"
            handles = buffer
            count = n
        }
        let outIndex = builder.freshTemp()
        entryAlloca(name: outIndex, type: "i32")
        bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: outIndex) + "\n"
        let outPresent = builder.freshTemp()
        entryAlloca(name: outPresent, type: "i32")
        bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: outPresent) + "\n"
        let (spelling, _, _) = arrayElementABI(element, allowAggregate: true)
        let printed = builder.printed(spelling)
        let outBytes = builder.freshTemp()
        entryAlloca(name: outBytes, type: printed)
        bodyIR += builder.fmtStore(value: Self.zeroLiteral(for: element), type: spelling, ptr: outBytes) + "\n"
        let errSlot = builder.freshTemp()
        entryAlloca(name: errSlot, type: "i64")
        bodyIR += builder.fmtStore(value: "0", type: "i64", ptr: errSlot) + "\n"
        markChanRuntime("pini_chan_select")
        let status = builder.freshTemp()
        bodyIR +=
            " \(status) = call i32 @pini_chan_select(ptr \(handles), i32 \(count), i32 \(timeoutValue.ssaName), ptr \(outIndex), ptr \(outPresent), ptr \(outBytes), ptr \(errSlot))\n"
        let okFlag = builder.freshTemp()
        bodyIR += " \(okFlag) = icmp eq i32 \(status), 0\n"
        let tagWord = builder.freshTemp()
        bodyIR += " \(tagWord) = select i1 \(okFlag), i64 0, i64 1\n"
        let present = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: present, type: "i32", ptr: outPresent) + "\n"
        let hasValue = builder.freshTemp()
        bodyIR += " \(hasValue) = icmp eq i32 \(present), 1\n"
        let optTag = builder.freshTemp()
        bodyIR += " \(optTag) = select i1 \(hasValue), i64 0, i64 1\n"
        let elementValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: elementValue, type: spelling, ptr: outBytes) + "\n"
        let optionalType = IRType.optional(wrapped: element)
        let optSpelling = builder.printed(optionalType.llvmSpelling)
        let withOptTag = builder.freshTemp()
        bodyIR += " \(withOptTag) = insertvalue \(optSpelling) undef, i64 \(optTag), 0\n"
        let optional = builder.freshTemp()
        bodyIR +=
            " \(optional) = insertvalue \(optSpelling) \(withOptTag), \(printed) \(elementValue), 1\n"
        let indexValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: indexValue, type: "i32", ptr: outIndex) + "\n"
        let okSpelling = builder.printed(okType.llvmSpelling)
        let withIndex = builder.freshTemp()
        bodyIR += " \(withIndex) = insertvalue \(okSpelling) undef, i32 \(indexValue), 0\n"
        let okValue = builder.freshTemp()
        bodyIR +=
            " \(okValue) = insertvalue \(okSpelling) \(withIndex), \(optSpelling) \(optional), 1\n"
        let errorValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: errorValue, type: "ptr", ptr: errSlot) + "\n"
        let resultSpelling = builder.printed(type.llvmSpelling)
        let withTag = builder.freshTemp()
        bodyIR += " \(withTag) = insertvalue \(resultSpelling) undef, i64 \(tagWord), 0\n"
        let withOk = builder.freshTemp()
        bodyIR +=
            " \(withOk) = insertvalue \(resultSpelling) \(withTag), \(okSpelling) \(okValue), 1\n"
        let filled = builder.freshTemp()
        bodyIR +=
            " \(filled) = insertvalue \(resultSpelling) \(withOk), \(builder.printed(errorType.llvmSpelling)) \(errorValue), 2\n"
        return IRValue(llvmType: resultSpelling, ssaName: filled)
    }

    // MARK: - 惰性引用（LazyRef）

    /// `LazyRef<T>(closure)`：取出初始化闭包的胖指针 { code, env }，确保类型特化的
    /// 装箱 wrapper 已就位，再调 `pini_lazyref_create(wrapper, code, env, bytes, tag)`。
    /// 句柄保持为不透明 `%pini_lazyref*`。
    private func emitLazyRefConstruct(closure: IRExpr, type: IRType) -> IRValue {
        guard case .lazyRef(let element) = type else {
            fatalError("IREmitter: lazyRefConstruct type is not a lazyRef (IRLowerer guarantees)")
        }
        let (elemSpelling, bytes, tag) = lazyRefElemABI(element)
        usesLazyRef = true
        let closureValue = emitExpr(closure)
        guard closureValue.llvmType == "{ ptr, ptr }" else {
            fatalError("IREmitter: LazyRef initializer is not a closure (IRLowerer guarantees)")
        }
        let code = builder.freshTemp()
        bodyIR += " \(code) = extractvalue { ptr, ptr } \(closureValue.ssaName), 0\n"
        let env = builder.freshTemp()
        bodyIR += " \(env) = extractvalue { ptr, ptr } \(closureValue.ssaName), 1\n"
        let wrapperName = ensureLazyRefWrapper(element: element, elemSpelling: elemSpelling)
        let handle = builder.freshTemp()
        bodyIR += " \(handle) = call ptr @pini_lazyref_create(ptr @\(wrapperName), ptr \(code), ptr \(env), i32 \(bytes), i32 \(tag))\n"
        let typed = handle
        return IRValue(llvmType: "%pini_lazyref*", ssaName: typed)
    }

    /// `handle.value`：`pini_lazyref_value(handle)` 交出缓存的元素箱，
    /// 再从箱里把元素读出来。
    private func emitLazyRefValue(handle: IRExpr, element: IRType) -> IRValue {
        usesLazyRef = true
        let handleValue = emitExpr(handle)
        let raw = handleValue.ssaName
        let box = builder.freshTemp()
        bodyIR += " \(box) = call ptr @pini_lazyref_value(ptr \(raw))\n"
        let spelling = element.llvmSpelling
        let value = builder.freshTemp()
        bodyIR += " \(value) = load \(spelling), ptr \(box)\n"
        return IRValue(llvmType: spelling, ssaName: value)
    }

    /// `weak 对象`：只建弱引用旁表项，不碰对象的强计数。句柄与其他容器同用一份 share 计数。
    private func emitWeakRefConstruct(target: IRExpr, type: IRType) -> IRValue {
        guard case .weakRef = type else {
            fatalError("IREmitter: weakRefConstruct type is not a weakRef (IRLowerer guarantees)")
        }
        usesWeakRef = true
        let targetValue = emitExpr(target)
        let handle = builder.freshTemp()
        bodyIR += " \(handle) = call ptr @pini_weak_create(ptr \(targetValue.ssaName))\n"
        let typed = handle
        return IRValue(llvmType: "%pini_weakref*", ssaName: typed)
    }

    /// `handle.value`：目标存活时留一份计数并包成 `some`，否则包成 `none`。
    /// 载荷槽在 `none` 时写空指针，SSA 因此不依赖未定义值。
    private func emitWeakRefValue(handle: IRExpr, type: IRType) -> IRValue {
        guard case .optional(let element) = type else {
            fatalError("IREmitter: weakRefValue type is not Optional (IRLowerer guarantees)")
        }
        usesWeakRef = true
        let handleValue = emitExpr(handle)
        let raw = handleValue.ssaName
        let object = builder.freshTemp()
        bodyIR += " \(object) = call ptr @pini_weak_value(ptr \(raw))\n"
        _ = retainCounted(IRValue(llvmType: "ptr", ssaName: object), type: element)
        let spelling = type.llvmSpelling
        let missing = builder.freshTemp()
        bodyIR += " \(missing) = icmp eq ptr \(object), null\n"
        let tag = builder.freshTemp()
        bodyIR += " \(tag) = select i1 \(missing), i64 1, i64 0\n"
        let withTag = builder.freshTemp()
        bodyIR += " \(withTag) = insertvalue \(spelling) undef, i64 \(tag), 0\n"
        let withPayload = builder.freshTemp()
        bodyIR += " \(withPayload) = insertvalue \(spelling) \(withTag), ptr \(object), 1\n"
        return IRValue(llvmType: spelling, ssaName: withPayload)
    }

    /// LazyRef 元素的装箱 ABI（bytes/tag）：串用裸指针 tag（4），**不是**数组族的
    /// tag 3 —— 串是不可变的 C 字节、没有份额计数，按计数句柄装箱会破坏清理。
    private func lazyRefElemABI(_ type: IRType) -> (spelling: String, bytes: Int, tag: Int32) {
        switch type {
        case .i32: return ("i32", 4, 0)
        case .f64: return ("double", 8, 1)
        case .boolean: return ("i1", 1, 2)
        case .string: return ("i8*", 8, 4)
        // `Char` 是八字节内联值，按 i32 族那一格走按值 tag：它不是指针，装箱既不留也不还。
        case .char: return ("i64", 8, 0)
        default:
            refuse(
                node: "lazyRefConstruct", family: .lazyRef,
                reason: "元素类型 \(type.llvmSpelling) 没有装箱 ABI（本通道能装的是 I32 / F64 / Bool / String / Char）")
            return ("i32", 4, 0)
        }
    }

    /// 缓冲（按类型去重）类型特化的装箱 wrapper `ptr @__lazyref_wrapper_<T>(code, env, out)`：
    /// 它调初始化代码，把元素存进运行时给的堆箱并返回 —— 所有类型共用一套 ptr ABI，
    /// 分配归运行时。
    private func ensureLazyRefWrapper(element: IRType, elemSpelling: String) -> String {
        let suffix: String
        switch element {
        case .i32: suffix = "i32"
        case .f64: suffix = "f64"
        case .boolean: suffix = "i1"
        case .string: suffix = "ptr"
        // `Char` 是八字节内联值，与 `string` 的指针 ABI 不同 ⇒ 各自一份包装，不能共用。
        case .char: suffix = "i64"
        default: suffix = elemSpelling.replacingOccurrences(of: " ", with: "_")
        }
        guard !lazyrefWrapperNames.contains(suffix) else { return "__lazyref_wrapper_\(suffix)" }
        lazyrefWrapperNames.insert(suffix)
        var def = "define ptr @__lazyref_wrapper_\(suffix)(ptr %code, ptr %env, ptr %out) {\n"
        def += " %val = call \(elemSpelling) %code(ptr %env)\n"
        def += " store \(elemSpelling) %val, ptr %out\n"
        def += " ret ptr %out\n"
        def += "}\n\n"
        lazyrefWrappers.append(def)
        return "__lazyref_wrapper_\(suffix)"
    }

    // MARK: - 名义类型

    /// 字段定位：聚合拼写取自接收者类型，槽位由声明序换成布局槽（契约第 6 节的基准）。
    /// 节点里存的就是声明序，这里不再按名字查声明表 —— 名字在降载期已经用掉。
    private func fieldAggregate(of base: IRExpr, slot: Int) -> (aggregate: String, index: Int) {
        guard let baseType = base.staticType, let aggregate = baseType.nominalAggregateSpelling else {
            fatalError("IREmitter: field access on non-nominal base (IRLowerer guarantees)")
        }
        return (aggregate, layout.fieldSlot(of: slot))
    }

    /// 默认实例的盒指针：隐式 `using` 位交出的就是它本身，取用方与物化面指向同一处。
    /// 策略层方法会写它自己的字段（入队 / 出队），队列状态必须活过派发点那一帧；把栈上副本的地址
    /// 交给运行时，等于把队列放进随帧消失的对象里，挑选循环随后拿到悬垂指针，症状是随机错乱。
    private func emitGivenBoxPointer(type: IRType) -> IRValue {
        guard case .nominal(let name, _) = type,
            let aggregate = type.nominalAggregateSpelling,
            moduleTypes.contains(where: { $0.name == name })
        else {
            fatalError("IREmitter: given box pointer of unknown nominal type (caller gates this)")
        }
        let slot = ensureGivenSlot(type: type)
        let initializer = ensureGivenInitializer(type: type)
        let sizeEnd = builder.freshTemp()
        bodyIR += builder.fmtGEP(name: sizeEnd, aggregate: aggregate, base: "null", indices: [1]) + "\n"
        let sizeTemp = builder.freshTemp()
        bodyIR += " \(sizeTemp) = ptrtoint ptr \(sizeEnd) to i64\n"
        let boxed = builder.freshTemp()
        bodyIR += " \(boxed) = call ptr @pini_given_get(ptr @\(slot), ptr @\(initializer), i64 \(sizeTemp))\n"
        return IRValue(llvmType: "ptr", ssaName: boxed)
    }

    /// 把一个已派发的任务与调度器绑定起来：策略是 Pini 值、方法体是编译产物，而运行时那层是纯 C
    /// ABI、拿不到方法表 ⇒ 由发射层交出三个机器字（策略实例 · 收下入口 · 选择下一任务入口）。
    /// 策略实例取盒指针而非副本（见 `emitGivenBoxPointer`）；方法不存在时不检查，由 `lli` 报未定义符号。
    private func emitSchedulerBinding(handle: String) {
        // 调度器类型不在本模块 ⇒ 没有策略可绑。 行不通  此时不绑：运行时的处置是
        // 「没有绑定 ⇒ 该任务按取消归约」，而那条路只有在**真有人 await** 时才有对象。
        guard moduleTypes.contains(where: { $0.name == PredefinedDecls.schedulerTypeName }) else {
            return
        }
        usesSchedBinding = true
        let schedulerType = IRType.nominal(
            name: PredefinedDecls.schedulerTypeName, isObject: false)
        let sched = emitGivenBoxPointer(type: schedulerType)
        let typeName = IRName.mangle(PredefinedDecls.schedulerTypeName)
        let accept = "@\(IRName.mangle(PredefinedDecls.acceptMethodName))__\(typeName)"
        let pick = "@\(IRName.mangle(PredefinedDecls.pickMethodName))__\(typeName)"
        let binding = builder.freshTemp()
        entryAlloca(name: binding, type: "[3 x ptr]")
        for (index, value) in [sched.ssaName, accept, pick].enumerated() {
            let field = builder.freshTemp()
            bodyIR += builder.fmtGEPByteOffset(name: field, base: binding, offset: "\(index * 8)") + "\n"
            bodyIR += builder.fmtStore(value: value, type: "ptr", ptr: field) + "\n"
        }
        let ignored = builder.freshTemp()
        bodyIR += " \(ignored) = call i32 @pini_task_bind_sched(ptr \(handle), ptr \(binding))\n"
    }

    // MARK: - export 块的 C 面

    /// 导出转发：函数项补一层同名转发，量项交出盒的字段区首地址，再补两个生命周期符号。
    /// 转发体只做搬运 —— Pini 函数已是朴素 ABI，签名与 C 同形，不需要新的调用约定。
    private func emitExportStubs(_ block: IRExportBlock) {
        for function in block.functions { emitExportFunction(function) }
        for storage in block.storages { emitExportGetter(storage) }
        emitExportLifecycle(block)
        emitExportStrerror(block)
        for definition in exportCallbackThunkDefs { bodyIR += definition }
    }

    /// C 入口上的形参拼写：函数指针写成裸 `ptr`（C 的 `int32_t (*)(int32_t)` 在 LLVM 里就是指针），
    /// 其余与值的拼写一致。
    private static func cEntrySpelling(_ type: IRType) -> String {
        if case .function = type { return "ptr" }
        return type.llvmSpelling
    }

    /// 导出回调的适配 thunk：`code(env, args)` 里 env 就是 C 的那个函数地址，
    /// thunk 直接 `call ret %env(args)`。每个不同的签名一份，按签名缓存。
    private func exportCallbackThunk(_ type: IRType) -> String {
        guard case .function(let params, let returnType, _) = type else {
            fatalError("IREmitter: export callback thunk requires a function type")
        }
        let ret = returnType?.llvmSpelling ?? "void"
        let key = ret + "|" + params.map { $0.llvmSpelling }.joined(separator: ",")
        if let existing = exportCallbackThunks[key] { return existing }
        let name = "__pini_cb_\(exportCallbackThunkCount)"
        exportCallbackThunkCount += 1
        var entry = ["ptr %env"]
        var forwarded: [String] = []
        for (index, param) in params.enumerated() {
            entry.append("\(param.llvmSpelling) %c\(index)")
            forwarded.append("\(param.llvmSpelling) %c\(index)")
        }
        var definition = "define \(ret) @\(name)(\(entry.joined(separator: ", "))) {\n"
        let argumentList = forwarded.joined(separator: ", ")
        if returnType != nil {
            definition += " %cb.r\(exportCallbackThunkCount) = call \(ret) %env(\(argumentList))\n"
            definition += " ret \(ret) %cb.r\(exportCallbackThunkCount)\n"
        } else {
            definition += " call void %env(\(argumentList))\n ret void\n"
        }
        definition += "}\n\n"
        exportCallbackThunkDefs.append(definition)
        exportCallbackThunks[key] = name
        return name
    }

    /// 一个导出函数的转发体。取用位在边界内填默认实例，交给被调的是副本（与取用点同语义），
    /// 故盒本身不外借 —— 被调方释放形参时不会碰到进程级单例。
    private func emitExportFunction(_ function: IRExportFunction) {
        builder.reset()
        let savedBody = bodyIR
        bodyIR = ""
        var signature: [String] = []
        for (index, type) in function.cParamTypes.enumerated() {
            signature.append("\(Self.cEntrySpelling(type)) %a\(index)")
        }
        let statusPayload = function.statusPayload
        if statusPayload != nil { signature.append("ptr %out") }
        let returnSpelling =
            statusPayload != nil ? "i32" : (function.returnType?.llvmSpelling ?? "void")
        bodyIR = "define \(returnSpelling) @\(function.cName)(\(signature.joined(separator: ", "))) {\n"

        var args: [String] = []
        // 借出的 `String` 形参在转发层复制一份：C 的缓冲归调用方，Pini 侧存下它就得自己持有。
        var borrowed: [String] = []
        var valueIndex = 0
        for param in function.params {
            if param.isUsing {
                let instance = emitGivenBoxPointer(type: param.type)
                args.append("\(builder.printed(instance.llvmType)) \(instance.ssaName)")
            } else {
                if case .string = param.type {
                    usesStringRefcount = true
                    let copy = builder.freshTemp()
                    bodyIR += " \(copy) = call ptr @pini_str_dup(ptr %a\(valueIndex))\n"
                    borrowed.append(copy)
                    args.append("ptr \(copy)")
                } else if case .function = param.type {
                    // C 传进来的是裸地址，Pini 要的是胖指针：配一份适配 thunk，环境位直接放那个地址，
                    // thunk 把 env 当函数调。转发层只搬指针，不碰它的生命周期。
                    let thunk = exportCallbackThunk(param.type)
                    let code = builder.freshTemp()
                    bodyIR += " \(code) = insertvalue { ptr, ptr } undef, ptr @\(thunk), 0\n"
                    let fat = builder.freshTemp()
                    bodyIR +=
                        " \(fat) = insertvalue { ptr, ptr } \(code), ptr %a\(valueIndex), 1\n"
                    args.append("{ ptr, ptr } \(fat)")
                } else {
                    args.append("\(param.type.llvmSpelling) %a\(valueIndex)")
                }
                valueIndex += 1
            }
        }
        let call = "@\(Self.mangle(function.pinName))(\(args.joined(separator: ", ")))"

        if let payload = statusPayload, let resultType = function.returnType?.llvmSpelling {
            // `^T` 的 C 形态：状态码返回、载荷走出参。标签 0 为 ok，与 `resultConstruct` 同一约定。
            let result = builder.freshTemp()
            bodyIR += " \(result) = call \(resultType) \(call)\n"
            releaseBorrowedStrings(borrowed)
            let tag = builder.freshTemp()
            bodyIR += " \(tag) = extractvalue \(resultType) \(result), 0\n"
            let isOk = builder.freshTemp()
            bodyIR += " \(isOk) = icmp eq i64 \(tag), 0\n"
            let okLabel = "export.ok.\(builder.freshLabel())"
            let errLabel = "export.err.\(builder.freshLabel())"
            let doneLabel = "export.done.\(builder.freshLabel())"
            bodyIR += " br i1 \(isOk), label %\(okLabel), label %\(errLabel)\n"
            bodyIR += "\(okLabel):\n"
            let value = builder.freshTemp()
            bodyIR += " \(value) = extractvalue \(resultType) \(result), 1\n"
            bodyIR += " store \(payload.llvmSpelling) \(value), ptr %out\n"
            bodyIR += " br label %\(doneLabel)\n"
            bodyIR += "\(errLabel):\n"
            // 失败码在导出边界算：ErrorValue 基址加 tag，用户枚举查码表或基址加 tag。
            let errPtr = builder.freshTemp()
            bodyIR += " \(errPtr) = extractvalue \(resultType) \(result), 2\n"
            let errCode = builder.freshTemp()
            if function.errorTagged {
                let tagPtr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEPByteOffset(name: tagPtr, base: errPtr, offset: "24") + "\n"
                let tag = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: tag, type: "i32", ptr: tagPtr) + "\n"
                if let codes = function.errorCodes {
                    let table = errorCodeTablePointer(codes)
                    let at = builder.freshTemp()
                    bodyIR +=
                        " \(at) = getelementptr [\(codes.count) x i32], ptr \(table),"
                        + " i64 0, i64 \(tag)\n"
                    bodyIR += " \(errCode) = load i32, ptr \(at)\n"
                } else {
                    bodyIR += " \(errCode) = add i32 \(function.errorBaseCode), \(tag)\n"
                }
            } else {
                bodyIR += " \(errCode) = add i32 \(function.errorBaseCode), 0\n"
            }
            bodyIR += " br label %\(doneLabel)\n"
            bodyIR += "\(doneLabel):\n"
            let code = builder.freshTemp()
            bodyIR += " \(code) = phi i32 [ 0, %\(okLabel) ], [ \(errCode), %\(errLabel) ]\n"
            bodyIR += " ret i32 \(code)\n"
        } else if let returnType = function.returnType {
            let result = builder.freshTemp()
            bodyIR += " \(result) = call \(returnType.llvmSpelling) \(call)\n"
            releaseBorrowedStrings(borrowed)
            bodyIR += " ret \(returnType.llvmSpelling) \(result)\n"
        } else {
            bodyIR += " call void \(call)\n"
            releaseBorrowedStrings(borrowed)
            bodyIR += " ret void\n"
        }
        bodyIR += "}\n\n"
        bodyIR = savedBody + bodyIR
    }

    /// 转发层复制品的归还点：调用一返回就放，早于任何分支 —— 三条出口都要走到；
    /// 被调方若把串存进字段，那份 +1 是它自己 retain 的。
    private func releaseBorrowedStrings(_ copies: [String]) {
        for copy in copies { bodyIR += " call void @pini_str_release(ptr \(copy))\n" }
    }

    /// 给定块的取址函数：物化由 `pini_given_get` 负责，返回的是盒的字段区首地址。
    /// C 看到的结构体只镜像字段，箱头在指针之前，调用方不需要知道它多宽。
    private func emitExportGetter(_ storage: IRExportStorage) {
        let type = IRType.nominal(name: storage.typeName, isObject: false)
        guard let aggregate = type.nominalAggregateSpelling else { return }
        builder.reset()
        let savedBody = bodyIR
        bodyIR = "define ptr @\(storage.getterName)() {\n"
        let boxed = emitGivenBoxPointer(type: type)
        let payload = builder.freshTemp()
        bodyIR +=
            builder.fmtGEP(
                name: payload, aggregate: aggregate, base: boxed.ssaName,
                indices: [0, layout.headerSlotCount]) + "\n"
        bodyIR += " ret ptr \(payload)\n}\n\n"
        bodyIR = savedBody + bodyIR
    }

    /// 两个生命周期符号。`init` 把每个导出的给定块物化一遍，否则 C 可能在首次取用之前读到空槽；
    /// `shutdown` 空实现，盒持有到进程结束，但符号要留 —— 后补必需调用是破坏性 ABI 变更。
    private func emitExportLifecycle(_ block: IRExportBlock) {
        builder.reset()
        let savedBody = bodyIR
        bodyIR = "define void @\(block.initName)() {\n"
        for storage in block.storages {
            _ = emitGivenBoxPointer(type: IRType.nominal(name: storage.typeName, isObject: false))
        }
        bodyIR += " ret void\n}\n\n"
        bodyIR += "define void @\(block.shutdownName)() {\n ret void\n}\n\n"
        bodyIR = savedBody + bodyIR
    }

    /// 码 → 名字：两张模块级常量（码、名字指针）加一层查表转发。名字取条目上的 `类型.用例`，
    /// 与头文件注释同源；固定码 `0`/`1`/`2` 由运行时答，不进表。
    private func emitExportStrerror(_ block: IRExportBlock) {
        let entries = block.errorCodes
        var codePointer = "null"
        var namePointer = "null"
        if !entries.isEmpty {
            let codeName = "@__pini_error_codes_\(block.name)"
            let nameName = "@__pini_error_names_\(block.name)"
            let codes = entries.map { "i32 \($0.code)" }.joined(separator: ", ")
            errorCodeConstantDefs.append(
                "\(codeName) = private constant [\(entries.count) x i32] [\(codes)]")
            let names = entries.map {
                "ptr \(Self.stringPayloadExpression(registerStringConstant($0.display)))"
            }.joined(separator: ", ")
            errorCodeConstantDefs.append(
                "\(nameName) = private constant [\(entries.count) x ptr] [\(names)]")
            codePointer = codeName
            namePointer = nameName
        }
        builder.reset()
        let savedBody = bodyIR
        bodyIR = "define ptr @\(block.name)_strerror(i32 %code) {\n"
        usesErrorShims = true
        let result = builder.freshTemp()
        bodyIR +=
            " \(result) = call ptr @pini_error_lookup(i32 %code, ptr \(codePointer),"
            + " ptr \(namePointer), i32 \(entries.count))\n"
        bodyIR += " ret ptr \(result)\n}\n\n"
        bodyIR = savedBody + bodyIR
    }

    /// 取（并在首次需要时定义）某类型的存放位符号。
    private func ensureGivenSlot(type: IRType) -> String {
        guard case .nominal(let name, _) = type else {
            fatalError("IREmitter: given slot for non-nominal type (IRLowerer guarantees)")
        }
        let symbol = "__given_slot_\(IRName.mangle(name))"
        if givenSlotNames.insert(symbol).inserted {
            givenSlotDefs.append("@\(symbol) = internal global ptr null\n")
        }
        return symbol
    }

    /// 合成（并按类型去重）该类型的初始化函数 `define ptr @__given_init_<T>(ptr %out)`。
    /// 字段初值当普通表达式降载，与 `emitConstruct` 同一套算法，只差落点：写进运行时给的 `%out`。
    /// 故保存/恢复发射上下文、在干净的子上下文里发射；可重入（字段初值可能取用另一个给定块）。
    private func ensureGivenInitializer(type: IRType) -> String {
        guard case .nominal(let name, _) = type,
            let aggregate = type.nominalAggregateSpelling,
            let decl = moduleTypes.first(where: { $0.name == name })
        else {
            fatalError("IREmitter: given initializer for unknown nominal type (IRLowerer guarantees)")
        }
        let symbol = "__given_init_\(IRName.mangle(name))"
        guard givenInitializerNames.insert(symbol).inserted else { return symbol }

        let savedBodyIR = bodyIR
        let savedBuilder = builder
        let savedScopes = scopes
        let savedSlotCounters = slotCounters
        let savedTerminated = terminated
        let savedControlStack = controlStack
        let savedBreakMergeLabels = breakMergeLabels
        let savedCleanupScopeBase = cleanupScopeBase
        let savedReturnType = currentReturnType
        let savedIsMain = currentIsMain
        let savedCaptureSlots = captureSlots
        let savedPendingCleanup = pendingCleanup

        builder = IRBuilder()
        bodyIR = ""
        scopes = [[:]]
        slotCounters = [:]
        terminated = false
        controlStack = []
        breakMergeLabels = []
        cleanupScopeBase = 0
        currentReturnType = nil
        currentIsMain = false
        captureSlots = [:]
        pendingCleanup = []
        // 给定初始化器也是独立体（新 `IRBuilder`）⇒ 临时箱账本同样换一份。
        heldBoxesStack.append(heldBoxes)
        heldBoxes = [:]
        heldAggregatesStack.append(heldAggregates)
        heldAggregates = [:]

        // 引用计数头（第 0 格）：`%out` 是运行时给的**程序级单例盒**，头格写 1；
        //  注意  它**不参与计数释放**（`pini_given_get` 持有到进程结束），写 1 只是形态一致。
        let rcPtr = builder.freshTemp()
        bodyIR += builder.fmtGEP(name: rcPtr, aggregate: aggregate, base: "%out", indices: [0, 0]) + "\n"
        bodyIR += builder.fmtStore(value: "1", type: "i32", ptr: rcPtr) + "\n"
        for (index, field) in decl.fields.enumerated() {
            let fieldPtr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(name: fieldPtr, aggregate: aggregate, base: "%out", indices: [0, layout.fieldSlot(of: index)]) + "\n"
            if let defaultValue = field.defaultValue {
                let value = emitExpr(defaultValue)
                bodyIR +=
                    builder.fmtStore(value: value.ssaName, type: field.type.llvmSpelling, ptr: fieldPtr) + "\n"
            } else {
                bodyIR +=
                    builder.fmtStore(value: zeroConst(for: field.type), type: field.type.llvmSpelling, ptr: fieldPtr)
                    + "\n"
            }
        }
        bodyIR += " ret ptr %out\n"
        givenInitializerDefs.append("define ptr @\(symbol)(ptr %out) {\n" + bodyIR + "}\n\n")

        bodyIR = savedBodyIR
        builder = savedBuilder
        scopes = savedScopes
        slotCounters = savedSlotCounters
        terminated = savedTerminated
        controlStack = savedControlStack
        breakMergeLabels = savedBreakMergeLabels
        cleanupScopeBase = savedCleanupScopeBase
        currentReturnType = savedReturnType
        currentIsMain = savedIsMain
        captureSlots = savedCaptureSlots
        pendingCleanup = savedPendingCleanup
        heldBoxes = heldBoxesStack.popLast() ?? [:]
        heldAggregates = heldAggregatesStack.popLast() ?? [:]
        return symbol
    }

    /// 名义箱的分配：`pini_nominal_alloc` 写头四格（强计数 1、弱计数 0、类型标识、旁表 null）。
    ///  行不通  不用栈 `alloca`：栈上的箱活不过创建帧，而名义值会随返回值 / 字段 / 闭包捕获跨帧。
    /// 大小用过尾指针的整数形式，只依赖聚合体定义；与 `pini_given_get` 的单例盒不是同一条通道。
    private func emitNominalAllocation(aggregate: String, typeID: Int32) -> String {
        usesNominalBoxes = true
        let sizeEnd = builder.freshTemp()
        bodyIR += builder.fmtGEP(name: sizeEnd, aggregate: aggregate, base: "null", indices: [1]) + "\n"
        let sizeTemp = builder.freshTemp()
        bodyIR += " \(sizeTemp) = ptrtoint ptr \(sizeEnd) to i64\n"
        let ptr = builder.freshTemp()
        bodyIR += " \(ptr) = call ptr @pini_nominal_alloc(i64 \(sizeTemp), i32 \(typeID))\n"
        return ptr
    }

    /// 名义类型在模块内的类型标识；未登记的类型答 0（= 未知）。
    private func nominalTypeID(for type: IRType) -> Int32 {
        switch type {
        case .nominal(let name, _): return structTypeIDs[name] ?? 0
        case .enumeration(let name): return enumTypeIDs[name] ?? 0
        default: return 0
        }
    }

    /// MARK: - 释放胶水（名义箱的寿命）

    /// 收集一棵 IR 子树里所有闭包字面量捕获的变量名（含嵌套闭包自己再捕获的）。
    /// 用 `Mirror` 反射而非手写 `switch`：IR 有几十种节点，漏掉一种的症状是「捕获槽还留在栈上」，
    /// 只在跨帧时炸。反射宁可宽 —— 多收只会多一次堆分配，漏收才出错。
    private func capturedNames(in value: Any) -> Set<String> {
        var names: Set<String> = []
        collectCaptures(value, into: &names)
        return names
    }

    private func collectCaptures(_ value: Any, into names: inout Set<String>) {
        if let expr = value as? IRExpr,
            case .closureLiteral(_, _, _, _, let captures, let body, _) = expr
        {
            for capture in captures { names.insert(capture.name) }
            collectCaptures(body, into: &names)
            return
        }
        for child in Mirror(reflecting: value).children {
            collectCaptures(child.value, into: &names)
        }
    }

    /// 名义类型的「胶水专用」拼写：`struct.<mangled>` / `object.<mangled>` / `enum.<mangled>`。
    /// `__release_*` 与 `__copy_*` 两族合成函数都按它去重，同名的 struct 与 enum 才不会撞在一起。
    private func nominalKindSpelling(_ type: IRType) -> String? {
        switch type {
        case .nominal(let name, let isObject):
            return "\(isObject ? "object" : "struct").\(IRName.mangle(name))"
        case .enumeration(let name):
            return "enum.\(IRName.mangle(name))"
        default:
            return nil
        }
    }

    /// 释放胶水对某个字段类型要做的动作。
    /// 名义字段递归调它自己的胶水且不判空（`pini_nominal_release(null)` 返回 0）；容器字段用
    /// `pini_*_destroy` 且必须判空（运行时的 destroy 对 null 是 `pini_panic`）；其余无动作。
    private func releaseCallee(for type: IRType) -> (symbol: String, needsNullGuard: Bool)? {
        if nominalKindSpelling(type) != nil {
            return (ensureReleaseFunction(for: type), false)
        }
        // 字符串字段的释放：`self.字段 = 新串` 的覆盖必须发释放，否则累积形态（`self.buf`）原样二次方。
        // `needsNullGuard = true`：结构体的字符串字段可能还没写过，是 null。
        if isRefcountedString(type) {
            usesStringRefcount = true
            return ("pini_str_release", true)
        }
        if let destroy = Self.collectionDestroySymbol(for: type) {
            return (destroy, true)
        }
        return nil
    }

    /// 某个类型在释放胶水里有没有动作。与 `releaseCallee` 的分工：那个会递归合成子类型胶水（有副作用），
    /// 这个只回答「要不要」—— 分派结构必须在合成之前算出来，否则会为只有标量载荷的 case 生成空 arm。
    private func needsReleaseAction(for type: IRType) -> Bool {
        if nominalKindSpelling(type) != nil { return true }
        if isRefcountedString(type) { return true }
        return Self.collectionDestroySymbol(for: type) != nil
    }

    /// 在胶水体里发一次「释放这个值」的调用；需要判空的那一族先生成分支。
    private func emitReleaseCall(
        callee: (symbol: String, needsNullGuard: Bool), valueName: String, spelling: String, tag: String
    ) {
        guard callee.needsNullGuard else {
            // 名义递归：直接传（null 进去返回 0，不做任何事）
            bodyIR += " call void @\(callee.symbol)(ptr \(valueName))\n"
            return
        }
        let nonNull = builder.freshTemp()
        bodyIR += " \(nonNull) = icmp ne \(spelling) \(valueName), null\n"
        bodyIR +=
            builder.fmtCondBr(cond: nonNull, thenLabelName: "rel.\(tag)", elseLabelName: "cont.\(tag)") + "\n"
        bodyIR += "rel.\(tag):\n"
        bodyIR += " call void @\(callee.symbol)(ptr \(valueName))\n"
        bodyIR += builder.fmtBr(labelName: "cont.\(tag)") + "\n"
        bodyIR += "cont.\(tag):\n"
    }

    /// 逐类型合成的值语义拷贝胶水 `define ptr @__copy_struct_<mangled>(ptr %src)`，规则对齐解释器的
    /// `RuntimeOps.copyIfStruct`：结构体字段递归拷贝；对象 / 枚举字段共享 + retain；容器字段共享 +
    /// retain；标量与字符串直接复制。null 入参返回 null，故调用点不必判空；只为结构体合成。
    private func ensureCopyFunction(for type: IRType) -> String? {
        guard case .nominal(let name, let isObject) = type, !isObject else { return nil }
        guard let decl = moduleTypes.first(where: { $0.name == name }),
            let aggregate = type.nominalAggregateSpelling
        else {
            fatalError("IREmitter: copy glue for unregistered struct (IRLowerer guarantees)")
        }
        let symbol = "__copy_struct_\(IRName.mangle(name))"
        guard copyFunctionNames.insert(symbol).inserted else { return symbol }

        let savedBodyIR = bodyIR
        let savedBuilder = builder
        let savedUsesNominalBoxes = usesNominalBoxes
        builder = IRBuilder()
        bodyIR = ""
        usesNominalBoxes = true

        let isNull = builder.freshTemp()
        bodyIR += " \(isNull) = icmp eq ptr %src, null\n"
        bodyIR += builder.fmtCondBr(cond: isNull, thenLabelName: "null.src", elseLabelName: "copy") + "\n"
        bodyIR += "null.src:\n"
        bodyIR += " ret ptr null\n"
        bodyIR += "copy:\n"
        let sizeEnd = builder.freshTemp()
        bodyIR += builder.fmtGEP(name: sizeEnd, aggregate: aggregate, base: "null", indices: [1]) + "\n"
        let sizeTemp = builder.freshTemp()
        bodyIR += " \(sizeTemp) = ptrtoint ptr \(sizeEnd) to i64\n"
        let dst = builder.freshTemp()
        let copyTypeID = nominalTypeID(for: type)
        bodyIR += " \(dst) = call ptr @pini_nominal_alloc(i64 \(sizeTemp), i32 \(copyTypeID))\n"
        for (index, field) in decl.fields.enumerated() {
            let srcPtr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(name: srcPtr, aggregate: aggregate, base: "%src", indices: [0, layout.fieldSlot(of: index)]) + "\n"
            let value = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: value, type: field.type.llvmSpelling, ptr: srcPtr) + "\n"
            let stored: String
            switch boxFamily(of: field.type) {
            case .container:
                // 容器：共享 + 留一份份额（COW 的分裂逻辑在运行时那一层）
                let raw = value
                bodyIR += " call void @pini_handle_retain(ptr \(raw))\n"
                stored = value
            case .nominal:
                if case .nominal(_, false) = field.type, let sub = ensureCopyFunction(for: field.type) {
                    // 结构体字段：值语义的一部分 ⇒ 递归拷贝
                    let copied = builder.freshTemp()
                    bodyIR += " \(copied) = call ptr @\(sub)(ptr \(value))\n"
                    let typed = copied
                    stored = typed
                } else {
                    // 对象 / 枚举字段：引用语义 ⇒ 共享 + retain
                    let raw = value
                    bodyIR += " call void @pini_nominal_retain(ptr \(raw))\n"
                    stored = value
                }
            case .string:
                // **字符串字段**在结构体拷贝里也要留一份 —— 源箱与新箱是两个持有者。
                //  注意  与另两族同规：`pini_str_retain` 对非本时段分配的串（全局常量）是无操作。
                usesStringRefcount = true
                bodyIR += " call void @pini_str_retain(ptr \(value))\n"
                stored = value
            case nil:
                stored = value  // 标量 / 外呼指针：直接复制
            }
            let dstPtr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(name: dstPtr, aggregate: aggregate, base: dst, indices: [0, layout.fieldSlot(of: index)]) + "\n"
            bodyIR += builder.fmtStore(value: stored, type: field.type.llvmSpelling, ptr: dstPtr) + "\n"
        }
        bodyIR += " ret ptr \(dst)\n"
        copyFunctionDefs.append("define ptr @\(symbol)(ptr %src) {\nentry:\n" + bodyIR + "}\n\n")

        bodyIR = savedBodyIR
        builder = savedBuilder
        usesNominalBoxes = savedUsesNominalBoxes
        return symbol
    }

    /// 按中端填的接收动作落值。发射层不再判「该拷贝还是该保留」—— 只翻译注解。
    @discardableResult
    private func applyAdopt(_ adopt: IRAdopt, _ value: IRValue, type: IRType) -> IRValue {
        switch adopt {
        case .none:
            return value
        case .take:
            // 临时值被持有位置接管 ⇒ 份额转移，本层不再负责释放它：字符串、箱、聚合各出一笔账。
            claimHeldString(value)
            claimHeldBox(value)
            claimHeldAggregate(value)
            return value
        case .copyStruct:
            guard let symbol = ensureCopyFunction(for: type) else {
                return retainCounted(value, type: type)
            }
            let copied = builder.freshTemp()
            bodyIR += " \(copied) = call ptr @\(symbol)(ptr \(value.ssaName))\n"
            let typed = copied
            return IRValue(llvmType: type.llvmTag, ssaName: typed)
        case .retain:
            return retainCounted(value, type: type)
        }
    }

    /// 计数族留一份；聚合按成员递归；不在计数族的（标量 · 空名单聚合）零动作。
    private func retainCounted(_ value: IRValue, type: IRType) -> IRValue {
        if case .aggregate = type.shareClass {
            retainAggregateMembers(value, type: type)
            return value
        }
        if case .retained(.char) = type.shareClass {
            usesCharacterShims = true
            let kept = builder.freshTemp()
            bodyIR += " \(kept) = call i64 @pini_char_retain(i64 \(value.ssaName))\n"
            return IRValue(llvmType: "i64", ssaName: kept)
        }
        guard let family = boxFamily(of: type) else { return value }
        let raw = value.ssaName
        switch family {
        case .container:
            bodyIR += " call void @pini_handle_retain(ptr \(raw))\n"
        case .nominal:
            usesNominalBoxes = true
            bodyIR += " call void @pini_nominal_retain(ptr \(raw))\n"
        case .string:
            usesStringRefcount = true
            bodyIR += " call void @pini_str_retain(ptr \(raw))\n"
        }
        return value
    }

    /// 该对象类型的析构符号（已 mangle），没声明答 nil。方法在 IR 里的名字是 `<方法>__<类型>`，
    /// 语义层已保证每个类型至多一个且零形参零返回，故这里只按名取一次。
    private func deinitFunctionName(for typeName: String) -> String? {
        let symbol = Self.mangle("deinit__\(typeName)")
        return moduleFunctions[symbol] == nil ? nil : symbol
    }

    /// 逐类型合成的释放胶水 `define void @__release_<kind>_<mangled>(ptr %box)`：先 `pini_nominal_release`
    /// 减头格，返回 1 表示归零，只有归零才进 sweep 逐字段释放并 `free`。
    /// 自引用类型靠「名字先占位」防合成期无限递归；枚举按 tag 分派，未选中 case 的载荷槽不碰。
    private func ensureReleaseFunction(for type: IRType) -> String {
        guard let kind = nominalKindSpelling(type) else {
            fatalError("IREmitter: release glue for non-nominal type (caller gates this)")
        }
        let symbol = "__release_\(kind)"
        guard releaseFunctionNames.insert(symbol).inserted else { return symbol }

        let savedBodyIR = bodyIR
        let savedBuilder = builder
        let savedUsesNominalBoxes = usesNominalBoxes
        builder = IRBuilder()
        bodyIR = ""
        usesNominalBoxes = true  // 胶水体自己要用 pini_nominal_release

        let dead = builder.freshTemp()
        bodyIR += " \(dead) = call i32 @pini_nominal_release(ptr %box)\n"
        let isZero = builder.freshTemp()
        bodyIR += " \(isZero) = icmp ne i32 \(dead), 0\n"
        bodyIR += builder.fmtCondBr(cond: isZero, thenLabelName: "sweep", elseLabelName: "done") + "\n"
        bodyIR += "sweep:\n"

        switch type {
        case .nominal(let name, _):
            guard let decl = moduleTypes.first(where: { $0.name == name }),
                let aggregate = type.nominalAggregateSpelling
            else {
                fatalError("IREmitter: release glue for unregistered nominal (IRLowerer guarantees)")
            }
            // 析构先跑：此刻字段还活着，清扫在它之后；类型没声明析构就不出这一行。
            // 实参就是 `%box` 本身：不透明指针下 `ptr` 无需转到具名类型，常量表达式也不再引用它。
            if let deinitSymbol = deinitFunctionName(for: name) {
                bodyIR += " call void @\(deinitSymbol)(ptr %box)\n"
            }
            for (index, field) in decl.fields.enumerated() {
                guard let callee = releaseCallee(for: field.type) else { continue }
                let fieldPtr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEP(name: fieldPtr, aggregate: aggregate, base: "%box", indices: [0, layout.fieldSlot(of: index)])
                    + "\n"
                let value = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: value, type: field.type.llvmSpelling, ptr: fieldPtr) + "\n"
                emitReleaseCall(
                    callee: callee, valueName: value, spelling: field.type.llvmSpelling, tag: "f\(index)")
            }
        case .enumeration(let name):
            guard let enumDecl = moduleEnums.first(where: { $0.name == name }),
                let aggregate = type.nominalAggregateSpelling
            else {
                fatalError(
                    "IREmitter: release glue for unregistered enum " + name + " in "
                        + currentFunctionDescription
                        + " (registered: " + moduleEnums.map(\.name).joined(separator: ",") + ")")
            }
            let tagPtr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(
                    name: tagPtr, aggregate: aggregate, base: "%box", indices: [0, layout.enumTagSlot])
                + "\n"
            let tagValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: tagValue, type: "i32", ptr: tagPtr) + "\n"
            //  注意  判据必须用 case 自己的 `payloadTypes`，不能用 `slotTypes`：同一个槽在不同 case 里可以是不同
            // 类型（如槽 0 在 `simple` 里是 `String`、在 `tupleType` 里是 `TypeAnnotationList`），按槽统一
            // 判断会给「槽里其实是字符串常量」的 case 也生成释放。另一半判据是只挑真有释放动作的 case。
            let payloadCases = enumDecl.cases.enumerated().filter { entry in
                entry.element.payloadTypes.contains { needsReleaseAction(for: $0) }
            }
            let afterLabel = "rel.cases.after"
            for (position, entry) in payloadCases.enumerated() {
                let (caseIndex, enumCase) = (entry.offset, entry.element)
                let matches = builder.freshTemp()
                bodyIR += " \(matches) = icmp eq i32 \(tagValue), \(enumCase.tag)\n"
                let armLabel = "rel.case.\(caseIndex)"
                let nextLabel =
                    position + 1 < payloadCases.count ? "rel.next.\(caseIndex)" : afterLabel
                bodyIR +=
                    builder.fmtCondBr(cond: matches, thenLabelName: armLabel, elseLabelName: nextLabel) + "\n"
                bodyIR += "\(armLabel):\n"
                for (slot, payloadType) in enumCase.payloadTypes.enumerated() {
                    guard let callee = releaseCallee(for: payloadType) else { continue }
                    // 拼写跟着**这个 case 的实际载荷类型**走 —— 与构造点的 `store` 同一套拼写。
                    let slotSpelling = payloadType.llvmSpelling
                    let fieldPtr = builder.freshTemp()
                    bodyIR +=
                        builder.fmtGEP(
                            name: fieldPtr, aggregate: aggregate, base: "%box",
                            indices: [0, layout.enumPayloadSlot(of: slot)])
                        + "\n"
                    let value = builder.freshTemp()
                    bodyIR += builder.fmtLoad(name: value, type: slotSpelling, ptr: fieldPtr) + "\n"
                    emitReleaseCall(
                        callee: callee, valueName: value, spelling: slotSpelling,
                        tag: "c\(caseIndex)s\(slot)")
                }
                bodyIR += builder.fmtBr(labelName: afterLabel) + "\n"
                if position + 1 < payloadCases.count {
                    bodyIR += "rel.next.\(caseIndex):\n"
                }
            }
            if !payloadCases.isEmpty {
                bodyIR += "\(afterLabel):\n"
            }
        default:
            break
        }

        bodyIR += " call void @free(ptr %box)\n"
        bodyIR += builder.fmtBr(labelName: "done") + "\n"
        bodyIR += "done:\n"
        bodyIR += " ret void\n"
        releaseFunctionDefs.append("define void @\(symbol)(ptr %box) {\nentry:\n" + bodyIR + "}\n\n")

        bodyIR = savedBodyIR
        builder = savedBuilder
        usesNominalBoxes = savedUsesNominalBoxes
        return symbol
    }

    /// 聚合元素的成员钩子：`__pini_agg_<n>_retain` / `__pini_agg_<n>_release`，入参是元素字节的地址。
    ///  注意  数组里存的是**内联结构体**，运行时不知道布局 ⇒ 深拷与销毁都调这两个函数；
    /// 按类型本身去重：同一形状只合成一对，拼写作键会把成分不同的聚合并成一个。
    private func ensureAggregateHooks(for type: IRType) -> (retain: String, release: String) {
        if let existing = aggregateHooks[type] { return existing }
        let stem = "__pini_agg_\(aggregateHooks.count)"
        let pair = (retain: "\(stem)_retain", release: "\(stem)_release")
        aggregateHooks[type] = pair

        // 名义箱与枚举箱：槽里存的是箱指针，保留加头格，归还交给逐类型合成的 `__release_*`。
        //  行不通  走下面那套逐成员钩子：`ownedAggregateMembers` 对名义类型是空表，会生成一对空函数，
        // 数组销毁只搬走指针、箱永远不还。
        if let family = boxFamily(of: type), family == .nominal {
            let releaseSymbol = ensureReleaseFunction(for: type)
            for (symbol, isRetain) in [(pair.retain, true), (pair.release, false)] {
                let savedBodyIR = bodyIR
                let savedBuilder = builder
                builder = IRBuilder()
                bodyIR = ""
                let loaded = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: "%slot") + "\n"
                if isRetain {
                    bodyIR += " call void @pini_nominal_retain(ptr \(loaded))\n"
                } else {
                    bodyIR += " call void @\(releaseSymbol)(ptr \(loaded))\n"
                }
                bodyIR += " ret void\n"
                aggregateHookDefs.append("define void @\(symbol)(ptr %slot) {\nentry:\n" + bodyIR + "}\n\n")
                bodyIR = savedBodyIR
                builder = savedBuilder
            }
            return pair
        }

        for (symbol, isRetain) in [(pair.retain, true), (pair.release, false)] {
            let savedBodyIR = bodyIR
            let savedBuilder = builder
            builder = IRBuilder()
            bodyIR = ""
            let loaded = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: "%slot") + "\n"
            let value = IRValue(llvmType: type.llvmTag, ssaName: loaded)
            if isRetain {
                retainAggregateMembers(value, type: type)
            } else {
                releaseAggregateMembers(value, type: type)
            }
            bodyIR += " ret void\n"
            aggregateHookDefs.append("define void @\(symbol)(ptr %slot) {\nentry:\n" + bodyIR + "}\n\n")
            bodyIR = savedBodyIR
            builder = savedBuilder
        }
        return pair
    }

    private func emitConstruct(type: IRType) -> IRValue {
        guard case .nominal(let name, _) = type,
            let aggregate = type.nominalAggregateSpelling,
            let decl = moduleTypes.first(where: { $0.name == name })
        else {
            fatalError("IREmitter: construct of unknown nominal type (IRLowerer guarantees)")
        }
        // 名义箱：分配器写四格头，字段从头之后的第一格起 —— 槽位问布局。
        // `isObject` 只影响聚合名拼写 —— 头两边都有，字段偏移不再分类讨论。
        let ptr = emitNominalAllocation(aggregate: aggregate, typeID: nominalTypeID(for: type))
        // 新箱起始 +1；入账由求值出口按效果表统一做。
        let zero = zeroConst(for:)
        for (index, field) in decl.fields.enumerated() {
            let fieldPtr = builder.freshTemp()
            bodyIR += builder.fmtGEP(name: fieldPtr, aggregate: aggregate, base: ptr, indices: [0, layout.fieldSlot(of: index)]) + "\n"
            if let defaultValue = field.defaultValue {
                let value = emitExpr(defaultValue)
                bodyIR += builder.fmtStore(value: value.ssaName, type: field.type.llvmSpelling, ptr: fieldPtr) + "\n"
            } else {
                bodyIR += builder.fmtStore(value: zeroConst(for: field.type), type: field.type.llvmSpelling, ptr: fieldPtr) + "\n"
            }
        }
        return IRValue(llvmType: type.llvmTag, ssaName: ptr)
    }

    /// 按字段类型的 LLVM 拼写给出零值常量。
    private func zeroConst(for type: IRType) -> String {
        switch type {
        case .i8, .u8, .i32, .i64, .u64, .boolean: return "0"
        case .f64: return "0.0"
        default: return "null"
        }
    }

    /// 清空一个槽用的常量。可选必须写成标签 1（无值）的完整聚合 —— 标签 0 是「有值」，
    /// 直接写零值会把槽留成「有值但载荷为空」，后续读取拿到假值。其余类型 zeroinitializer 即空。
    private func clearedConst(for type: IRType) -> String {
        if case .optional(let wrapped) = type {
            return "{ i64 1, \(wrapped.llvmSpelling) undef }"
        }
        return "zeroinitializer"
    }

    /// `container.slice(start, end)`：边界语义（负界尾计数、两端夹紧、空区间独立）全在运行时段。
    /// 数组与切片接收者走单条 `pini_array_slice` 共享视图；字符串走 `pini_string_slice` 按字素复制。
    private func emitSliceCall(container: IRExpr, start: IRExpr, end: IRExpr, type: IRType) -> IRValue {
        let containerType = irType(of: container)
        let containerValue = emitExpr(container)

        if containerType == .string {
            let startOpen = sliceBoundIsOpen(start)
            let endOpen = sliceBoundIsOpen(end)
            let startOperand = startOpen ? "0" : emitExpr(start).ssaName
            let endOperand = endOpen ? "0" : emitExpr(end).ssaName
            usesStringShims = true
            let sliced = builder.freshTemp()
            bodyIR +=
                " \(sliced) = call ptr @pini_string_slice(ptr \(containerValue.ssaName), "
                + "i32 \(startOpen ? "0" : "1"), i32 \(startOperand), "
                + "i32 \(endOpen ? "0" : "1"), i32 \(endOperand))\n"
            releaseOperand(container, containerValue)
            return IRValue(llvmType: "i8*", ssaName: sliced)
        }

        guard containerType.isArray || containerType.isSlice else {
            fatalError("IREmitter: slice on non-array/slice/string type '\(containerType)' (IRLowerer gates)")
        }
        let startOpen = sliceBoundIsOpen(start)
        let endOpen = sliceBoundIsOpen(end)
        let startOperand = startOpen ? "0" : emitExpr(start).ssaName
        let endOperand = endOpen ? "0" : emitExpr(end).ssaName
        let sliced = builder.freshTemp()
        bodyIR +=
            " \(sliced) = call ptr @pini_array_slice(ptr \(containerValue.ssaName), "
            + "i32 \(startOpen ? "0" : "1"), i32 \(startOperand), "
            + "i32 \(endOpen ? "0" : "1"), i32 \(endOperand))\n"
        if case .slice(let element) = type {
            emitAggregateElementHooks(sliced, elementType: element)
        }
        releaseOperand(container, containerValue)
        return IRValue(llvmType: "%pini_array*", ssaName: sliced)
    }

    /// `Dictionary.toArray()`：按条目序建立 `Array<(K, V)>`，键值各取一份份额装进元组聚合。
    private func emitDictionaryToArray(receiver: IRValue, resultType: IRType) -> IRValue {
        guard case .array(let elementType) = resultType,
            case .tuple(_, let fields) = elementType, fields.count == 2
        else {
            fatalError("IREmitter: Dictionary.toArray result must be Array<(K, V)> (IRLowerer guarantees)")
        }
        let keyType = fields[0]
        let valueType = fields[1]
        let (tupleSpelling, width, elemTag) = arrayElementABI(elementType, allowAggregate: true)
        let raw = receiver.ssaName
        let count = builder.freshTemp()
        bodyIR += " \(count) = call i32 @pini_dict_len(ptr \(raw))\n"
        let create = builder.freshTemp()
        bodyIR += " \(create) = call ptr @pini_array_create(i32 \(count))\n"
        emitAggregateElementHooks(create, elementType: elementType)
        let handleSlot = builder.freshTemp()
        entryAlloca(name: handleSlot, type: "%pini_array*")
        bodyIR += builder.fmtStore(value: create, type: "%pini_array*", ptr: handleSlot) + "\n"
        let indexSlot = builder.freshTemp()
        entryAlloca(name: indexSlot, type: "i32")
        bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: indexSlot) + "\n"
        let id = builder.freshLabel()
        let condLabel = "dict.toarray.cond.\(id)"
        let bodyLabel = "dict.toarray.body.\(id)"
        let incLabel = "dict.toarray.inc.\(id)"
        let endLabel = "dict.toarray.end.\(id)"
        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        bodyIR += "\(condLabel):\n"
        let index = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: index, type: "i32", ptr: indexSlot) + "\n"
        let inBounds = builder.freshTemp()
        bodyIR += " \(inBounds) = icmp slt i32 \(index), \(count)\n"
        bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: endLabel) + "\n"
        bodyIR += "\(bodyLabel):\n"
        let current = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: current, type: "%pini_array*", ptr: handleSlot) + "\n"
        let keyBox = builder.freshTemp()
        bodyIR += " \(keyBox) = call ptr @pini_dict_key_at(ptr \(raw), i32 \(index))\n"
        let valueBox = builder.freshTemp()
        bodyIR += " \(valueBox) = call ptr @pini_dict_val_at(ptr \(raw), i32 \(index))\n"
        let keyValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: keyValue, type: keyType.llvmSpelling, ptr: keyBox) + "\n"
        let valueValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: valueValue, type: valueType.llvmSpelling, ptr: valueBox) + "\n"
        let first = builder.freshTemp()
        bodyIR += " \(first) = insertvalue \(tupleSpelling) undef, \(keyType.llvmSpelling) \(keyValue), 0\n"
        let packed = builder.freshTemp()
        bodyIR += " \(packed) = insertvalue \(tupleSpelling) \(first), \(valueType.llvmSpelling) \(valueValue), 1\n"
        let boxPtr = builder.freshTemp()
        entryAlloca(name: boxPtr, type: tupleSpelling)
        bodyIR += builder.fmtStore(value: packed, type: tupleSpelling, ptr: boxPtr) + "\n"
        if elementType.holdsAShare {
            let hooks = ensureAggregateHooks(for: elementType)
            bodyIR += " call void @\(hooks.retain)(ptr \(boxPtr))\n"
        }
        let newRaw = builder.freshTemp()
        bodyIR += " \(newRaw) = call ptr @pini_array_set(ptr \(current), i32 \(index), ptr \(boxPtr), i32 \(width), i32 \(elemTag))\n"
        bodyIR += builder.fmtStore(value: newRaw, type: "%pini_array*", ptr: handleSlot) + "\n"
        bodyIR += builder.fmtBr(labelName: incLabel) + "\n"
        bodyIR += "\(incLabel):\n"
        let nextIndex = builder.freshTemp()
        bodyIR += " \(nextIndex) = add i32 \(index), 1\n"
        bodyIR += builder.fmtStore(value: nextIndex, type: "i32", ptr: indexSlot) + "\n"
        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        bodyIR += "\(endLabel):\n"
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: "%pini_array*", ptr: handleSlot) + "\n"
        return IRValue(llvmType: "%pini_array*", ssaName: result)
    }

    /// `Set.toArray()`：按集合遍历序把元素搬进 `Array<T>`；计数元素逐份留。
    private func emitSetToArray(receiver: IRValue, resultType: IRType) -> IRValue {
        guard case .array(let elementType) = resultType else {
            fatalError("IREmitter: Set.toArray result must be an Array (IRLowerer guarantees)")
        }
        let (_, width, elemTag) = arrayElementABI(elementType, allowAggregate: true)
        let raw = receiver.ssaName
        let count = builder.freshTemp()
        bodyIR += " \(count) = call i32 @pini_set_len(ptr \(raw))\n"
        let create = builder.freshTemp()
        bodyIR += " \(create) = call ptr @pini_array_create(i32 \(count))\n"
        emitAggregateElementHooks(create, elementType: elementType)
        let handleSlot = builder.freshTemp()
        entryAlloca(name: handleSlot, type: "%pini_array*")
        bodyIR += builder.fmtStore(value: create, type: "%pini_array*", ptr: handleSlot) + "\n"
        let indexSlot = builder.freshTemp()
        entryAlloca(name: indexSlot, type: "i32")
        bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: indexSlot) + "\n"
        let id = builder.freshLabel()
        let condLabel = "set.toarray.cond.\(id)"
        let bodyLabel = "set.toarray.body.\(id)"
        let incLabel = "set.toarray.inc.\(id)"
        let endLabel = "set.toarray.end.\(id)"
        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        bodyIR += "\(condLabel):\n"
        let index = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: index, type: "i32", ptr: indexSlot) + "\n"
        let inBounds = builder.freshTemp()
        bodyIR += " \(inBounds) = icmp slt i32 \(index), \(count)\n"
        bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: endLabel) + "\n"
        bodyIR += "\(bodyLabel):\n"
        let current = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: current, type: "%pini_array*", ptr: handleSlot) + "\n"
        let elementBox = builder.freshTemp()
        bodyIR += " \(elementBox) = call ptr @pini_set_at(ptr \(raw), i32 \(index))\n"
        if let family = boxFamily(of: elementType) {
            emitElementRetain(boxPtr: elementBox, elementType: elementType, family: family)
        } else if case .aggregate = elementType.shareClass, elementType.holdsAShare {
            let hooks = ensureAggregateHooks(for: elementType)
            bodyIR += " call void @\(hooks.retain)(ptr \(elementBox))\n"
        }
        let newRaw = builder.freshTemp()
        bodyIR += " \(newRaw) = call ptr @pini_array_set(ptr \(current), i32 \(index), ptr \(elementBox), i32 \(width), i32 \(elemTag))\n"
        bodyIR += builder.fmtStore(value: newRaw, type: "%pini_array*", ptr: handleSlot) + "\n"
        bodyIR += builder.fmtBr(labelName: incLabel) + "\n"
        bodyIR += "\(incLabel):\n"
        let nextIndex = builder.freshTemp()
        bodyIR += " \(nextIndex) = add i32 \(index), 1\n"
        bodyIR += builder.fmtStore(value: nextIndex, type: "i32", ptr: indexSlot) + "\n"
        bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
        bodyIR += "\(endLabel):\n"
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: "%pini_array*", ptr: handleSlot) + "\n"
        return IRValue(llvmType: "%pini_array*", ssaName: result)
    }

    /// 从 `pini_array_get` 交出的元素箱里读出计数族值并留一份（箱仍归源数组，这里只加计数）。
    private func emitElementRetain(boxPtr: String, elementType: IRType, family: BoxFamily) {
        let value = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: value, type: elementType.llvmSpelling, ptr: boxPtr) + "\n"
        let raw = value
        switch family {
        case .container:
            bodyIR += " call void @pini_handle_retain(ptr \(raw))\n"
        case .nominal:
            usesNominalBoxes = true
            bodyIR += " call void @pini_nominal_retain(ptr \(raw))\n"
        case .string:
            usesStringRefcount = true
            bodyIR += " call void @pini_str_retain(ptr \(raw))\n"
        }
    }

    /// 追加一个元素，产出**新的**数组句柄：入参句柄与其内容都不动，
    /// 与 `slice` 同一种函数式形状。元素 ABI（宽度 + tag）与别名规则取自
    /// 下标写入用的那张表 —— 借来的值保留一份，新造的值直接转移。
    private func emitArrayAppend(
        receiver: IRValue, elementNode: IRExpr, elementValue: IRValue, elementType: IRType
    ) -> IRValue {
        let (elemSpelling, width, elemTag) = arrayElementABI(elementType, allowAggregate: true)
        adoptElement(elementNode, elementValue, type: elementType)
        let boxPtr = builder.freshTemp()
        entryAlloca(name: boxPtr, type: elemSpelling)
        bodyIR += builder.fmtStore(value: elementValue.ssaName, type: elemSpelling, ptr: boxPtr) + "\n"
        let raw = receiver.ssaName
        let appended = builder.freshTemp()
        bodyIR += " \(appended) = call ptr @pini_array_append(ptr \(raw), ptr \(boxPtr), i32 \(width), i32 \(elemTag))\n"
        emitAggregateElementHooks(appended, elementType: elementType)
        let typed = appended
        return IRValue(llvmType: "%pini_array*", ssaName: typed)
    }

    /// `xs.last()`：末元素。空数组由 `pini_array_get` 的负下标判定终止，与 `xs[len(xs) - 1]`
    /// 同一条断言通道。 注意  调用节点的返回值按新份额记账，计数元素得在这里留一份再交出。
    private func emitArrayLast(receiver: IRValue, elementType: IRType) -> IRValue {
        let raw = receiver.ssaName
        let lastIndex = emitLastIndex(raw: raw)
        let boxPtr = builder.freshTemp()
        bodyIR += " \(boxPtr) = call ptr @pini_array_get(ptr \(raw), i32 \(lastIndex))\n"
        let value = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: value, type: elementType.llvmSpelling, ptr: boxPtr) + "\n"
        return retainCounted(
            IRValue(llvmType: elementType.llvmTag, ssaName: value), type: elementType)
    }

    /// `xs.pop()`：`(去掉末元素的数组, 末元素)`。两个字段都是新份额 —— 数组是刚建的，
    /// 元素在这里留一份。空数组的终止同 `last`：先读末元素，负下标即 panic。
    private func emitArrayPop(
        receiver: IRValue, elementType: IRType, resultType: IRType
    ) -> IRValue {
        let raw = receiver.ssaName
        let lastIndex = emitLastIndex(raw: raw)
        let boxPtr = builder.freshTemp()
        bodyIR += " \(boxPtr) = call ptr @pini_array_get(ptr \(raw), i32 \(lastIndex))\n"
        let value = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: value, type: elementType.llvmSpelling, ptr: boxPtr) + "\n"
        let keptLast = retainCounted(
            IRValue(llvmType: elementType.llvmTag, ssaName: value), type: elementType)
        let view = builder.freshTemp()
        bodyIR +=
            " \(view) = call ptr @pini_array_slice(ptr \(raw), i32 1, i32 0, i32 1, i32 \(lastIndex))\n"
        let withoutLastRaw = builder.freshTemp()
        bodyIR += " \(withoutLastRaw) = call ptr @pini_slice_to_array(ptr \(view))\n"
        bodyIR += " call void @pini_array_destroy(ptr \(view))\n"
        let withoutLast = IRValue(llvmType: "%pini_array*", ssaName: withoutLastRaw)
        let aggregate = resultType.llvmSpelling
        let head = builder.freshTemp()
        bodyIR += " \(head) = insertvalue \(aggregate) undef, ptr \(withoutLast.ssaName), 0\n"
        let pair = builder.freshTemp()
        bodyIR +=
            " \(pair) = insertvalue \(aggregate) \(head), "
            + "\(elementType.llvmSpelling) \(keptLast.ssaName), 1\n"
        return IRValue(llvmType: aggregate, ssaName: pair)
    }

    /// 末元素下标 `count - 1`：`count == 0` 时是 `-1`，由 `pini_array_get` 的边界判定终止。
    private func emitLastIndex(raw: String) -> String {
        let count = builder.freshTemp()
        bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
        let index = builder.freshTemp()
        bodyIR += " \(index) = sub i32 \(count), 1\n"
        return index
    }

    /// 切片的界是否是开界（`s[lo...]` / `s[...hi]` / `s[...]`）。判据是语法节点
    /// （`optionalConstruct` 的 `isSome == false`）而不是值 ⇒ 发射期即可定死，
    /// 运行时段只收一个标志位（C ABI 面没有 Optional 这个类型）。
    private func sliceBoundIsOpen(_ bound: IRExpr) -> Bool {
        if case .optionalConstruct(let isSome, _, _) = bound, !isSome { return true }
        return false
    }

    /// `arr.get(i)`：宽容读取 —— 负下标按尾部计数、越界检查、
    /// 命中给 some(载荷)、否则 none。数组经运行时句柄读，串的字素数
    /// 与字符也取自运行时。聚合经栈槽流转，故分支汇合不需要 phi。
    private func emitOptionalGet(container: IRExpr, index: IRExpr, type: IRType) -> IRValue {
        guard case .optional(let wrapped) = type else {
            fatalError("IREmitter: optionalGet type is not Optional (IRLowerer guarantees)")
        }
        let aggregate = type.llvmSpelling
        let containerValue = emitExpr(container)
        let indexValue = emitExpr(index)

        // 字典的宽容读：先问存在性再取值。`pini_dict_get` 对缺失键 panic，
        // 故「读回空再看」在这里不成立 —— 缺失键会直接终止进程。
        if case .dict(let keyType, _) = irType(of: container) {
            return emitDictOptionalGet(
                dict: containerValue, key: indexValue, keyType: keyType,
                wrapped: wrapped, aggregate: aggregate)
        }

        let isStringReceiver = irType(of: container) == .string
        let count: String
        var arrayRaw: String? = nil
        if isStringReceiver {
            // 契约 §2.9 第 22 条：String 的「字符」= **字素簇**（与 `len` 同一定义）。
            usesStringShims = true
            count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_string_count(ptr \(containerValue.ssaName))\n"
        } else {
            let raw = containerValue.ssaName
            arrayRaw = raw
            count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
        }
        let effective = tailCountIndex(index: indexValue.ssaName, count: count)

        let slot = builder.freshTemp()
        entryAlloca(name: slot, type: aggregate)
        let id = builder.freshLabel()
        let someLabel = "get.some.\(id)"
        let noneLabel = "get.none.\(id)"
        let endLabel = "get.end.\(id)"
        let inBounds = builder.freshTemp()
        bodyIR += " \(inBounds) = icmp slt i32 \(effective), \(count)\n"
        let notNegative = builder.freshTemp()
        bodyIR += " \(notNegative) = icmp sge i32 \(effective), 0\n"
        let ok = builder.freshTemp()
        bodyIR += " \(ok) = and i1 \(inBounds), \(notNegative)\n"
        bodyIR += builder.fmtCondBr(cond: ok, thenLabelName: someLabel, elseLabelName: noneLabel) + "\n"

        bodyIR += "\(someLabel):\n"
        let value: String
        if isStringReceiver {
            // 到此 `effective` 必在 `[0, count)` ⇒ 运行时段不会 panic（容错通道）。
            let charAt = builder.freshTemp()
            bodyIR +=
                " \(charAt) = call i64 @pini_string_char_at(ptr \(containerValue.ssaName), "
                + "i32 \(effective))\n"
            value = charAt
        } else {
            let boxPtr = builder.freshTemp()
            bodyIR += " \(boxPtr) = call ptr @pini_array_get(ptr \(arrayRaw!), i32 \(effective))\n"
            let loaded = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: loaded, type: wrapped.llvmSpelling, ptr: boxPtr) + "\n"
            value = loaded
        }
        let some0 = builder.freshTemp()
        bodyIR += " \(some0) = insertvalue \(aggregate) undef, i64 0, 0\n"
        let some1 = builder.freshTemp()
        bodyIR += " \(some1) = insertvalue \(aggregate) \(some0), \(wrapped.llvmSpelling) \(value), 1\n"
        bodyIR += builder.fmtStore(value: some1, type: aggregate, ptr: slot) + "\n"
        bodyIR += builder.fmtBr(labelName: endLabel) + "\n"

        bodyIR += "\(noneLabel):\n"
        let none0 = builder.freshTemp()
        bodyIR += " \(none0) = insertvalue \(aggregate) undef, i64 1, 0\n"
        bodyIR += builder.fmtStore(value: none0, type: aggregate, ptr: slot) + "\n"
        bodyIR += builder.fmtBr(labelName: endLabel) + "\n"

        bodyIR += "\(endLabel):\n"
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: aggregate, ptr: slot) + "\n"
        return IRValue(llvmType: aggregate, ssaName: result)
    }

    /// 字典的宽容读：`contains` 先行，命中才走 `get`（后者对缺失键 panic）。
    /// 两条路径共用同一个 boxed key，判断与取值之间没有中间写，故不需要二次校验。
    private func emitDictOptionalGet(
        dict: IRValue, key: IRValue, keyType: IRType,
        wrapped: IRType, aggregate: String
    ) -> IRValue {
        let (keySpelling, keyWidth, keyTag) = arrayElementABI(keyType)
        let keyBox = boxValue(key, spelling: keySpelling)
        let raw = dict.ssaName
        let present = builder.freshTemp()
        bodyIR +=
            " \(present) = call i32 @pini_dict_contains(ptr \(raw), ptr \(keyBox), "
            + "i32 \(keyWidth), i32 \(keyTag))\n"
        let slot = builder.freshTemp()
        entryAlloca(name: slot, type: aggregate)
        let id = builder.freshLabel()
        let someLabel = "dget.some.\(id)"
        let noneLabel = "dget.none.\(id)"
        let endLabel = "dget.end.\(id)"
        let hit = builder.freshTemp()
        bodyIR += " \(hit) = icmp ne i32 \(present), 0\n"
        bodyIR += builder.fmtCondBr(cond: hit, thenLabelName: someLabel, elseLabelName: noneLabel) + "\n"

        bodyIR += "\(someLabel):\n"
        let valueBox = builder.freshTemp()
        bodyIR +=
            " \(valueBox) = call ptr @pini_dict_get(ptr \(raw), ptr \(keyBox), "
            + "i32 \(keyWidth), i32 \(keyTag))\n"
        let value = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: value, type: wrapped.llvmSpelling, ptr: valueBox) + "\n"
        let some0 = builder.freshTemp()
        bodyIR += " \(some0) = insertvalue \(aggregate) undef, i64 0, 0\n"
        let some1 = builder.freshTemp()
        bodyIR += " \(some1) = insertvalue \(aggregate) \(some0), \(wrapped.llvmSpelling) \(value), 1\n"
        bodyIR += builder.fmtStore(value: some1, type: aggregate, ptr: slot) + "\n"
        bodyIR += builder.fmtBr(labelName: endLabel) + "\n"

        bodyIR += "\(noneLabel):\n"
        let none0 = builder.freshTemp()
        bodyIR += " \(none0) = insertvalue \(aggregate) undef, i64 1, 0\n"
        bodyIR += builder.fmtStore(value: none0, type: aggregate, ptr: slot) + "\n"
        bodyIR += builder.fmtBr(labelName: endLabel) + "\n"

        bodyIR += "\(endLabel):\n"
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: aggregate, ptr: slot) + "\n"
        return IRValue(llvmType: aggregate, ssaName: result)
    }

    /// 尾部计数下标解析：`i < 0 ? count + i : i`，用一条 select 表达 ——
    /// 越界策略由调用方各自决定。
    private func tailCountIndex(index: String, count: String) -> String {
        let isNegative = builder.freshTemp()
        bodyIR += " \(isNegative) = icmp slt i32 \(index), 0\n"
        let adjusted = builder.freshTemp()
        bodyIR += " \(adjusted) = add i32 \(count), \(index)\n"
        let effective = builder.freshTemp()
        bodyIR += " \(effective) = select i1 \(isNegative), i32 \(adjusted), i32 \(index)\n"
        return effective
    }

    // MARK: - 数组族

    /// 针对运行时 `_PiniTag` 的元素装箱 ABI：tag 把裸标量与嵌套容器句柄分开
    /// （释放 / COW 走后者）。串用裸指针 tag，**不是**句柄 tag ——
    /// 不可变 C 串没有份额计数，按句柄 tag 装箱会让字典 COW 去 retain 常量字节。
    private func arrayElementABI(
        _ type: IRType, allowAggregate: Bool = false
    ) -> (spelling: String, width: String, tag: Int32) {
        switch type {
        case .i32: return ("i32", "4", 0)
        // 其余整数宽度按自身宽度装箱（tag 0 = 纯标量，无成员份额）：字节缓冲与定长整数表
        // 都靠这一格；缺了它，`Array<U8>` 只有解释器能跑，编译器源码上不了原生通道。
        case .i8, .u8: return ("i8", "1", 0)
        case .i64, .u64: return ("i64", "8", 0)
        case .f64: return ("double", "8", 1)
        case .boolean: return ("i1", "1", 2)
        case .string: return ("i8*", "8", 3)
        // `Char` 按值装箱（tag 7）：指针形态持一份带头串，容器销毁时按它归还。
        case .char: return ("i64", "8", 7)
        case .array, .slice: return ("%pini_array*", "8", 4)
        case .dict: return ("%pini_dict*", "8", 4)
        case .set: return ("%pini_set*", "8", 4)
        // 聚合按字节内联（tag 8）：宽度是这个结构体的 ABI 尺寸，成员动作交给合成钩子。
        //  注意  尺寸只能写成 LLVM 常量表达式 —— 发射层没有 DataLayout，算不了布局。
        //  行不通  字典 / 集合还不带成员钩子，聚合键值会只搬字节不还成员 ⇒ 那两族仍拒绝（`allowAggregate`）。
        case .optional, .result, .tuple:
            guard allowAggregate else {
                refuse(
                    node: "containerElement", family: .collections,
                    reason: "元素类型 \(type.llvmSpelling) 还没有成员钩子（聚合目前只装进数组）")
                return ("i32", "4", 0)
            }
            return (type.llvmSpelling, Self.byteSize(of: type), 8)
        // 名义箱按指针内联进槽（宽度即指针），保留 / 归还由聚合钩子转给 `__release_*` 胶水 ——
        // 箱头与字段归还是发射层的事，运行时只认登记的钩子。
        case .nominal, .enumeration:
            guard allowAggregate else {
                refuse(
                    node: "containerElement", family: .collections,
                    reason: "元素类型 \(type.llvmSpelling) 还没有成员钩子（聚合目前只装进数组）")
                return ("i32", "4", 0)
            }
            return (type.llvmSpelling, "8", 8)
        //  重要  `*T` 走裸指针 tag（6），不是串那一格：它不参与计数，销毁时也就没有 release。
        //  注意  与 `String` 共用 tag 3 会让数组销毁把指针当串释放，指针恰好指向在册串时就是悬垂。
        //  注意  装箱搬的是**指针值本身** —— 它指向什么，不归本层管（它是不透明句柄）。
        case .pointer: return ("i8*", "8", 6)
        case .future:
            // 任务句柄是指针字，生命周期由 join / detach 管，数组只暂存 ⇒ 裸指针 tag，不计数。
            return ("ptr", "8", 6)
        // 通道 / 条件变量句柄是 inert 指针字：数组与通道元素只搬地址，不参与计数。
        case .chan, .condvar:
            return ("ptr", "8", 6)
        default:
            // 占位 ABI 只为了让发射走完：产物随即因 `refusals` 非空被丢掉，不会有人读到它。
            refuse(
                node: "arrayLiteral", family: .collections,
                reason: "元素类型 \(type.llvmSpelling) 没有装箱 ABI（本通道能装的是整数字 / F64 / Bool / String / Char / 聚合 / 容器句柄 / 指针）")
            return ("i32", "4", 0)
        }
    }

    /// 一个类型的 ABI 字节数，写成 LLVM 常量表达式 —— 让后端按自己的 DataLayout 求值。
    private static func byteSize(of type: IRType) -> String {
        "trunc (i64 ptrtoint (ptr getelementptr (\(type.llvmSpelling), ptr null, i32 1) to i64) to i32)"
    }

    /// 容器元素落槽：元素按箱共享 ⇒ 结构体也保留而不拷；临时元素移交，账本随之清掉。
    /// 与语句级存储点同一条规则（`IRType.adoption`），差别只在 `sharingStructs`。
    /// 运行时的写入口只搬字节：别名在这里 retain，临时值在这里销账，两半合起来才是槽里的那一份。
    private func adoptElement(_ node: IRExpr, _ value: IRValue, type: IRType) {
        _ = applyAdopt(type.adoption(of: node, sharingStructs: true), value, type: type)
    }

    // MARK: - 字符串临时值的账本

    /// 记下一个本层亲手分配、当前持有 +1 引用的字符串 SSA 名。
    /// 只有三类产出入账：`stringConcat` / `interpString` 的拼接结果，以及运行时段返回新分配串的内建。
    ///  行不通  借来的值（`load` / 全局常量 / 形参）不入账 —— 账本正是把这两类分开。
    private func holdString(_ name: String) {
        usesStringRefcount = true
        heldStrings.insert(name)
    }

    /// 交出份额：该值已被某个持有位置（变量槽 / 返回位 / 数组元素槽 / 字段）接管，此后由那里释放。
    /// 它与 `releaseHeldString` 互斥，一个值只能走一条；错成 claim 是泄漏（安全），错成 release 是
    /// 悬垂（危险）⇒ 凡「这个值要存下去」的位置，宁可用 claim。
    private func claimHeldString(_ value: IRValue) {
        guard value.llvmType == "i8*" else { return }
        heldStrings.remove(value.ssaName)
    }

    /// 就地消费掉一个字符串值（用完即扔，没有持有者接管它）：拼接的两个操作数、打印、长度查询、
    /// 作为内建实参。 行不通  对借用值（不在账里）是无操作 ⇒ 常量串、`load` 出的槽值、形参都不会被误释放。
    @discardableResult
    private func releaseHeldString(_ value: IRValue) -> Bool {
        guard value.llvmType == "i8*" else { return false }
        guard heldStrings.remove(value.ssaName) != nil else { return false }
        bodyIR += " call void @pini_str_release(ptr \(value.ssaName))\n"
        return true
    }

    /// 拼接链最左端的变量读：`s + a + b` 给出 `s`，其它形状给出 nil。
    /// 只有最左叶的份额可被消耗 —— 它读的是槽里那一份，消耗之后覆盖点就不再单独释放旧值。
    private static func leftmostStringSource(of expr: IRExpr) -> String? {
        guard case .stringConcat(let lhs, _) = expr else { return nil }
        if case .load(let source, let type) = lhs, case .string = type { return source }
        return leftmostStringSource(of: lhs)
    }

    // MARK: - 聚合的成员账（Optional · Result · 元组）

    /// 记下一个本层新造、尚无持有者的聚合值。与 `heldBoxes` 分账：聚合是寄存器值，整块没有头可减。
    private func holdAggregate(name: String, type: IRType) {
        heldAggregates[name] = type
    }

    /// 交出聚合份额：它已被槽 / 返回位 / 字段接管，此后由那里逐成员归还。
    private func claimHeldAggregate(_ value: IRValue) {
        heldAggregates.removeValue(forKey: value.ssaName)
    }

    /// 逐成员保留一份。`Optional` / `Result` 的未选中槽是 `undef`，先按 tag `select` 成零值：
    /// 零值上的保留是空操作，故不需要分支。
    private func retainAggregateMembers(_ value: IRValue, type: IRType) {
        for member in type.ownedAggregateMembers {
            _ = retainCounted(aggregateMember(value, member), type: member.type)
        }
    }

    /// 逐成员归还。与 `retainAggregateMembers` 同一份名单、同一个 `select` 口径，故两侧恒对称。
    private func releaseAggregateMembers(_ value: IRValue, type: IRType) {
        for member in type.ownedAggregateMembers {
            releaseCounted(aggregateMember(value, member), type: member.type)
        }
    }

    /// 取出一个成员，受 tag 保护的先与零值 `select`。返回值的 LLVM 类型是成员拼写。
    private func aggregateMember(
        _ value: IRValue, _ member: (slot: Int, type: IRType, tagSlot: Int, tagValue: Int)
    ) -> IRValue {
        let extracted = builder.freshTemp()
        bodyIR += " \(extracted) = extractvalue \(builder.printed(value.llvmType)) \(value.ssaName), \(member.slot)\n"
        guard member.tagSlot >= 0 else {
            return IRValue(llvmType: member.type.llvmTag, ssaName: extracted)
        }
        let tag = builder.freshTemp()
        bodyIR += " \(tag) = extractvalue \(builder.printed(value.llvmType)) \(value.ssaName), \(member.tagSlot)\n"
        let selected = builder.freshTemp()
        bodyIR += " \(selected) = icmp eq i64 \(tag), \(member.tagValue)\n"
        let chosen = builder.freshTemp()
        bodyIR +=
            " \(chosen) = select i1 \(selected), \(member.type.llvmSpelling) \(extracted),"
            + " \(member.type.llvmSpelling) \(Self.zeroLiteral(for: member.type))\n"
        return IRValue(llvmType: member.type.llvmTag, ssaName: chosen)
    }

    /// 计数类型的零值：指针族 `null`，标量与 `Char` 是 `0`，嵌套聚合是 `zeroinitializer`。
    private static func zeroLiteral(for type: IRType) -> String {
        switch type.shareClass {
        case .retained(.char), .inert: return "0"
        case .aggregate: return "zeroinitializer"
        case .retained, .valueBox: return "null"
        }
    }

    /// 就地归还一份份额：聚合递归，字符串直接传指针，其余先 `bitcast` 到 `ptr`。
    private func releaseCounted(_ value: IRValue, type: IRType) {
        switch type.shareClass {
        case .aggregate:
            releaseAggregateMembers(value, type: type)
        case .inert:
            break
        case .retained(.string):
            usesStringRefcount = true
            bodyIR += " call void @pini_str_release(ptr \(value.ssaName))\n"
        case .retained(.char):
            usesCharacterShims = true
            bodyIR += " call void @pini_char_release(i64 \(value.ssaName))\n"
        case .retained, .valueBox:
            guard let symbol = releaseSymbol(for: type) else { return }
            let raw = value.ssaName
            bodyIR += " call void @\(symbol)(ptr \(raw))\n"
        }
    }

    // MARK: - 临时箱的账本（名义箱 / 容器句柄）

    /// 记下一个本层亲手分配、当前持有 +1 的临时箱。它还没有持有位置 ⇒ 调用点 / 打印点用完即还。
    /// 只由构造点（`construct` / `enumConstruct` / 三个字面量）调用：借用值（变量 / 字段 / 形参）从不入账。
    private func holdBox(name: String, type: IRType) {
        heldBoxes[name] = type
    }

    /// 交出份额：该值已被某个持有位置（槽 / 字段 / 返回位 / 载荷槽）接管，此后由那里释放。
    /// 它与 `releaseHeldTemporary` 互斥，一个值只走一条；错成 claim 是泄漏（安全），错成 release 是悬垂。
    private func claimHeldBox(_ value: IRValue) {
        heldBoxes.removeValue(forKey: value.ssaName)
    }

    /// 就地还掉一个本层持有的临时值 —— 调用点与打印点的「用完即扔」。 行不通  借用值不在账里 ⇒ 无操作。
    /// 判据是账本而不是节点形状：只有确实由本层分配、且没被持有位置接管的那些才在账上。
    private func releaseHeldTemporary(_ value: IRValue) {
        if releaseHeldString(value) { return }
        if let aggregateType = heldAggregates.removeValue(forKey: value.ssaName) {
            releaseAggregateMembers(value, type: aggregateType)
            return
        }
        guard let type = heldBoxes.removeValue(forKey: value.ssaName) else { return }
        releaseCounted(value, type: type)
    }

    /// 一个只读操作数用完了：它若是本层新造的份额，就地归还；借用值不在账上 ⇒ 无操作。
    /// 与实参同规 —— 内建的操作数也是消费位，只是它不出现在 `call` 的实参表里。
    private func releaseOperand(_ node: IRExpr, _ value: IRValue) {
        guard node.shareEffect == .fresh else { return }
        releaseHeldTemporary(value)
    }

    /// 调用点的收尾：实参一律**借用**。被调方既不 retain 也不在出口释放（形参槽不进释放账本），
    /// 于是临时值的 +1 份额留在调用方，返回后当场还；变量 / 字段的别名份额不在账上，一条也不碰。
    private func releaseCallArguments(_ values: [IRValue]) {
        for value in values { releaseHeldTemporary(value) }
    }

    /// 调用结果入账：被调方在 `return` 上已按移交办，调用方接手的是一份干净的 +1。
    ///  注意  不入账就没有任何消费点会还它 —— 比较、实参与丢弃位置都只处理账上的临时值。
    private func holdCallResult(_ value: IRValue, type: IRType) {
        guard !value.ssaName.isEmpty else { return }
        switch type.shareClass {
        case .aggregate:
            if type.holdsAShare { holdAggregate(name: value.ssaName, type: type) }
        case .valueBox, .retained:
            if isRefcountedString(type) {
                holdString(value.ssaName)
            } else {
                holdBox(name: value.ssaName, type: type)
            }
        case .inert:
            break
        }
    }

    /// C 变参调用点的实参表。固定前缀原样传，变参尾按 C 的默认实参提升改写形状。
    /// 这件事必须在这里做：LLVM 看到的是 IR，不是源码，`clang` 替我们补不了。
    private func emitVariadicArguments(
        arguments: [IRExpr], values: [IRValue], fixedCount: Int
    ) -> String {
        var parts: [String] = []
        for (index, value) in values.enumerated() {
            if index < fixedCount {
                parts.append("\(builder.printed(value.llvmType)) \(value.ssaName)")
            } else {
                parts.append(promotedVariadicArgument(value, type: arguments[index].staticType))
            }
        }
        return parts.joined(separator: ", ")
    }

    /// 一个变参实参的提升：比 `int` 窄的整数升到 `i32`（符号性决定 `sext` / `zext`），
    /// `Bool` 从 `i1` 零扩展。宽度已经够的形状原样传，表外的形状由降载层拦住，到不了这里。
    private func promotedVariadicArgument(_ value: IRValue, type: IRType?) -> String {
        switch type {
        case .boolean:
            let temp = builder.freshTemp()
            bodyIR += " \(temp) = zext i1 \(value.ssaName) to i32\n"
            return "i32 \(temp)"
        case .i8:
            let temp = builder.freshTemp()
            bodyIR += " \(temp) = sext i8 \(value.ssaName) to i32\n"
            return "i32 \(temp)"
        case .u8:
            let temp = builder.freshTemp()
            bodyIR += " \(temp) = zext i8 \(value.ssaName) to i32\n"
            return "i32 \(temp)"
        default:
            return "\(builder.printed(value.llvmType)) \(value.ssaName)"
        }
    }

    /// 值在发射层的计数族：容器句柄、名义箱、计数串各走一套 C ABI（`pini_handle_*` / `pini_nominal_*` /
    /// `pini_str_*`），归还规则同一套（别名点 retain · 作用域退出 release · 写前 release 旧值）。
    /// 返回 nil = 该类型不在计数族（标量 · 外部指针 · 聚合 · `LazyRef` 缺口 …）。
    private enum BoxFamily { case container, nominal, string }

    private func boxFamily(of type: IRType) -> BoxFamily? {
        switch type.shareClass {
        case .retained(.string): return .string
        // `Char` 的指针形态虽也是带头串，但值宽与释放符号都不同 ⇒ 不走箱族，由 `releaseCounted` 直接分派。
        case .retained(.char): return nil
        case .retained(.array), .retained(.slice), .retained(.dict), .retained(.set): return .container
        case .retained(.object), .retained(.enumeration), .valueBox: return .nominal
        // `LazyRef` 的句柄与他族同一个 `_PiniBox` 计数头 ⇒ 保留走通用入口，释放走自己的符号。
        case .retained(.lazyRef): return .container
        case .retained(.weakRef): return .container
        case .aggregate, .inert: return nil
        }
    }

    /// 聚合元素的数组要在首次写入前登记成员钩子：深拷时逐成员保留、销毁时逐成员归还。
    ///  注意  其它元素类型零动作 —— 它们的 tag 已在运行时分派表里，不需要布局知识；
    /// 成员全是标量的聚合也不登记，销毁时按空动作跳过。
    private func emitAggregateElementHooks(_ handle: String, elementType: IRType) {
        let needsHooks: Bool
        switch elementType.shareClass {
        case .aggregate: needsHooks = elementType.holdsAShare
        case .valueBox: needsHooks = true
        case .retained(.enumeration), .retained(.object): needsHooks = true
        default: needsHooks = false
        }
        guard needsHooks else { return }
        let hooks = ensureAggregateHooks(for: elementType)
        bodyIR +=
            " call void @pini_array_set_element_hooks(ptr \(handle), ptr @\(hooks.retain),"
            + " ptr @\(hooks.release))\n"
    }

    private func emitArrayLiteral(elements: [IRExpr], type: IRType) -> IRValue {
        guard case .array(let elementType) = type else {
            fatalError("IREmitter: arrayLiteral type is not an array (IRLowerer guarantees)")
        }
        let (elemSpelling, width, elemTag) = arrayElementABI(elementType, allowAggregate: true)
        if elements.isEmpty {
            // 空数组统一用空句柄：长度零、释放与保留皆无操作，免去逐节点默认字段各建一箱。
            return IRValue(llvmType: "%pini_array*", ssaName: "null")
        }
        let createTemp = builder.freshTemp()
        bodyIR += " \(createTemp) = call ptr @pini_array_create(i32 \(elements.count))\n"
        emitAggregateElementHooks(createTemp, elementType: elementType)
        // 构造句柄本就唯一（create 起始 shares==1），但 set 调用仍按同一形状串联，
        // 好让构造路径与写回路径共用一套代码。
        var curRaw = createTemp
        for (index, element) in elements.enumerated() {
            let value = emitExpr(element)
            let boxPtr = builder.freshTemp()
            entryAlloca(name: boxPtr, type: elemSpelling)
            bodyIR += builder.fmtStore(value: value.ssaName, type: elemSpelling, ptr: boxPtr) + "\n"
            adoptElement(element, value, type: elementType)
            let nextRaw = builder.freshTemp()
            bodyIR += " \(nextRaw) = call ptr @pini_array_set(ptr \(curRaw), i32 \(index), ptr \(boxPtr), i32 \(width), i32 \(elemTag))\n"
            curRaw = nextRaw
        }
        let handle = curRaw
        // 新句柄起始 shares == 1；入账由求值出口按效果表统一做。
        return IRValue(llvmType: "%pini_array*", ssaName: handle)
    }

    private func emitSubscriptGet(container: IRExpr, index: IRExpr, type: IRType) -> IRValue {
        let containerValue = emitExpr(container)
        let indexValue = emitExpr(index)

        // 字典读取：键按自身类型装箱；键缺失时由 `pini_dict_get` 内部 panic，
        // 不能靠「读回空再看」来判存在性。
        if case .dict(let keyType, let valueType) = irType(of: container) {
            let (keySpelling, keyWidth, keyTag) = arrayElementABI(keyType)
            let keyBox = boxValue(indexValue, spelling: keySpelling)
            let raw = containerValue.ssaName
            let valueBox = builder.freshTemp()
            bodyIR += " \(valueBox) = call ptr @pini_dict_get(ptr \(raw), ptr \(keyBox), i32 \(keyWidth), i32 \(keyTag))\n"
            let value = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: value, type: valueType.llvmSpelling, ptr: valueBox) + "\n"
            return IRValue(llvmType: valueType.llvmTag, ssaName: value)
        }

        if irType(of: container) == .string {
            // 契约 §2.9 第 23 条：String 下标按字素簇，负值尾计数，越界走安全断言通道（E5-005）。
            // 按字节取会在非 ASCII 上取出非法 UTF-8，且与 `len` 的计数模型矛盾 —— 自举切错正是这样来的。
            // 语义（含越界 panic 与单字符结果）都在运行时段，与 `SubscriptReadStrategy` 的 `.string` 同源。
            usesStringShims = true
            let charAt = builder.freshTemp()
            bodyIR +=
                " \(charAt) = call i64 @pini_string_char_at(ptr \(containerValue.ssaName), "
                + "i32 \(indexValue.ssaName))\n"
            return IRValue(llvmType: "i64", ssaName: charAt)
        }

        let raw = containerValue.ssaName
        let count = builder.freshTemp()
        bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
        // 负下标按尾部计数；越界仍由 `pini_array_get` 内部 panic ——
        // 走安全断言通道，错误码 E5-005。
        let effective = tailCountIndex(index: indexValue.ssaName, count: count)
        let boxPtr = builder.freshTemp()
        bodyIR += " \(boxPtr) = call ptr @pini_array_get(ptr \(raw), i32 \(effective))\n"
        let value = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: value, type: type.llvmSpelling, ptr: boxPtr) + "\n"
        return IRValue(llvmType: type.llvmTag, ssaName: value)
    }

    private func emitLen(_ argument: IRExpr) -> IRValue {
        let value = emitExpr(argument)
        defer { releaseOperand(argument, value) }
        switch irType(of: argument) {
        case .dict:
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_dict_len(ptr \(raw))\n"
            return IRValue(llvmType: "i32", ssaName: count)
        case .set:
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_set_len(ptr \(raw))\n"
            return IRValue(llvmType: "i32", ssaName: count)
        case .string:
            // 契约 §2.9 第 22 条：**字素簇**计数，与解释器的 `text.count` 同一定义。
            //  行不通  旧形状数的是「非续字节」（= Unicode 标量）：纯 ASCII 与 CJK 上同值，
            // 只在组合序列上分歧 —— 但正是它与下标的字节寻址**叠在一起**，把自举切错。
            usesStringShims = true
            let charCount = builder.freshTemp()
            bodyIR += " \(charCount) = call i32 @pini_string_count(ptr \(value.ssaName))\n"
            return IRValue(llvmType: "i32", ssaName: charCount)
        default:
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
            return IRValue(llvmType: "i32", ssaName: count)
        }
    }

    /// 把标量 / 句柄值装进运行时箱（`alloca` + store），供字典的键值
    /// 与集合元素使用（C ABI 以指针传箱）。
    private func boxValue(_ value: IRValue, spelling: String) -> String {
        let boxPtr = builder.freshTemp()
        entryAlloca(name: boxPtr, type: spelling)
        bodyIR += builder.fmtStore(value: value.ssaName, type: spelling, ptr: boxPtr) + "\n"
        return boxPtr
    }

    private func emitDictLiteral(entries: [IRDictEntry], type: IRType) -> IRValue {
        guard case .dict(let keyType, let valueType) = type else {
            fatalError("IREmitter: dictLiteral type is not a dict (IRLowerer guarantees)")
        }
        let (keySpelling, keyWidth, keyTag) = arrayElementABI(keyType)
        let (valueSpelling, valueWidth, valueTag) = arrayElementABI(valueType)
        let create = builder.freshTemp()
        bodyIR += " \(create) = call ptr @pini_dict_create()\n"
        var curRaw = create
        for entry in entries {
            let keyNode = entry.key
            let valueNode = entry.value
            let keyValue = emitExpr(keyNode)
            let keyBox = boxValue(keyValue, spelling: keySpelling)
            adoptElement(keyNode, keyValue, type: keyType)
            let dictValue = IRValue(llvmType: "%pini_dict*", ssaName: curRaw)
            let raw = dictValue.ssaName
            let value = emitExpr(valueNode)
            let valueBox = boxValue(value, spelling: valueSpelling)
            adoptElement(valueNode, value, type: valueType)
            let nextRaw = builder.freshTemp()
            bodyIR += " \(nextRaw) = call ptr @pini_dict_set(ptr \(raw), ptr \(keyBox), i32 \(keyWidth), i32 \(keyTag), ptr \(valueBox), i32 \(valueWidth), i32 \(valueTag))\n"
            curRaw = nextRaw
        }
        let handle = curRaw
        // 新句柄起始 shares == 1；入账由求值出口按效果表统一做。
        return IRValue(llvmType: "%pini_dict*", ssaName: handle)
    }

    private func emitSetLiteral(elements: [IRExpr], type: IRType) -> IRValue {
        guard case .set(let elementType) = type else {
            fatalError("IREmitter: setLiteral type is not a set (IRLowerer guarantees)")
        }
        let (elemSpelling, width, elemTag) = arrayElementABI(elementType)
        let create = builder.freshTemp()
        bodyIR += " \(create) = call ptr @pini_set_create()\n"
        var curRaw = create
        for element in elements {
            let value = emitExpr(element)
            let box = boxValue(value, spelling: elemSpelling)
            adoptElement(element, value, type: elementType)
            let nextRaw = builder.freshTemp()
            bodyIR += " \(nextRaw) = call ptr @pini_set_add(ptr \(curRaw), ptr \(box), i32 \(width), i32 \(elemTag))\n"
            curRaw = nextRaw
        }
        let handle = curRaw
        // 新句柄起始 shares == 1；入账由求值出口按效果表统一做。
        return IRValue(llvmType: "%pini_set*", ssaName: handle)
    }

    /// 把任意标量载荷拓宽成类型擦除的错误字（i64）：
    /// 符号 / 零扩展、指针转整数，double 走位转。
    private func widenToWord(_ value: IRValue) -> IRValue {
        switch value.llvmType {
        case "i64":
            return value
        case "i32":
            let t = builder.freshTemp()
            bodyIR += " \(t) = sext i32 \(value.ssaName) to i64\n"
            return IRValue(llvmType: "i64", ssaName: t)
        case "i1":
            let t = builder.freshTemp()
            bodyIR += " \(t) = zext i1 \(value.ssaName) to i64\n"
            return IRValue(llvmType: "i64", ssaName: t)
        case "i8*":
            let t = builder.freshTemp()
            bodyIR += " \(t) = ptrtoint ptr \(value.ssaName) to i64\n"
            return IRValue(llvmType: "i64", ssaName: t)
        case "double":
            let t = builder.freshTemp()
            bodyIR += " \(t) = bitcast double \(value.ssaName) to i64\n"
            return IRValue(llvmType: "i64", ssaName: t)
        case "i8":
            let t = builder.freshTemp()
            bodyIR += " \(t) = sext i8 \(value.ssaName) to i64\n"
            return IRValue(llvmType: "i64", ssaName: t)
        case "ptr":
            let t = builder.freshTemp()
            bodyIR += " \(t) = ptrtoint ptr \(value.ssaName) to i64\n"
            return IRValue(llvmType: "i64", ssaName: t)
        default:
            // 具名指针（`%pini_array*` / `%struct.X*` / `%enum.X*` …）：与 `ptr` 同一条路。
            if value.llvmType.hasSuffix("*") {
                let t = builder.freshTemp()
                bodyIR += " \(t) = ptrtoint \(builder.printed(value.llvmType)) \(value.ssaName) to i64\n"
                return IRValue(llvmType: "i64", ssaName: t)
            }
            refuse(
                node: "join", family: .concurrency,
                reason: "载荷 \(builder.printed(value.llvmType)) 装不进三槽任务 ABI 的一个字（聚合载荷没有搬运通道）")
            return IRValue(llvmType: "i64", ssaName: "0")
        }
    }

    /// 短路逻辑：先算左值，它已定下结果时跳过右分支。两侧的值都写进同一块栈槽，
    /// 汇合点只读槽 —— 不为一个 i1 造 phi，槽在优化期被提升回寄存器。
    /// 右分支的标签必须在 `emitExpr(rhs)` 之前落下：右侧可以再套一层短路，其指令要落在本层块内。
    private func emitShortCircuit(op: IRLogicalOp, lhs: IRExpr, rhs: IRExpr) -> IRValue {
        let left = emitExpr(lhs)
        let slot = builder.freshTemp()
        entryAlloca(name: slot, type: "i1")
        bodyIR += builder.fmtStore(value: left.ssaName, type: "i1", ptr: slot) + "\n"
        let id = builder.freshLabel()
        let rhsLabel = "logic.rhs.\(id)"
        let endLabel = "logic.end.\(id)"
        switch op {
        case .and:
            bodyIR += builder.fmtCondBr(cond: left.ssaName, thenLabelName: rhsLabel, elseLabelName: endLabel) + "\n"
        case .or:
            bodyIR += builder.fmtCondBr(cond: left.ssaName, thenLabelName: endLabel, elseLabelName: rhsLabel) + "\n"
        }
        bodyIR += builder.fmtLabelDef(rhsLabel) + "\n"
        let right = emitExpr(rhs)
        bodyIR += builder.fmtStore(value: right.ssaName, type: "i1", ptr: slot) + "\n"
        bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
        bodyIR += builder.fmtLabelDef(endLabel) + "\n"
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: "i1", ptr: slot) + "\n"
        return IRValue(llvmType: "i1", ssaName: result)
    }

    private func emitBinary(op: IRBinaryOp, lhs: IRExpr, rhs: IRExpr, type: IRType) -> IRValue {
        let lhsValue = emitExpr(lhs)
        let rhsValue = emitExpr(rhs)
        let temp = builder.freshTemp()

        if op.isComparison {
            let lhsType = irType(of: lhs)
            let rhsType = irType(of: rhs)
            let comparison = emitComparisonValue(
                op: op, lhsValue: lhsValue, rhsValue: rhsValue, lhsType: lhsType, rhsType: rhsType)
            // 比较只读操作数：本层新造的那份（拼接结果、调用返回）用完即还，借用值不在账上。
            releaseOperand(lhs, lhsValue)
            releaseOperand(rhs, rhsValue)
            return comparison
        }

        // min/max 内建：I32 的 select 形态。
        if op == .minOf || op == .maxOf {
            let cond = builder.freshTemp()
            bodyIR += " \(cond) = icmp \(op == .minOf ? "slt" : "sgt") i32 \(lhsValue.ssaName), \(rhsValue.ssaName)\n"
            let sel = builder.freshTemp()
            bodyIR += " \(sel) = select i1 \(cond), i32 \(lhsValue.ssaName), i32 \(rhsValue.ssaName)\n"
            return IRValue(llvmType: "i32", ssaName: sel)
        }

        let instruction: String
        if lhsValue.llvmType == "double" {
            switch op {
            case .add: instruction = "fadd"
            case .subtract: instruction = "fsub"
            case .multiply: instruction = "fmul"
            case .divide: instruction = "fdiv"
            case .modulo: instruction = "frem"
            default: instruction = "add"
            }
        } else {
            // 符号性由左操作数的 IR 类型决定：`U8`/`U64` 的除、模与右移走无符号指令。
            let unsignedOperand = isUnsignedInteger(irType(of: lhs))
            switch op {
            case .add: instruction = "add"
            case .subtract: instruction = "sub"
            case .multiply: instruction = "mul"
            case .divide: instruction = unsignedOperand ? "udiv" : "sdiv"
            case .modulo: instruction = unsignedOperand ? "urem" : "srem"
            // 位运算族：LLVM 整型指令，与解释器的 int×int 求值表一一对应。
            // 移位对有符号用算术 `ashr`，对无符号用逻辑 `lshr`。
            case .bitwiseAnd: instruction = "and"
            case .bitwiseOr: instruction = "or"
            case .bitwiseXor: instruction = "xor"
            case .leftShift: instruction = "shl"
            case .rightShift: instruction = unsignedOperand ? "lshr" : "ashr"
            default: instruction = "add"
            }
        }
        // 整除先过除数检查：零即陷阱。LLVM 的 sdiv 遇零是未定义行为，不产生可捕获的错。
        var rhsName = rhsValue.ssaName
        if (op == .divide || op == .modulo),
            lhsValue.llvmType == "i32" || lhsValue.llvmType == "i64"
        {
            usesDivisorCheck = true
            let checker = lhsValue.llvmType == "i32" ? "_pini_check_divisor_i32" : "_pini_check_divisor_i64"
            let checked = builder.freshTemp()
            bodyIR +=
                " \(checked) = call \(lhsValue.llvmType) @\(checker)(\(lhsValue.llvmType) \(rhsName))\n"
            rhsName = checked
        }
        bodyIR += " \(temp) = \(instruction) \(builder.printed(lhsValue.llvmType)) \(lhsValue.ssaName), \(rhsName)\n"
        return IRValue(llvmType: type.llvmTag, ssaName: temp)
    }

    /// 比较值：元组逐分量递归，Char 走字符通道，枚举按用例与载荷比，其余交 comparePredicate。
    private func emitComparisonValue(
        op: IRBinaryOp, lhsValue: IRValue, rhsValue: IRValue, lhsType: IRType, rhsType: IRType
    ) -> IRValue {
        if case .tuple(_, let fields) = lhsType, case .tuple(_, _) = rhsType {
            return emitTupleComparison(
                op: op, lhsValue: lhsValue, rhsValue: rhsValue, fieldTypes: fields)
        }
        if lhsType == .char || rhsType == .char {
            return emitCharComparison(
                op: op, lhsValue: lhsValue, rhsValue: rhsValue, lhsType: lhsType, rhsType: rhsType)
        }
        if case .enumeration(let enumName) = lhsType {
            return emitEnumComparison(
                op: op, lhsValue: lhsValue, rhsValue: rhsValue, enumName: enumName)
        }
        let temp = builder.freshTemp()
        let predicate = comparePredicate(
            op: op, operandType: lhsValue.llvmType, operandIRType: lhsType, temp: temp,
            lhs: lhsValue, rhs: rhsValue)
        bodyIR += " \(temp) = \(predicate)\n"
        return IRValue(llvmType: "i1", ssaName: temp)
    }

    /// 元组比较：相等逐分量与，大小按首个不等分量定；空元组全等，标签不参与。
    private func emitTupleComparison(
        op: IRBinaryOp, lhsValue: IRValue, rhsValue: IRValue, fieldTypes: [IRType]
    ) -> IRValue {
        func extract(_ base: IRValue, _ index: Int, _ type: IRType) -> IRValue {
            let temp = builder.freshTemp()
            bodyIR += " \(temp) = extractvalue \(base.llvmType) \(base.ssaName), \(index)\n"
            return IRValue(llvmType: type.llvmTag, ssaName: temp)
        }
        let isEquality = op == .equal || op == .notEqual
        let needLess = op == .lessThan || op == .lessThanOrEqual
        let orderOp: IRBinaryOp = needLess ? .lessThan : .greaterThan
        var equalityTerms: [String] = []
        var orderTerms: [String] = []
        for (index, fieldType) in fieldTypes.enumerated() {
            let left = extract(lhsValue, index, fieldType)
            let right = extract(rhsValue, index, fieldType)
            let equal = emitComparisonValue(
                op: .equal, lhsValue: left, rhsValue: right, lhsType: fieldType, rhsType: fieldType)
            equalityTerms.append(equal.ssaName)
            if !isEquality {
                let ordered = emitComparisonValue(
                    op: orderOp, lhsValue: left, rhsValue: right,
                    lhsType: fieldType, rhsType: fieldType)
                orderTerms.append(ordered.ssaName)
            }
        }
        if isEquality {
            var allEqual = "true"
            for term in equalityTerms {
                let next = builder.freshTemp()
                bodyIR += " \(next) = and i1 \(allEqual), \(term)\n"
                allEqual = next
            }
            if op == .notEqual {
                let inverted = builder.freshTemp()
                bodyIR += " \(inverted) = xor i1 \(allEqual), true\n"
                return IRValue(llvmType: "i1", ssaName: inverted)
            }
            return IRValue(llvmType: "i1", ssaName: materializedBool(allEqual))
        }
        var decided = "false"
        var allEqual = "true"
        if !equalityTerms.isEmpty {
            for index in stride(from: equalityTerms.count - 1, through: 0, by: -1) {
                let next = builder.freshTemp()
                bodyIR +=
                    " \(next) = select i1 \(equalityTerms[index]), i1 \(decided), i1 \(orderTerms[index])\n"
                decided = next
                let merged = builder.freshTemp()
                bodyIR += " \(merged) = and i1 \(allEqual), \(equalityTerms[index])\n"
                allEqual = merged
            }
        }
        let result = builder.freshTemp()
        switch op {
        case .lessThan, .greaterThan:
            bodyIR += " \(result) = and i1 \(decided), true\n"
        case .lessThanOrEqual, .greaterThanOrEqual:
            bodyIR += " \(result) = or i1 \(decided), \(allEqual)\n"
        default:
            bodyIR += " \(result) = xor i1 \(decided), false\n"
        }
        return IRValue(llvmType: "i1", ssaName: result)
    }

    /// 常量布尔的 SSA 落点：指令操作数可用 `true`/`false`，返回值名字不能停在常量上。
    private func materializedBool(_ name: String) -> String {
        if name != "true" && name != "false" { return name }
        let temp = builder.freshTemp()
        bodyIR += " \(temp) = and i1 \(name), true\n"
        return temp
    }

    /// `Char` 参与的比较：两侧都是 `Char` 走整字比较，一侧是 `String` 走「长度加字节」。
    ///  行不通  按 `icmp` 直接比：指针形态比的是地址，不是内容 —— 两个相等的长字素会判不等。
    private func emitCharComparison(
        op: IRBinaryOp, lhsValue: IRValue, rhsValue: IRValue,
        lhsType: IRType, rhsType: IRType
    ) -> IRValue {
        usesCharacterShims = true
        if op == .equal || op == .notEqual {
            let raw = builder.freshTemp()
            if lhsType == .char, rhsType == .char {
                bodyIR +=
                    " \(raw) = call i32 @pini_char_equal(i64 \(lhsValue.ssaName), i64 \(rhsValue.ssaName))\n"
            } else if lhsType == .char {
                bodyIR +=
                    " \(raw) = call i32 @pini_char_equal_string(i64 \(lhsValue.ssaName), ptr \(rhsValue.ssaName))\n"
            } else {
                bodyIR +=
                    " \(raw) = call i32 @pini_char_equal_string(i64 \(rhsValue.ssaName), ptr \(lhsValue.ssaName))\n"
            }
            let flag = builder.freshTemp()
            bodyIR += " \(flag) = icmp \(op == .notEqual ? "eq" : "ne") i32 \(raw), 0\n"
            return IRValue(llvmType: "i1", ssaName: flag)
        }
        // 大小比较在 `Char` 上没有单独定义：两侧各自落成 C 串，再走字符串那条字典序。
        let left = lhsType == .char ? charToCString(lhsValue) : lhsValue
        let right = rhsType == .char ? charToCString(rhsValue) : rhsValue
        usesStrCmp = true
        let ordering = builder.freshTemp()
        bodyIR += " \(ordering) = call i32 @strcmp(ptr \(left.ssaName), ptr \(right.ssaName))\n"
        let predicate: String
        switch op {
        case .lessThan: predicate = "slt"
        case .lessThanOrEqual: predicate = "sle"
        case .greaterThan: predicate = "sgt"
        case .greaterThanOrEqual: predicate = "sge"
        default: predicate = "eq"
        }
        let flag = builder.freshTemp()
        bodyIR += " \(flag) = icmp \(predicate) i32 \(ordering), 0\n"
        return IRValue(llvmType: "i1", ssaName: flag)
    }

    /// 按运算数种类给出比较行的指令体。串先比长度、再 `memcmp` 与零比；
    /// 浮点用有序 fcmp；整数 / 布尔用 icmp。
    private func comparePredicate(
        op: IRBinaryOp, operandType: String, operandIRType: IRType? = nil, temp: String,
        lhs: IRValue, rhs: IRValue
    ) -> String {
        if operandType == "i8*" {
            // 等值比较先用头里的长度挡一道：长度不等时 `==` 直接假、`!=` 直接真，一个载荷字节都不读。
            // 长度相等才 `memcmp`，故代价是 O(1) 或 O(n)，不会为长度明显不同的一对白扫全串。
            //  行不通  退成裸 `strcmp`：它对长度不等也要一路读到 NUL，每次比较都付一次全串扫描。
            if op == .equal || op == .notEqual {
                usesMemCmp = true
                var lengths: [String] = []
                for side in [lhs, rhs] {
                    let slot = builder.freshTemp()
                    bodyIR +=
                        " \(slot) = getelementptr inbounds i8, ptr \(side.ssaName), i64 \(Self.stringLenOffset)\n"
                    let value = builder.freshTemp()
                    bodyIR += " \(value) = load i32, ptr \(slot)\n"
                    lengths.append(value)
                }
                let sameLength = builder.freshTemp()
                bodyIR += " \(sameLength) = icmp eq i32 \(lengths[0]), \(lengths[1])\n"
                // 不等长时把 `memcmp` 的长度压成 0：读零字节恒等，结论由 `sameLength` 那一支说了算。
                let compareLength = builder.freshTemp()
                bodyIR += " \(compareLength) = select i1 \(sameLength), i32 \(lengths[0]), i32 0\n"
                let compareLength64 = builder.freshTemp()
                bodyIR += " \(compareLength64) = zext i32 \(compareLength) to i64\n"
                let ordering = builder.freshTemp()
                bodyIR +=
                    " \(ordering) = call i32 @memcmp(ptr \(lhs.ssaName), ptr \(rhs.ssaName), i64 \(compareLength64))\n"
                let payloadEqual = builder.freshTemp()
                bodyIR += " \(payloadEqual) = icmp eq i32 \(ordering), 0\n"
                guard op == .notEqual else {
                    return "and i1 \(sameLength), \(payloadEqual)"
                }
                let equal = builder.freshTemp()
                bodyIR += " \(equal) = and i1 \(sameLength), \(payloadEqual)\n"
                return "xor i1 \(equal), true"
            }
            usesStrCmp = true
            let cmpTemp = builder.freshTemp()
            bodyIR += " \(cmpTemp) = call i32 @strcmp(ptr \(lhs.ssaName), ptr \(rhs.ssaName))\n"
            let intPredicate: String
            switch op {
            case .lessThan: intPredicate = "slt"
            case .lessThanOrEqual: intPredicate = "sle"
            case .greaterThan: intPredicate = "sgt"
            case .greaterThanOrEqual: intPredicate = "sge"
            default: intPredicate = "eq"
            }
            return "icmp \(intPredicate) i32 \(cmpTemp), 0"
        }
        let predicate: String
        if operandType == "double" {
            switch op {
            case .equal: predicate = "oeq"
            case .notEqual: predicate = "one"
            case .lessThan: predicate = "olt"
            case .lessThanOrEqual: predicate = "ole"
            case .greaterThan: predicate = "ogt"
            case .greaterThanOrEqual: predicate = "oge"
            default: predicate = "oeq"
            }
            return "fcmp \(predicate) \(operandType) \(lhs.ssaName), \(rhs.ssaName)"
        }
        let unsigned = operandIRType.map(isUnsignedInteger) ?? false
        switch op {
        case .equal: predicate = "eq"
        case .notEqual: predicate = "ne"
        case .lessThan: predicate = unsigned ? "ult" : "slt"
        case .lessThanOrEqual: predicate = unsigned ? "ule" : "sle"
        case .greaterThan: predicate = unsigned ? "ugt" : "sgt"
        case .greaterThanOrEqual: predicate = unsigned ? "uge" : "sge"
        default: predicate = "eq"
        }
        return "icmp \(predicate) \(operandType) \(lhs.ssaName), \(rhs.ssaName)"
    }

    /// 枚举比较：先比用例标签，标签相同再按该用例的载荷逐格比内容。
    ///  行不通  拿 `icmp eq` 比两只箱指针：两次独立构造必然不同址，值相同也判不等。
    /// 分派必须落成基本块：未命中用例的载荷格是无效值，提前读它会按 ptr 解一次垃圾。
    private func emitEnumComparison(
        op: IRBinaryOp, lhsValue: IRValue, rhsValue: IRValue, enumName: String
    ) -> IRValue {
        guard let aggregate = IRType.enumeration(name: enumName).nominalAggregateSpelling,
            let enumDecl = moduleEnums.first(where: { $0.name == enumName })
        else {
            fatalError("IREmitter: comparison on unregistered enum (IRLowerer guarantees)")
        }
        let id = builder.freshLabel()
        let resultSlot = declareLocalSlot(named: "%enum_eq_\(id)", spelling: "i1")
        let mismatchLabel = "enum.eq.no.\(id)"
        let checkLabel = "enum.eq.check.\(id)"
        let defaultLabel = "enum.eq.default.\(id)"
        let doneLabel = "enum.eq.done.\(id)"

        func loadTag(_ base: IRValue) -> String {
            let ptr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(
                    name: ptr, aggregate: aggregate, base: base.ssaName, indices: [0, layout.enumTagSlot])
                + "\n"
            let value = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: value, type: "i32", ptr: ptr) + "\n"
            return value
        }

        let lhsTag = loadTag(lhsValue)
        let rhsTag = loadTag(rhsValue)
        let sameTag = builder.freshTemp()
        bodyIR += " \(sameTag) = icmp eq i32 \(lhsTag), \(rhsTag)\n"
        bodyIR += builder.fmtCondBr(cond: sameTag, thenLabelName: checkLabel, elseLabelName: mismatchLabel)
            + "\n"
        bodyIR += "\(mismatchLabel):\n"
        bodyIR += " store i1 false, ptr \(resultSlot)\n"
        bodyIR += builder.fmtBr(labelName: doneLabel) + "\n"
        bodyIR += "\(checkLabel):\n"

        for (index, enumCase) in enumDecl.cases.enumerated() {
            let hit = builder.freshTemp()
            bodyIR += " \(hit) = icmp eq i32 \(lhsTag), \(enumCase.tag)\n"
            let caseLabel = "enum.eq.case.\(id).\(index)"
            let nextLabel = "enum.eq.check.\(id).\(index + 1)"
            bodyIR += builder.fmtCondBr(cond: hit, thenLabelName: caseLabel, elseLabelName: nextLabel) + "\n"
            bodyIR += "\(caseLabel):\n"
            let verdict = emitEnumPayloadComparison(
                aggregate: aggregate, enumCase: enumCase, lhs: lhsValue, rhs: rhsValue)
            bodyIR += " store i1 \(verdict), ptr \(resultSlot)\n"
            bodyIR += builder.fmtBr(labelName: doneLabel) + "\n"
            bodyIR += "\(nextLabel):\n"
        }

        // 标签落在任何用例之外：构造面产不出这种值，按相等收口，不另造语义。
        bodyIR += builder.fmtBr(labelName: defaultLabel) + "\n"
        bodyIR += "\(defaultLabel):\n"
        bodyIR += " store i1 true, ptr \(resultSlot)\n"
        bodyIR += builder.fmtBr(labelName: doneLabel) + "\n"
        bodyIR += "\(doneLabel):\n"
        let loaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: loaded, type: "i1", ptr: resultSlot) + "\n"
        guard op == .notEqual else {
            return IRValue(llvmType: "i1", ssaName: loaded)
        }
        let inverted = builder.freshTemp()
        bodyIR += " \(inverted) = xor i1 \(loaded), true\n"
        return IRValue(llvmType: "i1", ssaName: inverted)
    }

    /// 用例载荷逐格比较：沿用比较谓词既有口径（串先比长度再 `memcmp`，浮点走 `fcmp`），
    /// 其余按 LLVM 拼写直接 `icmp eq`。空载荷用例答常量 `true`。
    private func emitEnumPayloadComparison(
        aggregate: String, enumCase: IREnumCase, lhs: IRValue, rhs: IRValue
    ) -> String {
        var verdict: String?
        for (slot, payloadType) in enumCase.payloadTypes.enumerated() {
            let spelling = payloadType.llvmSpelling
            func loadSlot(_ base: IRValue) -> IRValue {
                let ptr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEP(
                        name: ptr, aggregate: aggregate, base: base.ssaName,
                        indices: [0, layout.enumPayloadSlot(of: slot)])
                    + "\n"
                let value = builder.freshTemp()
                bodyIR += builder.fmtLoad(name: value, type: spelling, ptr: ptr) + "\n"
                return IRValue(llvmType: spelling, ssaName: value)
            }
            let left = loadSlot(lhs)
            let right = loadSlot(rhs)
            let predicate: String
            if spelling == "i8*" {
                predicate = comparePredicate(
                    op: .equal, operandType: spelling, operandIRType: payloadType, temp: builder.freshTemp(),
                    lhs: left, rhs: right)
            } else if spelling == "double" {
                predicate =
                    "fcmp oeq double \(left.ssaName), \(right.ssaName)"
            } else {
                predicate = "icmp eq \(spelling) \(left.ssaName), \(right.ssaName)"
            }
            let term = builder.freshTemp()
            bodyIR += " \(term) = \(predicate)\n"
            if let previous = verdict {
                let merged = builder.freshTemp()
                bodyIR += " \(merged) = and i1 \(previous), \(term)\n"
                verdict = merged
            } else {
                verdict = term
            }
        }
        return verdict ?? "true"
    }

    /// 无符号整数类型：LLVM 的 `i8` / `i64` 同形，符号性只能由运算指令带出来。
    private func isUnsignedInteger(_ type: IRType) -> Bool {
        switch type {
        case .u8, .u64: return true
        default: return false
        }
    }

    /// 内建打印：值 + 换行。聚合按解释器的渲染递归展开（`[e1, e2]`、
    /// `some(载荷)` / `none`）。F64 经 `pini_double_to_string`（最短往返），
    /// 该 C 串在 printf 用完后立即释放。
    private func emitPrint(_ argument: IRExpr) -> IRValue {
        let type = irType(of: argument)
        let value = emitExpr(argument)
        // 一行是一条记录：拼装期的多段 `printf` 由 `pini_print_lock` 连成一段，并发下不与他行交错。
        bodyIR += " call void @pini_print_lock()\n"
        emitValuePrint(value: value, type: type)
        // 打印是消费点：临时值印完即还，变量 / 字段的份额不在账上 ⇒ 那一条不动作。
        releaseHeldTemporary(value)
        bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_newline)\n"
        bodyIR += " call void @pini_print_unlock()\n"
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// 常量枚举展示文本：按用例常量逐项比较，命中取该用例名的字符串常量，未知值回落 `<unknown>`。
    private func emitConstantEnumText(enumName: String, value: IRExpr) -> IRValue {
        guard let decl = moduleEnums.first(where: { $0.name == enumName && $0.isConstant }),
            let underlying = decl.constantUnderlying,
            let values = decl.constantValues
        else {
            fatalError("IREmitter: constantEnumText references non-constant enum '\(enumName)'")
        }
        let raw = emitExpr(value)
        var result = emitStringConstant("<unknown>")
        for (index, enumCase) in decl.cases.enumerated() where values.indices.contains(index) {
            let literal: String
            switch values[index] {
            case .integer(let v): literal = String(v)
            case .unsigned(let v): literal = String(v)
            case .float(let v): literal = doubleLiteral(v)
            case .boolean(let v): literal = v ? "true" : "false"
            }
            let compared = builder.freshTemp()
            bodyIR += " \(compared) = icmp eq \(underlying.llvmSpelling) \(raw.ssaName), \(literal)\n"
            let candidate = emitStringConstant(enumCase.name)
            let selected = builder.freshTemp()
            bodyIR +=
                " \(selected) = select i1 \(compared), ptr \(candidate.ssaName), ptr \(result.ssaName)\n"
            result = IRValue(llvmType: "i8*", ssaName: selected)
        }
        return result
    }

    /// 表达式的静态类型；无值节点（`print`、写文件一类）取 `.i32` 垫底。
    /// 类型表只有一份，住在 `IRExpr.staticType`：本处再写一份必然与它漂。
    private func irType(of expr: IRExpr) -> IRType {
        expr.staticType ?? .i32
    }

    /// 按 IR 拼写打印单个标量值（不带换行）。`type` 决定 8 位整数的
    /// 拓宽方向：`U8` 零扩展，`I8` 符号扩展。
    private func emitScalarPrint(_ value: IRValue, type: IRType) {
        switch value.llvmType {
        case "i1":
            let sel = builder.freshTemp()
            bodyIR += " \(sel) = select i1 \(value.ssaName), ptr @fmt_bool_true, ptr @fmt_bool_false\n"
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(sel))\n"
        case "i8":
            // 窄整数为 %d 拓宽到 i32 —— 变参要求如此。
            let extended = builder.freshTemp()
            var widen = "sext"
            if case .u8 = type { widen = "zext" }
            bodyIR += " \(extended) = \(widen) i8 \(value.ssaName) to i32\n"
            bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_int, i32 \(extended))\n"
        case "i64":
            // 为 `%d` 收窄到 i32：`sext i64 -> i32` 是非法 cast，故走 `trunc` 截断。
            let narrow = builder.freshTemp()
            bodyIR += " \(narrow) = trunc i64 \(value.ssaName) to i32\n"
            bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_int, i32 \(narrow))\n"
        case "double":
            let rendered = builder.freshTemp()
            bodyIR += " \(rendered) = call ptr @pini_double_to_string(double \(value.ssaName))\n"
            bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_string, ptr \(rendered))\n"
            // 这处临时串由本运行时段分配（`pini_double_to_string` 走带头的分配器）
            // ⇒ 释放入口跟着换族。 注意  它是**当场消费掉**的临时值，故直接还，
            //  行不通  不进账本（账本记的是待决定归属的那些）。
            usesStringRefcount = true
            bodyIR += " call void @pini_str_release(ptr \(rendered))\n"
        case "i8*":
            bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_string, ptr \(value.ssaName))\n"
        default:
            bodyIR += " call i32 (ptr, ...) @printf(ptr @fmt_int, \(builder.printed(value.llvmType)) \(value.ssaName))\n"
        }
    }

    /// 打印任意切片类型的值（不带换行）：数组遍历运行时句柄（len/get 循环，
    /// 归纳变量放栈槽，不用 phi）；Optional 按 tag 分支；
    /// 字面片段取自 `emitStringConstant`（模块级去重常量）。
    private func emitValuePrint(value: IRValue, type: IRType) {
        switch type {
        case .array(let elementType), .slice(let elementType):
            let open = emitStringConstant("[")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(open.ssaName))\n"
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
            let kSlot = builder.freshTemp()
            entryAlloca(name: kSlot, type: "i32")
            bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: kSlot) + "\n"
            let id = builder.freshLabel()
            let condLabel = "fmt.cond.\(id)"
            let bodyLabel = "fmt.body.\(id)"
            let sepLabel = "fmt.sep.\(id)"
            let elemLabel = "fmt.elem.\(id)"
            let incLabel = "fmt.inc.\(id)"
            let endLabel = "fmt.end.\(id)"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
            bodyIR += "\(condLabel):\n"
            let k = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: k, type: "i32", ptr: kSlot) + "\n"
            let inBounds = builder.freshTemp()
            bodyIR += " \(inBounds) = icmp slt i32 \(k), \(count)\n"
            bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: endLabel) + "\n"

            bodyIR += "\(bodyLabel):\n"
            let isFirst = builder.freshTemp()
            bodyIR += " \(isFirst) = icmp eq i32 \(k), 0\n"
            bodyIR += builder.fmtCondBr(cond: isFirst, thenLabelName: elemLabel, elseLabelName: sepLabel) + "\n"

            bodyIR += "\(sepLabel):\n"
            let separator = emitStringConstant(", ")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(separator.ssaName))\n"
            bodyIR += builder.fmtBr(labelName: elemLabel) + "\n"

            bodyIR += "\(elemLabel):\n"
            let boxPtr = builder.freshTemp()
            bodyIR += " \(boxPtr) = call ptr @pini_array_get(ptr \(raw), i32 \(k))\n"
            let element = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: element, type: elementType.llvmSpelling, ptr: boxPtr) + "\n"
            emitValuePrint(
                value: IRValue(llvmType: elementType.llvmTag, ssaName: element),
                type: elementType
            )
            bodyIR += builder.fmtBr(labelName: incLabel) + "\n"

            bodyIR += "\(incLabel):\n"
            let kValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: kValue, type: "i32", ptr: kSlot) + "\n"
            let kNext = builder.freshTemp()
            bodyIR += " \(kNext) = add i32 \(kValue), 1\n"
            bodyIR += builder.fmtStore(value: kNext, type: "i32", ptr: kSlot) + "\n"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"

            bodyIR += "\(endLabel):\n"
            let close = emitStringConstant("]")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(close.ssaName))\n"

        case .optional(let wrapped):
            let aggregate = type.llvmSpelling
            let tag = builder.freshTemp()
            bodyIR += " \(tag) = extractvalue \(aggregate) \(value.ssaName), 0\n"
            let isSome = builder.freshTemp()
            bodyIR += " \(isSome) = icmp eq i64 \(tag), 0\n"
            let id = builder.freshLabel()
            let someLabel = "fmt.some.\(id)"
            let noneLabel = "fmt.none.\(id)"
            let endLabel = "fmt.opt.end.\(id)"
            bodyIR += builder.fmtCondBr(cond: isSome, thenLabelName: someLabel, elseLabelName: noneLabel) + "\n"

            bodyIR += "\(someLabel):\n"
            let someText = emitStringConstant("some(")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(someText.ssaName))\n"
            let payload = builder.freshTemp()
            bodyIR += " \(payload) = extractvalue \(aggregate) \(value.ssaName), 1\n"
            emitValuePrint(
                value: IRValue(llvmType: wrapped.llvmTag, ssaName: payload),
                type: wrapped
            )
            let closeParen = emitStringConstant(")")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(closeParen.ssaName))\n"
            bodyIR += builder.fmtBr(labelName: endLabel) + "\n"

            bodyIR += "\(noneLabel):\n"
            let noneText = emitStringConstant("none")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(noneText.ssaName))\n"
            bodyIR += builder.fmtBr(labelName: endLabel) + "\n"

            bodyIR += "\(endLabel):\n"
            terminated = false

        case .tuple(let labels, let fieldTypes):
            // `[v1, v2]`，带标签的字段写作 `label: v` —— 与解释器 stringify 同形。
            // 聚合的载荷经 extractvalue 取出，按字段类型递归。
            let open = emitStringConstant("[")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(open.ssaName))\n"
            for (index, fieldType) in fieldTypes.enumerated() {
                if index > 0 {
                    let separator = emitStringConstant(", ")
                    bodyIR += " call i32 (ptr, ...) @printf(ptr \(separator.ssaName))\n"
                }
                if let label = labels[index] {
                    let labelText = emitStringConstant("\(label): ")
                    bodyIR += " call i32 (ptr, ...) @printf(ptr \(labelText.ssaName))\n"
                }
                let field = builder.freshTemp()
                bodyIR += " \(field) = extractvalue \(type.llvmSpelling) \(value.ssaName), \(index)\n"
                emitValuePrint(
                    value: IRValue(llvmType: fieldType.llvmTag, ssaName: field),
                    type: fieldType
                )
            }
            let close = emitStringConstant("]")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(close.ssaName))\n"

        case .nominal(let name, _):
            // 结构体 / 对象渲染（与解释器 stringify 同形）：`Name{field: value, ...}`，
            // 字段按名字排序。顺序在这里就定死、不放到运行期 —— 位置是静态的，
            // 故有序视图仍能读回各字段的原槽。对象的下标因头部一格整体后移一位。
            guard let decl = moduleTypes.first(where: { $0.name == name }),
                let aggregate = type.nominalAggregateSpelling
            else {
                fatalError("IREmitter: printing unregistered nominal (IRLowerer guarantees)")
            }
            let open = emitStringConstant("\(name){")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(open.ssaName))\n"
            // 字段槽一律问布局；四格头之后是第 0 个字段， 行不通  不能写死 1。
            let orderedFields = decl.fields.enumerated().sorted {
                $0.element.name < $1.element.name
            }
            for (position, entry) in orderedFields.enumerated() {
                if position > 0 {
                    let separator = emitStringConstant(", ")
                    bodyIR += " call i32 (ptr, ...) @printf(ptr \(separator.ssaName))\n"
                }
                let label = emitStringConstant("\(entry.element.name): ")
                bodyIR += " call i32 (ptr, ...) @printf(ptr \(label.ssaName))\n"
                let fieldPtr = builder.freshTemp()
                bodyIR +=
                    builder.fmtGEP(
                        name: fieldPtr, aggregate: aggregate, base: value.ssaName,
                        indices: [0, layout.fieldSlot(of: entry.offset)]
                    ) + "\n"
                let fieldValue = builder.freshTemp()
                bodyIR +=
                    builder.fmtLoad(
                        name: fieldValue, type: entry.element.type.llvmSpelling, ptr: fieldPtr
                    ) + "\n"
                emitValuePrint(
                    value: IRValue(
                        llvmType: entry.element.type.llvmTag, ssaName: fieldValue
                    ),
                    type: entry.element.type
                )
            }
            let close = emitStringConstant("}")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(close.ssaName))\n"

        case .enumeration(let name):
            // 枚举值渲染（与解释器 stringify 同形）：`caseName(p1, p2)` ——
            // 按运行期 tag 分派，载荷按声明类型递归打印。
            guard let enumDecl = moduleEnums.first(where: { $0.name == name }),
                let aggregate = type.nominalAggregateSpelling
            else {
                fatalError("IREmitter: printing unregistered enum (IRLowerer guarantees)")
            }
            let tagPtr = builder.freshTemp()
            bodyIR +=
                builder.fmtGEP(
                    name: tagPtr, aggregate: aggregate, base: value.ssaName,
                    indices: [0, layout.enumTagSlot])
                + "\n"
            let tag = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: tag, type: "i32", ptr: tagPtr) + "\n"
            let id = builder.freshLabel()
            let endLabel = "fmt.enum.end.\(id)"
            for (caseIndex, enumCase) in enumDecl.cases.enumerated() {
                let matchesTag = builder.freshTemp()
                bodyIR += " \(matchesTag) = icmp eq i32 \(tag), \(enumCase.tag)\n"
                let armLabel = "fmt.enum.arm.\(id).\(caseIndex)"
                let nextLabel =
                    caseIndex + 1 < enumDecl.cases.count
                    ? "fmt.enum.next.\(id).\(caseIndex)"
                    : "fmt.enum.fail.\(id)"
                bodyIR += builder.fmtCondBr(cond: matchesTag, thenLabelName: armLabel, elseLabelName: nextLabel) + "\n"

                bodyIR += "\(armLabel):\n"
                if enumCase.payloadTypes.isEmpty {
                    let caseText = emitStringConstant(enumCase.name)
                    bodyIR += " call i32 (ptr, ...) @printf(ptr \(caseText.ssaName))\n"
                } else {
                    let openText = emitStringConstant("\(enumCase.name)(")
                    bodyIR += " call i32 (ptr, ...) @printf(ptr \(openText.ssaName))\n"
                    for (slot, payloadType) in enumCase.payloadTypes.enumerated() {
                        if slot > 0 {
                            let separator = emitStringConstant(", ")
                            bodyIR += " call i32 (ptr, ...) @printf(ptr \(separator.ssaName))\n"
                        }
                        let fieldPtr = builder.freshTemp()
                        bodyIR +=
                            builder.fmtGEP(
                                name: fieldPtr, aggregate: aggregate, base: value.ssaName,
                                indices: [0, layout.enumPayloadSlot(of: slot)])
                            + "\n"
                        let element = builder.freshTemp()
                        bodyIR += builder.fmtLoad(name: element, type: payloadType.llvmSpelling, ptr: fieldPtr) + "\n"
                        emitValuePrint(
                            value: IRValue(llvmType: payloadType.llvmTag, ssaName: element),
                            type: payloadType
                        )
                    }
                    let closeText = emitStringConstant(")")
                    bodyIR += " call i32 (ptr, ...) @printf(ptr \(closeText.ssaName))\n"
                }
                bodyIR += builder.fmtBr(labelName: endLabel) + "\n"
                if caseIndex + 1 < enumDecl.cases.count {
                    bodyIR += "fmt.enum.next.\(id).\(caseIndex):\n"
                }
            }
            bodyIR += "fmt.enum.fail.\(id):\n"
            let failText = emitStringConstant("Pini runtime error: enum value has unknown tag")
            bodyIR += " call void @pini_panic(ptr \(failText.ssaName))\n"
            bodyIR += " unreachable\n"
            bodyIR += "\(endLabel):\n"
            terminated = false

        case .dict(let keyType, let valueType):
            // 字典渲染（与解释器 stringify 同形）：`{k: v, ...}`，
            // 经下标访问器遍历，键与值各按自身类型打印。
            let open = emitStringConstant("{")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(open.ssaName))\n"
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_dict_len(ptr \(raw))\n"
            let kSlot = builder.freshTemp()
            entryAlloca(name: kSlot, type: "i32")
            bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: kSlot) + "\n"
            let id = builder.freshLabel()
            let condLabel = "fmtd.cond.\(id)"
            let bodyLabel = "fmtd.body.\(id)"
            let sepLabel = "fmtd.sep.\(id)"
            let elemLabel = "fmtd.elem.\(id)"
            let incLabel = "fmtd.inc.\(id)"
            let endLabel = "fmtd.end.\(id)"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
            bodyIR += "\(condLabel):\n"
            let k = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: k, type: "i32", ptr: kSlot) + "\n"
            let inBounds = builder.freshTemp()
            bodyIR += " \(inBounds) = icmp slt i32 \(k), \(count)\n"
            bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: endLabel) + "\n"

            bodyIR += "\(bodyLabel):\n"
            let isFirst = builder.freshTemp()
            bodyIR += " \(isFirst) = icmp eq i32 \(k), 0\n"
            bodyIR += builder.fmtCondBr(cond: isFirst, thenLabelName: elemLabel, elseLabelName: sepLabel) + "\n"

            bodyIR += "\(sepLabel):\n"
            let separator = emitStringConstant(", ")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(separator.ssaName))\n"
            bodyIR += builder.fmtBr(labelName: elemLabel) + "\n"

            bodyIR += "\(elemLabel):\n"
            let keyBox = builder.freshTemp()
            bodyIR += " \(keyBox) = call ptr @pini_dict_key_at(ptr \(raw), i32 \(k))\n"
            let keyValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: keyValue, type: keyType.llvmSpelling, ptr: keyBox) + "\n"
            emitValuePrint(
                value: IRValue(llvmType: keyType.llvmTag, ssaName: keyValue),
                type: keyType
            )
            let colon = emitStringConstant(": ")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(colon.ssaName))\n"
            let valueBox = builder.freshTemp()
            bodyIR += " \(valueBox) = call ptr @pini_dict_val_at(ptr \(raw), i32 \(k))\n"
            let dictValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: dictValue, type: valueType.llvmSpelling, ptr: valueBox) + "\n"
            emitValuePrint(
                value: IRValue(llvmType: valueType.llvmTag, ssaName: dictValue),
                type: valueType
            )
            bodyIR += builder.fmtBr(labelName: incLabel) + "\n"

            bodyIR += "\(incLabel):\n"
            let kValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: kValue, type: "i32", ptr: kSlot) + "\n"
            let kNext = builder.freshTemp()
            bodyIR += " \(kNext) = add i32 \(kValue), 1\n"
            bodyIR += builder.fmtStore(value: kNext, type: "i32", ptr: kSlot) + "\n"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"

            bodyIR += "\(endLabel):\n"
            let close = emitStringConstant("}")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(close.ssaName))\n"

        case .set(let elementType):
            // 集合渲染：`{e1, e2, ...}`，用 `pini_set_at` 按序取元素。
            let open = emitStringConstant("{")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(open.ssaName))\n"
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_set_len(ptr \(raw))\n"
            let kSlot = builder.freshTemp()
            entryAlloca(name: kSlot, type: "i32")
            bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: kSlot) + "\n"
            let id = builder.freshLabel()
            let condLabel = "fmts.cond.\(id)"
            let bodyLabel = "fmts.body.\(id)"
            let sepLabel = "fmts.sep.\(id)"
            let elemLabel = "fmts.elem.\(id)"
            let incLabel = "fmts.inc.\(id)"
            let endLabel = "fmts.end.\(id)"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"
            bodyIR += "\(condLabel):\n"
            let k = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: k, type: "i32", ptr: kSlot) + "\n"
            let inBounds = builder.freshTemp()
            bodyIR += " \(inBounds) = icmp slt i32 \(k), \(count)\n"
            bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: bodyLabel, elseLabelName: endLabel) + "\n"

            bodyIR += "\(bodyLabel):\n"
            let isFirst = builder.freshTemp()
            bodyIR += " \(isFirst) = icmp eq i32 \(k), 0\n"
            bodyIR += builder.fmtCondBr(cond: isFirst, thenLabelName: elemLabel, elseLabelName: sepLabel) + "\n"

            bodyIR += "\(sepLabel):\n"
            let separator = emitStringConstant(", ")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(separator.ssaName))\n"
            bodyIR += builder.fmtBr(labelName: elemLabel) + "\n"

            bodyIR += "\(elemLabel):\n"
            let boxPtr = builder.freshTemp()
            bodyIR += " \(boxPtr) = call ptr @pini_set_at(ptr \(raw), i32 \(k))\n"
            let element = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: element, type: elementType.llvmSpelling, ptr: boxPtr) + "\n"
            emitValuePrint(
                value: IRValue(llvmType: elementType.llvmTag, ssaName: element),
                type: elementType
            )
            bodyIR += builder.fmtBr(labelName: incLabel) + "\n"

            bodyIR += "\(incLabel):\n"
            let kValue = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: kValue, type: "i32", ptr: kSlot) + "\n"
            let kNext = builder.freshTemp()
            bodyIR += " \(kNext) = add i32 \(kValue), 1\n"
            bodyIR += builder.fmtStore(value: kNext, type: "i32", ptr: kSlot) + "\n"
            bodyIR += builder.fmtBr(labelName: condLabel) + "\n"

            bodyIR += "\(endLabel):\n"
            let close = emitStringConstant("}")
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(close.ssaName))\n"

        case .mutex, .atomicI32, .atomicI64, .atomicBool, .chan, .condvar:
            // 同步与通道句柄只打印种类名，不泄露地址 —— 与解释器 stringify 的固定文本同口径。
            let label: String
            switch type {
            case .mutex: label = "Mutex"
            case .condvar: label = "Condvar"
            case .chan: label = "Chan"
            default: label = "Atomic"
            }
            let text = emitStringConstant(label)
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(text.ssaName))\n"

        case .char:
            // `Char` 是八字节内联值，标量打印会把它当整数打出来；先落成 C 串再走 `%s`。
            let text = charToCString(value)
            bodyIR += " call i32 (ptr, ...) @printf(ptr \(text.ssaName))\n"
            releaseHeldString(text)

        default:
            emitScalarPrint(value, type: type)
        }
    }

    /// 登记一个字符串常量（去重），返回它的全局名与字节长度。与 `emitStringConstant` 只差「取串的 GEP 由谁发」：
    /// 那个函数写进 `bodyIR`，而帧序要一条能排在任何块之前的取串指令，由调用方发。
    ///  注意  载荷前 16 字节是字符串头（`rc = 0` = 只读段常量），与运行时段的 `_piniStrHeaderBytes` 同宽。
    private func registerStringConstant(
        _ value: String, named: String? = nil
    ) -> (name: String, length: Int) {
        if let existing = stringConstants[value] { return existing }
        let name: String
        if let named {
            name = named
        } else {
            name = "@.str\(anonymousStringConstantCount)"
            anonymousStringConstantCount += 1
        }
        let bytes = Array(value.utf8)
        var hex = String(repeating: "\\00", count: 4)
        hex += Self.littleEndianHex(Int32(bytes.count))
        hex += Self.littleEndianHex(Int32(bytes.count))
        hex += Self.littleEndianHex(Int32(value.count))
        for byte in bytes {
            hex += String(format: "\\%02X", byte)
        }
        hex += "\\00"
        // 容量够一个 64 字素块的串要留索引表的槽：运行时按 `载荷 + cap + 8` 向下对齐定位。
        let hasSlot = bytes.count >= Self.stringTableMinCap
        if hasSlot { hex += String(repeating: "\\00", count: Self.stringSlotReserve) }
        let length = bytes.count + 1 + Self.stringHeaderBytes + (hasSlot ? Self.stringSlotReserve : 0)
        // 写`global` 而非 `constant`：头里的字素数缓存与表的槽都要写一次，只读段一写就是 SIGBUS。
        // 对齐是硬要求：头里的计数用原子加减，未对齐的 4 字节原子操作在 arm64 上是 SIGBUS。
        stringConstantDefs.append(
            "\(name) = private global [\(length) x i8] c\"\(hex)\", align 16")
        let entry = (name: name, length: length)
        stringConstants[value] = entry
        return entry
    }

    /// 字符串头长度（字节）：`rc` / `len` / `cap` / `graphemes` 四个 i32。
    ///  注意  运行时段的 `pini_str_header_bytes()` 是同一事实源，`StringHeaderLayoutTests` 断言两边相等。
    static let stringHeaderBytes = 16

    /// 带索引表槽的最小容量：更短的串连一个 64 字素块都填不满，建表不划算。
    ///  注意  运行时段的 `pini_str_table_min_cap()` 是同一事实源，测试断言两边相等。
    static let stringTableMinCap = 128

    /// 载荷之后为索引表槽预留的字节数：槽地址向下对齐后占 8 字节，最多用到 `cap + 15`。
    static let stringSlotReserve = 16

    /// 头里 `len` 字段相对**载荷首字节**的偏移：头在载荷之前，故为负值（`-16 + 4`）。
    /// 等值比较直接从这里取长度，省掉一次运行时段调用。
    ///  注意  与运行时段的 `_piniStrLen` 同源，`StringHeaderLayoutTests` 一并断言。
    static let stringLenOffset = -12

    /// 一个 i32 在 IR 常量数组里的小端字节写法。目标平台（arm64 / x86_64）都是小端。
    private static func littleEndianHex(_ value: Int32) -> String {
        let bits = UInt32(bitPattern: value)
        var out = ""
        for shift in stride(from: 0, to: 32, by: 8) {
            out += String(format: "\\%02X", UInt8(truncatingIfNeeded: bits >> UInt32(shift)))
        }
        return out
    }

    /// 常量数组里指向**载荷**（跳过 16 字节头）的常量表达式：不占 SSA 名，可放进 `ptr` 实参位或全局初始化器。
    private static func stringPayloadExpression(_ entry: (name: String, length: Int)) -> String {
        "getelementptr inbounds ([\(entry.length) x i8], ptr \(entry.name), "
            + "i64 0, i64 \(stringHeaderBytes))"
    }

    /// 登记一张错误码表（按用例 tag 索引），返回全局符号名。同内容的表只发一次：
    /// 同一 enum 的多个 `err(...)` 构造点共用它，产物里不会出现 N 份相同的数组。
    private func errorCodeTablePointer(_ codes: [Int32]) -> String {
        let key = codes.map(String.init).joined(separator: ",")
        if let existing = errorCodeTableNames[key] { return existing }
        let name = "@__pini_err_codes_\(errorCodeTableNames.count)"
        let values = codes.map { "i32 \($0)" }.joined(separator: ", ")
        errorCodeConstantDefs.append(
            "\(name) = private constant [\(codes.count) x i32] [\(values)]")
        errorCodeTableNames[key] = name
        return name
    }

    private func emitStringConstant(_ value: String) -> IRValue {
        let entry = registerStringConstant(value)
        let temp = builder.freshTemp()
        bodyIR += builder.fmtGEP(
            name: temp, aggregate: "[\(entry.length) x i8]", base: entry.name,
            indices: [0, Self.stringHeaderBytes]) + "\n"
        return IRValue(llvmType: "i8*", ssaName: temp)
    }

    // MARK: - 槽与字面量

    private func freshSlot(for name: String) -> String {
        let base = Self.mangle(name) + "_slot"
        let count = slotCounters[base] ?? 0
        slotCounters[base] = count + 1
        return count == 0 ? "%\(base)" : "%\(base)_\(count)"
    }

    private func lookupSlot(_ name: String) -> String? {
        if frameMode == .formed, let pointer = frameSlotPointers[name] { return pointer }
        for scope in scopes.reversed() {
            if let slot = scope[name] { return slot }
        }
        return nil
    }

    /// 这个名字是否与发射器自己生成的局部名同形。
    /// 生成名只有四族：`%t<数字>` · `%<mangled>_slot` 与 `_slot_<k>` · `%de6b.*` · `%arg<数字>_slot`。
    /// 源码标识符落进其中任何一族，生成的 IR 里就是两个同名局部值。
    static func isEmitterLocalShape(_ name: String) -> Bool {
        if name.hasPrefix("de6b.") { return true }
        if name.count > 1, name.hasPrefix("t"), name.dropFirst().allSatisfy({ $0.isNumber }) {
            return true
        }
        if name.hasSuffix("_slot") { return true }
        if let r = name.range(of: "_slot_", options: .backwards) {
            let tail = name[r.upperBound...]
            if !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) { return true }
        }
        return false
    }

    /// 形参的 SSA 名，与 `params` 按位置一一对应。
    /// 只在必要时改名：名字落进发射器自有命名族，或与前面某个形参重名；其余原样，故不相撞的程序
    /// 逐字节不变。改名形如 `<原名>.p<序号>` —— `.` 不在语言标识符字符集里，源码名不可能先占。
    private func parameterSSANames(_ names: [String]) -> [String] {
        var taken = Set<String>()
        var out: [String] = []
        for (index, name) in names.enumerated() {
            let raw = Self.mangle(name)
            var candidate = raw
            if Self.isEmitterLocalShape(raw) || taken.contains(raw) {
                candidate = "\(raw).p\(index)"
                var bump = 0
                while taken.contains(candidate) || Self.isEmitterLocalShape(candidate) {
                    bump += 1
                    candidate = "\(raw).p\(index).\(bump)"
                }
            }
            taken.insert(candidate)
            out.append(candidate)
        }
        return out
    }

    /// LLVM double 字面量：能无歧义往返时用十进制形式，
    /// 否则用十六进制位型（指数写法、inf/nan、-0.0）。
    private func doubleLiteral(_ value: Double) -> String {
        if value.isNaN || value.isInfinite || value == 0 {
            return "0x" + String(format: "%016llX", value.bitPattern)
        }
        let text = String(value)
        if text.contains("e") || text.contains("E") {
            return "0x" + String(format: "%016llX", value.bitPattern)
        }
        return text.contains(".") ? text : text + ".0"
    }

    /// 把非 ASCII 标识符按十六进制编成 LLVM 安全名（`点` → `_u70B9`）。
    /// 转交共享的 `IRName.mangle`：两条流水线共用这一份实现，IRType 的拼写也经它。
    static func mangle(_ name: String) -> String {
        IRName.mangle(name)
    }

    // MARK: - 闭包与高阶函数

    /// 创建点的闭包值：malloc 出环境，每个字段填捕获变量槽的指针（引用捕获），
    /// 再拼成 `{ code, env }` 胖指针。体 define 缓冲到模块末尾；
    /// `emitClosureBody` 在发射前后换出 / 换回每函数状态。
    private func emitClosureLiteral(
        id: Int,
        paramNames: [String],
        paramTypes: [IRType],
        returnType: IRType?,
        captures: [IRCapture],
        body: IRBlock,
        type: IRType
    ) -> IRValue {
        let mangled = "@__closure_\(id)"
        let envPtr: String
        if captures.isEmpty {
            envPtr = "null"
        } else {
            let envTypeName = "%__closure_env_\(id)"
            closureEnvTypeDecls.append("\(envTypeName) = type { " + captures.map { _ in "ptr" }.joined(separator: ", ") + " }")
            let mallocTemp = builder.freshTemp()
            bodyIR += " \(mallocTemp) = call ptr @malloc(i64 \(captures.count * 8))\n"
            for (index, capture) in captures.enumerated() {
                guard let slot = lookupSlot(capture.name) ?? captureSlots[capture.name] else {
                    fatalError("IREmitter: capture '\(capture.name)' has no visible slot (IRLowerer guarantees)")
                }
                let gepTemp = builder.freshTemp()
                bodyIR += builder.fmtGEP(name: gepTemp, aggregate: envTypeName, base: mallocTemp, indices: [0, index]) + "\n"
                bodyIR += builder.fmtStore(value: slot, type: "ptr", ptr: gepTemp) + "\n"
            }
            envPtr = mallocTemp
        }

        let codeTemp = builder.freshTemp()
        bodyIR += " \(codeTemp) = insertvalue { ptr, ptr } { ptr \(mangled), ptr null }, ptr \(mangled), 0\n"
        let closureTemp = builder.freshTemp()
        bodyIR += " \(closureTemp) = insertvalue { ptr, ptr } \(codeTemp), ptr \(envPtr), 1\n"

        emitClosureDefine(
            id: id, mangled: mangled, paramNames: paramNames, paramTypes: paramTypes,
            returnType: returnType, captures: captures, body: body
        )
        return IRValue(llvmType: "{ ptr, ptr }", ssaName: closureTemp)
    }

    /// 具名顶层函数当值用：给一个忽略环境的适配层胖指针。间接调用走闭包的
    /// ABI `code(ptr env, args...)`，而裸函数的 ABI 没有 env 槽，直接传它的
    /// 代码指针会让每个实参错位一格。适配层就是这两者之间的桥。
    private func emitFunctionValue(functionName: String) -> IRValue {
        let mangled = Self.mangle(functionName)
        emitAdapter(mangled: mangled)
        let codeTemp = builder.freshTemp()
        bodyIR += " \(codeTemp) = insertvalue { ptr, ptr } { ptr @__adapter_\(mangled), ptr null }, ptr @__adapter_\(mangled), 0\n"
        let closureTemp = builder.freshTemp()
        bodyIR += " \(closureTemp) = insertvalue { ptr, ptr } \(codeTemp), ptr null, 1\n"
        return IRValue(llvmType: "{ ptr, ptr }", ssaName: closureTemp)
    }

    /// 经函数值间接调用：先 extractvalue 取出 code 与 env，
    /// 再 `call ret code(ptr env, args...)`（统一的闭包 ABI）。
    private func emitIndirectCall(
        callee: IRExpr,
        arguments: [IRExpr],
        returnType: IRType?
    ) -> IRValue {
        let closure = emitExpr(callee)
        let code = builder.freshTemp()
        bodyIR += " \(code) = extractvalue { ptr, ptr } \(closure.ssaName), 0\n"
        let env = builder.freshTemp()
        bodyIR += " \(env) = extractvalue { ptr, ptr } \(closure.ssaName), 1\n"
        var argList = ["ptr \(env)"]
        var argValues: [IRValue] = []
        for argument in arguments {
            let value = emitExpr(argument)
            argValues.append(value)
            argList.append("\(builder.printed(value.llvmType)) \(value.ssaName)")
        }
        if let returnType = returnType {
            let retTemp = builder.freshTemp()
            bodyIR += " \(retTemp) = call \(returnType.llvmSpelling) \(code)(\(argList.joined(separator: ", ")))\n"
            releaseCallArguments(argValues)
            let produced = IRValue(llvmType: returnType.llvmTag, ssaName: retTemp)
            holdCallResult(produced, type: returnType)
            return produced
        }
        bodyIR += " call void \(code)(\(argList.joined(separator: ", ")))\n"
        releaseCallArguments(argValues)
        return IRValue(llvmType: "void", ssaName: "")
    }

    /// 缓冲（去重）具名函数的环境忽略适配层：
    /// 每个形参先落到槽、再读回，最后按普通 ABI 尾调原函数。
    private func emitAdapter(mangled: String) {
        guard !adapterNames.contains(mangled) else { return }
        adapterNames.insert(mangled)
        // 适配层的签名取自原函数 define，而它写在 `bodyIR` 里 —— 与其回头解析
        // 形参类型，不如按 `moduleFunctions`（`emit(module:)` 期间填充）惰性生成。
        guard let function = moduleFunctions[mangled] else {
            fatalError("IREmitter: adapter for unknown function '\(mangled)' (IRLowerer guarantees)")
        }
        var body = ""
        var callArgs: [String] = []
        for (index, param) in function.params.enumerated() {
            let spelling = param.type.llvmSpelling
            let argName = "%arg\(index)"
            let slotName = "%arg\(index)_slot"
            body += " \(slotName) = alloca \(spelling)\n"
            body += " store \(spelling) \(argName), ptr \(slotName)\n"
            let loadName = "%v\(index)"
            body += " \(loadName) = load \(spelling), ptr \(slotName)\n"
            callArgs.append("\(spelling) \(loadName)")
        }
        let returnType = function.returnType?.llvmSpelling ?? "void"
        var paramsIR = ["ptr %env"]
        for (index, param) in function.params.enumerated() {
            paramsIR.append("\(param.type.llvmSpelling) %arg\(index)")
        }
        var def = "define \(returnType) @__adapter_\(mangled)(\(paramsIR.joined(separator: ", "))) {\n"
        def += body
        if function.returnType == nil {
            def += " call void @\(mangled)(\(callArgs.joined(separator: ", ")))\n"
            def += " ret void\n"
        } else {
            def += " %r = call \(returnType) @\(mangled)(\(callArgs.joined(separator: ", ")))\n"
            def += " ret \(returnType) %r\n"
        }
        def += "}\n\n"
        adapterDefs.append(def)
    }

    // MARK: - 并发接线

    /// 让出点的产出档位：这一处让出要不要把结果交给后续代码。
    /// 抽成档位而不是两份发射函数：四个让出位置只差这一点，其余发射逐字共用；分成两份会让同一条
    /// 约定两处解释，而它（三槽装配、续跑块由入口 switch 跳入）本段只该有一处解释。
    private enum YieldProduce {
        /// 结果**丢弃** —— `await f()` 独占一行时走这一档。 注意  丢弃的是**结果**，不是**等待**。
        case discard
        /// 结果**存进给定的帧槽** —— 绑定语句、`match` 判别式与 `try` 操作数
        /// 都走这一档，只是槽的用途不同。
        ///  行不通  必须是**帧槽**：续跑块由入口 `switch` 跳入，让出点所在块里的 SSA 值**不支配**它。
        case frameSlot(String)
    }

    /// 顶层语句根部的 `await` 让出点：裸语句、绑定、判别式与 `try` 操作数四种位置共用这一发射器。
    /// 让出后句柄存帧槽，续跑块由入口 switch 跳入（`%hand` 不支配它），取值一律走帧槽。
    /// 仅允许函数体顶层（blockDepth == 1）：嵌套让出点的外层值不支配续跑块。
    private func emitYieldPoint(awaited: IRExpr, type: IRType, produce: YieldProduce) {
        guard blockDepth == 1 else {
            fatalError(
                "IREmitter: a resumable `await` must sit at the top level of an async body"
                    + " (nested control flow has no resume entry yet)")
        }
        guard case .result(let okType, let errorType) = type else {
            fatalError("IREmitter: await site type is not a Result (IRLowerer guarantees)")
        }
        //  重要  载荷宽度只在**真搬运**时才成为约束：结果被丢弃的那种让出点没有搬运通道要过，
        // 于是聚合载荷的 `await` 在那条路上是合法的。 行不通  不许把这个检查提到前面 ——
        // 那会让「丢弃」凭空多出一条与它无关的限制。
        if case .frameSlot = produce {
            guard isSingleWordPayload(okType) else {
                fatalError(
                    "IREmitter: task ok payload '\(okType.llvmSpelling)' is an aggregate — the three-slot task ABI carries one word")
            }
        }
        let handle = emitExpr(awaited)
        guard handle.llvmType == "ptr" else {
            fatalError("IREmitter: await operand is not a task handle (IRLowerer guarantees)")
        }
        yieldPointCount += 1
        let index = yieldPointCount
        // 句柄槽也走 `declareLocalSlot`：**同一个**声明序列 ⇒ 帧序里那串 `pini_task_slot` 的顺序与
        // 体走出来的顺序逐项一致，重放才命中同一批块。（名字给的是裸名，`%de6b.` 前缀由该函数加。）
        let handleSlot = declareLocalSlot(named: "%pending_handle_\(index)", spelling: "ptr")
        bodyIR += builder.fmtStore(value: handle.ssaName, type: "ptr", ptr: handleSlot) + "\n"

        let preOut = builder.freshTemp()
        bodyIR += " \(preOut) = alloca { i64, i64, i64 }, align 8\n"
        let status = builder.freshTemp()
        bodyIR += " \(status) = call i32 @pini_task_await(ptr \(handle.ssaName), ptr \(preOut))\n"
        let yields = builder.freshTemp()
        bodyIR += " \(yields) = icmp eq i32 \(status), 2\n"
        bodyIR += builder.fmtCondBr(cond: yields, thenLabelName: "de6b.yield.\(index)", elseLabelName: "de6b.resume.\(index)") + "\n"

        bodyIR += "de6b.yield.\(index):\n"
        bodyIR += builder.fmtStore(value: "\(index)", type: "i64", ptr: "%de6b.frame") + "\n"
        // 让出 = **从栈返回**。 行不通  这里**不**跑 defer、**不**释放句柄：体还没结束。
        let returnSpelling = currentReturnType?.llvmSpelling ?? "void"
        bodyIR += " ret \(returnSpelling) undef\n"

        bodyIR += "de6b.resume.\(index):\n"
        let handleReloaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: handleReloaded, type: "ptr", ptr: handleSlot) + "\n"
        let out = builder.freshTemp()
        bodyIR += " \(out) = alloca { i64, i64, i64 }, align 8\n"
        // 返回值**刻意丢弃**：与 `emitJoin` 同一条口径 —— 三槽已由运行时归一化，状态位不必再判。
        bodyIR += " call i32 @pini_task_await(ptr \(handleReloaded), ptr \(out))\n"
        //  重要  产出档位在这里分岔 —— 这是本段唯一的形态差异，其余发射**逐字共用**。
        switch produce {
        case .discard:
            // 结果丢弃那一档（`await f()` 独占一行）：结果按语言语义丢弃 ⇒ 续跑块到此为止。
            //  注意  仍保留上面那次 `pini_task_await`：丢弃的是结果，不是等待；省掉它会让「丢弃结果」顺带丢掉等待。
            break
        case .frameSlot(let slot):
            let filled = collectResult(
                from: out, type: type, okType: okType, errorType: errorType)
            bodyIR += builder.fmtStore(value: filled.ssaName, type: type.llvmSpelling, ptr: slot) + "\n"
        }
    }

    /// 三槽 → `Result` 聚合（与 `emitJoin` 的装配**同形**；三槽约定只有一处解释）。
    private func collectResult(
        from out: String, type: IRType, okType: IRType, errorType: IRType
    ) -> IRValue {
        let tag = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: tag, type: "i64", ptr: out) + "\n"
        let okSlot = builder.freshTemp()
        bodyIR += builder.fmtGEPByteOffset(name: okSlot, base: out, offset: "8") + "\n"
        let okValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: okValue, type: okType.llvmSpelling, ptr: okSlot) + "\n"
        let errSlot = builder.freshTemp()
        bodyIR += builder.fmtGEPByteOffset(name: errSlot, base: out, offset: "16") + "\n"
        let errValue = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: errValue, type: errorType.llvmSpelling, ptr: errSlot) + "\n"
        let resultType = type.llvmSpelling
        let withTag = builder.freshTemp()
        bodyIR += " \(withTag) = insertvalue \(resultType) undef, i64 \(tag), 0\n"
        let withOk = builder.freshTemp()
        bodyIR += " \(withOk) = insertvalue \(resultType) \(withTag), \(okType.llvmSpelling) \(okValue), 1\n"
        let filled = builder.freshTemp()
        bodyIR += " \(filled) = insertvalue \(resultType) \(withOk), \(errorType.llvmSpelling) \(errValue), 2\n"
        return IRValue(llvmType: resultType, ssaName: filled)
    }

    /// 一次异步调用在发射层的落点 = 一次派发：建盒、认父、起线程三件做完才返回，故调用方拿到句柄时
    /// 体已在自己推进。实参经堆上的缓冲交给体 —— 体跑在另一条线程，detach 后调用方的帧可能不在，
    /// 栈上实参会悬垂。那块缓冲就是体的持久帧（运行时分配且已清零，故续跑点 = 0 不必再 store）。
    private func emitTaskSpawn(
        callee: IRFunction, mangled: String, args: [IRValue], argEffects: [IRShareEffect]
    ) -> IRValue {
        usesTaskRuntime = true
        if Self.isFormedBody(callee) {
            emitFormedTaskBodyWrapper(callee: callee, mangled: mangled)
            usesTaskFrame = true
            usesTypedTaskRuntime = true
            let envRaw = builder.freshTemp()
            let frameType = Self.frameStructName(callee)
            let frameBytes = "ptrtoint (ptr getelementptr (\(frameType), ptr null, i32 1) to i64)"
            bodyIR += " \(envRaw) = call ptr @pini_task_frame(i64 \(frameBytes))\n"
            for (index, arg) in args.enumerated() where index < callee.params.count {
                let param = callee.params[index]
                guard let slot = callee.frameSlots.first(where: { $0.name == param.name }) else {
                    fatalError("IREmitter: formed task param '\(param.name)' has no frame slot")
                }
                let slotPtr = builder.freshTemp()
                bodyIR +=
                    " \(slotPtr) = getelementptr \(frameType), ptr \(envRaw), i64 0, i32 \(slot.slot)\n"
                bodyIR += builder.fmtStore(value: arg.ssaName, type: param.type.llvmSpelling, ptr: slotPtr) + "\n"
                handTaskArgument(arg, type: param.type, effect: argEffects[index])
            }
            guard case .result(let okType, let errorType)? = callee.returnType else {
                fatalError("IREmitter: formed task body must return Result")
            }
            let resultType = IRType.result(ok: okType, error: errorType)
            let layout = resultLayoutArguments(for: resultType)
            let handle = builder.freshTemp()
            bodyIR +=
                " \(handle) = call ptr @pini_task_spawn_typed(ptr @__task_body_\(mangled), ptr null, ptr \(envRaw), "
                + "i32 \(layout.bytes), i32 \(layout.okOffset), i32 \(layout.okBytes), i32 \(layout.okTag), "
                + "i32 \(layout.errOffset), i32 \(layout.errBytes), ptr \(layout.retain), ptr \(layout.release), "
                + "ptr \(layout.okRetain), ptr \(layout.okRelease))\n"
            emitSchedulerBinding(handle: handle)
            return IRValue(llvmType: "ptr", ssaName: handle)
        }
        emitTaskBodyWrapper(callee: callee, mangled: mangled)
        let envRaw = builder.freshTemp()
        usesTaskFrame = true
        bodyIR += " \(envRaw) = call ptr @pini_task_frame(i64 \(8 + args.count * 8))\n"
        for (index, arg) in args.enumerated() {
            let slot = builder.freshTemp()
            bodyIR += builder.fmtGEPByteOffset(name: slot, base: envRaw, offset: "\(8 + index * 8)") + "\n"
            let word = widenToWord(arg)
            bodyIR += builder.fmtStore(value: word.ssaName, type: "i64", ptr: slot) + "\n"
            handTaskArgument(arg, type: callee.params[index].type, effect: argEffects[index])
        }
        let handle = builder.freshTemp()
        bodyIR +=
            " \(handle) = call ptr @pini_task_spawn(ptr @__task_body_\(mangled), ptr null, ptr \(envRaw), i32 0, i32 0)\n"
        emitSchedulerBinding(handle: handle)
        return IRValue(llvmType: "ptr", ssaName: handle)
    }

    /// 结果布局参数：整块字节数、ok / err 载荷偏移与字节数、载荷标签与成员钩子。
    private func resultLayoutArguments(
        for resultType: IRType
    ) -> (bytes: String, okOffset: String, okBytes: String, okTag: Int32, errOffset: String,
        errBytes: String, retain: String, release: String, okRetain: String, okRelease: String)
    {
        guard case .result(let okType, let errorType) = resultType else {
            fatalError("IREmitter: task result type is not a Result")
        }
        let spelling = resultType.llvmSpelling
        func offset(_ field: Int) -> String {
            "trunc (i64 ptrtoint (ptr getelementptr (\(spelling), ptr null, i32 0, i32 \(field)) to i64) to i32)"
        }
        let okABI = arrayElementABI(okType, allowAggregate: true)
        var retain = "null"
        var release = "null"
        var okRetain = "null"
        var okRelease = "null"
        if resultType.holdsAShare {
            let hooks = ensureAggregateHooks(for: resultType)
            retain = "@\(hooks.retain)"
            release = "@\(hooks.release)"
        }
        if okABI.tag == 8, okType.holdsAShare {
            let hooks = ensureAggregateHooks(for: okType)
            okRetain = "@\(hooks.retain)"
            okRelease = "@\(hooks.release)"
        }
        return (
            Self.byteSize(of: resultType), offset(1), Self.byteSize(of: okType), okABI.tag, offset(2),
            Self.byteSize(of: errorType), retain, release, okRetain, okRelease
        )
    }

    /// 成形任务体的 wrapper：体以帧作参数（形参位传 undef，实参已写进帧槽），
    /// 返回后读帧首续跑字区分两态，跑完把 Result 整块写进运行时结果缓冲，再归还容器形参的份额。
    private func emitFormedTaskBodyWrapper(callee: IRFunction, mangled: String) {
        let name = "__task_body_\(mangled)"
        guard taskBodyNames.insert(name).inserted else { return }
        let trapName = "__task_trap_\(mangled)"
        guard case .result(let okType, let errorType)? = callee.returnType else {
            fatalError("IREmitter: task body wrapper needs a Result-returning body")
        }
        let resultType = IRType.result(ok: okType, error: errorType)
        let resultSpelling = resultType.llvmSpelling
        let frameType = Self.frameStructName(callee)
        let undefArgs = callee.params.map { "\($0.type.llvmSpelling) undef" }.joined(separator: ", ")
        var body = "define i32 @\(trapName)(ptr %code, ptr %env, ptr %out) {\n"
        let result = builder.freshTemp()
        body += " \(result) = call \(resultSpelling) @\(mangled)(\(undefArgs))\n"
        let resumePoint = builder.freshTemp()
        body += builder.fmtLoad(name: resumePoint, type: "i64", ptr: "%env") + "\n"
        let yielded = builder.freshTemp()
        body += " \(yielded) = icmp ne i64 \(resumePoint), 0\n"
        body += builder.fmtCondBr(cond: yielded, thenLabelName: "yielded", elseLabelName: "finished") + "\n"
        body += "yielded:\n"
        body += " ret i32 2\n"
        body += "finished:\n"
        body += " store \(resultSpelling) \(result), ptr %out\n"
        for param in callee.params where isOwningContainer(param.type) {
            guard let slot = callee.frameSlots.first(where: { $0.name == param.name }) else { continue }
            let slotPtr = builder.freshTemp()
            body += " \(slotPtr) = getelementptr \(frameType), ptr %env, i64 0, i32 \(slot.slot)\n"
            let loaded = builder.freshTemp()
            body += builder.fmtLoad(name: loaded, type: param.type.llvmSpelling, ptr: slotPtr) + "\n"
            let raw = builder.freshTemp()
            body += " \(raw) = bitcast \(param.type.llvmSpelling) \(loaded) to ptr\n"
            body += " call void @pini_handle_release(ptr \(raw))\n"
        }
        body += " ret i32 0\n}\n\n"
        taskBodyDefs.append(body)
        var shell = "define i32 @\(name)(ptr %code, ptr %env, ptr %out) {\n"
        if testMode {
            let status = builder.freshTemp()
            shell += " \(status) = call i32 @pini_trap_run(ptr @\(trapName), ptr %code, ptr %env, ptr %out)\n"
            let caught = builder.freshTemp()
            shell += " \(caught) = call i32 @_pini_trap_caught()\n"
            let tripped = builder.freshTemp()
            shell += " \(tripped) = icmp eq i32 \(caught), 1\n"
            shell += " br i1 \(tripped), label %trap.note, label %trap.done\n"
            shell += "trap.note:\n"
            shell += " store ptr null, ptr @\(Self.testMsgGlobal)\n"
            shell += " store ptr null, ptr @\(Self.testLocGlobal)\n"
            shell += " store i32 1, ptr @\(Self.testFailedGlobal)\n"
            shell += " br label %trap.done\n"
            shell += "trap.done:\n"
            shell += " ret i32 \(status)\n}\n\n"
        } else {
            shell += " %s.status = call i32 @\(trapName)(ptr %code, ptr %env, ptr %out)\n"
            shell += " ret i32 %s.status\n}\n\n"
        }
        taskBodyDefs.append(shell)
    }

    /// 每个异步函数一份的体 wrapper（`i32 (code, env, out)` 形态）：运行时要「一个 C 函数指针 + 一段
    /// 实参缓冲」，而被调用方的 IR 签名是它自己的形参表 —— wrapper 拆缓冲、把返回摊进三槽，按 IR 名去重。
    /// 两态报告靠帧头那个字：0 即跑到底、非零即已让出；拆两层后体叫 `__task_trap_`，壳经 `pini_trap_run` 套住。
    private func emitTaskBodyWrapper(callee: IRFunction, mangled: String) {
        let name = "__task_body_\(mangled)"
        guard !taskBodyNames.contains(name) else { return }
        let trapName = "__task_trap_\(mangled)"
        guard case .result(let okType, let errorType)? = callee.returnType else {
            fatalError("IREmitter: task body wrapper needs a Result-returning body (emitTaskSpawn gates this)")
        }
        let okSpelling = okType.llvmSpelling
        let resultType = IRType.result(ok: okType, error: errorType).llvmSpelling
        taskBodyNames.insert(name)
        var body = ""
        var callArgs: [String] = []
        var containerArgs: [(spelling: String, name: String)] = []
        for (index, param) in callee.params.enumerated() {
            let spelling = param.type.llvmSpelling
            let slot = builder.freshTemp()
            // 形参区自 **8** 起：帧头那 8 字节是续跑点。
            body += builder.fmtGEPByteOffset(name: slot, base: "%env", offset: "\(8 + index * 8)") + "\n"
            let word = builder.freshTemp()
            body += builder.fmtLoad(name: word, type: "i64", ptr: slot) + "\n"
            let (instruction, value) = narrowWord(word, to: spelling)
            body += instruction
            callArgs.append("\(spelling) \(value)")
            if isOwningContainer(param.type) {
                containerArgs.append((spelling, value))
            }
        }
        //  行不通  帧**不在这里释放**：帧跨让出存活，只在体**真跑完**时才该交还，而「真跑完」
        // 是下面那个分支才知道的事；何况份额已归运行时（由它分配、由它交还），
        // 这里是第二条释放路径的话就是 double free。
        let result = builder.freshTemp()
        body += " \(result) = call \(resultType) @\(mangled)(\(callArgs.joined(separator: ", ")))\n"
        let resumePoint = builder.freshTemp()
        body += builder.fmtLoad(name: resumePoint, type: "i64", ptr: "%env") + "\n"
        let yielded = builder.freshTemp()
        body += " \(yielded) = icmp ne i64 \(resumePoint), 0\n"
        body += builder.fmtCondBr(cond: yielded, thenLabelName: "yielded", elseLabelName: "finished") + "\n"
        body += "yielded:\n"
        body += " ret i32 2\n"
        body += "finished:\n"
        // 与派发侧的 retain 配对：容器形参的份额在体**真跑完**之后还回。
        for container in containerArgs {
            let raw = builder.freshTemp()
            body += " \(raw) = bitcast \(container.spelling) \(container.name) to ptr\n"
            body += " call void @pini_handle_release(ptr \(raw))\n"
        }
        // 三槽：槽 0 = tag · 槽 1 = ok 载荷 · 槽 2 = err 载荷；两格都按自己的类型写，槽宽各取 8 字节。
        let tagField = builder.freshTemp()
        body += " \(tagField) = extractvalue \(resultType) \(result), 0\n"
        let okField = builder.freshTemp()
        body += " \(okField) = extractvalue \(resultType) \(result), 1\n"
        let errField = builder.freshTemp()
        body += " \(errField) = extractvalue \(resultType) \(result), 2\n"
        let (okInstruction, okWord) = wordOf(okField, spelling: okSpelling)
        body += okInstruction
        body += builder.fmtStore(value: tagField, type: "i64", ptr: "%out") + "\n"
        let okSlot = builder.freshTemp()
        body += builder.fmtGEPByteOffset(name: okSlot, base: "%out", offset: "8") + "\n"
        body += builder.fmtStore(value: okWord, type: "i64", ptr: okSlot) + "\n"
        let errSlot = builder.freshTemp()
        body += builder.fmtGEPByteOffset(name: errSlot, base: "%out", offset: "16") + "\n"
        body += builder.fmtStore(value: errField, type: errorType.llvmSpelling, ptr: errSlot) + "\n"
        body += " ret i32 0\n"
        taskBodyDefs.append("define i32 @\(trapName)(ptr %code, ptr %env, ptr %out) {\n" + body + "}\n\n")
        // 壳：测试降载套工具帧，用例内陷阱登记失败后跳下一个；生产构建直接调体，陷阱终止进程。
        let status = builder.freshTemp()
        var shell: String = "define i32 @\(name)(ptr %code, ptr %env, ptr %out) {\n"
        if testMode {
            shell +=
                " \(status) = call i32 @pini_trap_run(ptr @\(trapName), ptr %code, ptr %env, ptr %out)\n"
            // 陷阱与正常的 err 结果同为 tag 1，靠线程本地标记区分；命中即记本用例失败。
            let caught = builder.freshTemp()
            shell += " \(caught) = call i32 @_pini_trap_caught()\n"
            let tripped = builder.freshTemp()
            shell += " \(tripped) = icmp eq i32 \(caught), 1\n"
            shell += " br i1 \(tripped), label %trap.note, label %trap.done\n"
            shell += "trap.note:\n"
            let errAt = builder.freshTemp()
            shell += " \(errAt) = getelementptr i8, ptr %out, i64 16\n"
            let box = builder.freshTemp()
            shell += " \(box) = load ptr, ptr \(errAt)\n"
            let text = builder.freshTemp()
            shell += " \(text) = call ptr @pini_error_message(ptr \(box))\n"
            shell += " store ptr \(text), ptr @\(Self.testMsgGlobal)\n"
            shell += " store ptr null, ptr @\(Self.testLocGlobal)\n"
            shell += " store i32 1, ptr @\(Self.testFailedGlobal)\n"
            shell += " call i32 @pini_nominal_release(ptr \(box))\n"
            shell += " br label %trap.done\n"
            shell += "trap.done:\n"
        } else {
            shell += " \(status) = call i32 @\(trapName)(ptr %code, ptr %env, ptr %out)\n"
        }
        shell += " ret i32 \(status)\n}\n\n"
        taskBodyDefs.append(shell)
    }

    /// `await` / `wait` 的落点（`pini_task_join`）。可恢复体顶层的 `await` 走让出路径，不经过本函数；
    /// 到达这里的只剩拿不到帧的体 —— 无声明返回类型的异步体与闭包体 —— 本段对它们响亮拒绝：
    /// 静默按阻塞处理就是把「让出」的承诺打折而不出声。`wait` 一类的承诺本就是阻塞，不受影响。
    private func emitJoin(future: IRExpr, type: IRType, form: JoinForm) -> IRValue {
        if form == .awaits {
            fatalError(
                "IREmitter: a resumable `await` must be lowered to a suspend node by the formation pass")
        }
        let handle = emitExpr(future)
        if handle.llvmType != "ptr" { return handle }
        guard case .result = type else {
            fatalError("IREmitter: join site type is not a Result (IRLowerer guarantees)")
        }
        usesTypedTaskRuntime = true
        let out = builder.freshTemp()
        bodyIR += " \(out) = alloca \(type.llvmSpelling), align 8\n"
        bodyIR += " call i32 @pini_task_join_typed(ptr \(handle.ssaName), ptr \(out))\n"
        let loaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: out) + "\n"
        return IRValue(llvmType: type.llvmSpelling, ssaName: loaded)
    }

    /// `joinWithin(future, ms)`：与 `pini_task_join` 共用三槽装配与 `Result` 收尾，
    /// 只多传一个时限；超时归约为取消由运行时保证。
    private func emitJoinWithin(
        handle: IRValue, timeout: IRValue, type: IRType, okType: IRType
    ) -> IRValue {
        usesTypedTaskRuntime = true
        guard case .result = type else {
            fatalError("IREmitter: joinWithin type is not a Result (IRLowerer guarantees)")
        }
        guard handle.llvmType == "ptr" else {
            fatalError("IREmitter: joinWithin operand is not a task handle (IRLowerer guarantees)")
        }
        let out = builder.freshTemp()
        bodyIR += " \(out) = alloca \(type.llvmSpelling), align 8\n"
        bodyIR += " call i32 @pini_task_join_within_typed(ptr \(handle.ssaName), i32 \(timeout.ssaName), ptr \(out))\n"
        let loaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: loaded, type: type.llvmSpelling, ptr: out) + "\n"
        return IRValue(llvmType: type.llvmSpelling, ssaName: loaded)
    }

    /// `joinAll`：字面量形态把成员句柄排进连续区，变量形态把数组盒交给运行时逐槽取。
    private func emitJoinAll(arguments: [IRExpr], returnType: IRType?) -> IRValue {
        guard let type = returnType, case .result(let okType, let errorType) = type, case .array(let elementType) = okType else {
            fatalError(
                "IREmitter: joinAll needs a Result<Array<...>> return type (IRLowerer guarantees)")
        }
        guard arguments.count == 1 else {
            fatalError("IREmitter: joinAll takes exactly one array (IRLowerer guarantees)")
        }
        usesTypedTaskRuntime = true
        let resultType = IRType.result(ok: okType, error: errorType)
        let okABI = arrayElementABI(elementType, allowAggregate: true)
        var elemRetain = "null"
        var elemRelease = "null"
        if okABI.tag == 8, elementType.holdsAShare {
            let hooks = ensureAggregateHooks(for: elementType)
            elemRetain = "@\(hooks.retain)"
            elemRelease = "@\(hooks.release)"
        }
        let spelling = resultType.llvmSpelling
        let bytes = Self.byteSize(of: resultType)
        let okOffset =
            "trunc (i64 ptrtoint (ptr getelementptr (\(spelling), ptr null, i32 0, i32 1) to i64) to i32)"
        let errOffset =
            "trunc (i64 ptrtoint (ptr getelementptr (\(spelling), ptr null, i32 0, i32 2) to i64) to i32)"
        let out = builder.freshTemp()
        bodyIR += " \(out) = alloca \(spelling), align 8\n"
        if case .arrayLiteral(let elements, _) = arguments[0], !elements.isEmpty {
            let handles = builder.freshTemp()
            bodyIR += " \(handles) = alloca [\(elements.count) x ptr], align 8\n"
            for (index, element) in elements.enumerated() {
                let value = emitExpr(element)
                guard value.llvmType == "ptr" else {
                    fatalError("IREmitter: joinAll member is not a task handle (IRLowerer guarantees)")
                }
                let slot = builder.freshTemp()
                bodyIR += " \(slot) = getelementptr inbounds [\(elements.count) x ptr], ptr \(handles), i64 0, i64 \(index)\n"
                bodyIR += " store ptr \(value.ssaName), ptr \(slot)\n"
            }
            bodyIR +=
                " call i32 @pini_task_join_all_typed(ptr \(handles), i32 \(elements.count), ptr \(out), "
                + "i32 \(bytes), i32 \(okOffset), i32 \(errOffset), i32 \(okABI.tag), ptr \(elemRetain), ptr \(elemRelease))\n"
        } else {
            let box = emitExpr(arguments[0])
            bodyIR +=
                " call i32 @pini_task_join_all_box_typed(ptr \(box.ssaName), ptr \(out), "
                + "i32 \(bytes), i32 \(okOffset), i32 \(errOffset), i32 \(okABI.tag), ptr \(elemRetain), ptr \(elemRelease))\n"
        }
        let loaded = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: loaded, type: spelling, ptr: out) + "\n"
        return IRValue(llvmType: spelling, ssaName: loaded)
    }

    private func isOwningContainer(_ type: IRType) -> Bool {
        switch type.shareClass {
        case .retained(.array), .retained(.slice), .retained(.dict), .retained(.set): return true
        case .valueBox, .inert, .aggregate, .retained: return false
        }
    }

    /// 派发点的实参处置。借用的留一份自己的份额（`detach` 之后调用方的帧可能已不在）；临时值
    /// 把手上那一份直接交过去，不再 retain，也不在调用方归还 —— 两次动作会多出一份谁都不还的账。
    private func handTaskArgument(_ value: IRValue, type: IRType, effect: IRShareEffect) {
        guard isOwningContainer(type) else { return }
        usesTaskArgRelease = true
        switch effect {
        case .fresh:
            claimHeldBox(value)
        case .borrowed, .inert:
            let raw = value.ssaName
            bodyIR += " call void @pini_handle_retain(ptr \(raw))\n"
        }
    }

    /// ok 载荷能否住进**一个字**（三槽 ABI 的宽度）。聚合值（元组 / optional / 嵌套 Result）
    /// 需要多于一个字，本后端没有搬运通道。
    private func isSingleWordPayload(_ type: IRType) -> Bool {
        switch type {
        case .tuple, .optional, .result: return false
        default: return true
        }
    }

    /// 把 env 槽里的一个字**收窄**回形参的 IR 拼写 —— `widenToWord` 的逆。
    /// 返回的指令文本为空表示该拼写本身就是字宽（`i64`），直接沿用那个名字。
    private func narrowWord(_ word: String, to spelling: String) -> (instruction: String, name: String) {
        let name = builder.freshTemp()
        switch spelling {
        case "i64":
            return ("", word)
        case "i32":
            return (" \(name) = trunc i64 \(word) to i32\n", name)
        case "i8":
            return (" \(name) = trunc i64 \(word) to i8\n", name)
        case "i1":
            return (" \(name) = trunc i64 \(word) to i1\n", name)
        case "double":
            return (" \(name) = bitcast i64 \(word) to double\n", name)
        default:
            // 指针一族（标签 `i8*` / `%pini_array*` / 具名聚合指针）按不透明指针还原。
            return (" \(name) = inttoptr i64 \(word) to \(spelling)\n", name)
        }
    }

    /// 把一个具名值加宽成一个字，返回指令文本。与 `widenToWord` 的分工：那个往调用方的 `bodyIR` 里写，
    /// 这个只返回文本 —— 任务体 wrapper 要写进自己的缓冲，不能碰调用方的 `bodyIR`。
    private func wordOf(_ name: String, spelling: String) -> (instruction: String, name: String) {
        let temp = builder.freshTemp()
        switch spelling {
        case "i64":
            return ("", name)
        case "i32":
            return (" \(temp) = sext i32 \(name) to i64\n", temp)
        case "i8":
            return (" \(temp) = sext i8 \(name) to i64\n", temp)
        case "i1":
            return (" \(temp) = zext i1 \(name) to i64\n", temp)
        case "double":
            return (" \(temp) = bitcast double \(name) to i64\n", temp)
        default:
            return (" \(temp) = ptrtoint \(spelling) \(name) to i64\n", temp)
        }
    }

    /// 换上一套干净的每函数状态，把闭包体发进私有缓冲，并记下缓冲的 `define`
    /// 供模块末尾拼装。捕获以槽指针入场（引用捕获：读写都经外层变量那个槽）。
    private func emitClosureDefine(
        id: Int,
        mangled: String,
        paramNames: [String],
        paramTypes: [IRType],
        returnType: IRType?,
        captures: [IRCapture],
        body: IRBlock
    ) {
        let savedScopes = scopes
        let savedSlotCounters = slotCounters
        let savedTerminated = terminated
        let savedControlStack = controlStack
        let savedBreakMergeLabels = breakMergeLabels
        let savedCleanupScopeBase = cleanupScopeBase
        let savedReturnType = currentReturnType
        let savedIsMain = currentIsMain
        let savedBodyIR = bodyIR
        let savedSlotAllocas = slotAllocas
        let savedBuilder = builder
        let savedCaptureSlots = captureSlots
        let savedCapturedNames = capturedNamesInFunction
        // 闭包是自己的释放作用域：它的体块是一摞新栈的第 0 帧，与函数体完全相同。
        // 否则它会继承外层帧，体内一次 `return`（释放到第 0 帧）就会连带丢掉
        // 外层函数顶层作用域里的句柄 —— 过度释放。
        let savedPendingCleanup = pendingCleanup
        // 闭包体是**自己的函数**，而它不是任务 ⇒ 没有帧可依。 行不通  不继承外层体的帧式：
        // 外层的帧槽是外层的，闭包体内的局部槽若发成「帧槽」，取的会是**外层那一块**（或者根本没有）。
        // 深度的重置同理 —— 闭包的函数体那一层也应该是 1。
        let savedFrameMode = frameMode
        let savedBlockDepth = blockDepth

        scopes = [[:]]
        slotCounters = [:]
        frameMode = .none
        blockDepth = 0
        terminated = false
        controlStack = []
        breakMergeLabels = []
        // 闭包体是它自己的函数：清理栈换成空的，`return` 只洗到 0，不碰外层函数的清理。
        cleanupScopeBase = 0
        currentReturnType = returnType
        currentIsMain = false
        builder = IRBuilder()
        bodyIR = ""
        slotAllocas = ""
        captureSlots = [:]
        pendingCleanup = []
        // 闭包体重建 `IRBuilder` ⇒ SSA 名从 `%t1` 重新编号，账本必须换新的，否则同名条目指向外层的值。
        heldBoxesStack.append(heldBoxes)
        heldBoxes = [:]
        heldAggregatesStack.append(heldAggregates)
        heldAggregates = [:]
        // 片 D：闭包体是**自己的**函数上下文 —— 它自己的嵌套闭包捕获的名字要在进体前算好
        // （同 `emitFunction` 的理由：声明点在捕获点之前）。
        capturedNamesInFunction = capturedNames(in: body)

        let envTypeName = "%__closure_env_\(id)"
        for (index, capture) in captures.enumerated() {
            // 环境字段存的是外层变量槽的指针；读进一个本地寄存器，
            // 登记为捕获名的槽，故体内每次访问都读写外层存储。
            let gepTemp = builder.freshTemp()
            bodyIR += builder.fmtGEP(name: gepTemp, aggregate: envTypeName, base: "%env", indices: [0, index]) + "\n"
            let slotTemp = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: slotTemp, type: "ptr", ptr: gepTemp) + "\n"
            scopes[scopes.count - 1][capture.name] = slotTemp
            captureSlots[capture.name] = slotTemp
        }
        for (index, paramType) in paramTypes.enumerated() {
            let spelling = paramType.llvmSpelling
            let slot = "%arg\(index)_slot"
            entryAlloca(name: slot, type: spelling)
            bodyIR += builder.fmtStore(value: "%arg\(index)", type: spelling, ptr: slot) + "\n"
            // 体内语句按源码名引用形参；声明顺序与 `paramTypes` 一一对应
            // （IRLowerer 的契约）。
            let name = index < paramNames.count ? paramNames[index] : "param\(index)"
            scopes[scopes.count - 1][name] = slot
        }

        emitBlock(body)

        if !terminated {
            bodyIR += builder.fmtBr(labelName: "exit_block") + "\n"
            bodyIR += "exit_block:\n"
            // 根帧的清理已在块尾执行完（`return` 也在自己的 ret 前发过一份副本）。
            if let returnType = returnType {
                bodyIR += " ret \(returnType.llvmSpelling) undef\n"
            } else {
                bodyIR += " ret void\n"
            }
        }

        var paramsIR = ["ptr %env"]
        for (index, paramType) in paramTypes.enumerated() {
            paramsIR.append("\(paramType.llvmSpelling) %arg\(index)")
        }
        let returnSpelling = returnType?.llvmSpelling ?? "void"
        closureDefs.append("define \(returnSpelling) \(mangled)(\(paramsIR.joined(separator: ", "))) {\n")
        closureDefs.append(slotAllocas + bodyIR)
        closureDefs.append("}\n\n")

        scopes = savedScopes
        slotCounters = savedSlotCounters
        terminated = savedTerminated
        controlStack = savedControlStack
        breakMergeLabels = savedBreakMergeLabels
        cleanupScopeBase = savedCleanupScopeBase
        currentReturnType = savedReturnType
        currentIsMain = savedIsMain
        bodyIR = savedBodyIR
        slotAllocas = savedSlotAllocas
        builder = savedBuilder
        captureSlots = savedCaptureSlots
        pendingCleanup = savedPendingCleanup
        heldBoxes = heldBoxesStack.popLast() ?? [:]
        heldAggregates = heldAggregatesStack.popLast() ?? [:]
        capturedNamesInFunction = savedCapturedNames
        frameMode = savedFrameMode
        blockDepth = savedBlockDepth
    }

    // MARK: - 字符串深化

    /// `s.upper()` / `s.lower()` —— 契约 §2.9 第 36 条：Unicode 感知，接收者不变。
    /// 逐字节 `toupper`/`tolower` 只在 ASCII 上对（`"café".upper()` 得 `CAFé`），且那个 memcpy 落在
    /// 调用点的变长 alloca 上，与 substring 同一个栈炸弹形状 ⇒ 语义与分配一起交给运行时段。
    private func emitStringCase(isUpper: Bool, source: String) -> IRValue {
        usesStringShims = true
        let symbol = isUpper ? "pini_string_upper" : "pini_string_lower"
        let converted = builder.freshTemp()
        bodyIR += " \(converted) = call ptr @\(symbol)(ptr \(source))\n"
        return IRValue(llvmType: "i8*", ssaName: converted)
    }

    /// `s.split(delim)` —— 真正的 `Array<String>`，委派给运行时段，镜像
    /// `IRExecutor` 的 `.split` 分支：空分隔符按字素逐字切；否则按子串匹配分隔符、
    /// 省略空子序列。`strtok` 两条规则都表达不了。
    private func emitStringSplit(source: String, delim: String, type: IRType) -> IRValue {
        let raw = builder.freshTemp()
        bodyIR += " \(raw) = call ptr @pini_string_split(ptr \(source), ptr \(delim))\n"
        let handle = raw
        return IRValue(llvmType: "%pini_array*", ssaName: handle)
    }

    /// `arr.join(sep)`：字符串数组的元素用 sep 逐个追加进一条运行时串（元素是裸 C 指针）。
    /// 追加走 `pini_str_append_cstr` 的容量倍增，结果长度不再有 4096 字节上限，总代价 O(总长)。
    private func emitArrayJoin(array: IRValue, sep: String, elementType: IRType) -> IRValue {
        let bufSlot = builder.freshTemp()
        entryAlloca(name: bufSlot, type: "i8*")
        bodyIR += builder.fmtStore(value: "null", type: "i8*", ptr: bufSlot) + "\n"
        let raw = array.ssaName
        let count = builder.freshTemp()
        bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
        let idxSlot = builder.freshTemp()
        entryAlloca(name: idxSlot, type: "i32")
        bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: idxSlot) + "\n"
        let id = builder.freshLabel()
        let header = "join.hdr.\(id)"
        let firstLabel = "join.first.\(id)"
        let sepLabel = "join.sep.\(id)"
        let elemLabel = "join.elem.\(id)"
        let incLabel = "join.inc.\(id)"
        let endLabel = "join.end.\(id)"
        bodyIR += builder.fmtBr(labelName: header) + "\n"
        bodyIR += "\(header):\n"
        let idx = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: idx, type: "i32", ptr: idxSlot) + "\n"
        let inBounds = builder.freshTemp()
        bodyIR += " \(inBounds) = icmp slt i32 \(idx), \(count)\n"
        bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: firstLabel, elseLabelName: endLabel) + "\n"
        bodyIR += "\(firstLabel):\n"
        let isFirst = builder.freshTemp()
        bodyIR += " \(isFirst) = icmp eq i32 \(idx), 0\n"
        bodyIR += builder.fmtCondBr(cond: isFirst, thenLabelName: elemLabel, elseLabelName: sepLabel) + "\n"
        bodyIR += "\(sepLabel):\n"
        appendToBuffer(sep, bufferSlot: bufSlot)
        bodyIR += builder.fmtBr(labelName: elemLabel) + "\n"
        bodyIR += "\(elemLabel):\n"
        let box = builder.freshTemp()
        bodyIR += " \(box) = call ptr @pini_array_get(ptr \(raw), i32 \(idx))\n"
        let element = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: element, type: elementType.llvmSpelling, ptr: box) + "\n"
        // 元素先按自身类型渲染成 C 串：整型走 `snprintf`、F64 走运行时、布尔取常量。
        // 直接按指针标签读只对 String 元素成立，其余形态把整数当指针传下去 —— 那是崩溃而非错值。
        let piece = stringifyValue(
            value: IRValue(llvmType: elementType.llvmTag, ssaName: element),
            type: elementType)
        appendToBuffer(piece.ssaName, bufferSlot: bufSlot)
        releaseHeldString(piece)
        bodyIR += builder.fmtBr(labelName: incLabel) + "\n"
        bodyIR += "\(incLabel):\n"
        let idxNext = builder.freshTemp()
        bodyIR += " \(idxNext) = add i32 \(idx), 1\n"
        bodyIR += builder.fmtStore(value: idxNext, type: "i32", ptr: idxSlot) + "\n"
        bodyIR += builder.fmtBr(labelName: header) + "\n"
        bodyIR += "\(endLabel):\n"
        // 结果已在堆上（运行时串），不再需要「交出前复制到堆」那一步。
        // 空数组一个字节都没追加，槽里仍是 null；此处换成空串 —— 调用方按串消费它。
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: "i8*", ptr: bufSlot) + "\n"
        let empty = emitStringConstant("")
        let isEmpty = builder.freshTemp()
        bodyIR += " \(isEmpty) = icmp eq ptr \(result), null\n"
        let picked = builder.freshTemp()
        bodyIR += " \(picked) = select i1 \(isEmpty), ptr \(empty.ssaName), ptr \(result)\n"
        return IRValue(llvmType: "i8*", ssaName: picked)
    }

    /// 把一条 C 串追加进 `bufferSlot` 指向的运行时串（槽里 `null` 表示还没开始），并写回槽。
    /// 追加可能搬家，故每次都读回槽里的最新指针 —— 这就是「就地增长」在发射层的全部形状。
    private func appendToBuffer(_ value: String, bufferSlot: String) {
        usesStringBuilders = true
        let current = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: current, type: "i8*", ptr: bufferSlot) + "\n"
        let next = builder.freshTemp()
        bodyIR += " \(next) = call ptr @pini_str_append_cstr(ptr \(current), ptr \(value), i32 1)\n"
        bodyIR += builder.fmtStore(value: next, type: "i8*", ptr: bufferSlot) + "\n"
    }

    /// 把栈上拼出来的串交出去之前复制到堆（返回堆指针）：还剩的调用点只有「必须先在本帧栈上成形」的那几处。
    /// 复制走 `pini_str_dup`（带计数头）。入账不在本函数：求值出口按效果表统一记。
    private func heapCopyOfStackString(_ buf: String) -> IRValue {
        let dup = builder.freshTemp()
        bodyIR += " \(dup) = call ptr @pini_str_dup(ptr \(buf))\n"
        return IRValue(llvmType: "i8*", ssaName: dup)
    }

    /// 字符串插值：各片段转成 C 串后追加进运行时串。
    /// 渲染走 `stringifyValue`（与打印同一条显示流水线）。
    private func emitInterpString(parts: [IRExpr]) -> IRValue {
        guard !parts.isEmpty else { return emitStringConstant("") }
        let bufSlot = builder.freshTemp()
        entryAlloca(name: bufSlot, type: "i8*")
        bodyIR += builder.fmtStore(value: "null", type: "i8*", ptr: bufSlot) + "\n"
        for part in parts {
            let piece = emitStringPiece(part)
            appendToBuffer(piece.ssaName, bufferSlot: bufSlot)
            // 标量片段是本帧栈缓冲（不在账上 ⇒ 无操作）；容器片段是刚造的堆串，用完即还。
            releaseHeldString(piece)
        }
        let result = builder.freshTemp()
        bodyIR += builder.fmtLoad(name: result, type: "i8*", ptr: bufSlot) + "\n"
        return IRValue(llvmType: "i8*", ssaName: result)
    }

    /// `Char` 落成带头串（计数 1）：消费点按串的规矩归还，故这里入账。
    ///  注意  不能给栈缓冲 —— `pini_str_concat` 与 `pini_str_release` 都读载荷前的头。
    private func charToCString(_ value: IRValue) -> IRValue {
        usesCharacterShims = true
        let rendered = builder.freshTemp()
        bodyIR +=
            " \(rendered) = call ptr @pini_char_to_heap_string(i64 \(value.ssaName))\n"
        holdString(rendered)
        return IRValue(llvmType: "i8*", ssaName: rendered)
    }

    /// 单个插值片段，产出 C 串指针。标量的缓冲是栈上 `alloca`；
    /// 容器片段经 `stringifyValue` 递归。
    private func emitStringPiece(_ part: IRExpr) -> IRValue {
        let type = irType(of: part)
        switch type {
        case .string:
            return emitExpr(part)
        case .char:
            let value = emitExpr(part)
            let rendered = charToCString(value)
            releaseOperand(part, value)
            return rendered
        default:
            let value = emitExpr(part)
            return stringifyValue(value: value, type: type)
        }
    }

    /// 把值显示进字符串：`emitValuePrint` 的建串镜像，覆盖语料会插值的
    /// 标量与容器（i32/F64/bool/string/array）；Optional、枚举与元组
    /// 走与各自打印路径相同的缓冲拼接形状。
    private func stringifyValue(value: IRValue, type: IRType) -> IRValue {
        switch type {
        case .i32:
            let buf = builder.freshTemp()
            entryAlloca(name: buf, type: "[32 x i8]")
            bodyIR += " call i32 (ptr, i64, ptr, ...) @snprintf(ptr \(buf), i64 31, ptr @fmt_int, i32 \(value.ssaName))\n"
            return IRValue(llvmType: "i8*", ssaName: buf)
        case .f64:
            let rendered = builder.freshTemp()
            bodyIR += " \(rendered) = call ptr @pini_double_to_string(double \(value.ssaName))\n"
            // 堆串：入账后由调用方（插值 / 数组渲染）用完归还。
            holdString(rendered)
            return IRValue(llvmType: "i8*", ssaName: rendered)
        case .boolean:
            let sel = builder.freshTemp()
            bodyIR += " \(sel) = select i1 \(value.ssaName), ptr @fmt_bool_true, ptr @fmt_bool_false\n"
            return IRValue(llvmType: "i8*", ssaName: sel)
        case .string:
            return value
        case .char:
            return charToCString(value)
        case .array(let elementType), .slice(let elementType):
            let bufSlot = builder.freshTemp()
            entryAlloca(name: bufSlot, type: "i8*")
            bodyIR += builder.fmtStore(value: "null", type: "i8*", ptr: bufSlot) + "\n"
            let open = emitStringConstant("[")
            appendToBuffer(open.ssaName, bufferSlot: bufSlot)
            let raw = value.ssaName
            let count = builder.freshTemp()
            bodyIR += " \(count) = call i32 @pini_array_len(ptr \(raw))\n"
            let idxSlot = builder.freshTemp()
            entryAlloca(name: idxSlot, type: "i32")
            bodyIR += builder.fmtStore(value: "0", type: "i32", ptr: idxSlot) + "\n"
            let id = builder.freshLabel()
            let header = "sarr.hdr.\(id)"
            let firstLabel = "sarr.first.\(id)"
            let sepLabel = "sarr.sep.\(id)"
            let elemLabel = "sarr.elem.\(id)"
            let incLabel = "sarr.inc.\(id)"
            let endLabel = "sarr.end.\(id)"
            bodyIR += builder.fmtBr(labelName: header) + "\n"
            bodyIR += "\(header):\n"
            let idx = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: idx, type: "i32", ptr: idxSlot) + "\n"
            let inBounds = builder.freshTemp()
            bodyIR += " \(inBounds) = icmp slt i32 \(idx), \(count)\n"
            bodyIR += builder.fmtCondBr(cond: inBounds, thenLabelName: firstLabel, elseLabelName: endLabel) + "\n"
            bodyIR += "\(firstLabel):\n"
            let isFirst = builder.freshTemp()
            bodyIR += " \(isFirst) = icmp eq i32 \(idx), 0\n"
            bodyIR += builder.fmtCondBr(cond: isFirst, thenLabelName: elemLabel, elseLabelName: sepLabel) + "\n"
            bodyIR += "\(sepLabel):\n"
            let separator = emitStringConstant(", ")
            appendToBuffer(separator.ssaName, bufferSlot: bufSlot)
            bodyIR += builder.fmtBr(labelName: elemLabel) + "\n"
            bodyIR += "\(elemLabel):\n"
            let box = builder.freshTemp()
            bodyIR += " \(box) = call ptr @pini_array_get(ptr \(raw), i32 \(idx))\n"
            let element = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: element, type: elementType.llvmSpelling, ptr: box) + "\n"
            let piece = stringifyValue(
                value: IRValue(llvmType: elementType.llvmTag, ssaName: element),
                type: elementType
            )
            appendToBuffer(piece.ssaName, bufferSlot: bufSlot)
            releaseHeldString(piece)
            bodyIR += builder.fmtBr(labelName: incLabel) + "\n"
            bodyIR += "\(incLabel):\n"
            let idxNext = builder.freshTemp()
            bodyIR += " \(idxNext) = add i32 \(idx), 1\n"
            bodyIR += builder.fmtStore(value: idxNext, type: "i32", ptr: idxSlot) + "\n"
            bodyIR += builder.fmtBr(labelName: header) + "\n"
            bodyIR += "\(endLabel):\n"
            let close = emitStringConstant("]")
            appendToBuffer(close.ssaName, bufferSlot: bufSlot)
            let rendered = builder.freshTemp()
            bodyIR += builder.fmtLoad(name: rendered, type: "i8*", ptr: bufSlot) + "\n"
            holdString(rendered)
            return IRValue(llvmType: "i8*", ssaName: rendered)
        default:
            refuse(
                node: "interpString", family: .strings,
                reason: "\(type.llvmSpelling) 不在字符串化网格里（标量 / String / Char / 数组 / Optional 之外没有渲染通道）")
            return emitStringConstant("")
        }
    }
}

extension IRType {
    /// 无符号整数面：`U8` 与 `U64` 在 LLVM 上与同宽有符号类型同拼写，符号性只在运算与扩展上体现。
    var isUnsignedIRType: Bool {
        if case .u8 = self { return true }
        if case .u64 = self { return true }
        return false
    }

    /// 整数位宽；非整数类型答 0 —— 浮点不参与位宽比较，走另一条分支。
    var integerBitWidth: Int {
        switch self {
        case .i8, .u8: return 8
        case .i32: return 32
        case .i64, .u64: return 64
        default: return 0
        }
    }
}
