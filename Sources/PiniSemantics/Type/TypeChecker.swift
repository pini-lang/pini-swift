import Foundation
import PiniSyntax

/// 类型检查器
/// 负责静态类型检查，验证表达式和语句的类型正确性
/// 当前三步走计划中使用动态解释器，类型检查为静态校验补充
public final class TypeChecker {
    private let inference: TypeInference
    private let typeEnv: TypeEnvironment

    /// 暴露给 codegen 复用。
    /// LLVM 后端在 `check(module:)` 之后取 `typeInference.infer(expression:)` 即可拿到已推导的
    /// 局部变量类型（如 `match a:` 中 `a: Optional<I32>`），无需回写 AST。
    public var typeInference: TypeInference { inference }

    /// 收集模式（多错同报）运行时态：非收集态下 `report` 直接抛出（throw-first，单错测试依赖）；
    /// 收集态下 `report` 把错误累积进 `diagnostics` 并静默——函数体内逐语句恢复（panic-mode），
    /// 跨语句 / 跨方法 / 跨顶级声明均不中断。
    private var diagnostics: [TypeError] = []
    private var collecting = false

    /// 检查期警告（当前仅同型 `as`）：每次公开检查入口从空表起累积，调用方按需取走。
    public private(set) var warnings: [SemanticWarning] = []

    public init() {
        self.typeEnv = TypeEnvironment()
        self.inference = TypeInference(environment: typeEnv)
        registerBuiltinTypes()
    }

    /// 已登记成员方法的内建类型（见 `registerBuiltinTypes`）。在这两类值上调用未登记的成员
    /// 必须报 unknownMember，不能静默放行。
    private static let builtinTypesWithMembers: Set<String> = ["String", "Array", "Slice", "Dictionary", "Set", "Chan", "Condvar"]

    /// 引用类型（object）的名字：其 `let` 仅约束引用本身、对象内容仍可变，故成员赋值不可变性
    /// 拦截须豁免这些类型名，值类型（struct）才须拦截。类型层把 struct/object 都注册为 `defineStruct`，
    /// 无法凭类型名区分，故显式维护此集合（registerTopLevelDeclSignature 按 objectDecl 名填充）。
    private var referenceTypeNames: Set<String> = []

    /// 结构类型的名字（含泛型结构模板）。类型层把 struct/object/给定块都注册为 `defineStruct`，
    /// 无法凭类型名区分，故显式维护；实现块的块形互斥判定要靠它。
    private var structTypeNames: Set<String> = []

    /// 给定块的名字。同上，供实现块形与目标类别比对。
    private var givenTypeNames: Set<String> = []

    /// `=>` 并发进程的函数名 → 形参名列表。只登记 async 函数：隔离规则只约束跨任务边界，
    /// 同步调用完全不受影响。形参名单独存是因为 `TypeEnvironment.FunctionSignature` 只保留类型，
    /// 而一条好的隔离报错必须指名道姓说出是哪个形参。
    private var asyncFunctionParamNames: [String: [String]] = [:]

    /// `Type.method` → 形参名列表，覆盖标了 `=>` 的方法（与自由函数同等对待）。
    private var asyncMethodParamNames: [String: [String]] = [:]

    /// 写自身方法分析：值类型只读接收者不可调用这些方法；跨模块导入时合并。
    private var writeSelfAnalysis = WriteSelfAnalysis()

    /// 类型名 → 字段表（登记阶段填充），供实现块方法体检查注入 self 字段作用域。
    private var typeFieldsByName: [String: [(name: String, type: TypeAnnotation)]] = [:]
    /// 已声明析构的类型名：每个类型至多一个 `deinit`，跨实现块累计。
    private var lifecycleOwners: Set<String> = []

    /// 实现块方法键（`类型.方法`）是否由通用实现块 `[[类型]]` 声明：
    /// 特征遵循只认通用实现块里的最终定义，`((值))` / `{{引用}}` 的同名方法不算遵循。
    private var implMethodIsUniversal: [String: Bool] = [:]

    /// 当前正在检查的泛型函数体的形参约束（形参名 → 约束注解）；体内成员查表与 len 约束都读它。
    private var activeGenericConstraints: [String: TypeAnnotation] = [:]

    /// 多文件包分析时的包级符号索引与当前正在分析的文件名。
    /// 单文件模式（`check(module:)`）下恒为 `nil`，故单文件路径不受影响。
    private var packageContext: (index: PackageSymbolIndex, currentFileName: String)? = nil

    /// 不安全上下文深度：`::unsafe` 函数体或 `unsafe (...)` 消耗点内大于 0。
    /// `&` 取地址与指针解引用只在深度大于 0 时放行。
    private var unsafeContextDepth: Int = 0
    /// 当前检查的函数体是否异步：`await` / `wait` 的上下文判据按它分，闭包体不继承外层。
    private var currentBodyIsAsync = false
    /// 当前语句所在块的体深度：函数体那一层是一，控制流子块逐层加一。
    private var currentBodyDepth = 0
    /// 当前语句根位置上被允许的 `await` 位置：只有体那一层的四类语句根给值。
    // foreign 函数名集合，调用位据此判定是否要过不安全门禁。
    // foreignDecl 进通用函数表时没有 foreign 标记，故在这里并行登记。
    private var foreignSymbolNames: Set<String> = []
    /// 声明了 `::readonly` 的外部数据符号：写侧禁令的判据来源。
    private var readonlyForeignData: Set<String> = []
    /// 声明了 `::macro` 的外部符号：构建期常量，没有存储，故取址一律拒。
    private var macroForeignNames: Set<String> = []
    /// 宏常量的求值失败表：名字到理由。空表即「要么不是宏，要么都求值成功」。
    /// 它只在读到该名字时转成诊断，未使用不报。
    private var foreignConstantFailures: [String: ForeignConstantFailure] = [:]
    /// 宏常量的声明位置：诊断文案里回指用，读者不必自己找。
    private var macroDeclarationLocations: [String: SourceLocation] = [:]
    /// 能交给 C 当回调的顶层自由函数：签名与取用位随声明记下，调用点逐位比对。
    /// 方法、闭包、泛型、`main` 与 `::test` 都不在表里 —— 它们的地址要么不是 C ABI，要么不该外泄。
    private var callbackFunctions: [String: (params: [TypeAnnotation], returns: [TypeAnnotation], usingIndices: Set<Int>)] = [:]

    /// C 面的声明上下文：条目只能引用本模块已声明的自由函数与给定块。
    /// 三张表在整模块预扫描时填一次，故 export 块写在被引用声明之前也能判定。
    private var exportCFunctions: [String: FuncDecl] = [:]
    private var exportCGivenBlocks: [String: GivenDecl] = [:]
    private var exportCForeignNames: Set<String> = []
    /// 被 `::c` 条目引用的本模块自由函数名。`StringHandle` 的合法面就靠它认：只有这些函数的
    /// 签名会原样写成 C 原型，句柄在那里有确切的形状。
    private var cExportPiniNames: Set<String> = []
    private var cSurfaceCount = 0
    private var cSurfaceFile: String?
    /// 实现内置 `错误` 特征的类型名。错误集与码表的取值范围由它给出。
    private var errorTypes: Set<String> = []

    private func registerBuiltinTypes() {
        let loc = SourceLocation(line: 0, column: 0, fileName: "<builtin>")
        // 内建自由函数的静态签名从单点登记表（BuiltinRegistry）派生：不登记则调用点查不到签名而跳过校验。
        // 带泛型、指针或通配位的特例由专属路径登记，表中 typeSignature 为 nil。
        // `defineFunction` 按名覆盖、不支持重载，故 abs 只登记 I32 形态（整数字面量推断为 I32）。
        for decl in BuiltinRegistry.decls {
            guard let sig = decl.typeSignature else { continue }
            typeEnv.defineFunction(
                name: decl.name,
                params: sig.params,
                returns: sig.returns,
                isVariadic: sig.isVariadic
            )
        }
        let string = TypeAnnotation.simple(name: "String", location: loc)

        // 指针原语内建，与 Interpreter.registerPointerBuiltins 对齐。
        // load/store 的参数用 Any 通配，接受任意 `*T`：元素类型由运行时指针值自描述，静态层不约束。
        let anyType = TypeAnnotation.simple(name: "Any", location: loc)
        let anyPtr = TypeAnnotation.pointer(element: TypeAnnotation.simple(name: "U8", location: loc), location: loc)
        // `load` 的返回类型按实参的 `*T` 元素在 `TypeInference` 里给出；静态签名只登记参数，
        // 登记成具体类型会与指针元素脱钩（`*U8` 与 `*I64` 共用一个签名）。
        typeEnv.defineFunction(name: "load", params: [anyType], returns: [])
        typeEnv.defineFunction(name: "store", params: [anyType, anyType], returns: [])
        typeEnv.defineFunction(name: "addressof", params: [anyType], returns: [anyPtr])

        // 内建**值**：类型层按**变量**登记它的类型（不是函数签名）。
        //  注意  形态与上面三个同属指针面，但处置不同：值没有形参与调用点，按名读到它即得。
        // 漏了这一步，那个名字在类型层没有类型 —— 静态侧算不出它参与的表达式的类型。
        for decl in BuiltinRegistry.decls {
            guard let valueType = decl.valueType else { continue }
            typeEnv.defineVariable(name: decl.name, type: valueType, isMutable: false)
        }

        registerConcurrencyBuiltins(loc: loc, string: string)

        // 内建特征 `Collection<T>` 骨架：必选 len / toArray；默认 isEmpty 由标准库特征实现块并入。
        // 四类内置集合的遵循在类型环境标记，方法派发由各层按遵循表分派。
        let elementType = TypeAnnotation.simple(name: "T", location: loc)
        let selfParam = Parameter(name: "self")
        func collectionMethod(_ name: String, returns: [TypeAnnotation]) -> FuncDecl {
            return FuncDecl(
                name: name,
                modifiers: [],
                genericParams: [],
                params: [selfParam],
                returnTypes: returns,
                body: nil,
                location: loc
            )
        }
        let collectionTrait = TraitDecl(
            name: "Collection",
            genericParams: [GenericParam(name: "T")],
            signatures: [
                collectionMethod("len", returns: [.simple(name: "I32", location: loc)]),
                collectionMethod(
                    "toArray",
                    returns: [.generic(name: "Array", params: [elementType], location: loc)]),
            ],
            location: loc
        )
        typeEnv.defineTrait(name: "Collection", trait: collectionTrait)
        for (typeName, traitNames) in BuiltinRegistry.conformances {
            typeEnv.markConformance(typeName: typeName, traits: traitNames)
        }

        // 内建成员方法签名从 BuiltinRegistry.memberMethods 派生，与运行时 evaluateMember 的表驱动派发共用一张表。
        // 效果是未知成员由类型层报 unknownMember，早于运行时的 undefinedVariable。
        // 集合字面量按元素推断；空数组取 I32，空字典 / 集合无期望类型时仍是未知，成员校验只对可解析者生效。
        for m in BuiltinRegistry.memberMethods {
            typeEnv.defineMethod(typeName: m.typeName, methodName: m.name, params: m.params, returns: m.returns)
        }
    }

    /// 并发内建类型：`Future<T, E>` 是 `=>` 函数的返回类型（运行中的并发进程句柄）；
    /// `Result<T, E>` 是错误即数据的和类型，`await` / `wait` 的结果，用例 `ok(v)` / `err(e)`；
    /// `Error` 是内建特征，`ErrorValue` 实现它；`MessageError` / `CancelError` 是构造入口。
    private func registerConcurrencyBuiltins(loc: SourceLocation, string: TypeAnnotation) {
        let t = TypeAnnotation.simple(name: "T", location: loc)
        let e = TypeAnnotation.simple(name: "E", location: loc)

        // Future<T, E>：无字段的不透明句柄，登记为泛型结构以便注解与实参个数校验生效。
        // 成员 `cancel()` 递归取消该任务及其所有子孙任务，返回 ()。
        typeEnv.defineGenericStruct(
            name: "Future",
            genericParams: ["T", "E"],
            fields: [],
            methods: [(name: "cancel", params: [], returns: [], paramCalls: [])]
        )

        // Result<T, E>：内建泛型枚举，用例为 ok(v) / err(e)。
        typeEnv.defineGenericEnum(
            name: "Result",
            genericParams: ["T", "E"],
            cases: [
                "ok": [t],
                "err": [e],
            ]
        )

        // 错误特征：要求 message()，准入两检（声明行 + 方法集）；实现由标准库的 ErrorValue 提供。
        let messageSignature = FuncDecl(
            name: "message",
            modifiers: [],
            genericParams: [],
            params: [],
            returnTypes: [string],
            body: nil,
            location: loc
        )
        typeEnv.defineTrait(
            name: Self.errorTraitName,
            trait: TraitDecl(
                name: Self.errorTraitName, genericParams: [], signatures: [messageSignature], location: loc))
        // 稳定码：标记式特征，没有成员。实现它表示该 enum 的用例码按「块名-类型名-用例名」散列，
        // 不随声明顺序漂移；非 enum 载体没有用例名，固定码仍走实现块的 `码()`。
        typeEnv.defineTrait(
            name: Self.stableCodeTraitName,
            trait: TraitDecl(
                name: Self.stableCodeTraitName, genericParams: [], signatures: [], location: loc))
        // Raw：标记特征，无成员；遵循仍须显式 [[类型::impl Raw]]，结构校验在 verifyTraitConformance。
        typeEnv.defineTrait(
            name: Self.rawTraitName,
            trait: TraitDecl(
                name: Self.rawTraitName, genericParams: [], signatures: [], location: loc))

        // joinAll：[Future<T, E>] → Result<Array<T>, ErrorValue>，结果为已结算值，直接消费。
        // 形参锚定 `Array<Future<_, _>>`：元素类型由数组字面量按元素推断给出，`_` 只定住
        // Future 的构造子与元数。写成裸 `Array` 会把推断出的 `Array<Future<...>>` 判成不匹配。
        let wildcard = TypeAnnotation.simple(name: "_", location: loc)
        typeEnv.defineFunction(
            name: "joinAll",
            params: [
                .generic(
                    name: "Array",
                    params: [.generic(name: "Future", params: [wildcard, wildcard], location: loc)],
                    location: loc
                )
            ],
            returns: [
                .generic(
                    name: "Result",
                    params: [
                        .generic(name: "Array", params: [wildcard], location: loc),
                        .simple(name: "ErrorValue", location: loc),
                    ],
                    location: loc
                )
            ]
        )

        // joinWithin：(Future<_, _>, I32) → Result<_, ErrorValue>，本身即阻塞 join，故返回 Result 而非 Future。
        // 超时归约为 err(CancelError)；载荷类型此刻不可解（无泛型函数推断），用 `_` 通配位锚定构造子与元数。
        typeEnv.defineFunction(
            name: "joinWithin",
            params: [
                .generic(name: "Future", params: [wildcard, wildcard], location: loc),
                .simple(name: "I32", location: loc),
            ],
            returns: [
                .generic(
                    name: "Result",
                    params: [wildcard, .simple(name: "ErrorValue", location: loc)],
                    location: loc
                )
            ]
        )

        // select：多路等待自由函数，形参 `Array<Chan<_>>` 与毫秒时限，结果 `Result<(I32, Optional<T>), ErrorValue>`。
        // 元素类型 T 由调用点实参推断（TypeInference 与 IRLowerer 按通道数组实参取），签名只用通配锚定构造子。
        let wildcardChan = TypeAnnotation.generic(name: "Chan", params: [wildcard], location: loc)
        typeEnv.defineFunction(
            name: "select",
            params: [
                .generic(name: "Array", params: [wildcardChan], location: loc),
                .simple(name: "I32", location: loc),
            ],
            returns: [
                .generic(
                    name: "Result",
                    params: [
                        .tuple(
                            labels: [nil, nil],
                            elements: [
                                .simple(name: "I32", location: loc),
                                .generic(name: "Optional", params: [wildcard], location: loc),
                            ],
                            location: loc),
                        .simple(name: "ErrorValue", location: loc),
                    ],
                    location: loc)
            ]
        )

        // detach（并发调度脊柱（甲）escape hatch）：fire-and-forget，把 Future 从父 scope 剪枝，
        // 不消费结果，返回 ()。与 Interpreter.registerBuiltins 对齐登记。
        typeEnv.defineFunction(
            name: "detach",
            params: [.generic(name: "Future", params: [wildcard, wildcard], location: loc)],
            returns: []
        )

        // 语言预置的调度特征：登记名字使其可被 `实现:` 引用，派发点由编译器插入取用；方法集两个
        // （`收下` 接任务 / `选择下一个任务` 空队返空句柄），是策略层接口，可被用户实现块覆盖。
        // 两个签名都带最小默认体而非纯抽象：校验只对无体签名要求实现，且真实现要访问队列字段。
        let schedulerSelfParam = Parameter(name: "self")
        let schedulerHandleType = TypeAnnotation.pointer(
            element: TypeAnnotation.simple(name: "U8", location: loc), location: loc)
        func schedulerMethod(
            _ name: String, extra: [Parameter], returns: [TypeAnnotation], body: [Statement]
        ) -> FuncDecl {
            return FuncDecl(
                name: name,
                modifiers: [],
                genericParams: [],
                params: [schedulerSelfParam] + extra,
                returnTypes: returns,
                body: Block(statements: body, location: loc),
                location: loc
            )
        }
        typeEnv.defineTrait(
            name: "调度器",
            trait: TraitDecl(
                name: "调度器",
                genericParams: [],
                signatures: [
                    // 默认体**无事**：「收下但不排」是一个合法（虽然无用）的策略，不是错误。
                    //  注意  它也必须是合法体 —— 一个什么也不做的策略不该因此过不了编译。
                    schedulerMethod(
                        "收下",
                        extra: [Parameter(name: "任务", typeAnnotation: schedulerHandleType)],
                        returns: [], body: []),
                    // 默认体**返回空句柄**：默认策略的队列恒为空，于是「没有下一个」是它唯一的答案。
                    schedulerMethod(
                        "选择下一个任务", extra: [], returns: [schedulerHandleType],
                        body: [
                            .returnStatement(
                                value: .identifier(
                                    name: BuiltinRegistry.emptyHandleName, location: loc),
                                location: loc)
                        ]),
                ],
                location: loc
            )
        )

        // 上述特征的给定块形态：语言提供的默认调度实例。
        // 只有特征不够——`using` 位的取用点只认给定块，名字仅有特征形态时形参类型在降载期解析不出来。
        // 声明内容住在预置声明里（唯一出处），此处按与用户声明同一条路径登记进类型环境。
        for decl in PredefinedDecls.all {
            registerTopLevelDeclSignature(decl)
        }
    }

    /// 取消态构造入口名：产 ErrorValue，不另立类型。

    /// 异步函数签名的返回归一：源码 `func f() => (T,)` 在类型层记为 `Future<T, Error>`。
    /// 同步函数原样返回其声明的返回类型。
    private static func signatureReturns(of f: FuncDecl) -> [TypeAnnotation] {
        guard f.isAsync else { return f.returnTypes }
        return [.generic(name: "Future", params: asyncPayloadAndError(of: f), location: f.location)]
    }

    /// `signatureReturns(of:)` 的标签伴生。`=>` 签名被改写为 `Future<T, Error>`，
    /// 不再对应源码写下的分量名，故取空；其余情况原样带上声明标签。
    private static func signatureReturnLabels(of f: FuncDecl) -> [String?] {
        f.isAsync ? [] : f.returnLabels
    }

    /// `=>` 函数**体内 return 的期望类型**为 `Result<T, ErrorValue>`（`return ok(v)` / `return err(e)`）。
    /// `=> ()`（无返回值的并发进程）返回空数组，沿用现有 void 放行路径。
    private static func bodyReturns(of f: FuncDecl) -> [TypeAnnotation] {
        guard f.isAsync, !f.returnTypes.isEmpty else { return f.returnTypes }
        return [.generic(name: "Result", params: asyncPayloadAndError(of: f), location: f.location)]
    }

    private static func asyncPayloadAndError(of f: FuncDecl) -> [TypeAnnotation] {
        let errorType = TypeAnnotation.simple(name: "ErrorValue", location: f.location)
        let payload: TypeAnnotation
        if f.returnTypes.count == 1 {
            payload = f.returnTypes[0]
        } else if f.returnTypes.isEmpty {
            payload = .simple(name: "Null", location: f.location)
        } else {
            payload = .tuple(labels: [], elements: f.returnTypes, location: f.location)
        }
        return [payload, errorType]
    }

    /// import 别名集——`别名.符号` 限定调用的类型推断与调用点校验都按它分派。
    private var importAliasNames: Set<String> = []
    /// 登记本文件的 import 别名，并同步给类型推断。两处各算一次就会出现
    /// 「校验放行、推断给不出类型」这种一半成立的状态。
    private func setImportAliases(_ aliases: Set<String>) {
        importAliasNames = aliases
        inference.importAliasNames = aliases
    }
    /// 已登记声明的隐式导入根：同一依赖被多文件导入时只注册一次，避免方法表重复。
    private var loadedImportRoots: Set<String> = []
    /// **给定块**的类型名集合。用于把「给定块类型名出现在值位」报成一条
    /// 可行动的静态诊断（否则落到 IRGen 层报「未声明的变量」，读起来像拼错了变量名）。
    private var givenBlockTypeNames: Set<String> = []
    /// 抑制计数：为正时跳过上面那条未登记判定——`配置()` 出现在 callee 位是显式构造，不是值位引用。
    private var givenBlockNameCheckSuppression = 0

    /// 收集在本程序里仍然生效的给定块类型名：本模块声明的加预置的（宿主提供）；本模块占了某名时
    /// 预置那份不生效，诊断随之不适用（让位规则住在预置声明的唯一出处）。`check(module:)` 与
    /// `checkCollecting(module:)` 两份平行初始化都要调，漏一处则该路集合恒空、诊断静默失效。
    private func collectGivenBlockTypeNames(_ module: Module) {
        var names: Set<String> = []
        for decl in module.declarations {
            if case .givenDecl(let g) = decl { names.insert(g.name) }
        }
        names.formUnion(PredefinedDecls.effectiveGivenBlockNames(in: module.declarations))
        givenBlockTypeNames = names
    }

    /// 预扫描 C 面能引用的声明：自由函数、给定块、外部符号名。
    /// export 块可以写在被引用声明之前，判据因此不能依赖声明顺序。
    private func collectExportCContext(_ declarations: [TopLevelDecl]) {
        exportCFunctions = [:]
        exportCGivenBlocks = [:]
        exportCForeignNames = []
        cSurfaceCount = 0
        cSurfaceFile = nil
        errorTypes = []
        for decl in declarations {
            switch decl {
            case .funcDecl(let f): exportCFunctions[f.name] = f
            case .givenDecl(let g):
                exportCGivenBlocks[g.name] = g
                collectErrorType(name: g.name, traits: g.traits)
            case .structDecl(let s): collectErrorType(name: s.name, traits: s.traits)
            case .objectDecl(let o): collectErrorType(name: o.name, traits: o.traits)
            case .enumDecl(let e): collectErrorType(name: e.name, traits: e.traits)
            case .foreignDecl(let block):
                for symbol in block.symbols { exportCForeignNames.insert(symbol.name) }
            default: break
            }
        }
    }

    /// 特征列表里出现 `Error` 即入错误集；方法集由声明校验另判。
    private func collectErrorType(name: String, traits: [String]) {
        if traits.contains(Self.errorTraitName) { errorTypes.insert(name) }
    }

    /// 内置错误特征的名字：要求 message()，`实现:` 行 + 方法集两检后入错误集。
    public static let errorTraitName = "Error"
    /// 稳定码特征的名字。标记式：只有它出现在 enum 的 `实现:` 里，用例码才走名字散列。
    public static let stableCodeTraitName = "稳定码"

    /// 内置标记特征 `Raw`：C 兼容类型的结构判据，对齐 Rust `Copy`（显式 impl + 编译器字段校验）。
    public static let rawTraitName = "Raw"

    /// export 块里 `::c` 条目的静态判据：引用的名字在册、形态可发布、C 名转写后不撞。
    /// 类型能否跨边界在这一层定死；降载层只按同一张表求拼写，不再改判。
    private func checkExportSurface(_ block: ExportDecl) throws {
        let cEntries = block.entries.filter { $0.target == .c }
        guard !cEntries.isEmpty else { return }
        cSurfaceCount += 1
        if cSurfaceCount > 1 {
            let first = cSurfaceFile.map { DiagnosticText.raw($0) } ?? DiagnosticText.key("E4-026_r51")
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r27", ["a1": String(describing: block.location.fileName)], nested: ["a0": first]),
                    location: block.location))
        }
        cSurfaceFile = block.location.fileName
        let blockName = CName.escape(block.name)
        try checkCMachineName(block.name, location: block.location)
        if let first = blockName.unicodeScalars.first, !Self.isCIdentifierStart(first) {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r28", ["a0": String(describing: block.name), "a1": String(describing: blockName)]),
                    location: block.location))
        }
        // 只含真正会发出去的符号。`_last_error` 不在此列：该符号从未实现，占着名字只会挡住
        // 想自己导出错误访问器的库。
        let lifecycleNames: Set<String> = [
            "\(blockName)_init", "\(blockName)_shutdown",
        ]
        var seen: [String: String] = [:]
        for entry in cEntries {
            let cName = CName.escape(entry.name)
            if lifecycleNames.contains(cName) {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r29", ["a0": String(describing: cName)]),
                        location: entry.location))
            }
            if let first = seen[cName] {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r30", ["a0": String(describing: first), "a1": String(describing: entry.name), "a2": String(describing: cName)]),
                        location: entry.location))
            }
            seen[cName] = entry.name
            try checkCMachineName(entry.name, location: entry.location)
            if exportCForeignNames.contains(entry.name) {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r31", ["a0": String(describing: entry.name)]),
                        location: entry.location))
            }
            try checkExportEntryTarget(symbolName: entry.symbol, location: entry.location)
        }
    }

    /// C 标识符首字符：ASCII 字母或下划线。转义后的文件名不能以数字开头。
    private static func isCIdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "_" { return true }
        switch scalar {
        case "A"..."Z", "a"..."z": return true
        default: return false
        }
    }

    /// `::c` 条目右端的本模块符号名。只认 C 面 —— `::pini` 条目不走 C 原型，句柄在那里没有形状。
    private static func cExportedPiniNames(_ blocks: [ExportDecl]) -> Set<String> {
        Set(blocks.flatMap { $0.entries }.filter { $0.target == .c }.map(\.symbol))
    }

    /// 一条 `::c` 条目的右端：自由函数按函数判，给定块按量判，其余给出能落地的下一步。
    /// 模块内同名重声明已被语义层拦下，故这里的查表只有一个答案。
    private func checkExportEntryTarget(symbolName: String, location: SourceLocation) throws {
        if exportCFunctions[symbolName] != nil {
            try checkExportCFunction(pinName: symbolName, location: location)
            return
        }
        if exportCGivenBlocks[symbolName] != nil {
            try checkExportCStorage(typeName: symbolName, location: location)
            return
        }
        let hint = typeFieldsByName[symbolName] != nil ? DiagnosticText.key("E4-026_r23") : DiagnosticText.key("E4-026_r24")
        try report(
            TypeError.exportCInvalid(
                reason: DiagnosticText("E4-026_r32", ["a0": String(describing: symbolName)], nested: ["a1": hint]), location: location))
    }

    /// 一个对外名字的两条形态禁令：与转义输出同形（解码歧义），以及落进 C 保留区。
    private func checkCMachineName(_ name: String, location: SourceLocation) throws {
        if CName.collidesWithEscape(name) {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r33", ["a0": String(describing: name)]),
                    location: location))
        }
        let escaped = CName.escape(name)
        if CName.isReserved(escaped) {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r34", ["a0": String(describing: escaped)]),
                    location: location))
        }
    }

    /// 函数项的判据：必须是本模块的自由函数、无泛型、非异步、非 `main` / `::test`，
    /// 且形参与返回都能写成 C 类型。取用位不进 C 原型，故不参与类型准入。
    private func checkExportCFunction(pinName: String, location: SourceLocation) throws {
        guard let function = exportCFunctions[pinName] else {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r35", ["a0": String(describing: pinName)]),
                    location: location))
            return
        }
        if pinName == "main" {
            try report(TypeError.exportCInvalid(reason: DiagnosticText.key("E4-026_r36"), location: location))
        }
        if function.modifiers.contains("test") {
            try report(TypeError.exportCInvalid(reason: DiagnosticText.key("E4-026_r37"), location: location))
        }
        if !function.genericParams.isEmpty {
            try report(TypeError.exportCInvalid(reason: DiagnosticText.key("E4-026_r38"), location: location))
        }
        if function.isAsync {
            try report(TypeError.exportCInvalid(reason: DiagnosticText.key("E4-026_r39"), location: location))
        }
        if function.returnTypes.count > 1 {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r40", ["a0": String(describing: pinName), "a1": String(describing: function.returnTypes.count)]),
                    location: location))
        }
        for param in function.params where !param.isUsing {
            guard let annotation = param.typeAnnotation else {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r41", ["a0": String(describing: param.name)]), location: location))
                continue
            }
            if let why = cExportRejection(annotation, position: .parameter) {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r42", ["a0": String(describing: param.name)], nested: ["a1": why]), location: location))
            }
        }
        if let declared = function.returnTypes.first, let why = cExportRejection(declared, position: .result) {
            try report(TypeError.exportCInvalid(reason: DiagnosticText("E4-026_r43", [:], nested: ["a0": why]), location: location))
        }
    }

    /// 量项的判据：右端必须是给定块，且字段全部能写成 C 标量或指针。
    /// 有一个字段不合格就整块拒，不留半布局。
    private func checkExportCStorage(typeName: String, location: SourceLocation) throws {
        guard let given = exportCGivenBlocks[typeName] else {
            let hint = typeFieldsByName[typeName] != nil ? DiagnosticText.key("E4-026_r25") : DiagnosticText.key("E4-026_r26")
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r44", ["a0": String(describing: typeName)], nested: ["a1": hint]), location: location))
            return
        }
        if given.fields.isEmpty {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r45", ["a0": String(describing: typeName)]), location: location))
        }
        if !given.genericParams.isEmpty {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText("E4-026_r46", ["a0": String(describing: typeName)]), location: location))
        }
        var seenFields: [String: String] = [:]
        for field in given.fields {
            try checkCMachineName(field.name, location: location)
            let escaped = CName.escape(field.name)
            if let first = seenFields[escaped] {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r47", ["a0": String(describing: first), "a1": String(describing: field.name), "a2": String(describing: escaped)]),
                        location: location))
            }
            seenFields[escaped] = field.name
            if let why = cExportRejection(field.typeAnnotation, position: .field) {
                try report(
                    TypeError.exportCInvalid(
                        reason: DiagnosticText("E4-026_r48", ["a0": String(describing: typeName), "a1": String(describing: field.name)], nested: ["a2": why]), location: location))
            }
        }
    }

    /// 常量枚举作 C 面标量的判定：须实现了 Raw 且底层是七个 Raw 标量之一。
    private func cConstantEnumScalar(_ name: String) -> String? {
        guard let info = typeEnv.constantEnumInfo(name: name),
            CPointerTarget.scalarNames.contains(info.underlying),
            typeEnv.conformsTo(typeName: name, traitName: Self.rawTraitName)
        else { return nil }
        return info.underlying
    }

    /// C 面可当标量用的名字：裸标量或已声明实现 Raw 的常量枚举，答其底层标量名。
    private func cScalarName(_ name: String) -> String? {
        if CPointerTarget.scalarNames.contains(name) { return name }
        return cConstantEnumScalar(name)
    }

    /// C 导出面上标注出现的位置。三个位置各有一套成立条件，混用一处就会放行错形状。
    /// 导出面指针目标判据：标量、已声明实现 Raw 的常量枚举或另一层指针。
    private func cPointerTargetRejection(_ element: TypeAnnotation) -> DiagnosticText? {
        switch element {
        case .simple(let name, _):
            if cScalarName(name) != nil { return nil }
            if typeEnv.constantEnumInfo(name: name) != nil {
                return DiagnosticText("E4-026_r01", ["a0": String(describing: name)])
            }
            if let sentence = CPointerTarget.sentence(for: name) { return sentence }
            return DiagnosticText("E4-026_r02", ["a0": String(describing: name)])
        case .pointer(let inner, _):
            if let why = cPointerTargetRejection(inner) { return why }
            return nil
        default:
            return DiagnosticText("E4-026_r02", ["a0": String(describing: element.describe())])
        }
    }

    private enum CExportPosition { case parameter, result, field }

    /// 一种类型能不能写成 C 类型；`nil` 表示可以，否则给一句原因。
    /// 位置是判据的一部分：`String` 只在形参位成立，`^T` 只在返回位成立。
    private func cExportRejection(_ t: TypeAnnotation, position: CExportPosition) -> DiagnosticText? {
        switch t {
        case .qualified(let owner, let name, _):
            return DiagnosticText("E4-026_r03", ["a0": String(describing: owner), "a1": String(describing: name)])
        case .simple(let name, _):
            if name == "StringHandle" {
                // 形参与返回位都成立：两侧在 C 侧都是不透明指针，计数归 C 自己管。
                return position == .field
                    ? DiagnosticText.key("E4-026_r04") : nil
            }
            if name == "String" {
                return position == .parameter
                    ? nil : DiagnosticText.key("E4-026_r05")
            }
            return cScalarName(name) != nil ? nil : DiagnosticText("E4-026_r06", ["a0": String(describing: name)])
        case .pointer(let element, _):
            return cPointerTargetRejection(element)
        case .generic(let name, let params, _)
        where name == "Result" && (params.count == 1 || params.count == 2):
            guard position == .result else { return DiagnosticText.key("E4-026_r07") }
            guard let payload = params.first else { return DiagnosticText.key("E4-026_r08") }
            if params.count == 2 {
                // 两参数形态是「带错误集的 Result」：E 必须实现 `错误`，否则 C 侧没有错误码可回填。
                guard case .simple(let errorType, _) = params[1], errorTypes.contains(errorType) else {
                    return DiagnosticText.key("E4-026_r09")
                }
            }
            if case .simple(let scalar, _) = payload, cScalarName(scalar) != nil { return nil }
            return DiagnosticText.key("E4-026_r10")
        case .tuple(_, let elements, _) where elements.isEmpty:
            return nil
        case .tuple:
            return DiagnosticText.key("E4-026_r11")
        case .function(let params, let returns, let captured, let usingIndices, _):
            // 函数类型只在形参位成立：C 侧写成 `ret (*)(params)`，转发层把裸地址包成 Pini 函数值。
            guard position == .parameter else {
                return DiagnosticText.key("E4-026_r12")
            }
            guard captured.isEmpty, usingIndices.isEmpty else {
                return DiagnosticText.key("E4-026_r13")
            }
            return callbackExportRejection(params: params, returns: returns)
        case .generic(let name, _, _):
            return DiagnosticText("E4-026_r14", ["a0": String(describing: name)])
        }
    }

    /// 导出回调的签名：参数与返回都只收 C 标量或指针，返回至多一项。
    /// `Bool` 单列一条：它在 Pini 是 `i1`、在 C 是 `_Bool`，回调方向没有转发层能替它转。
    private func callbackExportRejection(
        params: [TypeAnnotation], returns: [TypeAnnotation]
    ) -> DiagnosticText? {
        guard returns.count <= 1 else { return DiagnosticText.key("E4-026_r15") }
        for (index, param) in params.enumerated() {
            if let why = callbackElementRejection(param) {
                return DiagnosticText("E4-026_r16", ["a0": String(describing: index + 1)], nested: ["a1": why])
            }
        }
        if let declared = returns.first, let why = callbackElementRejection(declared) {
            return DiagnosticText("E4-026_r17", [:], nested: ["a0": why])
        }
        return nil
    }

    private func callbackElementRejection(_ t: TypeAnnotation) -> DiagnosticText? {
        switch t {
        case .simple(let name, _):
            if name == "Bool" { return DiagnosticText.key("E4-026_r18") }
            if let scalar = cScalarName(name) {
                if scalar == "Bool" { return DiagnosticText.key("E4-026_r19") }
                return nil
            }
            return DiagnosticText("E4-026_r20", ["a0": String(describing: name)])
        case .pointer(let element, _):
            if let why = cPointerTargetRejection(element) { return DiagnosticText("E4-026_r21", [:], nested: ["a0": why]) }
            return nil
        default:
            return DiagnosticText("E4-026_r22", ["a0": String(describing: t.describe())])
        }
    }

    /// 展开后的模块（已消去 `unroll` 并生成实例函数）；`pini expand` 与降载取这一份。
    public private(set) var elaboratedModule: Module?

    /// 编译期展开：在签名登记前跑一遍，错误按既有诊断通道报出（收集态累积、非收集态抛首条）。
    private func elaborate(module: Module, allDeclarations: [TopLevelDecl]? = nil) throws -> Module {
        let outcome = CompileTimeElaborator.elaborate(module: module, allDeclarations: allDeclarations)
        for error in outcome.errors { try report(error) }
        elaboratedModule = outcome.module
        typeInference.elaboratedOriginalModule = module
        typeInference.elaboratedModule = outcome.module
        typeInference.elaboratedModulesByFile[module.location.fileName] = outcome.module
        return outcome.module
    }

    private func elaborate(package: Package) throws -> Package {
        let allDeclarations = package.fileUnits.flatMap { $0.module.declarations }
        var units: [FileUnit] = []
        for unit in package.fileUnits {
            let expanded = try elaborate(module: unit.module, allDeclarations: allDeclarations)
            units.append(FileUnit(fileName: unit.fileName, module: expanded, warnings: unit.warnings))
        }
        return Package(
            name: package.name, fileUnits: units, rootPath: package.rootPath,
            unavailableNames: package.unavailableNames)
    }

    public func check(module sourceModule: Module, foreignConstantFailures: [String: ForeignConstantFailure]) throws {
        applyForeignConstantFailures(foreignConstantFailures)
        warnings = []
        let module = try elaborate(module: sourceModule)
        setImportAliases(Set(module.imports.map { $0.alias }))
        collectGivenBlockTypeNames(module)
        collectExportCContext(module.declarations)
        cExportPiniNames = Self.cExportedPiniNames(module.exports)
        BareCaseResolutionRegistry.reset()
        writeSelfAnalysis = WriteSelfAnalysis(declarations: module.declarations)
        // 预注册所有 trait 声明，确保后续类型声明（无论出现先后）都能解析其 `traits` 引用
        preregisterTraits(module)
        registerImportedDeclarations([module])
        for decl in module.declarations {
            registerTopLevelDeclSignature(decl)
        }
        for decl in module.declarations {
            try checkTopLevelDecl(decl)
        }
        for block in module.exports {
            try checkExportSurface(block)
        }
        try checkErrorCodeTable(module)
    }

    /// 检查包（多文件 / 单文件统一入口）。单文件包直接委托 `check(module:)`，行为等价；
    /// 多文件包把各文件顶级签名全局注册进 `typeEnv`，再逐文件在 `packageContext` 下检查函数体，
    /// 调用点据此 enforce 可见性。跨文件重声明由语义层 `PackageSymbolIndex.build` 先行拦截。
    public func check(package sourcePackage: Package, foreignConstantFailures: [String: ForeignConstantFailure]) throws {
        applyForeignConstantFailures(foreignConstantFailures)
        warnings = []
        if sourcePackage.fileUnits.count <= 1 {
            let module =
                sourcePackage.fileUnits.first?.module
                ?? Module(
                    declarations: [], imports: [], exports: [],
                    location: SourceLocation(line: 0, column: 0, fileName: sourcePackage.name))
            try check(module: module, foreignConstantFailures: foreignConstantFailures)
            return
        }

        let package = try elaborate(package: sourcePackage)
        let index = PackageSymbolIndex(package: package)
        writeSelfAnalysis = WriteSelfAnalysis(declarations: package.fileUnits.flatMap { $0.module.declarations })
        collectExportCContext(package.fileUnits.flatMap { $0.module.declarations })
        cExportPiniNames = Self.cExportedPiniNames(package.fileUnits.flatMap { $0.module.exports })
        // 预注册所有 trait + 顶级签名（全局命名空间，供跨文件解析）
        for unit in package.fileUnits {
            preregisterTraits(unit.module)
        }
        registerImportedDeclarations(package.fileUnits.map(\.module))
        for unit in package.fileUnits {
            for decl in unit.module.declarations {
                registerTopLevelDeclSignature(decl)
            }
        }
        // 逐文件检查函数体（函数体内部作用域仍按 push/pop 隔离，跨文件 private 不致泄漏）
        for unit in package.fileUnits {
            packageContext = (index: index, currentFileName: unit.fileName)
            defer { packageContext = nil }
            setImportAliases(Set(unit.module.imports.map(\.alias)))
            for decl in unit.module.declarations {
                try enforceDeclTypeVisibility(decl)
                try checkTopLevelDecl(decl)
            }
            for block in unit.module.exports {
                try enforceExportBlockVisibility(block)
                try checkExportSurface(block)
            }
        }
        try checkErrorCodeTable(
            Module(
                declarations: package.fileUnits.flatMap { $0.module.declarations },
                exports: package.fileUnits.flatMap { $0.module.exports },
                location: package.location))
    }

    /// 整包收集模式：与 `check(package:)` 同一套注册与上下文，逐条捕获而不首错即停。
    /// 供一次收全诊断的调用方使用；单文件包委托 `checkCollecting(module:)`。
    public func checkCollecting(
        package sourcePackage: Package, foreignConstantFailures: [String: ForeignConstantFailure]
    ) -> [TypeError] {
        applyForeignConstantFailures(foreignConstantFailures)
        warnings = []
        if sourcePackage.fileUnits.count <= 1 {
            let module =
                sourcePackage.fileUnits.first?.module
                ?? Module(
                    declarations: [], imports: [], exports: [],
                    location: SourceLocation(line: 0, column: 0, fileName: sourcePackage.name))
            return checkCollecting(module: module, foreignConstantFailures: foreignConstantFailures)
        }
        diagnostics = []
        collecting = true
        defer { collecting = false }

        let package: Package
        do {
            package = try elaborate(package: sourcePackage)
        } catch {
            return diagnostics
        }
        let index = PackageSymbolIndex(package: package)
        writeSelfAnalysis = WriteSelfAnalysis(declarations: package.fileUnits.flatMap { $0.module.declarations })
        collectExportCContext(package.fileUnits.flatMap { $0.module.declarations })
        cExportPiniNames = Self.cExportedPiniNames(package.fileUnits.flatMap { $0.module.exports })
        for unit in package.fileUnits {
            preregisterTraits(unit.module)
        }
        registerImportedDeclarations(package.fileUnits.map(\.module))
        for unit in package.fileUnits {
            for decl in unit.module.declarations {
                registerTopLevelDeclSignature(decl)
            }
        }
        for unit in package.fileUnits {
            packageContext = (index: index, currentFileName: unit.fileName)
            setImportAliases(Set(unit.module.imports.map(\.alias)))
            for decl in unit.module.declarations {
                do {
                    try enforceDeclTypeVisibility(decl)
                    try checkTopLevelDecl(decl)
                } catch let error as TypeError {
                    diagnostics.append(error)
                } catch {
                    // 非 TypeError 不应发生；保持防御
                }
            }
            for block in unit.module.exports {
                do {
                    try enforceExportBlockVisibility(block)
                    try checkExportSurface(block)
                } catch let error as TypeError {
                    diagnostics.append(error)
                } catch {
                    // 非 TypeError 不应发生；保持防御
                }
            }
            packageContext = nil
        }
        do {
            try checkErrorCodeTable(
                Module(
                    declarations: package.fileUnits.flatMap { $0.module.declarations },
                    exports: package.fileUnits.flatMap { $0.module.exports },
                    location: package.location))
        } catch let error as TypeError {
            diagnostics.append(error)
        } catch {
            // 非 TypeError 不应发生；保持防御
        }
        return DiagnosticDedupe.unique(diagnostics)
    }

    /// 码表缺陷（载体写错、码值撞固定码、派生区或 tag 空间溢出）只有在整张表排出来时才成立，
    /// 故合成整个模块查一次；警告侧走同一个 `ErrorCodePlan`，两边看到的是同一张表。
    private func checkErrorCodeTable(_ module: Module) throws {
        for issue in ErrorCodePlan.build(module: module).issues {
            try report(TypeError.errorCodeInvalid(reason: issue.reason, location: issue.location))
        }
    }

    // MARK: - 跨文件类型名可见性强制

    /// 待上报的常量枚举声明诊断：登记遍不抛错，由检查遍开头统一冲入。
    private var pendingConstantEnumErrors: [TypeError] = []

    /// 把登记遍攒下的常量枚举诊断按非收集 / 收集两种模式交出去。
    private func flushConstantEnumErrors() throws {
        guard !pendingConstantEnumErrors.isEmpty else { return }
        let errors = pendingConstantEnumErrors
        pendingConstantEnumErrors = []
        for error in errors { try report(error) }
    }

    /// 常量枚举声明校验：返回元信息；不含常量用例的普通枚举返回 nil。
    private func validateConstantEnum(_ e: EnumDecl) -> ConstantEnumInfo? {
        let flagged = e.cases.filter { $0.constantType != nil || $0.constantValue != nil }
        guard !flagged.isEmpty else { return nil }
        func fail(_ detail: DiagnosticText, at location: SourceLocation) -> ConstantEnumInfo? {
            pendingConstantEnumErrors.append(
                TypeError.invalidConstantEnum(typeName: e.name, detail: detail, location: location))
            return nil
        }
        if !e.genericParams.isEmpty {
            return fail(DiagnosticText.key("E4-056_d35"), at: e.location)
        }
        if flagged.count != e.cases.count {
            let missing = e.cases.filter { $0.constantType == nil && $0.constantValue == nil }
            return fail(
                DiagnosticText("E4-056_d36", ["a0": String(describing: missing.map(\.name).joined(separator: "、"))]),
                at: missing.first!.location)
        }
        if let payloadCase = e.cases.first(where: { !$0.associatedParams.isEmpty }) {
            return fail(DiagnosticText("E4-056_d37", ["a0": String(describing: payloadCase.name)]), at: payloadCase.location)
        }
        var underlying: String? = nil
        var seen: [(name: String, value: ConstantScalarValue)] = []
        for c in e.cases {
            guard let typeAnnotation = c.constantType, let valueExpr = c.constantValue else {
                return fail(DiagnosticText("E4-056_d38", ["a0": String(describing: c.name)]), at: c.location)
            }
            guard case .simple(let scalarName, _) = typeAnnotation,
                ConstantEnumEvaluator.scalarNames.contains(scalarName)
            else {
                return fail(
                    DiagnosticText("E4-056_d39", ["a0": String(describing: c.name), "a1": String(describing: typeAnnotation.describe())]),
                    at: c.location)
            }
            if let existing = underlying, existing != scalarName {
                return fail(
                    DiagnosticText("E4-056_d40", ["a0": String(describing: existing), "a1": String(describing: c.name), "a2": String(describing: scalarName)]),
                    at: c.location)
            }
            underlying = scalarName
            let evaluated: ConstantScalarValue
            do {
                evaluated = try ConstantEnumEvaluator.evaluate(valueExpr, as: scalarName)
            } catch {
                let detail: DiagnosticText = (error as? ConstantEnumEvaluator.Failure)?.detail ?? .raw("\(error)")
                return fail(DiagnosticText("E4-056_d34",
                    ["a0": String(describing: c.name)], nested: ["a1": detail]), at: valueExpr.location)
            }
            if let dup = seen.first(where: { $0.value == evaluated }) {
                return fail(
                    DiagnosticText("E4-056_d41", ["a0": String(describing: c.name), "a1": String(describing: evaluated.text), "a2": String(describing: dup.name)]),
                    at: valueExpr.location)
            }
            seen.append((c.name, evaluated))
        }
        let cases = zip(e.cases, seen).map { ConstantEnumCase(name: $0.name, value: $1.value) }
        return ConstantEnumInfo(name: e.name, underlying: underlying!, cases: cases)
    }

    /// 对一个「命名类型引用」执行跨文件可见性强制：若该类型（struct / object / enum / trait）
    /// 定义在另一文件且对当前文件不可见，报 `inaccessibleSymbol`。
    /// 内置类型（String / I32 / …）、泛型参数、Self 不在符号索引中，直接跳过（lookup 返回 nil）。
    private func enforceTypeVisibility(name: String, location: SourceLocation) throws {
        guard let ctx = packageContext else { return }
        guard let entry = ctx.index.lookup(name),
            !entry.isVisible(from: ctx.currentFileName)
        else { return }
        try report(
            TypeError.inaccessibleSymbol(
                name: name, definedIn: entry.fileName, level: entry.visibility, location: location
            ))
    }

    /// 递归遍历类型注解，对其中的命名类型（含泛型实参、元组元素、函数签名）做可见性 enforce。
    private func enforceAnnotationVisibility(_ annotation: TypeAnnotation) throws {
        switch annotation {
        case .simple(let name, let loc), .qualified(_, let name, let loc):
            try enforceTypeVisibility(name: name, location: loc)
        case .generic(let name, let params, let loc):
            try enforceTypeVisibility(name: name, location: loc)
            for p in params { try enforceAnnotationVisibility(p) }
        case .tuple(_, let elements, _):
            for e in elements { try enforceAnnotationVisibility(e) }
        case .function(let params, let returns, _, _, _):
            for p in params { try enforceAnnotationVisibility(p) }
            for r in returns { try enforceAnnotationVisibility(r) }
        case .pointer(let element, _):
            try enforceAnnotationVisibility(element)
        }
    }

    /// 对单个顶层声明提取所有「类型名引用」（字段类型、函数参数/返回、枚举关联值、trait 遵循）
    /// 并执行跨文件可见性 enforce。声明自身名字是定义方、不算引用，故不检查。
    private func enforceDeclTypeVisibility(_ decl: TopLevelDecl) throws {
        switch decl {
        case .structDecl(let s):
            for f in s.fields { try enforceAnnotationVisibility(f.typeAnnotation) }
            for t in s.traits { try enforceTypeVisibility(name: t, location: s.location) }
        case .objectDecl(let o):
            for f in o.fields { try enforceAnnotationVisibility(f.typeAnnotation) }
            for t in o.traits { try enforceTypeVisibility(name: t, location: o.location) }
        case .enumDecl(let e):
            for c in e.cases {
                for ap in c.associatedParams { try enforceAnnotationVisibility(ap.type) }
            }
        case .funcDecl(let f):
            for p in f.params {
                if let ta = p.typeAnnotation { try enforceAnnotationVisibility(ta) }
            }
            for rt in f.returnTypes { try enforceAnnotationVisibility(rt) }
        case .foreignDecl(let fd):
            for symbol in fd.symbols {
                for ta in symbol.paramTypes { try enforceAnnotationVisibility(ta) }
                for rt in symbol.returnTypes { try enforceAnnotationVisibility(rt) }
                if !symbol.isFunction { try enforceAnnotationVisibility(symbol.annotation) }
            }
        case .givenDecl(let g):
            // 给定块与对象同规：字段类型与 `实现: T` 都是类型名引用，须过可见性强制。
            for f in g.fields { try enforceAnnotationVisibility(f.typeAnnotation) }
            for t in g.traits { try enforceTypeVisibility(name: t, location: g.location) }
        case .traitDecl, .implDecl, .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    /// `::c` 条目的给定块右端是类型名引用：跨文件可见性与其它类型引用同规。
    private func enforceExportBlockVisibility(_ block: ExportDecl) throws {
        for entry in block.entries where entry.target == .c {
            if exportCGivenBlocks[entry.symbol] != nil {
                try enforceTypeVisibility(name: entry.symbol, location: entry.location)
            }
        }
    }

    // MARK: - 字段级 type-private 强制

    /// 当前访问者类型：若正处于某类型的方法体内，`self` 在类型环境中被注册为
    /// `.simple(name: 类型名)`，取其类型名即为「当前方法所属类型」。
    /// 不在任何方法体内（顶层函数 / lambda）时返回 nil。
    private func currentSelfTypeName() -> String? {
        guard let selfType = typeEnv.lookupVariable(name: "self") else { return nil }
        switch selfType {
        case .simple(let n, _): return n
        case .generic(let n, _, _): return n
        default: return nil
        }
    }

    /// 无主引用解包：`UnownedRef<T>` 的成员按 `T` 解析；`viaUnowned` 说这里要不要 unsafe 门禁。
    private func unwrapUnownedReceiver(_ type: TypeAnnotation) -> (type: TypeAnnotation, viaUnowned: Bool) {
        if case .generic(let name, let args, _) = type, name == "UnownedRef", args.count == 1 {
            return (args[0], true)
        }
        return (type, false)
    }

    /// `UnownedRef(x)` 的两条调用形态（省略实参与显式类型实参）共用：unsafe 上下文 + 对象实参。
    private func checkUnownedConstruction(_ operand: Expression, at location: SourceLocation) throws {
        if unsafeContextDepth == 0 {
            try report(
                TypeError.mismatch(
                    expected: DiagnosticText.key("E4-001_t06"),
                    got: DiagnosticText.key("E4-001_t07"),
                    location: location))
        }
        if let operandType = inference.infer(expression: operand) {
            var named: String? = nil
            switch operandType {
            case .simple(let name, _): named = name
            case .generic(let name, _, _): named = name
            default: break
            }
            if let named, !referenceTypeNames.contains(named) {
                try report(
                    TypeError.unownedOperandNotObject(
                        type: operandType.describe(), location: location))
            }
        }
    }

    /// 无主引用的访问门禁：解引用、调用与字段读写都要在 unsafe 上下文；持有、传递与比较不受限。
    private func enforceUnownedAccess(_ object: Expression, at location: SourceLocation, what: DiagnosticText) throws {
        guard let raw = inference.infer(expression: object) else { return }
        guard unwrapUnownedReceiver(raw).viaUnowned else { return }
        guard unsafeContextDepth == 0 else { return }
        try report(
            TypeError.mismatch(
                expected: DiagnosticText.key("E4-001_t06"),
                got: DiagnosticText("E4-001_t08", nested: ["a0": what]),
                location: location))
    }

    /// 对「成员访问 / 字段写」执行 type-private 强制：当且仅当字段名以 `_` 前缀、对象静态类型
    /// 确声明了该字段、且访问者类型不是声明类型时，报 `inaccessibleField`。内建类型 / Any /
    /// 未声明该字段的符号一律跳过（交 unknownMember 或运行时兜底），避免误报。
    private func enforceFieldVisibility(object: Expression, fieldName: String, location: SourceLocation) throws {
        guard fieldName.hasPrefix("_") else { return }
        guard let raw = inference.infer(expression: object) else { return }
        let objType = unwrapUnownedReceiver(raw).type
        let declaringType: String?
        switch objType {
        case .simple(let n, _): declaringType = n
        case .generic(let n, _, _): declaringType = n
        default: declaringType = nil
        }
        guard let t = declaringType else { return }
        // 仅当用户类型确实声明了该 `_` 字段才强制（同时确认字段真实存在、排除内建 / Any）。
        guard typeEnv.lookupField(typeName: t, fieldName: fieldName) != nil else { return }
        let accessor = currentSelfTypeName()
        if accessor != t {
            try report(TypeError.inaccessibleField(typeName: t, fieldName: fieldName, location: location))
        }
    }

    /// 收集模式入口：不抛出，返回模块内全部类型错误。
    /// 复用 `check` 的注册与检查逻辑；`report` 在收集态下累积并静默，
    /// 函数体内逐语句恢复（跨语句 / 跨方法 / 跨顶级声明均不中断），一次报出多错。
    public func checkCollecting(
        module sourceModule: Module, foreignConstantFailures: [String: ForeignConstantFailure]
    ) -> [TypeError] {
        applyForeignConstantFailures(foreignConstantFailures)
        warnings = []
        diagnostics = []
        collecting = true
        defer { collecting = false }
        let module: Module
        do {
            module = try elaborate(module: sourceModule)
        } catch {
            return diagnostics
        }
        setImportAliases(Set(module.imports.map { $0.alias }))
        collectGivenBlockTypeNames(module)
        collectExportCContext(module.declarations)
        cExportPiniNames = Self.cExportedPiniNames(module.exports)
        writeSelfAnalysis = WriteSelfAnalysis(declarations: module.declarations)
        preregisterTraits(module)
        registerImportedDeclarations([module])
        for decl in module.declarations {
            registerTopLevelDeclSignature(decl)
        }
        for decl in module.declarations {
            do {
                try checkTopLevelDecl(decl)
            } catch let error as TypeError {
                diagnostics.append(error)
            } catch {
                // 非 TypeError 不应发生；保持防御
            }
        }
        for block in module.exports {
            do {
                try checkExportSurface(block)
            } catch let error as TypeError {
                diagnostics.append(error)
            } catch {
                // 非 TypeError 不应发生；保持防御
            }
        }
        do {
            try checkErrorCodeTable(module)
        } catch let error as TypeError {
            diagnostics.append(error)
        } catch {
            // 非 TypeError 不应发生；保持防御
        }
        return DiagnosticDedupe.unique(diagnostics)
    }

    /// 错误上报单点：收集态累积并静默，非收集态直接抛出。
    /// 替换散布的 `throw TypeError.*`，使收集态下错误不再向上传播（全自动逐语句恢复）。
    private func report(_ error: TypeError) throws {
        if collecting {
            diagnostics.append(error)
        } else {
            throw error
        }
    }

    /// 失败表随检查入口换一次，声明位置表同步清空：同一个 checker 复用到下一个包时不带旧位置。
    private func applyForeignConstantFailures(_ failures: [String: ForeignConstantFailure]) {
        foreignConstantFailures = failures
        macroDeclarationLocations = [:]
    }

    // MARK: - Trait 支持

    /// 预注册所有 trait 声明（在类型声明注册前，保证 `traits` 引用可解析）。
    private func preregisterTraits(_ module: Module) {
        implMethodIsUniversal = [:]
        for decl in module.declarations {
            if case .traitDecl(let t) = decl {
                typeEnv.defineTrait(name: t.name, trait: t)
            }
        }
    }

    /// 把类型注解中的 `own` 替换为具体实现类型名：trait 约束求解与成员可见性都按具体类型判。
    private func replaceSelf(_ type: TypeAnnotation, with typeName: String) -> TypeAnnotation {
        switch type {
        case .simple(let name, let loc):
            return name == "own" ? .simple(name: typeName, location: loc) : type
        case .generic(let name, let params, let loc):
            let newName = name == "own" ? typeName : name
            return .generic(name: newName, params: params.map { replaceSelf($0, with: typeName) }, location: loc)
        default:
            return type
        }
    }

    /// 把 trait 的默认实现方法（body 非空）签名（Self 替换为具体类型）注册进实现类型的可见方法，
    /// 使 `obj.traitDefault()` 的成员调用能通过类型检查（lookupMethod 可命中）。抽象方法不注册，
    /// 由 verifyTraitConformance 校验缺失；缺省类型注解的形参以 "_" 哨兵占位。
    private func registerTraitMethods(for typeName: String, traits: [String], location: SourceLocation) {
        typeEnv.markConformance(typeName: typeName, traits: traits)
        for traitName in traits {
            guard let trait = typeEnv.lookupTrait(name: traitName) else { continue }
            // 泛型特征的默认体按接收者实参在查询时实例化，不在这里把模板形参当类型名固化进方法表。
            if !trait.genericParams.isEmpty { continue }
            for sig in trait.signatures where sig.body != nil {
                let kept = traitParamsDroppingSelf(sig.params)
                let params = kept.map {
                    $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: location)
                }
                let returns = sig.returnTypes.map { replaceSelf($0, with: typeName) }
                typeEnv.defineMethod(
                    typeName: typeName, methodName: sig.name, params: params, returns: returns,
                    paramCalls: Self.paramCalls(of: kept, at: sig.location))
                writeSelfAnalysis.inheritTraitMethod(
                    traitName: traitName, methodName: sig.name, into: typeName)
            }
        }
    }

    /// 剥掉首参数里的 `self`（与 struct/object 方法修饰符 self 不进 params 的约定一致）。
    private func traitParamsDroppingSelf(_ params: [Parameter]) -> [Parameter] {
        if let first = params.first, first.name == "self" {
            return Array(params.dropFirst())
        }
        return params
    }

    /// trait 方法签名参数：剥离首参数若为 `self`，缺省类型注解以 "_" 占位。
    private func traitParamsWithoutSelf(_ params: [Parameter], location: SourceLocation) -> [TypeAnnotation] {
        return traitParamsDroppingSelf(params).map {
            $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: location)
        }
    }

    /// `Raw` 结构判据的上下文：字段表、枚举表、引用集合与已有 Raw 遵循均读类型检查器当前状态。
    private func rawConformance() -> RawConformance {
        RawConformance(context: RawConformance.Context(
            isReferenceType: { [weak self] name in
                self?.referenceTypeNames.contains(name) ?? false
            },
            namedFields: { [weak self] name in
                guard let self else { return nil }
                if let fields = self.typeEnv.lookupNamedFields(typeName: name) { return fields }
                return self.typeFieldsByName[name]?.map { (name: $0.name, type: $0.type) }
            },
            isEnum: { [weak self] name in
                self?.typeEnv.isEnum(name: name) ?? false
            },
            constantEnumUnderlying: { [weak self] name in
                self?.typeEnv.constantEnumInfo(name: name)?.underlying
            },
            conformsTo: { [weak self] typeName, trait in
                self?.typeEnv.conformsTo(typeName: typeName, traitName: trait) ?? false
            },
            pointerTargetAllowed: { [weak self] element in
                switch element {
                case .pointer: return true
                case .simple(let name, _):
                    if CPointerTarget.scalarNames.contains(name) { return true }
                    return self?.cConstantEnumScalar(name) != nil
                default: return false
                }
            }
        ))
    }

    /// Raw 失败项的文案片段；`path` 为空时是类型自身不成立，否则指到首个不满足的字段 / 成员。
    private func rawFailureDetail(_ failure: RawConformance.Failure) -> DiagnosticText {
        if failure.path.literal == "" {
            return DiagnosticText("E4-055_d01", nested: ["a0": failure.typeName])
        }
        return DiagnosticText("E4-055_d02",
            nested: ["a0": failure.path, "a1": failure.typeName])
    }

    /// 类型层 trait 约束求解：声明 `traits: [T]` 的类型必须满足 T 的全部抽象方法
    /// （body 为空的签名）。已提供的方法需签名匹配（参数个数/类型、返回类型，Self 替换为具体类型）。
    private func verifyTraitConformance(typeName: String, traits: [String], location: SourceLocation) throws {
        for traitName in traits {
            guard let trait = typeEnv.lookupTrait(name: traitName) else {
                try report(TypeError.undefined(name: traitName, location: location))
                continue
            }
            if traitName == Self.rawTraitName {
                let actual = TypeAnnotation.simple(name: typeName, location: location)
                if let failure = rawConformance().failure(for: actual) {
                    try report(TypeError.rawConformanceViolation(
                        typeName: typeName, detail: rawFailureDetail(failure), location: location))
                }
                continue
            }
            var traitBindings: [String: TypeAnnotation] = [:]
            if trait.genericParams.count == 1,
                let reqToArray = trait.signatures.first(where: { $0.name == "toArray" && $0.body == nil }),
                let reqRet = reqToArray.returnTypes.first,
                case .generic(let reqHead, let reqArgs, _) = reqRet, reqHead == "Array",
                let reqPattern = reqArgs.first, case .simple(let paramName, _) = reqPattern,
                let providedToArray = typeEnv.lookupMethod(typeName: typeName, methodName: "toArray"),
                let providedRet = providedToArray.returns.first,
                case .generic(let providedHead, let providedArgs, _) = providedRet,
                providedHead == "Array", let providedElem = providedArgs.first
            {
                traitBindings[paramName] = providedElem
            }
            let traitSubstitutor = TypeSubstitutor(bindings: traitBindings)
            for req in trait.signatures where req.body == nil {
                guard let provided = typeEnv.lookupMethod(typeName: typeName, methodName: req.name) else {
                    try report(
                        TypeError.traitRequirementNotSatisfied(
                            typeName: typeName, traitName: traitName, methodName: req.name, location: location
                        ))
                    continue
                }
                guard implMethodIsUniversal["\(typeName).\(req.name)"] == true else {
                    try report(
                        TypeError.traitRequirementNotSatisfied(
                            typeName: typeName, traitName: traitName, methodName: req.name, location: location
                        ))
                    continue
                }
                let reqParams = traitParamsWithoutSelf(req.params, location: location).map {
                    traitSubstitutor.substitute(type: replaceSelf($0, with: typeName))
                }
                if reqParams.count != provided.params.count {
                    try report(
                        TypeError.traitMethodSignatureMismatch(
                            typeName: typeName, traitName: traitName, methodName: req.name,
                            detail: DiagnosticText("E4-008_d04", ["a0": String(describing: reqParams.count), "a1": String(describing: provided.params.count)]),
                            location: location
                        ))
                    continue
                }
                let reqKept = traitParamsDroppingSelf(req.params)
                for (i, rp) in reqKept.enumerated() where i < provided.paramCalls.count {
                    let pp = provided.paramCalls[i]
                    if rp.takesLabel != pp.takesLabel {
                        try report(
                            TypeError.traitMethodSignatureMismatch(
                                typeName: typeName, traitName: traitName, methodName: req.name,
                                detail: DiagnosticText("E4-008_d03",
                                ["a0": String(describing: i + 1)],
                                nested: ["a1": rp.takesLabel ? DiagnosticText.key("E4-008_d01") : DiagnosticText.key("E4-008_d02"),
                                         "a2": pp.takesLabel ? DiagnosticText.key("E4-008_d01") : DiagnosticText.key("E4-008_d02")]),
                                location: location
                            ))
                    }
                }
                for (i, rp) in reqParams.enumerated() {
                    let pp = provided.params[i]
                    if case .simple(let pname, _) = pp, (pname == "_" || pname == "Any") { continue }
                    if !isAssignable(actual: pp, expected: rp) {
                        try report(
                            TypeError.traitMethodSignatureMismatch(
                                typeName: typeName, traitName: traitName, methodName: req.name,
                                detail: DiagnosticText("E4-008_d05", ["a0": String(describing: i + 1), "a1": String(describing: rp.describe()), "a2": String(describing: pp.describe())]),
                                location: location
                            ))
                    }
                }
                let reqReturns = req.returnTypes.map {
                    traitSubstitutor.substitute(type: replaceSelf($0, with: typeName))
                }
                if reqReturns.count != provided.returns.count {
                    try report(
                        TypeError.traitMethodSignatureMismatch(
                            typeName: typeName, traitName: traitName, methodName: req.name,
                            detail: DiagnosticText("E4-008_d06", ["a0": String(describing: reqReturns.count), "a1": String(describing: provided.returns.count)]),
                            location: location
                        ))
                    continue
                }
                for (i, rr) in reqReturns.enumerated() {
                    let pr = provided.returns[i]
                    if !isAssignable(actual: pr, expected: rr) {
                        try report(
                            TypeError.traitMethodSignatureMismatch(
                                typeName: typeName, traitName: traitName, methodName: req.name,
                                detail: DiagnosticText("E4-008_d07", ["a0": String(describing: i + 1), "a1": String(describing: rr.describe()), "a2": String(describing: pr.describe())]),
                                location: location
                            ))
                    }
                }
            }
        }
    }

    /// 类型注解的基名：裸名与泛型特化都取外层名字，其余形状答 nil。
    private func baseTypeName(of type: TypeAnnotation) -> String? {
        switch type {
        case .simple(let name, _): return name
        case .generic(let name, _, _): return name
        default: return nil
        }
    }

    /// 约束注解拆成特征名与实参：`Collection<T>` 与裸特征名两种写法都收。
    private func traitConstraintParts(_ constraint: TypeAnnotation) -> (traitName: String, args: [TypeAnnotation]) {
        switch constraint {
        case .simple(let name, _): return (name, [])
        case .generic(let name, let args, _): return (name, args)
        default: return ("", [])
        }
    }

    /// 集合的元素类型：Array / Set 的唯一实参、Dictionary 的二元组、String 的 Char、
    /// 受 Collection 约束的泛型形参，以及实现 Collection 的用户名义类型（由 toArray 返回类型绑定）。
    private func collectionElementType(of type: TypeAnnotation) -> TypeAnnotation? {
        let loc = SourceLocation(line: 0, column: 0, fileName: "<collection>")
        switch type {
        case .simple(let name, _):
            if name == "String" { return .simple(name: "Char", location: loc) }
            // 特征实现块里的 self 以特征名出现：本体内只按 Collection 约束使用它。
            if name == "Collection" { return .simple(name: "_", location: loc) }
            if let constraint = activeGenericConstraints[name] {
                let parts = traitConstraintParts(constraint)
                if parts.traitName == "Collection" { return parts.args.first }
            }
            if typeEnv.conformanceTraits(typeName: name).contains("Collection"),
                let toArray = typeEnv.lookupMethod(typeName: name, methodName: "toArray"),
                let ret = toArray.returns.first,
                case .generic(let container, let args, _) = ret, container == "Array",
                let elem = args.first
            {
                return elem
            }
            return nil
        case .generic(let name, let args, _):
            if name == "Array" || name == "Set" || name == "Slice" {
                return args.count == 1 ? args[0] : nil
            }
            if name == "Dictionary", args.count == 2 {
                return .tuple(labels: [], elements: args, location: loc)
            }
            return nil
        default:
            return nil
        }
    }

    /// 泛型调用点的约束求解：实参类型须满足形参声明的特征约束，Collection 还核对元素类型一致。
    private func checkGenericFunctionConstraints(
        functionName: String, typeArgs: [TypeAnnotation], at location: SourceLocation
    ) throws {
        let constraints = typeEnv.genericFunctionConstraints(name: functionName)
        guard !constraints.isEmpty, let names = typeEnv.genericFunctionParamNames(name: functionName) else { return }
        var bindings: [String: TypeAnnotation] = [:]
        for (index, name) in names.enumerated() where index < typeArgs.count {
            bindings[name] = typeArgs[index]
        }
        let substitutor = TypeSubstitutor(bindings: bindings)
        for (paramName, rawConstraint) in constraints {
            guard let actual = bindings[paramName] else { continue }
            let constraint = substitutor.substitute(type: rawConstraint)
            let parts = traitConstraintParts(constraint)
            guard !parts.traitName.isEmpty else { continue }
            if parts.traitName == "Collection" {
                guard let actualElem = collectionElementType(of: actual) else {
                    let expected: DiagnosticText = parts.args.first.map { DiagnosticText("E4-001_t01", ["a0": String(describing: $0.describe())]) } ?? DiagnosticText.key("E4-001_t02")
                    try report(
                        TypeError.mismatch(expected: expected, got: .raw(actual.describe()), location: location))
                    continue
                }
                if let expectedElem = parts.args.first, actualElem.describe() != expectedElem.describe() {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText("E4-001_t09", ["a0": String(describing: expectedElem.describe())]),
                            got: DiagnosticText("E4-001_t10", ["a0": String(describing: actual.describe()), "a1": String(describing: actualElem.describe())]),
                            location: location))
                }
            } else if parts.traitName == Self.rawTraitName {
                if rawConformance().failure(for: actual) != nil {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t11"),
                            got: .raw(actual.describe()), location: location))
                }
            } else if let base = baseTypeName(of: actual),
                !typeEnv.conformsTo(typeName: base, traitName: parts.traitName)
            {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText("E4-001_t12", ["a0": String(describing: parts.traitName)]),
                        got: .raw(actual.describe()), location: location))
            }
        }
    }

    /// `稳定码` 的两条前置：只有 enum 有用例名可散列；离开 `错误` 它没有码可稳定。
    /// 单独写 `稳定码` 在特征层并不报错（标记式特征存在），语义约束只能在这一层补。
    private func checkStableCodeTrait(
        typeName: String, traits: [String], isEnum: Bool, location: SourceLocation
    ) throws {
        guard traits.contains(Self.stableCodeTraitName) else { return }
        guard isEnum else {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText.key("E4-026_r49"),
                    location: location))
            return
        }
        guard traits.contains(Self.errorTraitName) else {
            try report(
                TypeError.exportCInvalid(
                    reason: DiagnosticText.key("E4-026_r50"),
                    location: location))
            return
        }
    }

    /// 类型可接受性：结构等价优先，其次允许「枚举变体 → 联合类型」（`圆` 之于 `形状`），
    /// 泛型枚举特化（`Result<I32, ErrorValue>`）的用例名 `ok`/`err` 同样可赋值，实参精度另由下推路径校验。
    /// 裸名 case 记录：期望类型命中候选则记静态决议供运行期查表，歧义未解析则报「需限定形式」。
    private func noteBareCaseOutcome(_ expr: Expression, actual: TypeAnnotation, location: SourceLocation) throws {
        let bareName: String?
        let callLoc: SourceLocation
        let isDotForm: Bool
        switch expr {
        case .call(.identifier(let cn, _), _, let l):
            bareName = cn
            callLoc = l
            isDotForm = false
        case .identifier(let cn, let l):
            bareName = cn
            callLoc = l
            isDotForm = false
        case .call(.dotCaseRef(let cn, _), _, let l):
            bareName = cn
            callLoc = l
            isDotForm = true
        case .dotCaseRef(let cn, let l):
            bareName = cn
            callLoc = l
            isDotForm = true
        default:
            return
        }
        guard let n = bareName else { return }
        let parents = typeEnv.parentEnums(of: n)
        guard parents.count > 1 else { return }
        if case .simple(let t, _) = actual, parents.contains(t), t != n {
            BareCaseResolutionRegistry.record(callLoc, parent: t)
            return
        }
        if case .simple(let t, _) = actual, t == n {
            if isDotForm {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText("E4-001_t13", ["a0": String(describing: n), "a1": String(describing: n)]),
                        got: .raw(".\(n)"),
                        location: location
                    ))
            } else {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText("E4-001_t14", ["a0": String(describing: n)]),
                        got: .raw(n),
                        location: location
                    ))
            }
        }
    }

    /// 表达式作为「函数值」时的类型：只识具名函数标识符（`let f = 某函数`）。
    /// 推断层只查变量表与枚举用例，具名函数不在其中 ⇒ 这里补一次函数表查。
    /// 形参含未标注的 `_` 时返 nil：通配只在期望侧放行，实参侧的 `_` 无判据可用。
    private func functionValueType(of expr: Expression, location: SourceLocation) -> TypeAnnotation? {
        guard case .identifier(let name, _) = expr,
            let sig = typeEnv.lookupFunction(name: name)
        else { return nil }
        let unannotated = sig.params.contains { param in
            if case .simple(let typeName, _) = param { return typeName == "_" }
            return false
        }
        if unannotated { return nil }
        return .function(
            params: sig.params, returns: sig.returns, captured: [],
            usingIndices: sig.usingParamIndices, location: location
        )
    }

    /// 标注给出参数与返回，函数值补上自己的调用约定（哪些参数位由给定块填）。
    /// 取用位不参与类型等价，但它属于函数本身 —— 写标注不该把它切断：给定块类型在值位
    /// 无法显式构造，切断后这个变量永远调不动。
    private func annotationCarryingUsing(
        _ annotation: TypeAnnotation, from expr: Expression, location: SourceLocation
    ) -> TypeAnnotation {
        guard case .function(let params, let returns, let captured, _, let loc) = annotation,
            let usingIndices = usingIndicesInValue(of: expr, location: location)
        else { return annotation }
        return .function(
            params: params, returns: returns, captured: captured,
            usingIndices: usingIndices, location: loc
        )
    }

    /// 值的取用位：先查变量表（`var h = 取块` 的 h），再查函数表（`取块` 本身）。
    private func usingIndicesInValue(of expr: Expression, location: SourceLocation) -> Set<Int>? {
        if let inferred = inference.infer(expression: expr),
            case .function(_, _, _, let usingIndices, _) = inferred
        {
            return usingIndices
        }
        if let signature = functionValueType(of: expr, location: location),
            case .function(_, _, _, let usingIndices, _) = signature
        {
            return usingIndices
        }
        return nil
    }

    private func isAssignable(actual: TypeAnnotation, expected: TypeAnnotation) -> Bool {
        if actual.isStructurallyEquivalent(to: expected) { return true }
        // 隐式整型宽度转换（对齐解释器 leniency）：整型族（I8..I64/U8..U64）之间可互相赋值，
        // 如 I32 字面量 → I8 字段、I32 → I64。浮点与 Bool 不在集合内，`I32 → F64` 仍报 mismatch；
        // String↔I32 等异类仍走结构等价 → 报错。
        if case .simple(let aName, _) = actual,
            case .simple(let eName, _) = expected,
            isNumericPrimitive(aName), isNumericPrimitive(eName)
        {
            return true
        }
        // `Char → String` 单向加宽：两者表示同构，一个「恰含 1 个字素」的串本来就是串，故该方向恒安全。
        // 反向是窄化，不在此放行——方向性就是这条规则的全部内容；窄化入口只留 `s[i]` / `chars` / `chr`
        // 加一次显式转换，「恰含 1 个字素」的不变式因此仍归类型系统管。
        if isCharWideningTo(actual, expected) { return true }
        // 内建签名可在泛型实参位使用 `_` 通配（如 `joinWithin(t: Future<_, _>, ms: I32)`）：
        // 元素类型对内建而言无关紧要，只需锚定外层构造子与元数。顶层 `_` 早在
        // validateCallArguments 放行，此处覆盖嵌套位。
        if matchesWithWildcards(actual: actual, expected: expected) { return true }
        // nil 底值语义（varDecl 标注下推后暴露）：`Optional<Any>`（nil 构造的推断
        // 形态）可赋给任意 `Optional<T>`——none 是所有 Optional 特化的公共底值。
        if case .generic(let aName, let aArgs, _) = actual,
            aName == "Optional", aArgs.count == 1,
            case .simple(let aInner, _) = aArgs[0], aInner == "Any",
            case .generic(let eName, _, _) = expected, eName == "Optional"
        {
            return true
        }
        if case .simple(let aName, _) = actual {
            let parent = typeEnv.parentEnum(of: aName)
            if case .simple(let eName, _) = expected, parent == eName { return true }
            if case .generic(let eName, _, _) = expected, parent == eName { return true }
        }
        return false
    }

    /// 整型 primitive 判定（仅整型宽度族）：用于隐式整型宽度转换放行
    /// （I32 字面量 → I8/I16/I64 字段等），**不含浮点**——`I32 ↔ F64` 仍报 mismatch
    /// （语义测试依赖此严格性），也不含 Bool。
    private func isNumericPrimitive(_ name: String) -> Bool {
        switch name {
        case "I8", "I16", "I32", "I64", "U8", "U16", "U32", "U64":
            return true
        default:
            return false
        }
    }

    /// `as` 的可转类型面：整数与浮点标量。与 `isNumericPrimitive` 分开 —— 后者是整数字面量
    /// 的贴合判定，含浮点会放宽别处既有规则。指针与整数互转只在 unsafe 内成立，本版未接入。
    private func isCastableAnnotation(_ annotation: TypeAnnotation) -> Bool {
        guard case .simple(let name, _) = annotation else { return false }
        switch name {
        case "I8", "I16", "I32", "I64", "U8", "U16", "U32", "U64", "F32", "F64":
            return true
        default:
            return false
        }
    }

    /// `Char → String` 的单向加宽判定（`actual` 是实参侧、`expected` 是期望侧）。
    /// 只认这一个方向：反向由调用方判为窄化并拒绝，判据见 `isAssignable` 内的说明。
    private func isCharWideningTo(_ actual: TypeAnnotation, _ expected: TypeAnnotation) -> Bool {
        guard case .simple(let aName, _) = actual, aName == charTypeName,
            case .simple(let eName, _) = expected, eName == stringTypeName
        else { return false }
        return true
    }

    /// 二元运算的左右类型是否构成 `Char` / `String` 相容对。与 `isCharWideningTo` 的单向不同，
    /// 此处对称——`c + s` 与 `s + c` 同为合法。结果类型取 `String` 面而不管谁宽（见 `TypeInference`
    /// 的 `+` 分支）：否则 `c + c` 这类多字素结果就会绕开 `Char` 的「恰含 1 个字素」不变式。
    private func isCharStringPair(_ lhs: String, _ rhs: String) -> Bool {
        (lhs == charTypeName && rhs == stringTypeName) || (lhs == stringTypeName && rhs == charTypeName)
    }

    /// 两个内建标量名。集中一处，避免字面量散落。
    private var charTypeName: String { "Char" }
    private var stringTypeName: String { "String" }
    /// C 面的不透明句柄名。它不是 Pini 的通用类型：只在 `[..::foreign]` 与 `::c` 签名里成立。
    private var stringHandleTypeName: String { "StringHandle" }

    /// `_` / `Any` 通配的逐位匹配：仅当 `expected` 中出现通配位时才可能放行，
    /// 其余情形返回 false 交回原有结构等价路径（零回归）。
    private func matchesWithWildcards(actual: TypeAnnotation, expected: TypeAnnotation) -> Bool {
        if case .simple(let eName, _) = expected, eName == "_" || eName == "Any" {
            return true
        }
        switch (actual, expected) {
        case (.simple(let aName, _), .simple(let eName, _)):
            return aName == eName
        case (.generic(let aName, let aParams, _), .generic(let eName, let eParams, _)):
            guard aName == eName, aParams.count == eParams.count else { return false }
            for (a, e) in zip(aParams, eParams) where !matchesWithWildcards(actual: a, expected: e) {
                return false
            }
            return true
        default:
            return false
        }
    }

    /// 期望类型下推：`expr` 是「期望枚举类型的用例构造」时，按特化后的关联参数类型逐一校验实参
    /// 并返回 true（调用方跳过通用结构等价比对）。覆盖 `ok(v)`/`err(e)`（期望 `Result<T, E>`，
    /// 用 `T`/`E` 特化）、`圆(半径)`（期望 `形状`）与无关联值的 `none`；不匹配该模式返回 false。
    private func refineEnumCaseConstruction(expr: Expression, expected: TypeAnnotation) throws -> Bool {
        let caseName: String
        var args: [CallArgument] = []
        let location: SourceLocation

        switch expr {
        case .call(.dotCaseRef(let n, _), let arguments, let loc):
            // 点号构造（成员意图）：不经局部环境——前导点已声明成员归属，
            // 无同名变量遮蔽问题（与裸名构造的遮蔽守卫相反）。
            caseName = n
            args = arguments
            location = loc
        case .call(let callee, let arguments, let loc):
            guard case .identifier(let n, _) = callee else { return false }
            caseName = n
            args = arguments
            location = loc
        case .identifier(let n, let loc):
            // 无关联值用例仅当其确为枚举用例、且当前作用域没有同名变量遮蔽时才走此路径
            guard typeEnv.lookupVariable(name: n) == nil else { return false }
            caseName = n
            location = loc
        case .dotCaseRef(let n, let loc):
            caseName = n
            location = loc
        default:
            return false
        }

        // 裸名 case 消歧（静态收敛版）：期望类型命中的候选枚举优先；仅全局唯一时退回单值反查
        let caseCandidates = typeEnv.parentEnums(of: caseName)
        var refinedParent: String? = nil
        switch expected {
        case .simple(let eName, _): if caseCandidates.contains(eName) { refinedParent = eName }
        case .generic(let eName, _, _): if caseCandidates.contains(eName) { refinedParent = eName }
        default: break
        }
        if refinedParent == nil {
            refinedParent = caseCandidates.count == 1 ? caseCandidates[0] : typeEnv.parentEnum(of: caseName)
        }
        guard let parent = refinedParent else { return false }
        if caseCandidates.count > 1, refinedParent != nil {
            switch expr {
            case .call, .dotCaseRef:
                // .call 为既有行为；点号无实参形态同样登记——成员意图的期望决议须让运行期可见
                BareCaseResolutionRegistry.record(location, parent: parent)
            default:
                break  // 裸标识符形态维持既有行为（不登记）
            }
        }

        // arity（关联参数个数）已由 checkExpression → checkEnumCaseConstruction 统一校验（与期望类型无关），
        // 此处不再重复，避免双重报错。本函数仅补充「泛型枚举特化类型」下的逐参数类型比对：
        // 非泛型枚举的基础类型比对已由 checkEnumCaseConstruction 完成。
        switch expected {
        case .generic(let eName, let typeArgs, _) where eName == parent:
            guard
                let fields = typeEnv.lookupSpecializedEnumCase(
                    typeName: parent, typeArgs: typeArgs, caseName: caseName
                )
            else { return true }  // 泛型实参个数不符等：已由注解校验路径覆盖，此处不重复报错
            for (i, arg) in args.enumerated() where i < fields.count {
                guard let actual = inference.infer(expression: arg.expression) else { continue }
                if !isAssignable(actual: actual, expected: fields[i]) {
                    try report(
                        TypeError.mismatch(
                            expected: .raw(fields[i].describe()),
                            got: .raw(actual.describe()),
                            location: location
                        ))
                }
            }
            return true
        default:
            return false
        }
    }

    /// 枚举用例构造的 arity **始终**校验，与有无期望类型上下文无关；基础类型比对仅对非泛型枚举做，
    /// 泛型枚举的字段类型是占位符（如 `T`），比对无意义，留待 `refineEnumCaseConstruction` 在下推
    /// 路径校验以免误报。`parent == nil` 时经 `typeEnv.parentEnum(of:)` 反查父枚举，否则按 (父, case) 查。
    private func checkEnumCaseConstruction(
        parent: String?, caseName: String, args: [CallArgument], location: SourceLocation
    ) throws {
        if parent == nil, let info = typeEnv.constantEnumInfo(name: caseName) {
            guard args.count == 1 else {
                try report(
                    TypeError.argumentCountMismatch(expected: 1, got: args.count, location: location))
                return
            }
            let argument = args[0]
            guard let actual = inference.infer(expression: argument.expression) else { return }
            let expected = TypeAnnotation.simple(name: info.underlying, location: location)
            if !isAssignable(actual: actual, expected: expected) {
                try report(
                    TypeError.mismatch(
                        expected: .raw(info.underlying), got: .raw(actual.describe()), location: location))
            }
            return
        }
        let resolvedParent: String?
        if let p = parent {
            resolvedParent = p
        } else {
            resolvedParent = typeEnv.parentEnum(of: caseName)
        }
        guard let parent = resolvedParent else { return }
        // 裸名 case 消歧（静态收敛版）：同名 case 跨枚举歧义时，不得按单一猜测父枚举做 arity/类型校验
        // （E4-005 错误参量数即由此而来）；退化为「拟合任一候选即放行」，精度交由
        // refineEnumCaseConstruction（期望类型下推）与运行时动态消歧承担。
        let caseCandidates = typeEnv.parentEnums(of: caseName)
        if caseCandidates.count > 1 {
            var fitsSome = false
            for cand in caseCandidates {
                let total = typeEnv.lookupEnumCaseFields(enumName: cand, caseName: caseName)?.count ?? 0
                if args.count == total { fitsSome = true; break }
            }
            if !fitsSome {
                try report(
                    TypeError.argumentCountMismatch(
                        expected: args.count, got: args.count, location: location
                    ))
            }
            return
        }
        // 枚举用例构造按位置对位：实参可写标签（调用点装饰），不校验与声明名对应。
        let fields = typeEnv.lookupEnumCaseFields(enumName: parent, caseName: caseName) ?? []
        let total = fields.count
        guard args.count == total else {
            try report(
                TypeError.argumentCountMismatch(
                    expected: total, got: args.count, location: location
                ))
            return
        }
        // 泛型枚举的关联值类型为占位符（如 `T`），基础比对会误报；类型校验交由
        // refineEnumCaseConstruction 在期望特化类型下推路径处理。
        if typeEnv.genericEnumParamCount(name: parent) == nil {
            for (i, arg) in args.enumerated() {
                // 裸名 case 消歧（实参位补全）：以字段声明类型作期望——嵌套 case 构造的歧义名由此消歧；
                // 不线程期望则嵌套歧义名一律推断失败。
                guard let actual = inference.infer(expression: arg.expression, expected: fields[i]) else { continue }
                try noteBareCaseOutcome(arg.expression, actual: actual, location: location)
                if !isAssignable(actual: actual, expected: fields[i]) {
                    try report(
                        TypeError.mismatch(
                            expected: .raw(fields[i].describe()),
                            got: .raw(actual.describe()),
                            location: location
                        ))
                }
            }
        }
    }

    private func checkEnumCaseConstruction(
        calleeName: String, args: [CallArgument], location: SourceLocation
    ) throws {
        try checkEnumCaseConstruction(parent: nil, caseName: calleeName, args: args, location: location)
    }

    /// 集合字面量的期望类型下推：标注只做检查，内建签名契约不动。与 `refineEnumCaseConstruction`
    /// 同轨——形态匹配则逐元素校验（推断 + isAssignable），不符报 mismatch 并返回 true；不匹配返回
    /// false 走原路径。通配元素类型（`_` / `Any`）放行，覆盖 `[T]` / `{T,}` / `{K: V,}` 三族。
    private func refineCollectionLiteral(expr: Expression, expected: TypeAnnotation, location: SourceLocation) throws -> Bool {
        // 元素级校验助手：单值对期望元素类型
        func checkElement(_ elem: Expression, expected elementType: TypeAnnotation) throws -> Bool {
            guard let actual = inference.infer(expression: elem, expected: elementType) else { return true }
            try noteBareCaseOutcome(elem, actual: actual, location: location)
            if !isAssignable(actual: actual, expected: elementType) {
                try report(
                    TypeError.mismatch(
                        expected: .raw(elementType.describe()),
                        got: .raw(actual.describe()),
                        location: location
                    ))
                return false
            }
            return true
        }
        // 通配元素类型放行（`_` / `Any`：内建签名通配与 Any 顶型语义）
        func isWildcard(_ t: TypeAnnotation) -> Bool {
            if case .simple(let n, _) = t { return n == "_" || n == "Any" }
            return false
        }
        switch (expr, expected) {
        case (.arrayLiteral(let elements, _), .generic(let name, let typeArgs, _))
        where name == "Array" && typeArgs.count == 1 && !isWildcard(typeArgs[0]):
            for elem in elements {
                _ = try checkElement(elem, expected: typeArgs[0])
            }
            return true
        case (.dictionaryLiteral(let entries, _), .generic(let name, let typeArgs, _))
        where name == "Dictionary" && typeArgs.count == 2 && !isWildcard(typeArgs[0]) && !isWildcard(typeArgs[1]):
            for entry in entries {
                _ = try checkElement(entry.key, expected: typeArgs[0])
                _ = try checkElement(entry.value, expected: typeArgs[1])
            }
            return true
        case (.setLiteral(let elements, _), .generic(let name, let typeArgs, _))
        where name == "Set" && typeArgs.count == 1 && !isWildcard(typeArgs[0]):
            for elem in elements {
                _ = try checkElement(elem, expected: typeArgs[0])
            }
            return true
        default:
            return false
        }
    }

    /// `using` 形参的位置集合，与 `IRLowererSignatureInfo` 的同名字段是同一口径的两份：都按
    /// 「实参个数 == 形参个数 − using 个数」判省略式，并把实参按非 using 形参逐位对上。
    /// 一份判合法、一份真插入实参，口径不同步就会在 check 通过之后于降载层报错。
    private static func usingParamIndices(of params: [Parameter]) -> Set<Int> {
        Set(params.enumerated().filter { $0.element.isUsing }.map { $0.offset })
    }

    /// 导入模块的 public 声明进类型环境：语义层只判名字，类型层不登记结构、方法与签名，
    /// 导入类型的字段访问与构造会静默退化成 Any。显式别名同样登记——它只关掉裸名可见性，
    /// 限定写法 `别名.符号` 仍要按裸名查到同一份签名，名字解析不因此多一套表。
    private func registerImportedDeclarations(_ modules: [Module]) {
        for module in modules {
            for imp in module.imports {
                let dir = (imp.location.fileName as NSString).deletingLastPathComponent
                guard
                    let loaded = try? ModuleDependencyLoader.shared.load(
                        packagePath: imp.packagePath, relativeTo: dir)
                else { continue }
                guard loadedImportRoots.insert(loaded.rootPath).inserted else { continue }
                writeSelfAnalysis.merge(WriteSelfAnalysis(declarations: loaded.declarations))
                var extensions: [TopLevelDecl] = []
                for decl in loaded.declarations {
                    if case .implDecl(let ext) = decl {
                        if loaded.publicSymbols.contains(ext.targetType) {
                            extensions.append(decl)
                        }
                        continue
                    }
                    guard let name = ModuleDependencyLoader.declName(decl),
                        loaded.publicSymbols.contains(name), name != "main"
                    else { continue }
                    registerTopLevelDeclSignature(decl)
                }
                for decl in extensions { registerTopLevelDeclSignature(decl) }
            }
        }
    }

    private func registerTopLevelDeclSignature(_ decl: TopLevelDecl) {
        let loc = SourceLocation(line: 0, column: 0, fileName: "")
        switch decl {
        case .funcDecl(let f):
            // 保留形参个数（即使未标注类型也用 "_" 哨兵占位），以保证参数个数校验不因缺省类型而失真
            let paramTypes = f.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: f.location) }
            // `=>` 函数的签名返回类型为 Future<T, Error>（`=> T` 是语法糖）
            let returnTypes = TypeChecker.signatureReturns(of: f)
            // 登记并发进程的形参名，供任务隔离检查在报错时指名道姓
            if f.isAsync { asyncFunctionParamNames[f.name] = f.params.map { $0.name } }
            let paramCalls = Self.paramCalls(of: f.params, at: f.location)
            if !f.genericParams.isEmpty {
                // 泛型函数按模板注册，供调用点以 T 占位做通配比对（端到端）。
                var constraints: [String: TypeAnnotation] = [:]
                for param in f.genericParams {
                    if let constraint = param.constraint {
                        constraints[param.name] = constraint
                    }
                }
                typeEnv.defineGenericFunction(
                    name: f.name,
                    genericParams: f.genericParams.map { $0.name },
                    constraints: constraints,
                    params: paramTypes,
                    returns: returnTypes,
                    paramCalls: paramCalls
                )
            } else {
                typeEnv.defineFunction(
                    name: f.name, params: paramTypes, returns: returnTypes,
                    returnLabels: TypeChecker.signatureReturnLabels(of: f),
                    usingParamIndices: TypeChecker.usingParamIndices(of: f.params),
                    paramCalls: paramCalls
                )
            }
            // 回调候选表：只收顶层、非泛型、非 `::test`、非 `main` 的自由函数。
            // `main` 是进程入口，C 侧回调它没有意义；`::test` 不进发布面。
            if f.genericParams.isEmpty, !f.modifiers.contains("test"), f.name != "main" {
                callbackFunctions[f.name] = (
                    params: paramTypes, returns: returnTypes,
                    usingIndices: TypeChecker.usingParamIndices(of: f.params)
                )
            }
        case .structDecl(let s):
            structTypeNames.insert(s.name)
            typeFieldsByName[s.name] = s.fields.map { ($0.name, $0.typeAnnotation ?? .simple(name: "_", location: $0.location)) }
            if !s.genericParams.isEmpty {
                let fieldInfos = s.fields.map { (name: $0.name, type: $0.typeAnnotation) }
                let methodInfos = s.methods.map {
                    (
                        name: $0.name,
                        params: $0.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: loc) },
                        returns: $0.returnTypes,
                        paramCalls: TypeChecker.paramCalls(of: $0.params, at: $0.location)
                    )
                }
                typeEnv.defineGenericStruct(
                    name: s.name,
                    genericParams: s.genericParams.map { $0.name },
                    fields: fieldInfos,
                    methods: methodInfos
                )
            } else {
                let fieldInfos = s.fields.map { (name: $0.name, type: $0.typeAnnotation) }
                typeEnv.defineStruct(name: s.name, fields: fieldInfos)
                for method in s.methods {
                    let paramTypes = method.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: loc) }
                    registerMethodSignature(method, typeName: s.name, paramTypes: paramTypes)
                    if method.isAsync { asyncMethodParamNames["\(s.name).\(method.name)"] = method.params.map { $0.name } }
                }
                registerTraitMethods(for: s.name, traits: s.traits, location: loc)
            }
        case .objectDecl(let o):
            referenceTypeNames.insert(o.name)
            typeFieldsByName[o.name] = o.fields.map { ($0.name, $0.typeAnnotation ?? .simple(name: "_", location: $0.location)) }
            if !o.genericParams.isEmpty {
                let fieldInfos = o.fields.map { (name: $0.name, type: $0.typeAnnotation) }
                let methodInfos = o.methods.map {
                    (
                        name: $0.name,
                        params: $0.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: loc) },
                        returns: $0.returnTypes,
                        paramCalls: TypeChecker.paramCalls(of: $0.params, at: $0.location)
                    )
                }
                typeEnv.defineGenericStruct(
                    name: o.name,
                    genericParams: o.genericParams.map { $0.name },
                    fields: fieldInfos,
                    methods: methodInfos
                )
            } else {
                let fieldInfos = o.fields.map { (name: $0.name, type: $0.typeAnnotation) }
                typeEnv.defineStruct(name: o.name, fields: fieldInfos)
                for method in o.methods {
                    let paramTypes = method.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: loc) }
                    registerMethodSignature(method, typeName: o.name, paramTypes: paramTypes)
                    if method.isAsync { asyncMethodParamNames["\(o.name).\(method.name)"] = method.params.map { $0.name } }
                }
                registerTraitMethods(for: o.name, traits: o.traits, location: loc)
            }
        case .givenDecl(let g):
            givenTypeNames.insert(g.name)
            // 给定块与对象同规注册（字段表 / 类型环境 / `实现: T` 的方法）。
            //  注意  不登记 `referenceTypeNames`：值 / 引用语义尚未裁定，只落声明面，
            // 不预设语义（登记与否会改变构造与赋值的行为）。
            typeFieldsByName[g.name] = g.fields.map { ($0.name, $0.typeAnnotation ?? .simple(name: "_", location: $0.location)) }
            if !g.genericParams.isEmpty {
                let fieldInfos = g.fields.map { (name: $0.name, type: $0.typeAnnotation) }
                let methodInfos = g.methods.map {
                    (
                        name: $0.name,
                        params: $0.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: loc) },
                        returns: $0.returnTypes,
                        paramCalls: TypeChecker.paramCalls(of: $0.params, at: $0.location)
                    )
                }
                typeEnv.defineGenericStruct(
                    name: g.name,
                    genericParams: g.genericParams.map { $0.name },
                    fields: fieldInfos,
                    methods: methodInfos
                )
            } else {
                let fieldInfos = g.fields.map { (name: $0.name, type: $0.typeAnnotation) }
                typeEnv.defineStruct(name: g.name, fields: fieldInfos)
                for method in g.methods {
                    let paramTypes = method.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: loc) }
                    registerMethodSignature(method, typeName: g.name, paramTypes: paramTypes)
                    if method.isAsync { asyncMethodParamNames["\(g.name).\(method.name)"] = method.params.map { $0.name } }
                }
                registerTraitMethods(for: g.name, traits: g.traits, location: loc)
            }
        case .enumDecl(let e):
            // 注册判别联合：将各用例的关联参数类型存入类型环境，
            // 供 variant→union 可赋值性校验与 match 模式绑定类型注入使用。
            if let info = validateConstantEnum(e) {
                typeEnv.defineConstantEnum(info)
            }
            var caseMap: [String: [TypeAnnotation]] = [:]
            for c in e.cases {
                caseMap[c.name] = c.associatedParams.map { $0.type }
            }
            if !e.genericParams.isEmpty {
                // 泛型枚举按模板注册，实例化由特化路径完成。
                typeEnv.defineGenericEnum(
                    name: e.name,
                    genericParams: e.genericParams.map { $0.name },
                    cases: caseMap
                )
            } else {
                typeEnv.defineEnum(name: e.name, cases: caseMap)
            }
            if !e.traits.isEmpty {
                registerTraitMethods(for: e.name, traits: e.traits, location: e.location)
            }
        case .traitDecl(let t):
            typeEnv.defineTrait(name: t.name, trait: t)
        case .implDecl(let x):
            // 实现块的方法注册到目标类型，与类型自身声明的方法同等对待。
            registerImplMethods(x)
        case .foreignDecl(let fd):
            // 一条外部符号要么是函数、要么是数据：种类由类型决定，两张表分开登记。
            for symbol in fd.symbols {
                foreignSymbolNames.insert(symbol.name)
                if symbol.isFunction {
                    typeEnv.defineFunction(
                        name: symbol.name, params: symbol.paramTypes, returns: symbol.returnTypes,
                        isVariadic: symbol.isVariadic)
                } else {
                    typeEnv.defineForeignData(name: symbol.name, type: symbol.annotation)
                    if symbol.flags.contains("readonly") {
                        readonlyForeignData.insert(symbol.name)
                    }
                    if symbol.flags.contains("macro") {
                        macroForeignNames.insert(symbol.name)
                        if macroDeclarationLocations[symbol.name] == nil {
                            macroDeclarationLocations[symbol.name] = symbol.location
                        }
                    }
                }
            }
        case .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    // MARK: - `*T` 的 C 兼容性校验（ARC 隔离）

    /// 遍历声明的全部类型注解并校验 `*T` 元素 C 兼容性。
    private func validateDeclPointerTypes(_ decl: TopLevelDecl) throws {
        switch decl {
        case .structDecl(let s):
            for f in s.fields { try validatePointerAnnotations(f.typeAnnotation) }
            for m in s.methods { try validateFuncDeclPointerTypes(m) }
        case .objectDecl(let o):
            for f in o.fields { try validatePointerAnnotations(f.typeAnnotation) }
            for m in o.methods { try validateFuncDeclPointerTypes(m) }
        case .enumDecl(let e):
            for c in e.cases {
                for ap in c.associatedParams { try validatePointerAnnotations(ap.type) }
            }
            for m in e.methods { try validateFuncDeclPointerTypes(m) }
        case .funcDecl(let f):
            try validateFuncDeclPointerTypes(f)
        case .traitDecl(let t):
            for sig in t.signatures { try validateFuncDeclPointerTypes(sig) }
        case .implDecl(let x):
            for m in x.methods { try validateFuncDeclPointerTypes(m) }
        case .foreignDecl:
            // 导入面的闭合表（`FFIType.resolve`）判的是同一件事，且码更精确，这里不再插手。
            break
        case .givenDecl(let g):
            // 给定块字段与对象字段同规过 `*T` C 兼容校验。
            for f in g.fields { try validatePointerAnnotations(f.typeAnnotation) }
            for m in g.methods { try validateFuncDeclPointerTypes(m) }
        case .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    private func validateFuncDeclPointerTypes(_ f: FuncDecl) throws {
        for p in f.params {
            if let ta = p.typeAnnotation { try validatePointerAnnotations(ta) }
        }
        for r in f.returnTypes { try validatePointerAnnotations(r) }
    }

    /// 递归校验一个类型注解内的所有 `*T`：元素须是白名单标量或另一层指针，
    /// 禁 object（ARC 隔离）。
    private func validatePointerAnnotations(_ annotation: TypeAnnotation) throws {
        switch annotation {
        case .pointer(let element, let loc):
            try validatePointerAnnotations(element)
            if let failure = pointerTargetFailure(in: element) {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t15"),
                        got: pointerTargetMessage(element: element, failure: failure),
                        location: loc
                    ))
            }
        case .tuple(_, let elements, _):
            for e in elements { try validatePointerAnnotations(e) }
        case .generic(let name, let params, let typeLocation):
            if name == "Chan", let element = params.first {
                try validateChanElement(element, location: typeLocation)
            }
            for p in params { try validatePointerAnnotations(p) }
        case .function(let params, let returns, _, _, _):
            for p in params { try validatePointerAnnotations(p) }
            for r in returns { try validatePointerAnnotations(r) }
        case .simple, .qualified:
            break
        }
    }

    /// 通道元素边界：元素类型（含字段 / 容器 / 元组 / 泛型实参递归）不得含 `object`。
    /// 通道句柄是 inert 句柄，可作不透明值跨任务传递；若元素含 `object`，它就成共享可变引用的旁路。
    private func validateChanElement(_ element: TypeAnnotation, location: SourceLocation) throws {
        var visiting: Set<String> = []
        if let leaked = escapingReferenceType(in: element, visiting: &visiting) {
            try report(
                TypeError.chanElementNotShareable(
                    type: leaked, element: element.describe(), location: location))
        }
    }

    /// `*T` 目标不合格的三类情形：换目标（ARC 对象 / 含 object）、聚合未落地、或认名字。
    private enum PointerTargetFailure {
        /// 目标是 object。
        case arcObject(name: String)
        /// 目标含 object（自身为复合类型，经字段、容器、元组或泛型实参携带）。
        case containsObject(name: String, leaked: String)
        /// Raw 成立但表示未落地：聚合值指针尚未实现。
        case rawWithoutRepresentation(name: String)
        /// 名字本身作不了目标：未登记、宽度不在 IR、有运行时表示、已是句柄。
        case notRepresentable(name: String, reason: DiagnosticText, displayName: DiagnosticText? = nil)
    }

    /// `*T` 目标成立当且仅当它是白名单里的标量、合法常量枚举或另一层指针；其余形状一律不合格。
    /// 对象禁令看整个结构：自身是 object 或经字段、容器、元组与泛型实参携带都拒。
    private func pointerTargetFailure(in type: TypeAnnotation) -> PointerTargetFailure? {
        var visiting: Set<String> = []
        switch type {
        case .simple(let name, _), .qualified(_, let name, _):
            if CPointerTarget.scalarNames.contains(name) { return nil }
            if let info = typeEnv.constantEnumInfo(name: name) {
                if CPointerTarget.scalarNames.contains(info.underlying),
                    typeEnv.conformsTo(typeName: name, traitName: Self.rawTraitName)
                {
                    return nil
                }
                return .notRepresentable(
                    name: name, reason: DiagnosticText("E4-001_r01", ["a0": String(describing: name)]))
            }
            if referenceTypeNames.contains(name) { return .arcObject(name: name) }
            if let leaked = escapingReferenceType(in: type, visiting: &visiting) {
                return .containsObject(name: name, leaked: leaked)
            }
            if rawConformance().failure(for: type) == nil {
                return .rawWithoutRepresentation(name: name)
            }
            return .notRepresentable(
                name: name, reason: CPointerTarget.rejection(for: name) ?? DiagnosticText.key("E4-028_r05"))
        case .pointer:
            return nil
        case .function:
            return .notRepresentable(
                name: "函数类型", reason: DiagnosticText.key("E4-001_r02"), displayName: DiagnosticText.key("E4-001_r03"))
        case .tuple, .generic:
            if let leaked = escapingReferenceType(in: type, visiting: &visiting) {
                return .containsObject(name: type.describe(), leaked: leaked)
            }
            if rawConformance().failure(for: type) == nil {
                return .rawWithoutRepresentation(name: type.describe())
            }
            return .notRepresentable(
                name: type.describe(), reason: DiagnosticText.key("E4-001_r04"))
        }
    }

    /// 失败原因的成句。点名出问题的那个名字：嵌套位（`[*Foo]`）里只报外层拼写等于没说。
    private func pointerTargetMessage(
        element: TypeAnnotation, failure: PointerTargetFailure
    ) -> DiagnosticText {
        let target = element.describe()
        switch failure {
        case .arcObject(let name):
            return DiagnosticText("E4-001_r05", ["a0": String(describing: name)])
        case .containsObject(let name, let leaked):
            return DiagnosticText("E4-001_r09", ["a0": String(describing: name), "a1": String(describing: leaked)])
        case .rawWithoutRepresentation(let name):
            return DiagnosticText("E4-001_r06", ["a0": String(describing: name)])
        case .notRepresentable(let name, let reason, let displayName):
            if target == name, typeEnv.constantEnumInfo(name: name) == nil,
                let sentence = CPointerTarget.sentence(for: name) { return sentence }
            return DiagnosticText("E4-001_r07",
                ["a0": String(describing: target)], nested: ["a1": displayName ?? .raw(name), "a2": reason])
        }
    }

    /// 形参的调用面：名字、标签要求与声明位置。内建与外部函数不走这里，留空即豁免标签判据。
    /// 标准库前奏与内建同一面：它的声明位置是虚拟文件名，调用点不判标签。
    private static func paramCalls(
        of params: [Parameter], at location: SourceLocation
    ) -> [TypeEnvironment.ParamCallInfo] {
        if location.fileName.hasPrefix("<") { return [] }
        return params.map {
            TypeEnvironment.ParamCallInfo(
                name: $0.name, takesLabel: $0.takesLabel,
                declFile: location.fileName, declLine: location.line)
        }
    }

    private func registerMethodSignature(
        _ method: FuncDecl,
        typeName: String,
        paramTypes: [TypeAnnotation]
    ) {
        let usingIndices = TypeChecker.usingParamIndices(of: method.params)
        let calls = Self.paramCalls(of: method.params, at: method.location)
        if method.modifiers.contains("own") {
            typeEnv.defineOwnMethod(
                typeName: typeName, methodName: method.name, params: paramTypes,
                returns: method.returnTypes, returnLabels: method.returnLabels,
                usingParamIndices: usingIndices, paramCalls: calls
            )
        } else {
            typeEnv.defineMethod(
                typeName: typeName, methodName: method.name, params: paramTypes,
                returns: method.returnTypes, returnLabels: method.returnLabels,
                usingParamIndices: usingIndices, paramCalls: calls
            )
        }
    }

    /// 把实现块方法注册进目标类型的方法表（struct/object/enum 统一走 defineMethod）。
    /// 目标类型必须已注册（实现块与其类型同文件、声明顺序由「数据与逻辑分离」保证类型在前）。
    private func registerImplMethods(_ x: ImplDecl) {
        let isUniversal = x.kind == .universalImpl
        for method in x.methods {
            let paramTypes = method.params.map { $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: method.location) }
            registerMethodSignature(method, typeName: x.targetType, paramTypes: paramTypes)
            implMethodIsUniversal["\(x.targetType).\(method.name)"] = isUniversal
            if method.isAsync { asyncMethodParamNames["\(x.targetType).\(method.name)"] = method.params.map { $0.name } }
        }
        // 通用实现块头 `[[名::impl 特征+特征]]` 声明的遵循登记进类型环境。
        if !x.conformsTraits.isEmpty {
            registerTraitMethods(for: x.targetType, traits: x.conformsTraits, location: x.location)
        }
        // 目标为特征：方法追加进特征签名（抽象签名与默认实现并存），供 conformance 校验可见。
        // 特征实现块 `<<T>>` 与通用实现块 `[[T]]` 在这一层同归，块形差异已在目标比对时判过。
        if x.kind == .traitImpl || x.kind == .universalImpl, let trait = typeEnv.lookupTrait(name: x.targetType) {
            let merged = TraitDecl(
                name: trait.name,
                genericParams: trait.genericParams,
                signatures: trait.signatures + x.methods,
                location: trait.location
            )
            typeEnv.defineTrait(name: x.targetType, trait: merged)
        }
    }

    /// 实现块目标的实际类别：块形收受面与「签名有没有体」都按它判。
    /// 类型层把 struct / object / 给定块都注册成 `defineStruct`，故类别靠上面三个名字集合分辨。
    private enum ImplTargetKind {
        case structure
        case objectType
        case enumeration
        case givenBlock
        case builtin
        case trait
        /// 已登记但未细分的名义类型（泛型枚举模板等）：通用形收，定形不收。
        case nominalOther
        case unresolved
    }

    private func implTargetKind(_ name: String) -> ImplTargetKind {
        if typeEnv.lookupTrait(name: name) != nil { return .trait }
        if structTypeNames.contains(name) { return .structure }
        if referenceTypeNames.contains(name) { return .objectType }
        if typeEnv.isEnum(name: name) { return .enumeration }
        if givenTypeNames.contains(name) { return .givenBlock }
        if TypeChecker.builtinTypesWithMembers.contains(name) { return .builtin }
        if typeEnv.isNominalType(name: name) { return .nominalOther }
        return .unresolved
    }

    /// 实现块形的源码写法，报错时原样回显。
    private func implBlockSpelling(_ x: ImplDecl) -> String {
        if let header = x.header {
            var text = "[[\(x.targetType)|\(header.rawValue)"
            if !x.conformsTraits.isEmpty { text += " " + x.conformsTraits.joined(separator: "+") }
            return text + "]]"
        }
        switch x.kind {
        case .structImpl: return "((\(x.targetType)))"
        case .objectImpl: return "{{\(x.targetType)}}"
        case .universalImpl: return "[[\(x.targetType)]]"
        case .traitImpl: return "<<\(x.targetType)>>"
        }
    }

    /// 块形的收受面：每形只收本形目标，面外的目标一律排异。
    /// `(( ))` 收结构、`{{ }}` 收对象、`<< >>` 收特征；`[[ ]]` 是通用形，六类目标都在面内。
    private func implFormAccepts(_ kind: ImplDecl.Kind, target: ImplTargetKind) -> Bool {
        switch kind {
        case .structImpl: return target == .structure
        case .objectImpl: return target == .objectType
        case .traitImpl: return target == .trait
        case .universalImpl: return true
        }
    }

    /// 按收受面排异：面外的目标、面外的签名形态都在落点处拒掉，不必再查别的东西。
    /// 未登记的通用形目标留待归并层报「无法归并」；无体成员只有特征收得下。
    private func admitImpl(_ x: ImplDecl) throws {
        let target = implTargetKind(x.targetType)
        // 目标必须在场：实现块没有可挂的地方，比「归并不了」更早说清楚。
        guard target != .unresolved else {
            throw TypeError.undefined(name: x.targetType, location: x.location)
        }
        guard implFormAccepts(x.kind, target: target) else {
            throw TypeError.implFormRejectsTarget(
                block: implBlockSpelling(x), location: x.location)
        }
        // 特征遵循列表只允许出现在通用实现块 `[[名::impl ...]]` 上，且目标须是类型（特征自身不遵循特征）。
        if !x.conformsTraits.isEmpty && (x.kind != .universalImpl || target == .trait) {
            throw TypeError.implFormRejectsTarget(
                block: implBlockSpelling(x), location: x.location)
        }
        guard target != .trait else { return }
        for method in x.methods where method.body == nil {
            throw TypeError.abstractMemberOutsideTrait(
                targetType: x.targetType, methodName: method.name, location: method.location)
        }
    }

    // MARK: - 声明检查

    /// 析构成员：`deinit` 只挂在对象类型上，零形参、零返回、不同步，每个类型至多一个。
    /// 形状不合格时释放胶水会按错的原型调用它，故在声明处拦下，不进 IR。
    private func checkLifecycleMember(_ method: FuncDecl, owner: String) throws {
        guard method.name == "deinit" else { return }
        guard referenceTypeNames.contains(owner) else {
            throw TypeError.lifecycleShapeInvalid(
                reason: DiagnosticText("E4-040_r01", ["a0": String(describing: owner)]), location: method.location)
        }
        guard method.params.isEmpty else {
            throw TypeError.lifecycleShapeInvalid(
                reason: DiagnosticText.key("E4-040_r02"), location: method.location)
        }
        guard method.returnTypes.isEmpty else {
            throw TypeError.lifecycleShapeInvalid(
                reason: DiagnosticText.key("E4-040_r03"), location: method.location)
        }
        guard !method.isAsync else {
            throw TypeError.lifecycleShapeInvalid(
                reason: DiagnosticText.key("E4-040_r04"), location: method.location)
        }
        guard lifecycleOwners.insert(owner).inserted else {
            throw TypeError.lifecycleShapeInvalid(
                reason: DiagnosticText("E4-040_r05", ["a0": String(describing: owner)]), location: method.location)
        }
    }

    private func checkTopLevelDecl(_ decl: TopLevelDecl) throws {
        try flushConstantEnumErrors()
        // `StringHandle` 只在 C 面上成立；这一条先跑，免得它在普通函数体里留下一个不可解释的类型。
        try rejectStringHandleOutsideCFace(decl)
        // `*T` 目标须为 Raw 且当前有表示（标量 / 常量枚举 / 另一层指针）；禁 object 与未落地聚合。
        // 此时 register 已完成，类型表完整。
        try validateDeclPointerTypes(decl)
        switch decl {
        case .funcDecl(let f):
            try checkFuncBody(f)
        case .structDecl(let s):
            for method in s.methods {
                try checkLifecycleMember(method, owner: s.name)
                try checkFuncBody(method, fields: s.fields.map { ($0.name, $0.typeAnnotation ?? .simple(name: "_", location: $0.location)) }, typeName: s.name)
            }
            if !s.traits.isEmpty { try verifyTraitConformance(typeName: s.name, traits: s.traits, location: s.location) }
            try checkStableCodeTrait(
                typeName: s.name, traits: s.traits, isEnum: false, location: s.location)
        case .objectDecl(let o):
            for method in o.methods {
                try checkLifecycleMember(method, owner: o.name)
                try checkFuncBody(method, fields: o.fields.map { ($0.name, $0.typeAnnotation ?? .simple(name: "_", location: $0.location)) }, typeName: o.name)
            }
            if !o.traits.isEmpty { try verifyTraitConformance(typeName: o.name, traits: o.traits, location: o.location) }
            try checkStableCodeTrait(
                typeName: o.name, traits: o.traits, isEnum: false, location: o.location)
        case .enumDecl(let e):
            for method in e.methods {
                try checkLifecycleMember(method, owner: e.name)
                try checkFuncBody(method)
            }
            if !e.traits.isEmpty { try verifyTraitConformance(typeName: e.name, traits: e.traits, location: e.location) }
            try checkStableCodeTrait(
                typeName: e.name, traits: e.traits, isEnum: true, location: e.location)
        case .implDecl(let x):
            // 块形按收受面排异、抽象签名的位置规则，都在这一层判（此时类型表已完整）。
            try admitImpl(x)
            // 通用实现块头列出的特征遵循与类型体 `实现:` 走同一套满足校验。
            if !x.conformsTraits.isEmpty {
                try verifyTraitConformance(
                    typeName: x.targetType, traits: x.conformsTraits, location: x.location)
            }
            // 特征实现块的默认体按具体接收者展开后检查，模板期不查体。
            // 其余实现块按目标类型作用域检查方法体，字段表供同文件私有字段访问。
            let targetFields = typeFieldsByName[x.targetType] ?? []
            if x.kind != .traitImpl {
                for method in x.methods {
                    try checkLifecycleMember(method, owner: x.targetType)
                    try checkFuncBody(method, fields: targetFields, typeName: x.targetType)
                }
            }
        case .foreignDecl(let fd):
            // 顶层签名静态校验：拒绝 by-value 结构体、元组、函数指针、泛型；
            // 标量 / 指针 / 引用类型（含 shim 友好的 String）放行——shim 经原生函数表解析。
            try checkForeignDeclSignatures(fd)
        case .givenDecl(let g):
            // 给定块方法体按字段作用域检查，外加 `实现: T` 的一致性校验（与对象同规）。
            for method in g.methods {
                try checkFuncBody(method, fields: g.fields.map { ($0.name, $0.typeAnnotation ?? .simple(name: "_", location: $0.location)) }, typeName: g.name)
            }
            if !g.traits.isEmpty { try verifyTraitConformance(typeName: g.name, traits: g.traits, location: g.location) }
            try checkStableCodeTrait(
                typeName: g.name, traits: g.traits, isEnum: false, location: g.location)
        case .traitDecl, .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    // MARK: - FFI 类型面：闭合表

    /// 宏常量只收 C 标量：IR 里它是一个字面量，没有存储，也没有指针形态。
    private static func isScalarFFIType(_ type: FFIType) -> Bool {
        switch type {
        case .i8, .u8, .i32, .i64, .u64, .f64, .boolean: return true
        default: return false
        }
    }

    /// `[名称::foreign]` 块内每一项都过闭合表：函数项按形参 / 返回两个位置判，数据项按数据位判。
    /// 表本身只有一份（`FFIType`），这里只负责把失败翻成诊断码。
    private func checkForeignDeclSignatures(_ fd: ForeignDecl) throws {
        for symbol in fd.symbols {
            if symbol.isFunction {
                for annotation in symbol.paramTypes {
                    try checkFFIType(annotation, at: .parameter, symbol: symbol)
                }
                for annotation in symbol.returnTypes {
                    try checkFFIType(annotation, at: .result, symbol: symbol)
                }
            } else {
                // 变参是调用点的性质，数据符号没有调用点；标志写错了就地报，别让它悄悄无效。
                if symbol.flags.contains("varargs") {
                    try report(
                        TypeError.foreignVarargsOnNonFunction(
                            symbol: symbol.name, location: symbol.location))
                }
                // 宏常量只收 C 标量：指针、字符串、句柄与常量枚举在 C 侧都没有「一个值」的形态。
                // 只在类型本身可表达时报，表外类型留给 E4-028，免得一处声明两条码。
                var reportedMacroEnum = false
                if symbol.flags.contains("macro") {
                    if case .simple(let name, _) = symbol.annotation,
                        typeEnv.constantEnumInfo(name: name) != nil
                    {
                        try report(
                            TypeError.foreignMacroTypeNotScalar(
                                name: symbol.name, type: symbol.annotation.describe(),
                                location: symbol.location))
                        reportedMacroEnum = true
                    } else if let resolved = try? FFIType.resolve(symbol.annotation, at: .data),
                        !Self.isScalarFFIType(resolved)
                    {
                        try report(
                            TypeError.foreignMacroTypeNotScalar(
                                name: symbol.name, type: symbol.annotation.describe(),
                                location: symbol.location))
                    }
                }
                if reportedMacroEnum { continue }
                try checkFFIType(symbol.annotation, at: .data, symbol: symbol)
            }
        }
    }

    /// `StringHandle` 的可用面。它不是 Pini 的通用类型：只活在两句声明里 —— `[..::foreign]` 的符号，
    /// 以及被 `::c` 条目引用的自由函数签名（C 侧形参与返回两个方向）。其余位置一律报 E4-035：
    /// 放行会开出第三条字符串路径，而「借出 / 取回 / 句柄」三层各管一段，多一层就没人数账。
    private func rejectStringHandleOutsideCFace(_ decl: TopLevelDecl) throws {
        switch decl {
        case .foreignDecl, .importDecl, .exportDecl, .statement:
            return
        case .funcDecl(let f):
            guard !cExportPiniNames.contains(f.name) else { return }
            try rejectStringHandle(in: Self.signatureAnnotations(of: f))
        case .structDecl(let s):
            try rejectStringHandle(in: s.fields.compactMap(\.typeAnnotation))
            for method in s.methods { try rejectStringHandle(in: Self.signatureAnnotations(of: method)) }
        case .objectDecl(let o):
            try rejectStringHandle(in: o.fields.compactMap(\.typeAnnotation))
            for method in o.methods { try rejectStringHandle(in: Self.signatureAnnotations(of: method)) }
        case .givenDecl(let g):
            try rejectStringHandle(in: g.fields.compactMap(\.typeAnnotation))
            for method in g.methods { try rejectStringHandle(in: Self.signatureAnnotations(of: method)) }
        case .implDecl(let x):
            for method in x.methods { try rejectStringHandle(in: Self.signatureAnnotations(of: method)) }
        case .traitDecl(let t):
            for signature in t.signatures {
                try rejectStringHandle(in: Self.signatureAnnotations(of: signature))
            }
        case .enumDecl(let e):
            for enumCase in e.cases {
                try rejectStringHandle(in: enumCase.associatedParams.map(\.type))
            }
            for method in e.methods { try rejectStringHandle(in: Self.signatureAnnotations(of: method)) }
        case .varDecl(let statement):
            if case .varDecl(_, let annotation, _, _, _) = statement, let annotation {
                try rejectStringHandle(in: [annotation])
            }
        }
    }

    /// 一条函数签名上的全部标注：形参与返回。`StringHandle` 的检查面就这两处。
    private static func signatureAnnotations(of decl: FuncDecl) -> [TypeAnnotation] {
        decl.params.compactMap(\.typeAnnotation) + decl.returnTypes
    }

    /// 逐个标注找 `StringHandle`（含嵌套位：`*StringHandle`、`Array<StringHandle>` 都算）。
    private func rejectStringHandle(in annotations: [TypeAnnotation]) throws {
        for annotation in annotations {
            guard annotation.mentionsStringHandle else { continue }
            try report(
                TypeError.stringHandleOutsideCFace(
                    type: annotation.describe(), location: Self.location(of: annotation)))
        }
    }

    private static func location(of annotation: TypeAnnotation) -> SourceLocation {
        switch annotation {
        case .simple(_, let location), .qualified(_, _, let location), .tuple(_, _, let location),
            .generic(_, _, let location), .function(_, _, _, _, let location), .pointer(_, let location):
            return location
        }
    }

    /// 三类失败各有一个码：不在表内、宽度 IR 表达不了、`String` 落在返回位。
    /// 位置一并交给归一函数判，因为同一份标注换个位置成立与否不同。
    private func checkFFIType(
        _ annotation: TypeAnnotation, at position: FFIType.Position, symbol: ForeignSymbol
    ) throws {
        do {
            _ = try FFIType.resolve(
                annotation, at: position,
                constantEnumUnderlying: { [weak self] name in self?.cConstantEnumScalar(name) })
        } catch let error as FFITypeError {
            switch error {
            case .notRepresentable(let type, let reason):
                try report(
                    TypeError.foreignTypeNotRepresentable(
                        type: type, reason: reason, location: symbol.location))
            case .widthNotInIR(let type):
                try report(
                    TypeError.foreignTypeWidthNotInIR(type: type, location: symbol.location))
            case .cStringInReturnPosition:
                try report(
                    TypeError.foreignStringInReturnPosition(location: symbol.location))
            case .callbackOutsideParameter:
                try report(
                    TypeError.foreignTypeNotRepresentable(
                        type: DiagnosticText.key("E4-028_t01"),
                        reason: DiagnosticText.key("E4-028_r22"),
                        location: symbol.location))
            case .booleanInCallback:
                try report(TypeError.foreignCallbackBoolean(location: symbol.location))
            }
        }
    }

    /// 外部函数调用点：函数形参位上的实参必须是一个顶层自由函数的名字，且签名逐位相同。
    /// 判据放在调用点而不是声明点 —— 声明只说「这里要一个地址」，能不能给出地址由实参决定。
    private func checkForeignCallbackArguments(
        callee: String, arguments: [CallArgument],
        signature: TypeEnvironment.FunctionSignature, location: SourceLocation
    ) throws {
        guard
            signature.params.contains(where: {
                if case .function = $0 { return true }; return false
            })
        else { return }
        // 个数与 `using` 的错配已由 `validateCallArguments` 报过；这里只按位置对齐，
        // 再报一次只是同一错配的二次噪声。
        guard arguments.count == signature.params.count else { return }
        for (index, param) in signature.params.enumerated() {
            guard case .function(let callbackParams, let callbackReturns, _, _, _) = param else { continue }
            let position = DiagnosticText("E4-031_t01", ["a0": String(describing: index + 1)])
            guard case .identifier(let name, let argumentLocation) = arguments[index].expression else {
                try report(
                    TypeError.foreignCallbackNotFreeFunction(
                        reason: DiagnosticText("E4-031_r01", [:], nested: ["a0": position]),
                        location: location))
                return
            }
            guard typeEnv.lookupVariable(name: name) == nil else {
                try report(
                    TypeError.foreignCallbackNotFreeFunction(
                        reason: DiagnosticText("E4-031_r02", ["a0": String(describing: name)]),
                        location: argumentLocation))
                return
            }
            guard let candidate = callbackFunctions[name] else {
                try report(
                    TypeError.foreignCallbackNotFreeFunction(
                        reason: DiagnosticText("E4-031_r03", ["a0": String(describing: name)]),
                        location: argumentLocation))
                return
            }
            guard candidate.usingIndices.isEmpty else {
                try report(
                    TypeError.foreignCallbackNotFreeFunction(
                        reason: DiagnosticText("E4-031_r04", ["a0": String(describing: name)]),
                        location: argumentLocation))
                return
            }
            let signatureMatches =
                candidate.params.count == callbackParams.count
                && zip(candidate.params, callbackParams).allSatisfy { $0.isStructurallyEquivalent(to: $1) }
                && candidate.returns.count == callbackReturns.count
                && zip(candidate.returns, callbackReturns).allSatisfy { $0.isStructurallyEquivalent(to: $1) }
            guard signatureMatches else {
                let declared =
                    "(" + callbackParams.map { $0.describe() }.joined(separator: ", ") + ") -> "
                    + "(" + callbackReturns.map { $0.describe() }.joined(separator: ", ") + ")"
                try report(
                    TypeError.foreignCallbackNotFreeFunction(
                        reason: DiagnosticText("E4-031_r05", ["a0": String(describing: name), "a1": String(describing: declared)]),
                        location: argumentLocation))
                return
            }
        }
    }

    /// 变参调用点：固定前缀之外的实参按 C 的默认实参提升传，只收闭合表里的类型。
    /// 放宽的只是上限——少于固定前缀仍按 arity 错报，因为 C 侧会照声明读那几个槽。
    private func checkForeignVariadicArguments(
        callee: String, arguments: [CallArgument],
        signature: TypeEnvironment.FunctionSignature, location: SourceLocation
    ) throws {
        guard signature.isVariadic else { return }
        let fixed = signature.params.count
        guard arguments.count >= fixed else {
            try report(
                TypeError.argumentCountMismatch(
                    expected: fixed, got: arguments.count, location: location))
            return
        }
        for index in fixed..<arguments.count {
            // 裸函数名不是值，推断给不出类型；它却是最容易写错的一笔，单独认一次。
            if case .identifier(let name, _) = arguments[index].expression,
                typeEnv.lookupFunction(name: name) != nil
            {
                try report(
                    TypeError.foreignVariadicArgument(
                        position: index + 1, type: DiagnosticText("E4-034_t01", ["a0": String(describing: name)]),
                        reason: DiagnosticText.key("E4-034_r01"),
                        location: location))
                continue
            }
            guard let type = inference.infer(expression: arguments[index].expression) else { continue }
            // 句柄在变参尾也没有落脚处：创建即复制发生在声明的形参位，C 从变参尾看不出这里要一个句柄。
            if case .simple(let name, _) = type, name == stringHandleTypeName {
                try report(
                    TypeError.foreignVariadicArgument(
                        position: index + 1, type: .raw(type.describe()),
                        reason: DiagnosticText.key("E4-034_r02"),
                        location: location))
                continue
            }
            // 回调在变参尾没有落脚处：提升表里没有它的形状，C 也从签名看不出这里要一个函数指针。
            if case .function = type {
                try report(
                    TypeError.foreignVariadicArgument(
                        position: index + 1, type: .raw(type.describe()),
                        reason: DiagnosticText.key("E4-034_r01"),
                        location: location))
                continue
            }
            do {
                _ = try FFIType.resolve(
                    type, at: .parameter,
                    constantEnumUnderlying: { [weak self] name in self?.cConstantEnumScalar(name) })
            } catch let error as FFITypeError {
                try report(
                    TypeError.foreignVariadicArgument(
                        position: index + 1, type: .raw(type.describe()),
                        reason: Self.variadicRejectionReason(error), location: location))
            }
        }
    }

    /// 归一失败的原因原样搬给变参诊断：它已经是一句自足的说明，这一层不再改写。
    private static func variadicRejectionReason(_ error: FFITypeError) -> DiagnosticText {
        switch error {
        case .notRepresentable(_, let reason): return reason
        case .widthNotInIR(let name): return DiagnosticText("E4-034_r03", ["a0": String(describing: name)])
        case .cStringInReturnPosition: return DiagnosticText.key("E4-034_r04")
        case .callbackOutsideParameter: return DiagnosticText.key("E4-034_r05")
        case .booleanInCallback: return DiagnosticText.key("E4-034_r06")
        }
    }

    /// 控制流子块自成一个类型作用域：内层声明不能顶掉外层同名绑定。
    /// 与语义分析器、IR 校验器、LLVM 后端一致，三者都是每块开一层作用域。
    private func checkInBlockScope(_ statements: [Statement]) throws {
        typeEnv.pushScope()
        currentBodyDepth += 1
        defer {
            currentBodyDepth -= 1
            typeEnv.popScope()
        }
        for stmt in statements { try checkStatement(stmt) }
    }

    private func checkFuncBody(_ funcDecl: FuncDecl, fields: [(name: String, type: TypeAnnotation)] = [], typeName: String? = nil) throws {
        guard let body = funcDecl.body else { return }
        // 函数体自成异步上下文与体深度一；闭包体经 checkFuncBody 重入，按最近体原则各判各的。
        let savedIsAsync = currentBodyIsAsync
        let savedBodyDepth = currentBodyDepth
        currentBodyIsAsync = funcDecl.isAsync
        currentBodyDepth = 1
        defer {
            currentBodyIsAsync = savedIsAsync
            currentBodyDepth = savedBodyDepth
        }
        // `::unsafe` 函数体自动处于不安全上下文。
        // foreign 块内声明的函数在声明期已注入 `unsafe` 修饰符（该路径没有 body，不进入这里）。
        let bodyUnsafe = funcDecl.modifiers.contains("unsafe")
        if bodyUnsafe { unsafeContextDepth += 1 }
        defer { if bodyUnsafe { unsafeContextDepth -= 1 } }
        let savedConstraints = activeGenericConstraints
        for param in funcDecl.genericParams {
            if let constraint = param.constraint {
                activeGenericConstraints[param.name] = constraint
            }
        }
        inference.activeGenericConstraints = activeGenericConstraints
        defer {
            activeGenericConstraints = savedConstraints
            inference.activeGenericConstraints = savedConstraints
        }
        typeEnv.pushScope()
        // 方法体作用域：注册 self 与所属类型字段，使字段引用可参与类型推断；字段先于参数注册，
        // 参数可遮蔽同名字段。二者都传 `persistent: false`——按类型注入的名字进跨作用域兜底表会顶掉
        // 别处同名局部变量（该表按裸名索引、模块内共享），成员归字段表、self 归方法签名，都不归它管。
        if let tn = typeName {
            // self 的注册不得以「类型有字段」为前提——否则无字段类型
            // （或字段表未传入）的实现块方法拿不到 self，方法体内 self 调用退化 Any。
            typeEnv.defineVariable(
                name: "self", type: .simple(name: tn, location: funcDecl.location), persistent: false)
        }
        if !fields.isEmpty {
            for (fname, ftype) in fields {
                typeEnv.defineVariable(name: fname, type: ftype, persistent: false)
            }
        }
        for param in funcDecl.params {
            if let paramType = param.typeAnnotation {
                typeEnv.defineVariable(
                    name: param.name, type: paramType, isMutable: false,
                    isParameter: true, isUsing: param.isUsing)
            }
        }
        for stmt in body.statements {
            try checkStatement(stmt)
        }
        if !funcDecl.returnTypes.isEmpty {
            // 返回类型按可赋值口径比对（与变量初始化、字段写同一把尺）：结构等价之外还收同族加宽，
            // 返回 `I32` 值给 `I64` 返回位因此成立。void 已由 `!isEmpty` 守卫跳过；
            // `=>` 函数体内 return 的期望类型为 Result<T, ErrorValue>（错误即数据）。
            let expected = TypeChecker.bodyReturns(of: funcDecl)

            var findings: [ReturnFinding] = []
            try collectReturnFindings(in: body, into: &findings)
            for f in findings {
                if !f.hasValue {
                    // 非 void 函数中裸 return（返回 void）→ 期望返回类型，实际 void
                    let expectedDesc = expected.map { $0.describe() }.joined(separator: ", ")
                    try report(TypeError.mismatch(expected: .raw(expectedDesc), got: "()", location: f.location))
                }
                // 判别联合：`return ok(v)` / `return err(e)` / `return 圆(r)` 这类「枚举用例构造」
                // 在期望类型为该枚举（或其特化）时，按期望类型下推校验实参，
                // 而非拿用例名做结构等价比对（用例名不是类型名，直接比对必然失配）。
                if expected.count == 1, let e = f.expr,
                    try refineEnumCaseConstruction(expr: e, expected: expected[0])
                {
                    continue
                }
                // 值位：非 void 函数里 `return 无返回值调用(...)` 须报错 —— `f.type` 为 nil，
                // 下方 `guard let actual` 会静默跳过。`-> ()` 函数体不进入本段（无返回类型可比）。
                if let e = f.expr, isVoidCall(e) {
                    let expectedDesc = expected.map { $0.describe() }.joined(separator: ", ")
                    try report(
                        TypeError.mismatch(expected: .raw(expectedDesc), got: "()", location: f.location))
                    continue
                }
                guard let actual = f.type else { continue }  // 无法推断则跳过
                if expected.count == 1 {
                    if !isAssignable(actual: actual, expected: expected[0]) {
                        try report(TypeError.mismatch(expected: .raw(expected[0].describe()), got: .raw(actual.describe()), location: f.location))
                    }
                } else {
                    // 多返回：actual 须为同长度元组且逐分量可赋值
                    if case .tuple(_, let actualElems, _) = actual, actualElems.count == expected.count {
                        for (i, exp) in expected.enumerated() {
                            if !isAssignable(actual: actualElems[i], expected: exp) {
                                try report(TypeError.mismatch(expected: .raw(exp.describe()), got: .raw(actualElems[i].describe()), location: f.location))
                            }
                        }
                    } else {
                        let expectedDesc = expected.map { $0.describe() }.joined(separator: ", ")
                        try report(TypeError.mismatch(expected: .raw(expectedDesc), got: .raw(actual.describe()), location: f.location))
                    }
                }
            }
            // 出口完整性：值返回体的每条路径都要交出值，函数级报一次即可（不看具体哪条缺）。
            if !bodyDeliversValue(body) {
                let displayName: DiagnosticText = funcDecl.name.isEmpty ? DiagnosticText.key("E4-041_t01") : .raw(funcDecl.name)
                try report(TypeError.missingReturn(function: displayName, location: funcDecl.location))
            }
        }
        typeEnv.popScope()
    }

    /// 值返回体的出口完整性：任一路径要么 `return`，要么末句是交出值的表达式语句。
    /// 只认末句的表达式 —— 更早的表达式语句降载时按丢弃处理，不产出返回值。
    private func bodyDeliversValue(_ block: Block) -> Bool {
        for (index, stmt) in block.statements.enumerated() {
            if deliversValue(stmt, isTrailing: index == block.statements.count - 1) { return true }
        }
        return false
    }

    /// 单条语句是否交出值：`return` 恒算；`if` 要每个分支都交；`match` 还要覆盖全部用例。
    private func deliversValue(_ stmt: Statement, isTrailing: Bool) -> Bool {
        switch stmt {
        case .returnStatement:
            return true
        case .ifStatement(_, let thenBlock, let elifs, let elseBlock, _, _):
            guard let elseBlock, bodyDeliversValue(thenBlock) else { return false }
            for branch in elifs where !bodyDeliversValue(branch.block) { return false }
            return bodyDeliversValue(elseBlock)
        case .matchStatement(let value, let cases, _):
            for c in cases where !bodyDeliversValue(c.block) { return false }
            return matchCoversAllCases(value, cases: cases)
        case .scopedBlock(_, let body, _):
            return bodyDeliversValue(body)
        case .expressionStmt(let expr, _):
            // `panic(消息)` 是无条件出口，等同于 return 之后不可达；尾位与否都算交出值。
            if isPanicCall(expr) { return true }
            // 尾位才是返回值；`print(...)` 这类 void 调用交出的是 ()，仍算缺口。
            return isTrailing && !isVoidCall(expr)
        case .passStatement:
            return isTrailing
        default:
            return false
        }
    }

    /// `match` 是否覆盖全部来源：有兜底即完整，否则要求枚举用例一个不落。
    private func matchCoversAllCases(_ value: Expression, cases: [MatchCase]) -> Bool {
        if cases.contains(where: { if case .wildcard = $0.pattern { return true }; return false }) {
            return true
        }
        var covered: Set<String> = []
        for c in cases {
            if case .enumCase(let name) = c.pattern { covered.insert(name) }
        }
        guard let subjectType = inference.infer(expression: value) else { return false }
        // 糖出来的两个内建：`^T` 的 ok/err 与 `?T` 的 some/none，两支写全即穷尽。
        if case .generic(let name, _, _) = subjectType {
            if name == "Result" { return covered.contains("ok") && covered.contains("err") }
            if name == "Optional" { return covered.contains("some") && covered.contains("none") }
        }
        guard case .simple(let enumName, _) = subjectType,
            let all = typeEnv.caseNames(of: enumName)
        else { return false }
        return Set(all).isSubset(of: covered)
    }

    /// 收集函数体内所有 return 语句的返回信息（是否带值、推断类型、位置）。
    /// 供返回类型一致性校验使用；不递归进内层 lambda——lambda 有独立的返回语义。
    private typealias ReturnFinding = (
        hasValue: Bool,
        type: TypeAnnotation?,
        expr: Expression?,
        location: SourceLocation
    )

    /// 为单个 match case 推入作用域、注入模式绑定变量（取自用例关联参数类型），执行闭包后弹出；
    /// 「语句检查」与「return 收集」复用。`subjectType` 为泛型枚举特化类型（如 `Result<I32, ErrorValue>`）
    /// 时用其类型实参特化关联参数，使 `case ok(v)` 的 `v` 精确为 `I32`；为空或非泛型走原路径。
    private func withMatchCaseBindings(
        _ c: MatchCase,
        subjectType: TypeAnnotation? = nil,
        _ body: () throws -> Void
    ) throws {
        typeEnv.pushScope()
        // match 按 scrutinee 解析：歧义 case 名按 scrutinee 类型在候选集中解析，
        // 不得信任单值反查（跨枚举同名会绑到错误父枚举的字段，E4-005）。
        var resolvedParent: String? = nil
        if case .enumCase(let name) = c.pattern {
            let candidates = typeEnv.parentEnums(of: name)
            if candidates.count == 1 {
                resolvedParent = candidates[0]
            } else if let st = subjectType {
                let sName: String?
                switch st {
                case .simple(let n, _): sName = n
                case .generic(let n, _, _): sName = n
                default: sName = nil
                }
                if let sName = sName, candidates.contains(sName) { resolvedParent = sName }
            }
            if resolvedParent == nil { resolvedParent = typeEnv.parentEnum(of: name) }
        }
        if case .enumCase(let name) = c.pattern,
            let parent = resolvedParent,
            let arity = typeEnv.lookupEnumCaseFields(enumName: parent, caseName: name)?.count,
            arity != c.bindings.count
        {
            // 泛型枚举的注解实参少于模板形参时（`Result<I32>` 对 `Result<T, E>`）特化失败，
            // 关联值类型不可得，但个数仍可判：省略括号的臂在此报，不因缺类型放过。
            try report(
                TypeError.argumentCountMismatch(
                    expected: arity, got: c.bindings.count, location: c.patternLocation))
        } else if case .enumCase(let name) = c.pattern,
            let parent = resolvedParent,
            case .generic(let subjectName, let typeArgs, _)? = subjectType,
            subjectName == parent,
            let fields = typeEnv.lookupSpecializedEnumCase(
                typeName: parent, typeArgs: typeArgs, caseName: name
            )
        {
            try bindMatchCaseVariables(c, fields: fields)
        } else if case .enumCase(let name) = c.pattern,
            let parent = resolvedParent,
            let fields = typeEnv.lookupEnumCase(enumName: parent, caseName: name)
        {
            try bindMatchCaseVariables(c, fields: fields)
        }
        try body()
        typeEnv.popScope()
    }

    /// 将 match 用例的解构绑定按位置注入当前作用域；标签写法保留但不参与对位。绑定数与关联值数不匹配
    /// 即报 E4 类型错误（不再静默错绑或兜底 Any）；`_` 占位计入数量但不注入变量。
    private func bindMatchCaseVariables(
        _ c: MatchCase,
        fields: [TypeAnnotation]
    ) throws {
        if !c.bindings.isEmpty, c.bindings.count != fields.count {
            try report(
                TypeError.argumentCountMismatch(
                    expected: fields.count,
                    got: c.bindings.count,
                    location: c.patternLocation
                ))
            return
        }
        for (index, binding) in c.bindings.enumerated() {
            if binding.varName == "_" { continue }
            let type: TypeAnnotation
            if index < fields.count {
                type = fields[index]
            } else {
                type = TypeAnnotation.simple(name: "Any", location: c.location)
            }
            typeEnv.defineVariable(name: binding.varName, type: type)
        }
    }

    /// try-else handler 内的 return 语句计入返回完整性收集
    /// （handler 是表达式内嵌块，语句级 switch 不会自然递归到它）。
    private func collectReturnFindingsInTryExpression(_ expr: Expression, into result: inout [ReturnFinding]) throws {
        switch expr {
        case .tryExpression(_, _, let handler, _):
            try collectReturnFindings(in: handler, into: &result)
        default:
            break
        }
    }

    private func collectReturnFindings(in block: Block, into result: inout [ReturnFinding]) throws {
        for stmt in block.statements {
            switch stmt {
            case .returnStatement(let value, let location):
                if let v = value {
                    // 注：即使推断为 nil（如枚举用例构造、lambda 等），仍记为「带值返回」并保留原
                    // 表达式，供 checkFuncBody 按期望类型下推（refineEnumCaseConstruction）复核。
                    result.append(
                        (
                            hasValue: true,
                            type: inference.infer(expression: v),
                            expr: v,
                            location: location
                        ))
                } else {
                    result.append((hasValue: false, type: nil, expr: nil, location: location))
                }
            case .ifStatement(_, let thenBlock, let elifs, let elseBlock, _, _):
                try collectReturnFindings(in: thenBlock, into: &result)
                for elif in elifs {
                    try collectReturnFindings(in: elif.block, into: &result)
                }
                if let eb = elseBlock {
                    try collectReturnFindings(in: eb, into: &result)
                }
            case .whileStatement(_, let body, let step, _, _):
                try collectReturnFindings(in: body, into: &result)
                if let step = step { try collectReturnFindings(in: step, into: &result) }
            case .forStatement(_, _, let body, let step, _, _):
                try collectReturnFindings(in: body, into: &result)
                if let step = step { try collectReturnFindings(in: step, into: &result) }
            case .matchStatement(let subject, let cases, _):
                let subjectType = inference.infer(expression: subject)
                for c in cases {
                    try withMatchCaseBindings(c, subjectType: subjectType) {
                        try collectReturnFindings(in: c.block, into: &result)
                    }
                }
            // `case _:` 通配作为 case 进入 cases，无独立 default/wildcard 块。
            case .varDecl(_, _, let initializer, _, _), .varDestructure(_, _, let initializer, _, _):
                // try-else 常驻 let 初始化式（`let x = try f() else e: return err`），
                // handler 内 return 亦计入返回完整性收集。
                if let initExpr = initializer {
                    try collectReturnFindingsInTryExpression(initExpr, into: &result)
                }
            case .expressionStmt(let expr, _):
                try collectReturnFindingsInTryExpression(expr, into: &result)
            default:
                break
            }
        }
    }

    private func typeName(from annotation: TypeAnnotation) -> String {
        // 复杂类型与指针都取完整拼写：空串会让诊断印出「expected , got I32」，
        // 还会让两种不同的泛型类型名同为空串而漏报。
        return annotation.describe()
    }

    /// 元组分量可比性：同型标量可等值，数值可按同族拓宽；排序只收数值、String 与 Char。
    private func tupleComponentComparable(
        _ left: TypeAnnotation, _ right: TypeAnnotation, ordering: Bool
    ) -> Bool {
        switch (left.unqualified, right.unqualified) {
        case (.simple(let leftName, _), .simple(let rightName, _)):
            if leftName == rightName {
                if ordering {
                    let ordered: Set<String> = ["I8", "I16", "I32", "I64", "U8", "U16", "U32", "U64",
                        "F32", "F64", "String", "Char"]
                    return ordered.contains(leftName)
                }
                return true
            }
            if NumericPromotion.widerName(leftName, rightName) != nil { return true }
            if !ordering && isCharStringPair(leftName, rightName) { return true }
            return false
        case (.tuple(_, let leftElements, _), .tuple(_, let rightElements, _)):
            guard leftElements.count == rightElements.count else { return false }
            return zip(leftElements, rightElements).allSatisfy {
                tupleComponentComparable($0, $1, ordering: ordering)
            }
        default:
            return false
        }
    }

    // MARK: - 语句检查

    /// 写目标根标识符：沿成员、下标与元组链回溯到名字；不是名字起头答 nil。
    private func rootIdentifier(of expr: Expression) -> String? {
        switch expr {
        case .identifier(let name, _): return name
        case .member(let base, _, _): return rootIdentifier(of: base)
        case .subscript(let base, _, _): return rootIdentifier(of: base)
        case .tupleIndex(let base, _, _): return rootIdentifier(of: base)
        default: return nil
        }
    }

    /// 写权限宽容的引用承载：object 与无主引用指针可写，其余值类型只读。
    private func isWritableReference(_ typeName: String) -> Bool {
        referenceTypeNames.contains(typeName) || typeName == "UnownedRef"
    }

    private func variableTypeName(_ name: String) -> String? {
        guard let type = typeEnv.lookupVariable(name: name) else { return nil }
        switch type {
        case .simple(let name, _): return name
        case .generic(let name, _, _): return name
        default: return nil
        }
    }

    private func expressionTypeName(_ expr: Expression) -> String? {
        guard let type = inference.infer(expression: expr) else { return nil }
        switch type {
        case .simple(let name, _): return name
        case .generic(let name, _, _): return name
        default: return nil
        }
    }

    /// 只读根写守卫：using 形参与 object 引用根放行，其余值类型根拒绝；self 方法接收者豁免。
    private func enforceWritableRoot(
        _ expr: Expression, location: SourceLocation, treatIdentifierAsBinding: Bool = false
    ) throws {
        if case .identifier(let name, _) = expr {
            if treatIdentifierAsBinding {
                if let mutable = typeEnv.lookupVariableMutability(name: name), !mutable {
                    if typeEnv.lookupVariableIsParameter(name: name) {
                        try report(TypeError.readonlyParameterReassignment(parameterName: name, location: location))
                    } else {
                        try report(TypeError.reassignmentToImmutable(variableName: name, location: location))
                    }
                }
            } else if let mutable = typeEnv.lookupVariableMutability(name: name), !mutable {
                if typeEnv.lookupVariableIsParameter(name: name) && typeEnv.lookupVariableIsUsing(name: name) {
                    return
                }
                if let tn = variableTypeName(name), isWritableReference(tn) { return }
                if typeEnv.lookupVariableIsParameter(name: name) {
                    try report(TypeError.readonlyParameterWrite(parameterName: name, location: location))
                } else {
                    try report(TypeError.reassignmentToImmutable(variableName: name, location: location))
                }
            }
            return
        }
        guard let root = rootIdentifier(of: expr), root != "self" else { return }
        guard let mutable = typeEnv.lookupVariableMutability(name: root), !mutable else { return }
        if typeEnv.lookupVariableIsParameter(name: root) && typeEnv.lookupVariableIsUsing(name: root) { return }
        if let tn = variableTypeName(root), isWritableReference(tn) { return }
        if typeEnv.lookupVariableIsParameter(name: root) {
            try report(TypeError.readonlyParameterWrite(parameterName: root, location: location))
        } else {
            try report(TypeError.reassignmentToImmutable(variableName: root, location: location))
        }
    }

    /// 只读值类型接收者不可调用写自身方法；object 引用、using 形参与可写绑定放行。
    private func enforceReadonlyReceiver(
        object: Expression, methodName: String, location: SourceLocation
    ) throws {
        guard let root = rootIdentifier(of: object), root != "self" else { return }
        guard let mutable = typeEnv.lookupVariableMutability(name: root), !mutable else { return }
        if typeEnv.lookupVariableIsParameter(name: root) && typeEnv.lookupVariableIsUsing(name: root) { return }
        if let rootType = variableTypeName(root), isWritableReference(rootType) { return }
        let receiverType = expressionTypeName(object) ?? variableTypeName(root)
        guard let receiverType, !isWritableReference(receiverType) else { return }
        guard writeSelfAnalysis.writesSelf(typeName: receiverType, methodName: methodName) else { return }
        try report(TypeError.readonlyReceiverMethodCall(
            typeName: receiverType, methodName: methodName, variableName: root, location: location))
    }

    private func checkStatement(_ stmt: Statement) throws {
        switch stmt {
        case .varDecl(let name, let annot, let initializer, let isMutable, let location):
            // 局部声明与签名位同一道 `*T` 判据：同一份标注换个位置不该换结论。
            if let annot { try validatePointerAnnotations(annot) }
            // 裸名 case 消歧（静态收敛版）：显式标注作为期望类型下推——枚举用例构造走 refine
            // （跨枚举同名 case 按标注消歧），其余按标注比对；绑定类型 = 标注（与宿主声明类型语义对齐）。
            let declaredType: TypeAnnotation
            if let initExpr = initializer {
                try checkExpression(initExpr, allowingTry: true)
                // 值位：无返回值调用不能做初值 —— 推断侧返 nil 会让下文整段比对被跳过。
                if isVoidCall(initExpr) {
                    try report(
                        TypeError.mismatch(
                            expected: annot.map { .raw($0.describe()) } ?? DiagnosticText.key("E4-001_t03"), got: "()", location: location))
                }
                if let annot = annot {
                    if (try refineEnumCaseConstruction(expr: initExpr, expected: annot)) {
                        // 枚举用例构造已按期望类型下推校验
                    } else if try refineCollectionLiteral(expr: initExpr, expected: annot, location: location) {
                    // 集合字面量已按 [T]/{T,}/{K: V,} 逐元素校验（[T] 元素标注）
                    } else {
                        if let actual = inference.infer(expression: initExpr, expected: annot) {
                            try noteBareCaseOutcome(initExpr, actual: actual, location: location)
                            if !isAssignable(actual: actual, expected: annot) {
                                try report(
                                    TypeError.mismatch(
                                        expected: .raw(annot.describe()), got: .raw(actual.describe()), location: initExpr.location
                                    ))
                            }
                        } else if let actual = functionValueType(of: initExpr, location: location) {
                            // 具名函数作值：推断层只查变量表与枚举用例，具名函数不在其中 ⇒ 补查函数表。
                            // 不补则整段比对被跳过，赋值点的类型错误要漂到降载层才报。
                            if !isAssignable(actual: actual, expected: annot) {
                                try report(
                                    TypeError.mismatch(
                                        expected: .raw(annot.describe()), got: .raw(actual.describe()), location: initExpr.location
                                    ))
                            }
                        }
                    }
                    declaredType = annotationCarryingUsing(annot, from: initExpr, location: location)
                } else {
                    let actual = inference.infer(expression: initExpr)
                    if let actual = actual {
                        try noteBareCaseOutcome(initExpr, actual: actual, location: location)
                    }
                    declaredType =
                        actual ?? functionValueType(of: initExpr, location: location)
                        ?? .simple(name: "Any", location: location)
                }
            } else {
                declaredType = annot ?? .simple(name: "Any", location: location)
            }
            typeEnv.defineVariable(name: name, type: declaredType, isMutable: isMutable)

        case .varDestructure(let names, _, let initializer, let isMutable, let location):
            // 右值须推断为元组，且分量数等于绑定数（含 `_` 占位）。
            guard let initExpr = initializer else {
                try report(TypeError.mismatch(expected: "tuple", got: "missing initializer", location: location))
                break
            }
            try checkExpression(initExpr)
            guard let tupleType = inference.infer(expression: initExpr) else { break }
            var elemTypes: [TypeAnnotation] = []
            switch tupleType {
            case .tuple(_, let elems, _):
                elemTypes = elems
            default:
                try report(TypeError.mismatch(expected: "tuple", got: .raw(tupleType.describe()), location: location))
                break
            }
            if names.count != elemTypes.count {
                try report(
                    TypeError.mismatch(
                        expected: .raw("tuple(\(elemTypes.count))"),
                        got: .raw("bind \(names.count)"),
                        location: location
                    ))
                break
            }
            for (i, name) in names.enumerated() where name != "_" {
                typeEnv.defineVariable(name: name, type: elemTypes[i], isMutable: isMutable)
            }

        case .assign(let target, let value, let location):
            try checkExpression(value)
            // 值位：无返回值调用不能做赋值右值（推断返 nil，下文各分支的比对会跳过）。
            if isVoidCall(value) {
                try report(TypeError.mismatch(expected: DiagnosticText.key("E4-001_t03"), got: "()", location: location))
            }
            switch target {
            case .identifier(let name):
                if let mutable = typeEnv.lookupVariableMutability(name: name), !mutable {
                    if typeEnv.lookupVariableIsParameter(name: name) {
                        try report(TypeError.readonlyParameterReassignment(parameterName: name, location: location))
                    } else {
                        try report(TypeError.reassignmentToImmutable(variableName: name, location: location))
                    }
                }
                if let varType = typeEnv.lookupVariable(name: name) {
                    // [T] 元素标注：标注位仍逐项校验——推断只给出共同元素类型，
                    // 混合元素会收敛成 `Array<Any>`，单靠通用比对看不出「哪一项不合标注」。
                    if try refineCollectionLiteral(expr: value, expected: varType, location: location) {
                        // 集合字面量已逐元素校验
                    } else if let valType = inference.infer(expression: value) {
                        if !isAssignable(actual: valType, expected: varType) {
                            try report(TypeError.mismatch(expected: .raw(typeName(from: varType)), got: .raw(typeName(from: valType)), location: location))
                        }
                    }
                }
            case .member(let object, let name):
                // 无主引用的字段写同样要 unsafe：它是解引用的一种，不能靠「持有安全」绕过。
                try enforceUnownedAccess(object, at: location, what: DiagnosticText.key("E4-001_t36"))
                // 字段写同样受 type-private 约束（与读对称）；写入方须为声明类型自身的方法。
                try enforceFieldVisibility(object: object, fieldName: name, location: location)
                try enforceWritableRoot(object, location: location)
                // 字段类型校验：成员赋值须与字段声明类型一致。
                // AssignTarget.member 为 (object, name) 二元组，需重组为 Expression.member(object, name, location) 再推断字段类型。
                // [T] 元素标注：字面量右值按字段元素类型逐项校验（与 identifier target 同轨）。
                if let fieldType = inference.infer(expression: .member(object: object, name: name, location: location)) {
                    if try refineCollectionLiteral(expr: value, expected: fieldType, location: location) {
                        // 集合字面量已逐元素校验
                    } else if let valType = inference.infer(expression: value),
                        !isAssignable(actual: valType, expected: fieldType)
                    {
                        try report(TypeError.mismatch(expected: .raw(typeName(from: fieldType)), got: .raw(typeName(from: valType)), location: location))
                    }
                }
            case .subscript(let containerExpr, let indexExpr):
                try checkExpression(indexExpr)
                try enforceWritableRoot(containerExpr, location: location)
            }
        case .returnStatement(let value, _):
            if let v = value { try checkExpression(v, allowingTry: true) }

        case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
            try checkExpression(condition)
            try checkInBlockScope(thenBlock.statements)
            for elif in elifs {
                try checkExpression(elif.condition)
                try checkInBlockScope(elif.block.statements)
            }
            if let els = elseBlock {
                try checkInBlockScope(els.statements)
            }

        case .whileStatement(let condition, let body, let step, _, _):
            try checkExpression(condition)
            try checkInBlockScope(body.statements)
            if let step = step { try checkInBlockScope(step.statements) }

        case .forStatement(_, let iterable, let body, let step, _, _):
            try checkExpression(iterable)
            try checkInBlockScope(body.statements)
            if let step = step { try checkInBlockScope(step.statements) }

        case .scopedBlock(_, let body, _):
            try checkInBlockScope(body.statements)

        case .unrollStatement(_, let table, let body, _):
            // 残模专用分支：正常路径上展开器已在类型检查前消掉本节点。
            try checkExpression(table)
            currentBodyDepth += 1
            defer { currentBodyDepth -= 1 }
            for s in body.statements { try checkStatement(s) }

        case .matchStatement(let value, let cases, _):
            try checkExpression(value)
            let subjectType = inference.infer(expression: value)
            for c in cases {
                try withMatchCaseBindings(c, subjectType: subjectType) {
                    currentBodyDepth += 1
                    defer { currentBodyDepth -= 1 }
                    for s in c.block.statements { try checkStatement(s) }
                }
            }
        // `case _:` 通配作为 case 进入 cases，无独立 default/wildcard 块。

        case .expressionStmt(let expr, _):
            try checkExpression(expr, allowingTry: true)

        case .detachStatement(let expr, _):
            try checkExpression(expr)

        case .deferStatement(let statement, _):
            try checkStatement(statement)

        case .breakStatement, .continueStatement:
            break
        case .passStatement(_):
            break
        case .captureStatement(_):
            break
        }
    }

    // MARK: - 表达式检查

    /// `@` 内建表达式的专项检查：`@members` 只能作 unroll 表（合法表位已在展开期消化），
    /// `@field` 按名取字段（名须编译期字符串、接收者须结构或对象、字段须存在），未知名报 E4-065。
    private func checkAtBuiltin(name: String, arguments: [CallArgument], location: SourceLocation) throws {
        switch name {
        case "members":
            try report(TypeError.atMembersOutsideUnrollTable(location: location))
            for argument in arguments {
                try checkExpression(argument.expression)
            }
        case "field":
            guard arguments.count == 2 else {
                try report(
                    TypeError.atBuiltinArgumentCountMismatch(
                        name: name, expected: 2, got: arguments.count, location: location))
                for argument in arguments { try checkExpression(argument.expression) }
                return
            }
            try checkExpression(arguments[0].expression)
            guard case .stringLiteral(let fieldName, _) = arguments[1].expression else {
                try report(TypeError.atFieldNameNotCompileTime(location: arguments[1].expression.location))
                return
            }
            guard let receiverType = inference.infer(expression: arguments[0].expression) else { return }
            let typeName: String
            let typeArgs: [TypeAnnotation]?
            switch receiverType {
            case .simple(let n, _):
                typeName = n
                typeArgs = nil
            case .generic(let n, let args, _):
                typeName = n
                typeArgs = args
            default:
                try report(
                    TypeError.atFieldReceiverNotStructOrObject(
                        typeName: receiverType.describe(), location: location))
                return
            }
            guard structTypeNames.contains(typeName) || referenceTypeNames.contains(typeName) else {
                try report(
                    TypeError.atFieldReceiverNotStructOrObject(
                        typeName: receiverType.describe(), location: location))
                return
            }
            let found: Bool
            if let typeArgs {
                found = typeEnv.lookupSpecializedField(
                    typeName: typeName, typeArgs: typeArgs, fieldName: fieldName) != nil
            } else {
                found = typeEnv.lookupField(typeName: typeName, fieldName: fieldName) != nil
            }
            if !found {
                try report(
                    TypeError.typeHasNoField(
                        typeName: typeName, fieldName: fieldName, location: location))
                return
            }
            try enforceFieldVisibility(
                object: arguments[0].expression, fieldName: fieldName, location: location)
        default:
            try report(TypeError.unknownAtBuiltin(name: name, location: location))
            for argument in arguments {
                try checkExpression(argument.expression)
            }
        }
    }

    /// `allowingTry` 只在三处白名单的根节点传 true：语句位、变量初值位、返回位。
    /// 它不下传 —— 嵌进操作数或实参的 try 仍在白名单之外。
    private func checkExpression(_ expr: Expression, allowingTry: Bool = false) throws {
        // 给定块的**类型名不是值** —— 默认实例只能经 `using` 形参取用。
        // 同名局部变量 / 形参在作用域内时按遮蔽放行（那时这个名字确实是值）：类型名只登记进
        // **字段表**（`defineStruct`）、不进**变量表**，故 `lookupVariable` 为 nil 即「未被值遮蔽」。
        if givenBlockNameCheckSuppression == 0,
            case .identifier(let givenName, let givenLoc) = expr,
            givenBlockTypeNames.contains(givenName),
            typeEnv.lookupVariable(name: givenName) == nil
        {
            try report(TypeError.givenBlockTypeInValuePosition(typeName: givenName, location: givenLoc))
        }
        // 宏常量未求值：只有读到它才报；类型仍按声明类型算，下游不因缺值改道。
        // 放在 unsafe 门禁之前——宏是常量，读它本来就不需要 unsafe。
        if case .identifier(let macroName, let macroLoc) = expr,
            let failure = foreignConstantFailures[macroName]
        {
            let declaration = macroDeclarationLocations[macroName]
            let at: DiagnosticText =
                declaration.map {
                    DiagnosticText("E4-044_r08", ["a0": String(describing: $0.fileName), "a1": String(describing: $0.line)])
                } ?? .raw("")
            try report(
                TypeError.foreignMacroUnavailable(
                    name: macroName,
                    reason: DiagnosticText("E4-044_r07", nested: ["a0": failure.reasonText, "a1": at]),
                    location: macroLoc))
            return
        }
        // 读外部数据符号与调 foreign 函数是同一条门禁：两者都触碰宿主内存，只应在 unsafe 上下文里发生。
        // 取址（`&符号`）由 `.addressOf` 分支先判上下文，走到这里时深度已 > 0，不会重复报。
        if unsafeContextDepth == 0,
            case .identifier(let foreignName, let foreignLoc) = expr,
            typeEnv.lookupForeignData(name: foreignName) != nil,
            !macroForeignNames.contains(foreignName)
        {
            try report(
                TypeError.mismatch(
                    expected: DiagnosticText.key("E4-001_t06"),
                    got: DiagnosticText("E4-001_t16", ["a0": String(describing: foreignName)]),
                    location: foreignLoc
                ))
            return
        }
        switch expr {
        case .binary, .unary, .tryExpression:
            try checkBinaryAndTry(expr, allowingTry: allowingTry)

        case .call:
            try checkCallExpr(expr, allowingTry: allowingTry)

        case .member, .tuple, .tupleIndex, .arrayLiteral,
            .dictionaryLiteral, .setLiteral, .subscript:
            try checkCollectionAccess(expr, allowingTry: allowingTry)

        case .genericConstruct:
            try checkGenericConstruct(expr, allowingTry: allowingTry)

        case .funcLiteral, .integerLiteral, .atBuiltin, .dotCaseRef,
            .join, .unsafe, .weakRef, .identifier,
            .floatLiteral, .stringLiteral, .boolLiteral, .stringInterpolation,
            .selfKeyword, .selfTypeKeyword:
            try checkBuiltinsAndLambdas(expr, allowingTry: allowingTry)

        case .addressOf, .cast:
            try checkAddressAndCast(expr, allowingTry: allowingTry)
        }
    }
    private func checkBinaryAndTry(_ expr: Expression, allowingTry: Bool) throws {
        switch expr {
        case .binary(let left, let op, let right, let location):
            try checkExpression(left)
            try checkExpression(right)
            try checkBinaryOperandTypes(left: left, op: op, right: right, location: location)

        case .unary(let op, let operand, let location):
            if op == .increment || op == .decrement {
                switch operand {
                case .identifier:
                    try enforceWritableRoot(operand, location: location, treatIdentifierAsBinding: true)
                case .member, .subscript:
                    try enforceWritableRoot(operand, location: location)
                default:
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t17"),
                            got: DiagnosticText.key("E4-001_t18"),
                            location: location
                        ))
                }
            }
            if op == .forceUnwrap {
                // 强制解包 `!` 仅在 unsafe 上下文可用（与 `&` 取地址同构）。
                guard unsafeContextDepth > 0 else {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t06"),
                            got: DiagnosticText.key("E4-001_t19"),
                            location: location
                        ))
                    return
                }
                try checkExpression(operand)
                // 操作数须为 Optional<T>；可静态解析为具体非 Optional 类型时报错，不可推断（nil）时放行。
                if let operandType = inference.infer(expression: operand) {
                    let isOptional: Bool
                    if case .generic(let name, _, _) = operandType { isOptional = (name == "Optional") } else { isOptional = false }
                    if !isOptional {
                        try report(
                            TypeError.mismatch(
                                expected: "Optional<T>",
                                got: .raw(operandType.describe()),
                                location: location
                            ))
                    }
                }
                return
            }
            try checkExpression(operand)

        case .tryExpression(let operand, let errorVar, let handler, let location):
            // try-else 操作数静态要求 Result<T, E>（静态拦截）；
            // `ok(...)`/`err(...)` 为 Result 的用例构造（推断为 case 名），同样放行；推断不可达时由运行时兜底。
            if !allowingTry {
                try report(TypeError.tryPositionInvalid(location: location))
            }
            try checkExpression(operand)
            if let t = inference.infer(expression: operand) {
                let isResult: Bool
                switch t {
                case .generic(let name, _, _): isResult = (name == "Result")
                case .simple(let name, _): isResult = (name == "Result" || name == "ok" || name == "err")
                default: isResult = false
                }
                if !isResult {
                    try report(TypeError.mismatch(expected: "Result<T, E>", got: .raw(t.describe()), location: location))
                }
            }
            // handler：errorVar 绑定子作用域 + 块校验；块形式须以控制流语句终止。
            typeEnv.pushScope()
            typeEnv.defineVariable(name: errorVar, type: .simple(name: "Any", location: location))
            for s in handler.statements { try checkStatement(s) }
            typeEnv.popScope()
        default:
            invariantFailure("TypeChecker: checkBinaryAndTry received expression outside its bucket")
        }
    }

    private func checkCallExpr(_ expr: Expression, allowingTry: Bool) throws {
        switch expr {
        case .call(let callee, let arguments, let location):
            // `配置()` 是**显式构造**（合法），其 callee 位不是值位引用 ⇒ 豁免上面那条检查。
            if case .identifier(let calleeName, _) = callee, givenBlockTypeNames.contains(calleeName) {
                givenBlockNameCheckSuppression += 1
                defer { givenBlockNameCheckSuppression -= 1 }
                try checkExpression(callee)
            } else {
                try checkExpression(callee)
            }
            for arg in arguments { try checkExpression(arg.expression) }

            // 调用点校验：按被调用者形态分派。
            switch callee {
            case .identifier(let calleeName, let calleeLocation):
                // 枚举用例构造的 arity 始终校验（与期望类型无关），覆盖变量初始化 / return / 实参等位置。
                try checkEnumCaseConstruction(calleeName: calleeName, args: arguments, location: location)
                // 指针读：返回类型由实参的 `*T` 元素给出（TypeInference 特判）。这里钉住实参形态，
                // 让 `load(1)` 在静态层就红，而不是等到降载才报 "expects a *T pointer"。
                if calleeName == "load", arguments.count == 1,
                    let argumentType = inference.infer(expression: arguments[0].expression)
                {
                    let isPointerOrWildcard: Bool
                    switch argumentType {
                    case .pointer: isPointerOrWildcard = true
                    case .simple(let typeName, _): isPointerOrWildcard = typeName == "Any" || typeName == "_"
                    default: isPointerOrWildcard = false
                    }
                    if !isPointerOrWildcard {
                        try report(
                            TypeError.mismatch(
                                expected: DiagnosticText.key("E4-001_t20"), got: .raw(argumentType.describe()), location: location))
                        return
                    }
                }
                // `::readonly` 的写侧禁令：只认「取址结果直接作 store 目标」这一形。先存进变量再写追不到来源，
                // 静态检查到这里就是边界 —— 声明方的承诺在 C 侧，Pini 侧挡的是最直白的那一笔。
                if calleeName == "store", arguments.count == 2,
                    case .addressOf(let target, _) = arguments[0].expression,
                    case .identifier(let symbolName, _) = target,
                    readonlyForeignData.contains(symbolName)
                {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t21"),
                            got: DiagnosticText("E4-001_t22", ["a0": String(describing: symbolName)]),
                            location: location))
                    return
                }
                // 词法作用域优先：形参与顶层函数同名时，调用点的答案在局部那份；标准库的形参
                // 因此不会被用户的同名函数顶替。
                if calleeName == "len", typeEnv.lookupVariable(name: "len") == nil {
                    if arguments.count == 1, let argType = inference.infer(expression: arguments[0].expression),
                        collectionElementType(of: argType) == nil
                    {
                        try report(
                            TypeError.mismatch(
                                expected: DiagnosticText.key("E4-001_t23"),
                                got: .raw(argType.describe()),
                                location: location))
                    }
                }
                if calleeName == "Chan" {
                    // 通道构造：零实参无界，或单个带 `capacity` 标签的 I32 实参（有界）。
                    if arguments.count > 1 {
                        try report(
                            TypeError.argumentCountMismatch(
                                expected: 1, got: arguments.count, location: location))
                    } else if arguments.count == 1 {
                        let argument = arguments[0]
                        if argument.label != "capacity" {
                            try report(
                                TypeError.mismatch(
                                    expected: "capacity: I32",
                                    got: argument.label.map { DiagnosticText.raw("\($0):") } ?? DiagnosticText.key("E4-001_t04"),
                                    location: location))
                        } else if let argType = inference.infer(expression: argument.expression),
                            !isAssignable(
                                actual: argType,
                                expected: .simple(name: "I32", location: location))
                        {
                            try report(
                                TypeError.mismatch(
                                    expected: "I32", got: .raw(argType.describe()), location: location))
                        }
                    }
                    return
                }
                if calleeName == "LazyRef" {
                    // 类型构造器不是用户函数：只判「一个初值闭包」，元素类型由初值的返回给出。
                    if arguments.count != 1 {
                        try report(
                            TypeError.mismatch(
                                expected: DiagnosticText.key("E4-001_t24"),
                                got: DiagnosticText("E4-001_t25", ["a0": String(describing: arguments.count)]),
                                location: location))
                    }
                    return
                }
                if calleeName == "UnownedRef" {
                    // 类型构造器：一个对象实参、且只在 unsafe 上下文 —— 它声称目标必然存活。
                    if arguments.count != 1 {
                        try report(
                            TypeError.mismatch(
                                expected: DiagnosticText.key("E4-001_t26"),
                                got: DiagnosticText("E4-001_t25", ["a0": String(describing: arguments.count)]),
                                location: location))
                        return
                    }
                    try checkUnownedConstruction(arguments[0].expression, at: location)
                    return
                }
                if let varType = typeEnv.lookupVariable(name: calleeName),
                    case .function(let params, let returns, _, let usingIndices, _) = varType
                {
                    try validateCallArguments(
                        arguments: arguments,
                        signature: TypeEnvironment.FunctionSignature(
                            params: params, returns: returns, usingParamIndices: usingIndices
                        ),
                        location: location
                    )
                } else if let sig = typeEnv.lookupFunction(name: calleeName) {
                    // foreign 调用是「该消耗而未消耗」的反向缺口：安全上下文里裸调 foreign 必须拦截，
                    // 与「空 unsafe 消耗点无害」正交；`::unsafe` 函数体 / `unsafe (...)` 消耗点 / 块内自动 `::unsafe` 均放行。
                    if foreignSymbolNames.contains(calleeName), unsafeContextDepth == 0 {
                        try report(
                            TypeError.mismatch(
                                expected: DiagnosticText.key("E4-001_t06"),
                                got: DiagnosticText("E4-001_t27", ["a0": String(describing: calleeName)]),
                                location: calleeLocation
                            ))
                        return
                    }
                    // 回调实参：外部函数形参位上的函数类型要一个真地址，判据在调用点。
                    // 排在校验实参之前——签名差一位时，讲「C 会按声明调用它」比讲「类型不匹配」有用。
                    if foreignSymbolNames.contains(calleeName) {
                        try checkForeignCallbackArguments(
                            callee: calleeName, arguments: arguments, signature: sig, location: location)
                        // 变参尾的实参不在 `validateCallArguments` 的下标循环里，判据单独一条。
                        try checkForeignVariadicArguments(
                            callee: calleeName, arguments: arguments, signature: sig, location: location)
                    }
                    try validateCallArguments(
                        arguments: arguments, signature: sig, location: location, callee: .raw(calleeName),
                        arityLocation: calleeLocation)
                    // 并发进程调用点的任务隔离：引用类型不得越过 `=>` 边界。
                    if let paramNames = asyncFunctionParamNames[calleeName] {
                        try enforceTaskIsolation(
                            functionName: calleeName, paramNames: paramNames,
                            arguments: arguments, signature: sig, location: location
                        )
                    }
                    // 跨文件可见性强制：被调函数定义在其他文件且不可见时报错。
                    if let ctx = packageContext,
                        let entry = ctx.index.lookup(calleeName),
                        !entry.isVisible(from: ctx.currentFileName)
                    {
                        try report(
                            TypeError.inaccessibleSymbol(
                                name: calleeName, definedIn: entry.fileName, level: entry.visibility, location: location
                            ))
                    }
                }
            case .member(let object, let memberName, _):
                if case .identifier(let typeName, _) = object,
                    let sig = typeEnv.lookupOwnMethod(typeName: typeName, methodName: memberName)
                {
                    try validateCallArguments(
                        arguments: arguments, signature: sig, location: location,
                        callee: .raw("\(typeName).\(memberName)"))
                } else if case .identifier(let parentName, _) = object,
                    typeEnv.lookupEnumCase(enumName: parentName, caseName: memberName) != nil
                {
                    try checkEnumCaseConstruction(parent: parentName, caseName: memberName, args: arguments, location: location)
                } else if case .identifier(let aliasBase, _) = object, importAliasNames.contains(aliasBase) {
                    // 跨模块限定调用——类型层不透明（运行时限定派发），仅校验实参
                    for arg in arguments { try checkExpression(arg.expression) }
                } else if let sig = lookupMethodSignature(for: object, memberName: memberName) {
                    try validateCallArguments(
                        arguments: arguments, signature: sig, location: location, callee: .raw(memberName))
                    try enforceReadonlyReceiver(object: object, methodName: memberName, location: object.location)
                    // 通道发送实参同样受元素边界约束：接收者为推断出通配元素的 `Chan` 时，
                    // 实参类型（含嵌套字段 / 容器 / 元组 / 泛型实参）不得含 object。
                    if memberName == "send" || memberName == "trySend" || memberName == "sendWithin",
                        let recvType = inference.infer(expression: object),
                        case .generic(let container, _, _) = recvType, container == "Chan",
                        let first = arguments.first,
                        let argType = inference.infer(expression: first.expression)
                    {
                        try validateChanElement(argType, location: location)
                    }
                    // 标了 `=>` 的方法与自由函数同等对待：方法也是并发进程的派发入口。
                    if let recv = inference.infer(expression: object) {
                        let recvName: String?
                        switch recv {
                        case .simple(let n, _): recvName = n
                        case .generic(let n, _, _): recvName = n
                        default: recvName = nil
                        }
                        if let typeName = recvName,
                            let paramNames = asyncMethodParamNames["\(typeName).\(memberName)"]
                        {
                            try enforceTaskIsolation(
                                functionName: "\(typeName).\(memberName)", paramNames: paramNames,
                                arguments: arguments, signature: sig, location: location
                            )
                        }
                    }
                } else if let objType = inference.infer(expression: object) {
                    // 已知内建类型（String / Array）上调用未注册成员 → 静态报错。
                    // 接收者可能是简单类型（String）或泛型特化（Array<T>），取基类型名统一判定；
                    // 只匹配 `.simple` 的做法会让 Array<T> 的未知成员检测失效，只能运行时兜底。
                    let baseName: String?
                    switch objType {
                    case .simple(let n, _): baseName = n
                    case .generic(let n, _, _): baseName = n
                    default: baseName = nil
                    }
                    if let typeName = baseName,
                        TypeChecker.builtinTypesWithMembers.contains(typeName),
                        typeEnv.lookupMethod(typeName: typeName, methodName: memberName) == nil
                    {
                        try report(TypeError.unknownMember(typeName: .raw(typeName), memberName: memberName, location: location))
                    }
                } else if case .identifier(let typeName, _) = object,
                    typeEnv.lookupFieldTypes(typeName: typeName) != nil
                {
                    // 类型名不是值，推断为空；已登记类型上的未知成员在这里点名，不落到降载期。
                    try report(TypeError.unknownMember(typeName: .raw(typeName), memberName: memberName, location: location))
                }
            case .dotCaseRef(let caseName, _):
                // 点号用例构造（成员意图）：期望类型无关的 arity 校验与裸名同轨
                //（内建 some/none 经 parentEnum 反查为 nil 自然跳过）；期望类型决议
                // 由 refineEnumCaseConstruction / noteBareCaseOutcome 下推位承担。
                try checkEnumCaseConstruction(calleeName: caseName, args: arguments, location: location)
            default:
                // 函数类型变量调用（f(...)：高阶函数形参 / 匿名函数绑定变量）——按 callee
                // 推断出的函数类型校验实参：匿名函数参数标注与函数类型实参校验在此闭合。
                if let calleeType = inference.infer(expression: callee),
                    case .function(let params, let returns, _, let usingIndices, _) = calleeType
                {
                    try validateCallArguments(
                        arguments: arguments,
                        signature: TypeEnvironment.FunctionSignature(
                            params: params, returns: returns, usingParamIndices: usingIndices
                        ),
                        location: location
                    )
                }
            }
        default:
            invariantFailure("TypeChecker: checkCallExpr received expression outside its bucket")
        }
    }

    private func checkCollectionAccess(_ expr: Expression, allowingTry: Bool) throws {
        switch expr {
        case .member(let object, let name, let location):
            // 类型名作接收者且成员已登记为本型方法时，接收者不是值，跳过值位检查。
            if case .identifier(let receiverName, _) = object,
                typeEnv.lookupOwnMethod(typeName: receiverName, methodName: name) != nil
            {
                break
            }
            try checkExpression(object)
            try enforceUnownedAccess(object, at: location, what: DiagnosticText.key("E4-001_t37"))
            // 命名元组 `.名称` 标签访问——object 为元组类型时，name 必须在 labels 中存在，
            // 未知标签报 unknownMember；命中则跳过字段可见性检查。
            if let t = inference.infer(expression: object), case .tuple(let labels, _, _) = t {
                if !labels.contains(where: { $0 == name }) {
                    try report(TypeError.unknownMember(typeName: .raw(t.describe()), memberName: name, location: location))
                }
                break
            }
            // 字段级 type-private 强制。`_` 前缀字段仅声明类型自身方法可访问；
            // 同文件普通函数 / 跨类型方法 / 跨文件访问均报 inaccessibleField。
            try enforceFieldVisibility(object: object, fieldName: name, location: location)

        case .tuple(_, let elements, _):
            for elem in elements { try checkExpression(elem) }

        case .tupleIndex(let object, let index, let location):
            // `.0` 位置访问——object 必须推断为元组类型且索引不越界；
            // 非元组或越界均报类型错误（静态拦截，运行时另有兜底）。
            try checkExpression(object)
            if let t = inference.infer(expression: object) {
                switch t {
                case .tuple(_, let elements, _):
                    if index < 0 || index >= elements.count {
                        try report(
                            TypeError.mismatch(
                                expected: .raw("tuple(\(elements.count))"),
                                got: .raw("index \(index)"),
                                location: location
                            ))
                    }
                default:
                    try report(
                        TypeError.mismatch(
                            expected: "tuple",
                            got: .raw(t.describe()),
                            location: location
                        ))
                }
            }

        case .arrayLiteral(let elements, _):
            for elem in elements { try checkExpression(elem) }

        case .dictionaryLiteral(let entries, let location):
            for entry in entries {
                try checkExpression(entry.key)
                try checkExpression(entry.value)
                // 显式类型条目（`{k: T = v,}`）只在此处约束值，不进入降载。
                if let declared = entry.valueType,
                    let actual = inference.infer(expression: entry.value, expected: declared),
                    !isAssignable(actual: actual, expected: declared)
                {
                    try report(
                        TypeError.mismatch(
                            expected: .raw(declared.describe()),
                            got: .raw(actual.describe()),
                            location: location
                        ))
                }
            }

        case .setLiteral(let elements, _):
            for elem in elements { try checkExpression(elem) }

        case .subscript(let container, let index, _):
            try checkExpression(container)
            try checkExpression(index)
        default:
            invariantFailure("TypeChecker: checkCollectionAccess received expression outside its bucket")
        }
    }

    private func checkGenericConstruct(_ expr: Expression, allowingTry: Bool) throws {
        switch expr {
        case .genericConstruct(let typeName, let typeArgs, let arguments, let location):
            // 泛型函数调用点比对（T 占位通配）——优先于类型构造分派。
            if let expectedG = typeEnv.genericFunctionParamCount(name: typeName) {
                if typeArgs.count != expectedG {
                    try report(
                        TypeError.genericArgumentCountMismatch(
                            typeName: typeName,
                            expected: expectedG,
                            got: typeArgs.count,
                            location: location
                        ))
                } else if let sig = typeEnv.lookupSpecializedFunctionSignature(name: typeName, typeArgs: typeArgs) {
                    try validateCallArguments(
                        arguments: arguments, signature: sig, location: location, callee: .raw(typeName))
                    try checkGenericFunctionConstraints(
                        functionName: typeName, typeArgs: typeArgs, at: location)
                }
            } else if let expectedCount = typeEnv.genericParamCount(name: typeName) {
                // 泛型实例化实参个数须与声明的泛型形参个数一致。
                if typeArgs.count != expectedCount {
                    try report(
                        TypeError.genericArgumentCountMismatch(
                            typeName: typeName,
                            expected: expectedCount,
                            got: typeArgs.count,
                            location: location
                        ))
                }
            } else if let expectedG = typeEnv.genericEnumParamCount(name: typeName) {
                // 泛型枚举实参个数须与声明的泛型形参个数一致。
                if typeArgs.count != expectedG {
                    try report(
                        TypeError.genericArgumentCountMismatch(
                            typeName: typeName,
                            expected: expectedG,
                            got: typeArgs.count,
                            location: location
                        ))
                }
            } else if typeName == "LazyRef" {
                // 初值闭包的返回须与元素类型实参同型；不同型时后端会按目标类型重解释，静默错值。
                if typeArgs.count != 1 {
                    try report(
                        TypeError.genericArgumentCountMismatch(
                            typeName: typeName, expected: 1, got: typeArgs.count, location: location))
                } else if arguments.count != 1 {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t24"),
                            got: DiagnosticText("E4-001_t25", ["a0": String(describing: arguments.count)]),
                            location: location))
                } else if case .funcLiteral(let decl, _) = arguments[0].expression,
                    decl.returnTypes.count == 1,
                    decl.returnTypes[0].describe() != typeArgs[0].describe()
                {
                    try report(
                        TypeError.mismatch(
                            expected: .raw(typeArgs[0].describe()),
                            got: .raw(decl.returnTypes[0].describe()),
                            location: location))
                }
            } else if typeName == "UnownedRef" {
                // 显式类型实参形态：只判个数与实参，元素类型由类型实参说定。
                if typeArgs.count != 1 {
                    try report(
                        TypeError.genericArgumentCountMismatch(
                            typeName: typeName, expected: 1, got: typeArgs.count, location: location))
                } else if arguments.count != 1 {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t26"),
                            got: DiagnosticText("E4-001_t25", ["a0": String(describing: arguments.count)]),
                            location: location))
                } else {
                    try checkUnownedConstruction(arguments[0].expression, at: location)
                }
            } else if typeName == "Chan" {
                // 显式类型实参形态：元素类型一个，且不得含 object；构造形态与裸名同规。
                if typeArgs.count != 1 {
                    try report(
                        TypeError.genericArgumentCountMismatch(
                            typeName: "Chan", expected: 1, got: typeArgs.count, location: location))
                } else {
                    try validateChanElement(typeArgs[0], location: location)
                }
                if arguments.count > 1 {
                    try report(
                        TypeError.argumentCountMismatch(
                            expected: 1, got: arguments.count, location: location))
                } else if arguments.count == 1 {
                    let argument = arguments[0]
                    if argument.label != "capacity" {
                        try report(
                            TypeError.mismatch(
                                expected: "capacity: I32",
                                got: argument.label.map { DiagnosticText.raw("\($0):") } ?? DiagnosticText.key("E4-001_t04"),
                                location: location))
                    } else if let argType = inference.infer(expression: argument.expression),
                        !isAssignable(actual: argType, expected: .simple(name: "I32", location: location))
                    {
                        try report(
                            TypeError.mismatch(
                                expected: "I32", got: .raw(argType.describe()), location: location))
                    }
                }
            } else if typeEnv.lookupVariable(name: typeName) == nil,
                typeEnv.lookupFunction(name: typeName) != nil
            {
                // 非泛型函数带显式类型实参：声明的类型形参是 0 个，写几个都对不上。
                // 不报这条时，推断会把 `f<T>` 当类型构造，错留到更远的返回位报成类型不匹配。
                try report(
                    TypeError.genericArgumentCountMismatch(
                        typeName: typeName, expected: 0, got: typeArgs.count, location: location))
            }
        default:
            invariantFailure("TypeChecker: checkGenericConstruct received expression outside its bucket")
        }
    }

    private func checkBuiltinsAndLambdas(_ expr: Expression, allowingTry: Bool) throws {
        switch expr {
        case .funcLiteral(let decl, _):
            // 匿名函数体内部类型检查：复用 checkFuncBody——标注参数定义 + body 语句检查 +
            // 返回类型一致性（闭合缺口①）。无标注参数保持推断（checkFuncBody 跳过无标注参数，
            // body 里无类型信息时不误报）。
            try validateFuncDeclPointerTypes(decl)  // 匿名函数不是顶层声明，签名位不在那条遍历上
            try checkFuncBody(decl)

        case .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral, .stringInterpolation,
            .identifier, .selfKeyword, .selfTypeKeyword:
            break

        case .atBuiltin(let name, let arguments, let location):
            try checkAtBuiltin(name: name, arguments: arguments, location: location)

        case .dotCaseRef(let name, let location):
            // 点号用例构造（成员意图标记）：期望类型决议在 refineEnumCaseConstruction /
            // noteBareCaseOutcome 下推位承担；此处校验名字确为某枚举用例
            //（内建 Optional 的 some/none 走特判通道，不经用户枚举注册表）。
            if name != "some", name != "none", typeEnv.parentEnums(of: name).isEmpty {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText("E4-001_t28", ["a0": String(describing: name)]),
                        got: .raw(name),
                        location: location
                    ))
            }

        case .join(let inner, let location, let form):
            // 上下文判据在检查期落地，check 与 run/emit 同报规范 §8.2 的 E6-009。
            switch form {
            case .awaits:
                if !currentBodyIsAsync {
                    try report(TypeError.joinContextMismatch(location: location))
                }
            case .waits:
                if currentBodyIsAsync {
                    try report(TypeError.joinContextMismatch(location: location))
                }
            }
            try checkExpression(inner)
            // `await` / `wait` 的操作数必须是 Future<_,_>；`Chan` 不是可等待对象，
            // 接收只走方法调用（`recv` / `recvWithin` / `tryRecv` / `select`）。
            // 操作数类型推不出、是 Result 或任何其它类型都按类型不匹配拒，不跳过。
            let operandType = inference.infer(expression: inner)
            var isJoinable = false
            if let operandType,
                case .generic(let name, let params, _) = operandType,
                name == "Future",
                params.count == 2
            {
                isJoinable = true
            }
            if !isJoinable {
                try report(
                    TypeError.mismatch(
                        expected: "Future<T, Error>",
                        got: operandType.map { .raw($0.describe()) } ?? DiagnosticText.key("E4-001_t05"),
                        location: location
                    ))
            }

        case .unsafe(let operand, let location):
            // 不安全消耗点：进入不安全上下文后检查操作数。
            unsafeContextDepth += 1
            defer { unsafeContextDepth -= 1 }
            try checkExpression(operand)

        case .weakRef(let operand, let location):
            // 弱引用只对对象成立：结构、枚举、标量与函数值没有旁表，放行会让降载期无处落表。
            try checkExpression(operand)
            if let operandType = inference.infer(expression: operand) {
                var named: String? = nil
                switch operandType {
                case .simple(let name, _): named = name
                case .generic(let name, _, _): named = name
                default: break
                }
                if let named, !referenceTypeNames.contains(named) {
                    try report(
                        TypeError.weakOperandNotObject(
                            type: operandType.describe(), location: location))
                }
            }
        default:
            invariantFailure("TypeChecker: checkBuiltinsAndLambdas received expression outside its bucket")
        }
    }

    private func checkAddressAndCast(_ expr: Expression, allowingTry: Bool) throws {
        switch expr {
        case .addressOf(let operand, let location):
            // `&` 取地址仅在 unsafe 上下文可用。
            guard unsafeContextDepth > 0 else {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t06"),
                        got: DiagnosticText.key("E4-001_t29"),
                        location: location
                    ))
                return
            }
            // 取址只收变量或外部数据符号的标识符；其余形态在语义层拒，不留给降载。
            guard case .identifier(let symbolName, _) = operand else {
                try checkExpression(operand)
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t40"),
                        got: DiagnosticText.key("E4-001_t41"),
                        location: location))
                return
            }
            // 外部宏常量没有地址可取；不递归，免得未求值宏在一条表达式上再报一条。
            if macroForeignNames.contains(symbolName) {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t30"),
                        got: DiagnosticText("E4-001_t31", ["a0": String(describing: symbolName)]),
                        location: location))
                return
            }
            let foreignType = typeEnv.lookupForeignData(name: symbolName)
            let variableType = typeEnv.lookupVariable(name: symbolName)
            guard let targetType = variableType ?? foreignType else {
                if givenBlockTypeNames.contains(symbolName) {
                    try checkExpression(operand)
                    return
                }
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t40"),
                        got: DiagnosticText.key("E4-001_t41"),
                        location: location))
                return
            }
            // 外部数据符号的裸名不再递归：unsafe 已在此处判过，它也没有子表达式要查。
            if variableType != nil { try checkExpression(operand) }
            if let failure = pointerTargetFailure(in: targetType) {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t15"),
                        got: pointerTargetMessage(element: targetType, failure: failure),
                        location: location))
            }

        case .cast(let operand, let target, let location):
            try checkExpression(operand)
            // 显式转换：源与目标都必须是数值标量。指针与整数互转只在 unsafe 上下文成立，
            // 本版未接入，故落在这里的类型面判定之外，一律报错而不是静默放行。
            guard isCastableAnnotation(target) else {
                try report(
                    TypeError.mismatch(
                        expected: DiagnosticText.key("E4-001_t32"),
                        got: .raw(target.describe()),
                        location: location))
                return
            }
            if let operandType = inference.infer(expression: operand) {
                if case .simple(let enumName, _) = operandType,
                    let info = typeEnv.constantEnumInfo(name: enumName)
                {
                    // 常量枚举只许 `as 底层标量` 取整数；目标换成别的标量不是新类型转换。
                    guard case .simple(let targetName, _) = target, targetName == info.underlying else {
                        try report(
                            TypeError.mismatch(
                                expected: DiagnosticText("E4-001_t33", ["a0": String(describing: info.underlying), "a1": String(describing: enumName)]),
                                got: .raw(target.describe()),
                                location: location))
                        return
                    }
                    return
                }
                if !isCastableAnnotation(operandType) {
                    try report(
                        TypeError.mismatch(
                            expected: DiagnosticText.key("E4-001_t34"),
                            got: .raw(operandType.describe()),
                            location: location))
                } else if case .simple(let operandName, _) = operandType,
                    case .simple(let targetName, _) = target, operandName == targetName
                {
                    // 同型转换不改变值；只告警不阻断，去掉多余的 `as`。
                    warnings.append(.sameTypeCast(typeName: targetName, location: location))
                }
            }
        default:
            invariantFailure("TypeChecker: checkAddressAndCast received expression outside its bucket")
        }
    }


    /// 检查二元运算左右操作数类型是否兼容
    private func checkBinaryOperandTypes(
        left: Expression,
        op: BinaryOperator,
        right: Expression,
        location: SourceLocation
    ) throws {
        // 逻辑运算两侧都必须是 Bool：结果由运算本身定，不随操作数类型变。
        // 只看能推断成简单类型名的一侧；复杂类型与推不出的留给降载层兜底。
        if op == .and || op == .or {
            for (side, operand) in [(DiagnosticText.key("E4-001_t38"), left), (DiagnosticText.key("E4-001_t39"), right)] {
                guard case .some(.simple(let name, _)) = inference.infer(expression: operand),
                    name != "Bool"
                else { continue }
                try report(
                    TypeError.mismatch(expected: DiagnosticText("E4-001_t35", nested: ["a0": side]), got: .raw(name), location: location))
            }
            return
        }
        // 算术与比较按左右一致判断
        let needsConsistency: Bool
        switch op {
        case .plus, .minus, .multiply, .divide, .modulo,
            .bitwiseAnd, .bitwiseOr, .bitwiseXor, .leftShift, .rightShift,
            .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            needsConsistency = true
        case .assign, .plusAssign, .minusAssign, .multiplyAssign, .divideAssign,
            .moduloAssign, .andAssign, .orAssign, .xorAssign,
            .leftShiftAssign, .rightShiftAssign:
            needsConsistency = false
        // 逻辑运算已在上方按 Bool 判过，一致性这条对它们不适用。
        case .and, .or:
            needsConsistency = false
        }

        guard needsConsistency else { return }

        guard let leftType = inference.infer(expression: left),
            let rightType = inference.infer(expression: right)
        else {
            // 类型无法推断（如标识符、调用等），交由运行时处理
            return
        }

        // 元组比较：逐分量可比，标签不参与；大小比较要求每个分量可排序。
        let isComparison: Bool
        switch op {
        case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            isComparison = true
        default:
            isComparison = false
        }
        if isComparison, case .tuple(_, let leftElements, _) = leftType,
            case .tuple(_, let rightElements, _) = rightType
        {
            let ordering = !(op == .equal || op == .notEqual)
            if leftElements.count != rightElements.count {
                try report(TypeError.mismatch(
                    expected: .raw(leftType.describe()), got: .raw(rightType.describe()), location: location))
                return
            }
            for (leftElement, rightElement) in zip(leftElements, rightElements)
            where !tupleComponentComparable(leftElement, rightElement, ordering: ordering)
            {
                try report(TypeError.mismatch(
                    expected: .raw(leftElement.describe()), got: .raw(rightElement.describe()), location: location))
                return
            }
            return
        }

        let leftName = typeName(from: leftType)
        let rightName = typeName(from: rightType)

        // `Char` / `String` 视为相容对：二者表示同构，类型名不等并不代表不可运算；放宽只覆盖这一对，
        // 二元运算对称，方向性不适用。这里只放宽「能不能运算」，支持哪些算符仍是既有事实，
        // 与 `String` 一致：`+` / `==` / `!=` 有实现，`<` 一族在运行时响亮拒绝。
        if leftName != rightName, !isCharStringPair(leftName, rightName),
            NumericPromotion.widerName(leftName, rightName) == nil
        {
            try report(TypeError.mismatch(expected: .raw(leftName), got: .raw(rightName), location: location))
        }
    }

    // MARK: - 调用点校验辅助

    /// 该表达式是否为无返回值调用（返回类型为空，即 `()`）。`TypeInference` 对这类调用返回 `nil`，
    /// 与「推不出类型」同一出口，而 `nil` 在值位按「未知」放行——二者须分开：`nil` 是推不出，
    /// `()` 是没有值可给。值位消费点用本判定把后者拦下。
    private func isVoidCall(_ expression: Expression) -> Bool {
        switch expression {
        case .call(let callee, _, _):
            return isVoidCallee(callee)
        case .unsafe(let operand, _):
            return isVoidCall(operand)
        default:
            return false
        }
    }

    /// 无条件陷阱调用：`panic(消息)`。它不返回，故算作出口。
    private func isPanicCall(_ expression: Expression) -> Bool {
        switch expression {
        case .call(.identifier(let name, _), _, _):
            return name == "panic"
        case .unsafe(let operand, _):
            return isPanicCall(operand)
        default:
            return false
        }
    }

    /// 被调用者的返回类型是否为空（`()`）：自由函数 / 函数类型变量 / 方法三条登记面。
    private func isVoidCallee(_ callee: Expression) -> Bool {
        switch callee {
        case .identifier(let name, _):
            // `load` 有返回值（元素类型由实参的 `*T` 给出）；静态签名登记为空只为不绑死元素类型。
            if name == "load" { return false }
            if let sig = typeEnv.lookupFunction(name: name) { return sig.returns.isEmpty }
            if let bound = typeEnv.lookupVariable(name: name),
                case .function(_, let returns, _, _, _) = bound
            {
                return returns.isEmpty
            }
            return false
        case .member(let object, let memberName, _):
            guard let receiver = inference.infer(expression: object) else { return false }
            switch receiver {
            case .simple(let typeName, _):
                return typeEnv.lookupMethod(typeName: typeName, methodName: memberName)?
                    .returns.isEmpty ?? false
            case .generic(let typeName, let typeArgs, _):
                return typeEnv.lookupSpecializedMethod(
                    typeName: typeName, typeArgs: typeArgs, methodName: memberName
                )?.returns.isEmpty ?? false
            default:
                return false
            }
        default:
            return false
        }
    }

    /// 校验一次调用的实参：标签按名对位、位置实参填剩余位；标签面未知时沿用按位置对位。
    /// 标签面来自签名（`paramCalls`）：空数组 = 内建、函数值或未登记声明，只做类型比对。
    /// `arityLocation` 是实参个数错的主标签位：调用方给被调名字，缺省退回调用点。
    private func validateCallArguments(
        arguments: [CallArgument],
        signature sig: TypeEnvironment.FunctionSignature,
        location: SourceLocation,
        callee: DiagnosticText = DiagnosticText.key("E4-028_t01"),
        arityLocation: SourceLocation? = nil
    ) throws {
        // 值位：无返回值调用不能做实参 —— 形参宽松（`_` / `Any`）不等于值位宽松。
        // 独立成一轮，不依赖形参位置映射：变参溢出位的实参不在下方下标循环里。
        for arg in arguments where isVoidCall(arg.expression) {
            try report(TypeError.mismatch(expected: DiagnosticText.key("E4-001_t03"), got: "()", location: location))
        }
        // `using` 形参的实参可由编译器插入 ⇒ 除「全显式」外「省略式」也合法（实参个数 = 形参个数 −
        // using 个数）。映射助手把两种形态统一成「形参位置序列」，标签与位置两条通路共用它。
        let paramIndices = sig.argumentToParamIndices(argumentCount: arguments.count)
        if !sig.isVariadic && paramIndices == nil {
            try report(
                TypeError.argumentCountMismatch(
                    expected: sig.params.count - sig.usingParamIndices.count,
                    got: arguments.count,
                    location: arityLocation ?? location
                ))
        }
        let effectiveIndices = paramIndices ?? Array(sig.params.indices)
        let labels = sig.paramCalls.count == sig.params.count ? sig.paramCalls : []
        var filled = Array(repeating: false, count: sig.params.count)
        var cursor = 0

        for arg in arguments {
            let index: Int
            if let label = arg.label, !labels.isEmpty {
                guard let at = labels.firstIndex(where: { $0.name == label }) else {
                    try report(TypeError.unknownMember(typeName: DiagnosticText.key("E4-028_t01"), memberName: label, location: location))
                    continue
                }
                if filled[at] {
                    try report(TypeError.duplicateArgumentLabel(callee: callee, param: label, location: location))
                    continue
                }
                if !labels[at].takesLabel {
                    try report(TypeError.unexpectedArgumentLabel(callee: callee, param: label, location: location))
                }
                filled[at] = true
                index = at
            } else {
                while cursor < effectiveIndices.count && filled[effectiveIndices[cursor]] { cursor += 1 }
                guard cursor < effectiveIndices.count else { continue }
                index = effectiveIndices[cursor]
                cursor += 1
                if !labels.isEmpty, labels[index].takesLabel {
                    try report(
                        TypeError.missingArgumentLabel(
                            callee: callee, param: labels[index].name, paramIndex: index,
                            declFile: labels[index].declFile, declLine: labels[index].declLine,
                            location: arg.location ?? arg.expression.location))
                }
                filled[index] = true
            }
            let paramType = sig.params[index]
            if case .simple(let pname, _) = paramType, (pname == "_" || pname == "Any") { continue }
            guard let argType = inference.infer(expression: arg.expression, expected: paramType) else { continue }
            try noteBareCaseOutcome(arg.expression, actual: argType, location: location)
            // 句柄位收 Pini 串：边界上复制一份、计数交给 C。方向只有这一条——
            // 句柄变不回串（要读字节得由 C 侧给它一个入口），故不进 `isAssignable` 的通路。
            if case .simple(let expectedName, _) = paramType, expectedName == stringHandleTypeName,
                case .simple(let actualName, _) = argType, actualName == stringTypeName
            {
                continue
            }
            if !isAssignable(actual: argType, expected: paramType) {
                try report(TypeError.mismatch(expected: .raw(paramType.describe()), got: .raw(argType.describe()), location: location))
            }
        }
    }

    // MARK: - 任务隔离：跨 `=>` 边界的数据竞争防护

    /// 校验一次并发调用（被调方标了 `=>`）的实参未把引用类型带过任务边界。取类型优先级为形参声明
    /// 类型 > 实参推断类型：形参标注为 `_`/`Any` 哨兵时声明类型不携带信息，退回推断，避免「不标注
    /// 形参类型即可绕过隔离」的后门；两者都拿不到时跳过，与 validateCallArguments 的保守策略一致。
    private func enforceTaskIsolation(
        functionName: String,
        paramNames: [String],
        arguments: [CallArgument],
        signature sig: TypeEnvironment.FunctionSignature,
        location: SourceLocation
    ) throws {
        // 与 `validateCallArguments` 用**同一个**映射 —— 否则省略式调用下
        // 「越界的是哪个形参」会指错，隔离判定随之失真。
        let effectiveIndices =
            sig.argumentToParamIndices(argumentCount: arguments.count)
            ?? Array(sig.params.indices)
        for (index, arg) in arguments.enumerated() {
            var candidate: TypeAnnotation? = nil
            if index < effectiveIndices.count {
                let declared = sig.params[effectiveIndices[index]]
                if case .simple(let pname, _) = declared, pname == "_" || pname == "Any" {
                    candidate = inference.infer(expression: arg.expression)
                } else {
                    candidate = declared
                }
            } else {
                candidate = inference.infer(expression: arg.expression)
            }
            // 函数类型实参携带闭包捕获集，而 declared 形参类型不携带——须从实参实际类型取 captured 并入
            // 检测，否则闭包捕获的引用类型可借「闭包 + => 边界」双重通道偷渡。仅当实参实际类型确为带
            // 捕获的函数类型时才覆盖，非函数实参走 declared / 推断路径。
            if let actual = inference.infer(expression: arg.expression),
                case .function(_, _, let actualCaptured, _, _) = actual, !actualCaptured.isEmpty
            {
                candidate = actual
            }
            guard let argType = candidate else { continue }
            var visiting: Set<String> = []
            guard let leaked = escapingReferenceType(in: argType, visiting: &visiting) else { continue }
            let paramName = index < paramNames.count ? paramNames[index] : "#\(index + 1)"
            try report(
                TypeError.sharedReferenceAcrossTasks(
                    typeName: leaked,
                    paramName: paramName,
                    functionName: functionName,
                    location: location
                ))
        }
    }

    /// 递归判定类型是否携带引用语义（object），返回首个命中的类型名，否则 nil。必须递归：包进
    /// struct 字段或容器（`Array<Counter>` / `Future<Counter, Error>`）就能偷渡同一个 `ObjectReference`。
    /// 函数类型还下钻 captured（参数与返回不持有实例）；`visiting` 防自引用类型无限递归。
    private func escapingReferenceType(in type: TypeAnnotation, visiting: inout Set<String>) -> String? {
        switch type {
        case .simple(let name, _), .qualified(_, let name, _):
            if referenceTypeNames.contains(name) { return name }
            guard !visiting.contains(name) else { return nil }
            visiting.insert(name)
            guard let fieldTypes = typeEnv.lookupFieldTypes(typeName: name) else { return nil }
            for field in fieldTypes {
                if let hit = escapingReferenceType(in: field, visiting: &visiting) { return hit }
            }
            return nil
        case .tuple(_, let elements, _):
            for element in elements {
                if let hit = escapingReferenceType(in: element, visiting: &visiting) { return hit }
            }
            return nil
        case .generic(let name, let params, _):
            if referenceTypeNames.contains(name) { return name }
            for param in params {
                if let hit = escapingReferenceType(in: param, visiting: &visiting) { return hit }
            }
            return nil
        case .function(_, _, let captured, _, _):
            for cap in captured {
                if let hit = escapingReferenceType(in: cap, visiting: &visiting) { return hit }
            }
            return nil
        case .pointer(let element, _):
            // `*T` 禁 object（ARC 隔离），元素理论上不会是引用类型；
            // 仍递归下钻以防御含 object 的纯值结构体被误用作指针元素。
            return escapingReferenceType(in: element, visiting: &visiting)
        }
    }

    /// 经接收者表达式推断对象类型，交 `lookupAnyMethod` 分派（泛型模板特化 + 内建容器元素回填）。
    private func lookupMethodSignature(for object: Expression, memberName: String) -> TypeEnvironment.FunctionSignature? {
        guard let raw = inference.infer(expression: object) else { return nil }
        // 无主引用透传：方法在元素类型上找；unsafe 门禁由调用点单独把关。
        let objType = unwrapUnownedReceiver(raw).type
        switch objType {
        case .simple(let typeName, _):
            if let sig = typeEnv.lookupAnyMethod(typeName: typeName, typeArgs: nil, methodName: memberName) {
                return sig
            }
            if let constraint = activeGenericConstraints[typeName] {
                let parts = traitConstraintParts(constraint)
                if !parts.traitName.isEmpty {
                    return typeEnv.lookupTraitMethodSignature(
                        traitName: parts.traitName, typeArgs: parts.args, methodName: memberName)
                }
            }
            return nil
        case .generic(let typeName, let typeArgs, _):
            return typeEnv.lookupAnyMethod(typeName: typeName, typeArgs: typeArgs, methodName: memberName)
        default:
            return nil
        }
    }
}
