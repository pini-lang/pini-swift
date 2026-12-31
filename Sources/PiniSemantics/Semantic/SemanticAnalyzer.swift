import Foundation
import PiniSyntax

/// 语义分析器
/// 负责语义检查：变量是否定义、函数是否定义、类型是否定义等
public final class SemanticAnalyzer {
    public var symbolTable: SymbolTable

    /// 本模块枚举的「case 名 → 父枚举名列表」与「枚举名 → 全部 case 名」，在
    /// `registerTopLevelDecl` 预登记阶段填充，供 `checkValidatedMatch` 做 best-effort 穷尽性校验。
    /// case 名按枚举命名空间隔离，故天然是多父映射，穷尽性校验对跨枚举同名碰撞做退化处理。
    private var enumCaseParents: [String: [String]] = [:]
    private var enumAllCases: [String: [String]] = [:]
    /// 常量枚举名：它们的 match 穷尽性不因写了 `case _:` 而豁免。
    private var constantEnumNames: Set<String> = []

    /// 内建泛型枚举没有源码声明：`Result` 的用例集在此登记，供臂名与穷尽性判定共用。
    /// `Optional` 不登记——规范未定其穷尽性，只走类型层的名字与绑定检查。
    private static let builtinEnumCases: [String: [String]] = ["Result": ["ok", "err"]]

    /// 名字级「变量 / 参数 / 方法可见字段 → 类型名」登记，`typeNameOf` 的输入：让 `match` 按被匹配
    /// 值的类型解析父枚举，而不是按 case 名反查。判不出类型时不留登记，上层据此跳过校验。
    /// 进入块 / 函数时快照、离开时回滚，使同名遮蔽不把外层类型带给内层之后的判断。
    private var declaredTypes: [String: String] = [:]
    /// 当前函数作用域内的泛型形参名：体内按类型值绑定，类型实参位认它们为类型而非局部变量。
    private var activeGenericTypeParams: Set<String> = []
    /// 写自身方法分析：`using` 形参调用写自身方法时据此发竞争风险警告。
    private var writeSelfAnalysis = WriteSelfAnalysis()

    /// 类型字段表（登记阶段填充），供实现块方法体检查时注入 self 字段作用域。
    private var typeFields: [String: [FieldDecl]] = [:]

    /// 语义警告（非致命）：目前只含未使用局部变量，检测点在块作用域。
    public private(set) var warnings: [SemanticWarning] = []

    // 当前文件的注入导入（`_` 前缀别名 → 目标 public 符号集）与裸名集。
    // 注入 = 全导入：目标 public 符号进入本文件裸名空间（文件级）；冲突即 E3-013。
    private struct InjectedImport {
        let alias: String
        /// 目标包名，供「未被使用」警告的文案用；清单读不到时退回别名去掉 `_`。
        let targetName: String
        let symbols: Set<String>
        /// 可裸写的枚举用例名；与 `symbols` 分属两条解析通道，判「用过没有」时两条都算。
        let caseNames: Set<String>
        let location: SourceLocation
    }
    private var currentInjections: [InjectedImport] = []
    private var currentInjectNames: Set<String> = []
    /// 本文件真正引用过的注入别名：裸名、裸 `.用例`、`_别名.符号` 限定访问任一命中即记。
    /// 只用于 E7-010 的清理判据，不参与解析——漏记的后果是少报一条警告，不会误删仍在用的行。
    private var usedInjectionAliases: Set<String> = []
    private var deferredInjectConflict: SemanticError? = nil

    /// 已被读取引用的符号名集合（`requireDefined` 解析命中时记录）。
    /// 已知限制：name 级键，跨作用域同名符号会互相「洗白」未使用判定；符号表结构化（唯一 id）后升级。
    private var usedSymbols: Set<String> = []

    /// import 别名登记表：别名 → (publicSymbols 跨模块可引入集, allSymbols 全部顶级符号)。
    /// 静态互斥：本地符号声明与别名同名即重声明错误。
    private var importAliasInfos: [String: (publicSymbols: Set<String>, allSymbols: Set<String>)] = [:]
    /// 别名 → 该模块导出的枚举用例名。限定写法 `别名.用例` 只认本别名这一份；
    /// 与 `importedCaseNames` 分开是因为显式别名不进裸名空间，用例名不能跟着全局可见。
    private var importAliasCaseNames: [String: Set<String>] = [:]
    /// 点号用例构造（成员意图）的名字登记集：全部已见枚举用例名（含内建 Optional 的
    /// some/none）。与前导点解析配套——`.name` 只要求名字是某枚举的用例，不受本地位
    /// 遮蔽影响（前导点已声明成员归属，期望类型决议在类型层完成）。
    private var enumCaseNames: Set<String> = ["some", "none"]
    /// 隐式导入（`_别名`）带来的 public 枚举用例名：`.用例` 的归属在声明侧已定，
    /// 本单元只需要「这个名字存在」这一关，故与本地用例名分开放，不并进 `enumCaseNames`。
    private var importedCaseNames: Set<String> = []
    /// 显式别名导入的用例名：它不进裸名空间，只让前导点 `.用例` 过「名字存在」这一关。
    /// 前导点本身即声明了「这是某枚举的成员」，归属与穷尽性由类型层与模式检查判，不靠这张表。
    private var importedDotCaseNames: Set<String> = []

    /// capture 校验上下文栈：每个活跃匿名函数字面量一层
    ///（boundary = 字面量体作用域边界；captured = 已先行声明的捕获名集合）。
    /// ①引用外层局部未捕获 → captureWithoutDeclaration；嵌套字面量各持独立一层。
    private var captureContexts: [(boundary: Scope, captured: Set<String>)] = []

    /// 多文件包分析时的包级符号索引与当前正在分析的文件名。
    /// 单文件模式（`analyze(module:)`）下恒为 `nil`，故单文件路径不受影响。
    private var packageContext: (index: PackageSymbolIndex, currentFileName: String)? = nil

    /// 生成面跳过名：`pini bind` 看见却没有产出声明的宏名与理由。
    /// 只在名字解析失败时使用，不产生符号、不参与类型，故解析命中时它完全不可见。
    private var unavailableForeignNames: [String: DiagnosticText] = [:]

    /// 本模块的外部符号表：跨文件合并与冲突裁决在注册之前一次做完，注册阶段只认合并后的那一份。
    /// `nil` 表示建表已失败（收集模式），此后外部符号按原样逐个登记，不再判冲突。
    private var foreignSymbols: ForeignSymbolTable?
    /// 本次分析里已登记进符号表的外部符号名。每个文件一份符号表，故随文件重置。
    private var registeredForeignNames: Set<String> = []

    public init() {
        self.symbolTable = SymbolTable()
        installIdentityHooks()
        installBuiltinEnums()
        registerBuiltins()
    }

    /// 混淆告警挂在符号表上：同作用域的每次定义都判一次，分析器只负责收结果。
    private func installIdentityHooks() {
        symbolTable.onConfusableIdentifier = { [weak self] name, existing, location in
            self?.warnings.append(
                .confusableIdentifier(name: name, existing: existing, location: location))
        }
    }

    /// 重置符号表为干净全局作用域并重新登记内建（多文件模式下每个文件独立分析用）。
    private func resetSymbolTable() {
        symbolTable = SymbolTable()
        installIdentityHooks()
        enumCaseParents = [:]
        enumAllCases = [:]
        constantEnumNames = []
        installBuiltinEnums()
        usedSymbols = []  // B2：每文件独立的读取引用集（跨文件同名不互相洗白）
        registerBuiltins()
    }

    /// 把内建泛型枚举的用例集装回两张表：用例名要能判可达，父枚举要能判归属。
    /// 表清空的两个入口（构造与逐文件重置）都经这里，避免内建用例只活到第一个文件。
    private func installBuiltinEnums() {
        for (name, cases) in Self.builtinEnumCases {
            enumAllCases[name] = cases
            for c in cases { enumCaseParents[c, default: []].append(name) }
        }
    }

    private func registerBuiltins() {
        let dummyLoc = SourceLocation(line: 0, column: 0, fileName: "<builtin>")
        // 内建符号从单点登记表（BuiltinRegistry）派生：名字与归组只声明一次，解释器 / 类型检查 /
        // 本层各自取用。本层不登记则示例或用户代码调用这些自由函数会被误报 undefinedFunction；
        // 字符串成员方法走成员调用路径、不经符号表，无需登记。表里除函数还有值，按值类型分流登记。
        for decl in BuiltinRegistry.decls where decl.definesSymbol {
            let kind: SymbolKind =
                decl.valueType == nil
                ? .function
                : .variable(isMutable: false)
            symbolTable.define(Symbol(name: decl.name, kind: kind, location: dummyLoc))
        }
    }

    /// 分析模块
    public func analyze(module: Module) throws {
        unavailableForeignNames = [:]
        try analyzeModule(module)
    }

    /// 单模块主体：入口负责重置状态，包级入口据此携带跳过名表。
    private func analyzeModule(_ module: Module) throws {
        warnings = []  // B2：每次分析重置（实例可复用）
        writeSelfAnalysis = WriteSelfAnalysis(declarations: module.declarations)
        usedSymbols = []
        // 登记 import 别名（被引入模块的加载与环检测由加载器负责）。
        importAliasInfos = [:]
        importAliasCaseNames = [:]
        importedCaseNames = []
        importedDotCaseNames = []
        for imp in module.imports {
            let dir = (imp.location.fileName as NSString).deletingLastPathComponent
            let loaded = try ModuleDependencyLoader.shared.load(packagePath: imp.packagePath, relativeTo: dir)
            writeSelfAnalysis.merge(WriteSelfAnalysis(declarations: loaded.declarations))
            importAliasInfos[imp.alias] = (loaded.publicSymbols, loaded.allSymbols)
            importAliasCaseNames[imp.alias] = loaded.caseNames
            // 裸 `.用例` 只在 `_别名` 下进裸名空间；普通别名走限定访问，不进这一关。
            if imp.alias.hasPrefix("_") { importedCaseNames.formUnion(loaded.caseNames) }
            importedDotCaseNames.formUnion(loaded.caseNames)
        }

        try setupInjections(for: module)
        defer { teardownInjections() }
        // 外部符号先建表：同名同型合并、异型与同名冲突都在声明处定案，注册阶段才有一份确定的名字。
        foreignSymbols = try ForeignSymbolTable.build(
            units: [
                (fileName: module.location.fileName, declarations: module.declarations, exports: module.exports)
            ])
        registeredForeignNames = []
        // 预置声明（宿主提供）先注册，让语言预置的名字在本文件里存在——缺了这步，该名字落在值位会被
        // 判「未定义变量」，而它确实存在、只是不能作值。只注册未被本模块占名的那些：用户已占名时
        // 再注册会被判重声明，而这类名字的处置承诺是用户声明优先（让位规则，与降载层同源）。
        for decl in PredefinedDecls.effective(in: module.declarations) {
            try registerTopLevelDecl(decl)
        }
        // 第一遍：预注册所有顶级声明
        for decl in module.declarations {
            try registerTopLevelDecl(decl)
        }

        try checkTypeNameConflicts(module.declarations)

        // 第二遍：检查函数体
        for decl in module.declarations {
            try checkTopLevelDecl(decl)
        }
        appendErrorCodeWarnings(module)
        appendForeignPortabilityWarnings(module)
        if let c = deferredInjectConflict { throw c }
        emitUnusedInjectionWarnings(for: module)
    }

    /// 分析包（多文件 / 单文件统一入口）。单文件包直接委托 `analyze(module:)`，行为等价；多文件包
    /// 先建包级符号索引（跨文件重声明在此抛出），再逐文件分析——每个文件用干净符号表承载自身
    /// 顶级声明，跨文件引用经索引解析并 enforce 4 级可见性。
    public func analyze(package: Package) throws {
        warnings = []  // B2：每包重置（实例可复用）
        unavailableForeignNames = package.unavailableNames
        if package.fileUnits.count <= 1 {
            let module =
                package.fileUnits.first?.module
                ?? Module(
                    declarations: [], imports: [], exports: [],
                    location: SourceLocation(line: 0, column: 0, fileName: package.name))
            try analyzeModule(module)
            return
        }

        let index = try PackageSymbolIndex.build(package: package)
        writeSelfAnalysis = WriteSelfAnalysis(declarations: package.fileUnits.flatMap { $0.module.declarations })
        // 建表覆盖全包：外部符号是模块级资源，跨文件同名必须在这里定案，
        // 晚一步就退回「后注册者覆盖前者」的松口径。
        foreignSymbols = try ForeignSymbolTable.build(
            units: package.fileUnits.map {
                (fileName: $0.fileName, declarations: $0.module.declarations, exports: $0.module.exports)
            })
        for unit in package.fileUnits {
            resetSymbolTable()
            registeredForeignNames = []
            packageContext = (index: index, currentFileName: unit.fileName)
            defer { packageContext = nil }
            importAliasInfos = [:]
            importAliasCaseNames = [:]
            importedCaseNames = []
            importedDotCaseNames = []
            for imp in unit.module.imports {
                let dir = (imp.location.fileName as NSString).deletingLastPathComponent
                let loaded = try ModuleDependencyLoader.shared.load(packagePath: imp.packagePath, relativeTo: dir)
                writeSelfAnalysis.merge(WriteSelfAnalysis(declarations: loaded.declarations))
                importAliasInfos[imp.alias] = (loaded.publicSymbols, loaded.allSymbols)
                importAliasCaseNames[imp.alias] = loaded.caseNames
                if imp.alias.hasPrefix("_") { importedCaseNames.formUnion(loaded.caseNames) }
                importedDotCaseNames.formUnion(loaded.caseNames)
            }
            try setupInjections(for: unit.module)
            defer { teardownInjections() }

            // 预置声明先注册（理由见单模块入口）；本路径逐文件独立符号表，
            // 故每个文件各注册一份，互不冲突。
            for decl in PredefinedDecls.effective(in: unit.module.declarations) {
                try registerTopLevelDecl(decl)
            }
            // 第一遍：预注册当前文件自身的顶级声明（跨文件符号不入本表，防 private 泄漏）
            for decl in unit.module.declarations {
                try registerTopLevelDecl(decl)
            }
            try checkTypeNameConflicts(unit.module.declarations)
            // 第二遍：检查当前文件函数体（引用点经索引做跨文件可见性 enforce）
            for decl in unit.module.declarations {
                try checkTopLevelDecl(decl)
            }
            appendForeignPortabilityWarnings(unit.module)
            if let c = deferredInjectConflict { throw c }
            // 必须在 teardown 之前发：注入清单与引用记录都在 teardown 里清空。
            emitUnusedInjectionWarnings(for: unit.module)
        }
        // 导出面与错误类型可能分处两个文件，逐文件算码表只能看到一半；合成一次再发警告，
        // 否则「导出函数与错误类型分处两文件」的包永远不提醒。
        appendErrorCodeWarnings(
            Module(
                declarations: package.fileUnits.flatMap { $0.module.declarations },
                exports: package.fileUnits.flatMap { $0.module.exports },
                location: package.location))
    }

    /// 码表的两类提醒同源：自动码不承诺稳定，撞码让 C 侧分不清。排一次表，两条都从结果里读 ——
    /// 分开排会让警告与导出面看到的不是同一张表。
    private func appendErrorCodeWarnings(_ module: Module) {
        let plan = ErrorCodePlan.build(module: module)
        for entry in plan.automaticEntries {
            warnings.append(
                .automaticErrorCode(
                    typeName: entry.typeName, code: entry.code, location: entry.location))
        }
        appendDuplicateErrorCodeWarnings(plan)
    }

    /// 只在一条通道上成立的能力，在声明处提醒一次：变参调用需要 C 变参 ABI，
    /// 句柄要用到运行时段的符号 —— 两者解释器都给不了。写声明时就知道，好过跑起来才发现。
    private func appendForeignPortabilityWarnings(_ module: Module) {
        for decl in module.declarations {
            guard case .foreignDecl(let block) = decl else { continue }
            for symbol in block.symbols {
                if symbol.isVariadic {
                    warnings.append(
                        .variadicForeignSymbol(name: symbol.name, location: symbol.location))
                }
                // 句柄只看函数条目：数据符号的标注位在 `ffiType(.data)` 那一层就已被拒。
                if symbol.isFunction,
                    (symbol.paramTypes + symbol.returnTypes).contains(where: \.mentionsStringHandle)
                {
                    warnings.append(
                        .stringHandleForeignSymbol(name: symbol.name, location: symbol.location))
                }
            }
        }
    }

    /// 同一个码落在两个条目上，且至少一方是手写码：能自动避让的来源（自动、散列）已经避开了，
    /// 剩下的相撞只可能是作者写重或手写码压到了派生码上。合并成同一状态可能是有意的，故只提醒。
    private func appendDuplicateErrorCodeWarnings(_ plan: ErrorCodePlan) {
        var grouped: [Int32: [PiniErrorCode]] = [:]
        for entry in plan.entries { grouped[entry.code, default: []].append(entry) }
        for code in grouped.keys.sorted() {
            guard let group = grouped[code], group.count > 1,
                group.contains(where: { $0.source == .declared }),
                let anchor = group.first(where: { $0.source == .declared })
            else { continue }
            let others = group.filter { $0.display != anchor.display }
                .map { "'\($0.display)'" }.sorted().joined(separator: "、")
            warnings.append(
                .duplicateErrorCode(
                    code: code, first: anchor.display, others: others,
                    location: anchor.location))
        }
    }

    // MARK: - 隐式别名注入（全导入 + 裸调用，冲突即 E3-013）

    /// 收集本文件的注入导入并安装哨兵。`_别名 = path` 的别名不必等于目标模块名，不一致仅发弱警告；
    /// 注入的 public 符号进入本文件裸名空间，可裸调用或 `_别名.符号` 限定；与本文件任何可裸引用名
    /// 相撞即报错，修复方式是改写显式别名并限定调用。
    private func setupInjections(for module: Module) throws {
        currentInjections = []
        currentInjectNames = []
        usedInjectionAliases = []
        var explicitAliasNames = Set<String>()
        for imp in module.imports {
            if imp.alias.hasPrefix("_") {
                let dir = (imp.location.fileName as NSString).deletingLastPathComponent
                let loaded = try ModuleDependencyLoader.shared.load(packagePath: imp.packagePath, relativeTo: dir)
                let canonical = ModuleDependencyLoader.shared.canonicalPath(
                    packagePath: imp.packagePath,
                    relativeTo: dir)
                let targetName = (try? FileLoader.loadManifest(directory: canonical))?.name
                    ?? String(imp.alias.dropFirst())
                currentInjections.append(
                    InjectedImport(
                        alias: imp.alias, targetName: targetName,
                        symbols: loaded.publicSymbols, caseNames: loaded.caseNames,
                        location: imp.location))
                // 跨包枚举登记：注入的裸 `.用例` 要能判穷尽与可达，判定表只认本文件声明，
                // 故把目标模块的 public 枚举并进来。同名 case 跨枚举合法，按父枚举多值累积。
                for decl in loaded.declarations {
                    guard case .enumDecl(let e) = decl, loaded.publicSymbols.contains(e.name) else { continue }
                    enumAllCases[e.name] = e.cases.map(\.name)
                    if e.cases.contains(where: { $0.constantType != nil || $0.constantValue != nil }) {
                        constantEnumNames.insert(e.name)
                    }
                    for enumCase in e.cases {
                        enumCaseParents[enumCase.name, default: []].append(e.name)
                    }
                }
                // #1 弱警告：别名（去 `_`）与目标模块名不一致——检查但不强制
                if targetName != String(imp.alias.dropFirst()) {
                    warnings.append(
                        .implicitAliasNameMismatch(
                            alias: imp.alias, targetName: targetName,
                            location: imp.location))
                }
            } else {
                explicitAliasNames.insert(imp.alias)
            }
        }
        for inj in currentInjections { currentInjectNames.formUnion(inj.symbols) }

        // (b) 注入 vs 注入：两个隐式模块导出同名符号
        for i in 0..<currentInjections.count {
            for j in (i + 1)..<currentInjections.count {
                let a = currentInjections[i], b = currentInjections[j]
                if let s = a.symbols.intersection(b.symbols).sorted().first {
                    throw SemanticError.injectedSymbolConflict(
                        symbol: s,
                        holder: DiagnosticText("E3-013_r01", ["a0": String(describing: a.alias), "a1": String(describing: b.alias)]),
                        location: b.location)
                }
            }
        }
        // (c) 注入 vs 显式别名 / 内建
        let builtinNames = Set(BuiltinRegistry.decls.filter(\.definesSymbol).map(\.name))
        for inj in currentInjections {
            for s in inj.symbols.sorted() {
                if explicitAliasNames.contains(s) {
                    throw SemanticError.injectedSymbolConflict(
                        symbol: s,
                        holder: DiagnosticText("E3-013_r02", ["a0": String(describing: inj.alias), "a1": String(describing: s)]), location: inj.location)
                }
                if builtinNames.contains(s) {
                    throw SemanticError.injectedSymbolConflict(
                        symbol: s,
                        holder: DiagnosticText("E3-013_r03", ["a0": String(describing: inj.alias), "a1": String(describing: s)]), location: inj.location)
                }
            }
        }
        // (a) 注入 vs 本文件顶级/局部声明：哨兵挂到符号表，define 命中即记录（两遍均生效）
        symbolTable.forbiddenNames = currentInjectNames
        symbolTable.onForbiddenDefine = { [weak self] name in
            guard let self, self.deferredInjectConflict == nil else { return }
            if let inj = self.currentInjections.first(where: { $0.symbols.contains(name) }) {
                self.deferredInjectConflict = SemanticError.injectedSymbolConflict(
                    symbol: name,
                    holder: DiagnosticText("E3-013_r04", ["a0": String(describing: inj.alias), "a1": String(describing: name)]),
                    location: inj.location)
            }
        }
    }

    private func teardownInjections() {
        symbolTable.forbiddenNames = []
        symbolTable.onForbiddenDefine = nil
        currentInjections = []
        currentInjectNames = []
        usedInjectionAliases = []
    }

    /// 命中注入符号时把来源别名记为「已用」。同名只可能来自一个注入——注入之间的同名冲突
    /// 在 `setupInjections` 已报，故命中多个时全记，宁可少报一条死行也不误判。
    private func markInjectionUsed(symbol name: String) {
        for inj in currentInjections where inj.symbols.contains(name) {
            usedInjectionAliases.insert(inj.alias)
        }
    }

    /// 裸 `.用例` 的同一登记：用例名走 `importedCaseNames` 这条通道，与普通符号分开判。
    private func markInjectionUsed(case name: String) {
        for inj in currentInjections where inj.caseNames.contains(name) {
            usedInjectionAliases.insert(inj.alias)
        }
    }

    /// 类型位的名字不走 `requireDefined`，须把注解单独扫一遍：漏了这条，只在签名或字段里
    /// 用到注入类型的文件会被判成死行，照警告删行会让类型静默退化成 unknown。
    private func markInjectionsUsedInTypes(_ module: Module) {
        func visit(_ annotation: TypeAnnotation?) {
            guard let annotation else { return }
            switch annotation {
            case .simple(let name, let typeLocation):
                markInjectionUsed(symbol: name)
            case .qualified(let owner, let name, _):
                // 限定名自带模块前缀：别名本身即已用，末段名不再当裸注入名算一遍。
                usedInjectionAliases.insert(owner)
                markInjectionUsed(symbol: name)
            case .tuple(_, let elements, _):
                for e in elements { visit(e) }
            case .generic(let name, let params, let typeLocation):
                markInjectionUsed(symbol: name)
                for p in params { visit(p) }
            case .function(let params, let returns, _, _, _):
                for p in params { visit(p) }
                for r in returns { visit(r) }
            case .pointer(let element, _):
                visit(element)
            }
        }
        func visitMethod(_ f: FuncDecl) {
            for p in f.params { visit(p.typeAnnotation) }
            for r in f.returnTypes { visit(r) }
        }
        for decl in module.declarations {
            switch decl {
            case .structDecl(let s):
                for f in s.fields { visit(f.typeAnnotation) }
                for m in s.methods { visitMethod(m) }
            case .objectDecl(let o):
                for f in o.fields { visit(f.typeAnnotation) }
                for m in o.methods { visitMethod(m) }
            case .givenDecl(let g):
                for f in g.fields { visit(f.typeAnnotation) }
                for m in g.methods { visitMethod(m) }
            case .enumDecl(let e):
                for c in e.cases { for p in c.associatedParams { visit(p.type) } }
                for m in e.methods { visitMethod(m) }
            case .funcDecl(let f):
                visitMethod(f)
            case .traitDecl(let t):
                for s in t.signatures { visitMethod(s) }
            case .implDecl(let e):
                for m in e.methods { visitMethod(m) }
            case .varDecl(let st), .statement(let st):
                if case .varDecl(_, let annotation, _, _, _) = st { visit(annotation) }
            case .foreignDecl, .importDecl, .exportDecl:
                break  // 外部符号用 C 类型面，导入/导出块不引入类型注解
            }
        }
    }

    /// 每个文件分析收尾调用一次：一个公开名都没被引用过的注入别名发 E7-010。
    /// 判据取「三条通道都没命中」——裸名、裸用例、限定访问；只用前两条会把仍在限定调用的行判成死行。
    private func emitUnusedInjectionWarnings(for module: Module) {
        markInjectionsUsedInTypes(module)
        for inj in currentInjections where !usedInjectionAliases.contains(inj.alias) {
            warnings.append(
                .unusedInjectedAlias(
                    alias: inj.alias, targetName: inj.targetName, location: inj.location))
        }
    }

    /// 包级用例判定：跨文件的用例声明在包索引里，按可见性与种类两关确认。
    private func packageDeclaresCase(_ name: String) -> Bool {
        if importedCaseNames.contains(name) {
            markInjectionUsed(case: name)
            return true
        }
        guard let ctx = packageContext, let entry = ctx.index.lookup(name) else { return false }
        return entry.kind == .enumCase && entry.isVisible(from: ctx.currentFileName)
    }

    /// 引用点解析单点：先查当前文件作用域；未命中且处于多文件包时查包级索引，
    /// 按符号的可见性级别判定（private / internal 跨文件不可见 → `inaccessibleSymbol`）。
    /// 单文件模式下 `packageContext` 为 nil，判据与单纯的符号表解析一致。
    private func requireDefined(_ name: String, _ location: SourceLocation, isFunction: Bool) throws {
        // 内建类型名静态层无需注册：裸 `Optional` / `Optional.none` 与解释器特判对齐；
        // `LazyRef`、`UnownedRef` 是类型构造器而不是用户函数，省略类型实参的写法没有声明可查。
        if name == "Optional" || name == "LazyRef" || name == "UnownedRef" { return }
        if let hit = symbolTable.resolveWithScope(name) {
            // ①：匿名函数体内引用外层局部变量时，其 capture 声明须先于本使用出现
            if let ctx = captureContexts.last,
                !hit.scope.isWithin(ctx.boundary),
                Self.isCapturableKind(hit.symbol.kind),
                !ctx.captured.contains(name)
            {
                throw SemanticError.captureWithoutDeclaration(name: name, location: location)
            }
            usedSymbols.insert(name)  // B2：记录读取引用（未使用检测依据）
            return
        }
        if let ctx = packageContext,
            let entry = ctx.index.lookup(name)
        {
            if entry.isVisible(from: ctx.currentFileName) { return }
            throw SemanticError.inaccessibleSymbol(
                name: name, definedIn: entry.fileName, level: entry.visibility, location: location
            )
        }
        // 未命中本地/包级时，注入的 public 符号可裸引用（文件级全导入；冲突已由哨兵排除）
        if currentInjectNames.contains(name) {
            markInjectionUsed(symbol: name)
            return
        }
        // 生成面见过这个名字却没产出声明：报「翻译没做」比报「没定义」多给一条出路。
        if let reason = unavailableForeignNames[name] {
            throw SemanticError.untranslatedForeignMacro(
                name: name, reason: reason, location: location)
        }
        if isFunction {
            throw SemanticError.undefinedFunction(name: name, location: location)
        } else {
            throw SemanticError.undefinedVariable(name: name, location: location)
        }
    }

    /// 收集模式分析：不抛出，返回模块内全部语义错误，用于多错误同报。注册阶段逐顶级声明 catch 并
    /// 继续（遇重声明仍尝试登记该名，避免后续误报未定义）；检查阶段同样逐声明继续，但函数体内
    /// 仍遇错即抛，不跨函数累积。
    public func analyzeCollecting(module: Module) -> [SemanticError] {
        warnings = []  // B2：收集模式同样重置（实例可复用）
        writeSelfAnalysis = WriteSelfAnalysis(declarations: module.declarations)
        unavailableForeignNames = [:]
        usedSymbols = []
        var errors: [SemanticError] = []
        // 登记 import 别名（与 analyze(module:) 同规则）；加载失败收集为诊断
        importedCaseNames = []
        importedDotCaseNames = []
        for imp in module.imports {
            let dir = (imp.location.fileName as NSString).deletingLastPathComponent
            do {
                let loaded = try ModuleDependencyLoader.shared.load(packagePath: imp.packagePath, relativeTo: dir)
                writeSelfAnalysis.merge(WriteSelfAnalysis(declarations: loaded.declarations))
                importAliasInfos[imp.alias] = (loaded.publicSymbols, loaded.allSymbols)
                importAliasCaseNames[imp.alias] = loaded.caseNames
                if imp.alias.hasPrefix("_") { importedCaseNames.formUnion(loaded.caseNames) }
                importedDotCaseNames.formUnion(loaded.caseNames)
            } catch let e as SemanticError {
                errors.append(e)
            } catch {
                errors.append(.moduleRootMissing(path: imp.packagePath))
            }
        }

        // 外部符号建表：失败收成一条诊断并把表置空，后续按原样登记，其它问题照旧报得出来。
        do {
            foreignSymbols = try ForeignSymbolTable.build(
                units: [
                    (fileName: module.location.fileName, declarations: module.declarations, exports: module.exports)
                ])
        } catch let error as SemanticError {
            errors.append(error)
            foreignSymbols = nil
        } catch {}
        registeredForeignNames = []

        // 预置声明先注册 —— 与单错误入口同一规则、同一顺序，理由见那里。
        //  注意  本入口是 `pini check` 实际走的那个：只在另一处加，命令行探针会**照旧**报
        // 「未定义的变量」，而单元测试（走前者）却绿 ⇒ 一处漏改会伪装成「已修好」。
        for decl in PredefinedDecls.effective(in: module.declarations) {
            do {
                try registerTopLevelDecl(decl)
            } catch let error as SemanticError {
                errors.append(error)
            } catch {
                // 非 SemanticError 不阻断后续（与下面同规）
            }
        }

        for decl in module.declarations {
            do {
                try registerTopLevelDecl(decl)
            } catch let error as SemanticError {
                errors.append(error)
                recoverRegister(decl)
            } catch {
                // 非 SemanticError 不阻断后续（理论不应发生）
            }
        }

        // 名字空间冲突并入收集模式诊断，与其余语义错误同批返回。
        do {
            try checkTypeNameConflicts(module.declarations)
        } catch let error as SemanticError {
            errors.append(error)
        } catch {}

        for decl in module.declarations {
            do {
                try checkTopLevelDecl(decl)
            } catch let error as SemanticError {
                errors.append(error)
            } catch {
                // 同上
            }
        }

        appendErrorCodeWarnings(module)
        warnings = DiagnosticDedupe.unique(warnings)
        return DiagnosticDedupe.unique(errors)
    }

    /// 重声明导致 registerTopLevelDecl 中途失败时，尽力把该声明头登记进符号表，
    /// 以免后续合法引用被误报为未定义（仅收集模式走这条路径）。
    private func recoverRegister(_ decl: TopLevelDecl) {
        switch decl {
        case .structDecl(let s):
            symbolTable.define(Symbol(name: s.name, kind: .struct, location: s.location))
        case .objectDecl(let o):
            symbolTable.define(Symbol(name: o.name, kind: .object, location: o.location))
        case .enumDecl(let e):
            symbolTable.define(Symbol(name: e.name, kind: .enum, location: e.location))
            for enumCase in e.cases {
                symbolTable.define(Symbol(name: enumCase.name, kind: .enumCase, location: enumCase.location))
                enumCaseNames.insert(enumCase.name)
            }
        case .funcDecl(let f):
            symbolTable.define(Symbol(name: f.name, kind: .function, location: f.location))
        case .traitDecl(let t):
            symbolTable.define(Symbol(name: t.name, kind: .trait, location: t.location))
        case .givenDecl(let g):
            // 给定块是具名复合类型 ⇒ 纳入包级符号表（与对象同族）。
            symbolTable.define(Symbol(name: g.name, kind: .object, location: g.location))
        case .foreignDecl(let fd):
            for symbol in fd.symbols where registeredForeignNames.insert(symbol.name).inserted {
                symbolTable.define(Symbol(name: symbol.name, kind: .foreignSymbol, location: symbol.location))
            }
        case .implDecl, .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    // MARK: - 注册阶段（重声明检测）

    // 第一遍预注册：若同名顶级符号已存在则抛出 redeclaredSymbol。
    // 注：当前为「遇错即抛」单错误模式；错误收集接入后可累积多错误。
    private func registerTopLevelDecl(_ decl: TopLevelDecl) throws {
        switch decl {
        case .structDecl(let s):
            typeFields[s.name] = s.fields
            return try registerStructLike(s.name, fields: s.fields, methods: s.methods, location: s.location)
        case .objectDecl(let o):
            typeFields[o.name] = o.fields
            return try registerStructLike(o.name, fields: o.fields, methods: o.methods, location: o.location)
        case .givenDecl(let g):
            // 给定块与对象体同规 ⇒ 同路径注册（字段表 / 符号表 / 重声明检测 / 成员名冲突）。
            typeFields[g.name] = g.fields
            return try registerStructLike(g.name, fields: g.fields, methods: g.methods, location: g.location)
        case .enumDecl(let e):
            try defineUnique(name: e.name, kind: .enum, location: e.location)
            // case 名按枚举命名空间隔离，只检测同一枚举内重名；跨枚举同名 case 允许共存。
            // case 名仍以 `symbolTable.define` 登记（覆盖、不抛错），保证未限定构造 `圆(5.0)` 的
            // requireDefined 能解析通过。
            var seenInEnum: Set<String> = []
            for enumCase in e.cases {
                if seenInEnum.contains(enumCase.name) {
                    throw SemanticError.redeclaredSymbol(name: enumCase.name, location: enumCase.location)
                }
                seenInEnum.insert(enumCase.name)
                symbolTable.define(Symbol(name: enumCase.name, kind: .enumCase, location: enumCase.location))
                enumCaseNames.insert(enumCase.name)
            }
            // 填充本模块枚举映射，供 validated 匹配模式做 best-effort 穷尽性校验。
            for enumCase in e.cases {
                enumCaseParents[enumCase.name, default: []].append(e.name)
            }
            enumAllCases[e.name] = e.cases.map { $0.name }
            if e.cases.contains(where: { $0.constantType != nil || $0.constantValue != nil }) {
                constantEnumNames.insert(e.name)
            }
        case .funcDecl(let f):
            try defineUnique(name: f.name, kind: .function, location: f.location)
        case .traitDecl(let t):
            try defineUnique(name: t.name, kind: .trait, location: t.location)
        case .implDecl(let x):
            // 实现块不引入新符号；方法名须与目标类型字段 / 其它方法不冲突。
            let targetFields = typeFields[x.targetType] ?? []
            var seen: [String: SourceLocation] = [:]
            for f in targetFields { seen[f.name] = f.location }
            for method in x.methods {
                if let previous = seen[method.name] {
                    throw SemanticError.redeclaredSymbol(name: method.name, location: method.location)
                }
                seen[method.name] = method.location
            }
            return
        case .foreignDecl(let fd):
            // 外部符号是模块级名字：同名只登记一次（同型合并已由 ForeignSymbolTable 定案）。
            // 块本身不引入符号，C 符号在运行期解析。
            for symbol in fd.symbols where registeredForeignNames.insert(symbol.name).inserted {
                try defineUnique(name: symbol.name, kind: .foreignSymbol, location: symbol.location)
            }
            return
        case .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    /// struct/object 的注册公共路径（含方法成员冲突检测）。
    private func registerStructLike(_ name: String, fields: [FieldDecl], methods: [FuncDecl], location: SourceLocation) throws {
        try defineUnique(name: name, kind: .struct, location: location)
        try checkMemberNameConflicts(fields: fields, methods: methods)
    }

    private func defineUnique(name: String, kind: SymbolKind, location: SourceLocation) throws {
        if symbolTable.resolve(name) != nil {
            throw SemanticError.redeclaredSymbol(name: name, location: location)
        }
        // 静态互斥：本地顶级符号不得与 import 别名同名。
        if importAliasInfos[name] != nil {
            throw SemanticError.redeclaredSymbol(name: name, location: location)
        }
        symbolTable.define(Symbol(name: name, kind: kind, location: location))
    }

    /// 类型成员名冲突检测：结构体 / 对象内部的字段与字段、方法与字段、
    /// 方法与方法之间不允许同名。名字在「类型自身」范围内唯一，不污染全局符号表。
    private func checkMemberNameConflicts(fields: [FieldDecl], methods: [FuncDecl]) throws {
        var seen: [String: SourceLocation] = [:]
        for field in fields {
            if let previous = seen[field.name] {
                throw SemanticError.redeclaredSymbol(name: field.name, location: field.location)
            }
            seen[field.name] = field.location
        }
        for method in methods {
            if let previous = seen[method.name] {
                throw SemanticError.redeclaredSymbol(name: method.name, location: method.location)
            }
            seen[method.name] = method.location
        }
    }

    /// 声明期禁重名：本型方法参与的同一目标类型同名报 E3-004，纯实例方法之间沿用按名合并。
    /// 先收类型成员再收实现块方法，与书写顺序无关；字段与用例名同处一张名字空间表。
    private func checkTypeNameConflicts(_ declarations: [TopLevelDecl]) throws {
        var names: [String: [String: Bool]] = [:]
        func reserve(_ target: String, _ name: String, _ isOwn: Bool, _ location: SourceLocation) throws {
            if let occupied = names[target]?[name] {
                if occupied || isOwn {
                    throw SemanticError.redeclaredSymbol(name: name, location: location)
                }
                return
            }
            names[target, default: [:]][name] = isOwn
        }
        for decl in declarations {
            switch decl {
            case .structDecl(let s):
                for field in s.fields {
                    try reserve(s.name, field.name, false, field.location)
                }
                for method in s.methods {
                    try reserve(s.name, method.name, method.modifiers.contains("own"), method.location)
                }
            case .objectDecl(let o):
                for field in o.fields {
                    try reserve(o.name, field.name, false, field.location)
                }
                for method in o.methods {
                    try reserve(o.name, method.name, method.modifiers.contains("own"), method.location)
                }
            case .givenDecl(let g):
                for field in g.fields {
                    try reserve(g.name, field.name, false, field.location)
                }
                for method in g.methods {
                    try reserve(g.name, method.name, method.modifiers.contains("own"), method.location)
                }
            case .enumDecl(let e):
                for enumCase in e.cases {
                    try reserve(e.name, enumCase.name, false, enumCase.location)
                }
                for method in e.methods {
                    try reserve(e.name, method.name, method.modifiers.contains("own"), method.location)
                }
            default:
                break
            }
        }
        for decl in declarations {
            guard case .implDecl(let x) = decl, x.kind != .traitImpl else { continue }
            for method in x.methods {
                try reserve(x.targetType, method.name, method.modifiers.contains("own"), method.location)
            }
        }
    }

    // MARK: - 检查阶段

    private func checkTopLevelDecl(_ decl: TopLevelDecl) throws {
        switch decl {
        case .funcDecl(let f):
            try checkFuncDecl(f)
        case .structDecl(let s):
            for method in s.methods {
                try checkFuncDecl(method, fields: s.fields)
            }
        case .objectDecl(let o):
            for method in o.methods {
                try checkFuncDecl(method, fields: o.fields)
            }
        case .enumDecl(let e):
            for method in e.methods {
                try checkFuncDecl(method)
            }
        case .implDecl(let x):
            // 实现块方法体检查：注入目标类型字段作用域（同文件实现块可访问私有字段）。
            let targetFields = typeFields[x.targetType] ?? []
            for method in x.methods {
                try checkFuncDecl(method, fields: targetFields)
            }
        case .givenDecl(let g):
            // 给定块的方法体按字段作用域检查（`methods` 目前恒空 —— 方法写实现块再归并；
            // 此处按同规处理，归并实装后无需回改本处）。
            for method in g.methods {
                try checkFuncDecl(method, fields: g.fields)
            }
        case .foreignDecl:
            // 仅签名、无函数体，无检查项。
            break
        case .traitDecl, .varDecl, .statement, .importDecl, .exportDecl:
            break
        }
    }

    private func checkFuncDecl(_ funcDecl: FuncDecl, fields: [FieldDecl] = []) throws {
        let savedTypes = declaredTypes
        let savedGenericParams = activeGenericTypeParams
        symbolTable.enterScope(name: funcDecl.name)
        defer {
            declaredTypes = savedTypes
            activeGenericTypeParams = savedGenericParams
            symbolTable.exitScope()
        }

        // 方法体作用域：注册 self 与所属类型的字段，使方法体可直接引用字段
        // （如 trait 方法体里返回 `名字` 字段）。字段先于参数注册，参数可遮蔽同名字段。
        if !fields.isEmpty {
            symbolTable.define(Symbol(name: "self", kind: .variable(isMutable: false), location: funcDecl.location))
            for field in fields {
                symbolTable.define(Symbol(name: field.name, kind: .variable(isMutable: false), location: field.location))
                recordDeclaredType(field.name, typeNameOfAnnotation(field.typeAnnotation))
            }
        }

        // 注册参数
        for param in funcDecl.params {
            symbolTable.define(Symbol(name: param.name, kind: .parameter(isUsing: param.isUsing), location: funcDecl.location))
            if let annotation = param.typeAnnotation {
                recordDeclaredType(param.name, typeNameOfAnnotation(annotation))
            }
        }
        // 泛型形参在体内按类型值可用（`@members(T)`、转发 `T`）：登记为不可变绑定供名字解析；
        // 同时记进泛型形参集，类型实参位（`Array<T>`）据此认它为类型而不是局部变量。
        for param in funcDecl.genericParams {
            symbolTable.define(Symbol(name: param.name, kind: .variable(isMutable: false), location: funcDecl.location))
            activeGenericTypeParams.insert(param.name)
        }

        // 检查函数体：包一层 body scope，使局部 var 在独立作用域——未使用检测只在此与嵌套块
        // （checkBlock）执行，参数（函数 scope）、方法字段（函数 scope）、for 模式变量（for-loop scope）天然排除。
        if let body = funcDecl.body {
            symbolTable.enterScope(name: "body")
            defer {
                emitUnusedWarnings()
                symbolTable.exitScope()
            }
            for stmt in body.statements {
                try checkStatement(stmt)
            }
        }
    }

    // MARK: - 语句检查

    private func checkStatement(_ stmt: Statement) throws {
        if case .captureStatement(let name, let location) = stmt {
            // 解析器已把 capture 限制在匿名函数体缩进体顶层；此处防御非常规构造路径
            guard !captureContexts.isEmpty else {
                throw SemanticError.invalidCaptureTarget(
                    name: name, reason: DiagnosticText.key("E3-009_r01"), location: location)
            }
            // ②捕获一致性：目标必须是创建点外层的局部变量
            if name == "self" {
                throw SemanticError.invalidCaptureTarget(
                    name: name, reason: DiagnosticText.key("E3-009_r02"), location: location)
            }
            if symbolTable.isDefinedInCurrentScope(name) {
                throw SemanticError.invalidCaptureTarget(
                    name: name, reason: DiagnosticText.key("E3-009_r03"), location: location)
            }
            let boundary = captureContexts[captureContexts.count - 1].boundary
            guard let hit = symbolTable.resolveWithScope(name),
                Self.isCapturableKind(hit.symbol.kind),
                !hit.scope.isWithin(boundary)
            else {
                throw SemanticError.invalidCaptureTarget(
                    name: name, reason: DiagnosticText.key("E3-009_r04"), location: location)
            }
            captureContexts[captureContexts.count - 1].captured.insert(name)
            usedSymbols.insert(name)  // capture 即引用（B2 未使用判定）
            return
        }
        switch stmt {
        case .varDecl(let name, let annotation, let initializer, let isMutable, let location):
            if let initExpr = initializer {
                try checkExpression(initExpr)
            }
            if symbolTable.isDefinedInCurrentScope(name) {
                throw SemanticError.redeclaredSymbol(name: name, location: location)
            }
            try checkAliasNameConflict(name, location)
            symbolTable.define(Symbol(name: name, kind: .variable(isMutable: isMutable), location: location))
            recordDeclaredType(name, declaredTypeName(annotation: annotation, initializer: initializer))

        case .varDestructure(let names, _, let initializer, let isMutable, let location):
            // 逐个定义非 `_` 分量（`_` 为占位不定义）；先检查初始值子表达式。
            if let initExpr = initializer {
                try checkExpression(initExpr)
            }
            for name in names where name != "_" {
                if symbolTable.isDefinedInCurrentScope(name) {
                    throw SemanticError.redeclaredSymbol(name: name, location: location)
                }
                try checkAliasNameConflict(name, location)
                symbolTable.define(Symbol(name: name, kind: .variable(isMutable: isMutable), location: location))
            }

        case .assign(let target, let value, let location):
            recordUsingWrite(target: target, location: location)
            switch target {
            case .identifier(let name):
                try requireDefined(name, location, isFunction: false)
            case .member(let obj, _):
                try checkExpression(obj)
            case .subscript(let containerExpr, let indexExpr):
                try checkExpression(containerExpr)
                try checkExpression(indexExpr)
            }
            try checkExpression(value)

        case .returnStatement(let value, _):
            if let v = value {
                try checkExpression(v)
            }

        case .breakStatement, .continueStatement:
            break

        case .ifStatement(let condition, let thenBlock, let elifs, let elseBlock, _, _):
            try checkExpression(condition)
            try checkBlock(thenBlock)
            for elif in elifs {
                try checkExpression(elif.condition)
                try checkBlock(elif.block)
            }
            if let elseBlk = elseBlock {
                try checkBlock(elseBlk)
            }

        case .whileStatement(let condition, let body, let step, _, _):
            try checkExpression(condition)
            try checkBlock(body)
            if let step = step { try checkBlock(step) }

        case .forStatement(let pattern, let iterable, let body, let step, _, let loc):
            try checkExpression(iterable)
            // 模式变量注入 for 作用域（`_` 占位不登记），否则 body/step 内引用会被误报 undefinedVariable
            symbolTable.enterScope(name: "for-loop")
            for name in pattern where name != "_" {
                symbolTable.define(Symbol(name: name, kind: .variable(isMutable: true), location: loc))
            }
            try checkBlock(body)
            if let step = step { try checkBlock(step) }
            symbolTable.exitScope()

        case .scopedBlock(_, let body, _):
            try checkBlock(body)

        case .unrollStatement(let pattern, let table, let body, let location):
            // 正常路径上展开器已在类型检查前消掉本节点；走到这里说明是解析残模（有别的语法错），
            // 模式名按不可变变量登记，体照常查 —— 否则体内引用会被连坐成「未定义」。
            try checkExpression(table)
            symbolTable.enterScope(name: "unroll")
            for name in pattern where name != "_" {
                symbolTable.define(Symbol(name: name, kind: .variable(isMutable: false), location: location))
            }
            try checkBlock(body)
            symbolTable.exitScope()

        case .matchStatement(let value, let cases, let location):
            try checkExpression(value)
            for matchCase in cases {
                // 将 match 模式绑定变量（如 case 圆(半径: r,): 中的 r）注入该 case 作用域，
                // 否则 case 体内引用绑定变量会被误报 undefinedVariable。
                symbolTable.enterScope(name: "match-case")
                for binding in matchCase.bindings {
                    symbolTable.define(Symbol(name: binding.varName, kind: .variable(isMutable: false), location: matchCase.location))
                }
                try checkBlock(matchCase.block)
                symbolTable.exitScope()
            }
            // 穷尽性 / 可达性检查总是开启，`case _:` 通配兜底豁免；`default:` / `pass` 通配子块不受支持。
            try checkMatchExhaustive(value: value, cases: cases, location: location)

        case .expressionStmt(let expr, _):
            try checkExpression(expr)

        case .detachStatement(let expr, _):
            try checkExpression(expr)

        case .deferStatement(let statement, _):
            if let exit = Self.firstExit(in: statement) {
                throw SemanticError.deferBodyExit(reason: DiagnosticText("E2-007_r27", ["a0": String(describing: exit.keyword)]), location: exit.location)
            }
            try checkStatement(statement)
        case .passStatement(_):
            break
        case .captureStatement:
            return
        }
    }

    /// 延迟体里的出口：`return` / `break` / `continue` 任一条即拒。
    /// 只下钻语句，不进闭包体；闭包有自己的出口，与延迟体无关。
    private static func firstExit(in statement: Statement) -> (keyword: String, location: SourceLocation)? {
        switch statement {
        case .returnStatement(_, let location):
            return ("return", location)
        case .breakStatement(_, let location):
            return ("break", location)
        case .continueStatement(_, let location):
            return ("continue", location)
        case .scopedBlock(_, let body, _):
            return firstExit(in: body)
        case .ifStatement(_, let thenBlock, let elifs, let elseBlock, _, _):
            if let hit = firstExit(in: thenBlock) { return hit }
            for branch in elifs {
                if let hit = firstExit(in: branch.block) { return hit }
            }
            if let elseBlock {
                return firstExit(in: elseBlock)
            }
            return nil
        case .whileStatement(_, let body, let step, _, _):
            if let hit = firstExit(in: body) { return hit }
            if let step { return firstExit(in: step) }
            return nil
        case .forStatement(_, _, let body, let step, _, _):
            if let hit = firstExit(in: body) { return hit }
            if let step { return firstExit(in: step) }
            return nil
        case .unrollStatement(_, _, let body, _):
            return firstExit(in: body)
        case .matchStatement(_, let cases, _):
            for arm in cases {
                if let hit = firstExit(in: arm.block) { return hit }
            }
            return nil
        case .deferStatement(let inner, _):
            return firstExit(in: inner)
        default:
            return nil
        }
    }

    private static func firstExit(in block: Block) -> (keyword: String, location: SourceLocation)? {
        for statement in block.statements {
            if let hit = firstExit(in: statement) { return hit }
        }
        return nil
    }

    // MARK: - 类型名解析（match 的父枚举判据）

    /// 确定不是枚举的内建标量类型名。未列出的名字一律不作「非枚举」判断 —— 判不出就不校验，
    /// 这样导入 / 内建 / 尚未登记的类型不会被误拒。
    private static let scalarTypeNames: Set<String> = [
        "I8", "I16", "I32", "I64", "U8", "U16", "U32", "U64",
        "F32", "F64", "Bool", "Char", "String", "Nothing",
    ]

    /// 内建类型构造名：这些名字没有源码声明，`名<...>(...)` 是类型构造而不是函数调用。
    /// 判据只用于泛型构造的名字面；名字表与自举侧的类型面同集。
    private static let builtinConstructorNames: Set<String> = [
        "Array", "Slice", "Dictionary", "Set", "Optional", "Result", "Future", "WeakRef",
        "LazyRef", "UnownedRef", "StringHandle",
        "Mutex", "AtomicI32", "AtomicI64", "AtomicBool", "Chan", "Condvar",
        "I8", "I16", "I32", "I64", "U8", "U16", "U32", "U64", "F32", "F64",
        "Bool", "Char", "String", "Nothing", "Any",
    ]

    /// 符号是否表示一个类型：结构、对象、枚举与特征四类，其余（函数、变量、用例、参数、外部符号）都不是。
    private static func isTypeSymbol(_ kind: SymbolKind) -> Bool {
        switch kind {
        case .struct, .object, .enum, .trait: return true
        default: return false
        }
    }

    /// 注解 → 类型名；泛型取头名（`Result<T>` → `Result`），元组 / 函数 / 指针不判定（返回 ""）。
    private func typeNameOfAnnotation(_ annotation: TypeAnnotation) -> String {
        switch annotation {
        case .simple(let name, _): return name
        case .generic(let name, _, _): return name
        default: return ""
        }
    }

    /// 该名字是否已登记为本模块的具名类型（结构体 / 对象 / trait）。
    private func isNominalTypeName(_ name: String) -> Bool {
        guard !name.isEmpty, let symbol = symbolTable.resolve(name) else { return false }
        switch symbol.kind {
        case .struct, .object, .trait: return true
        default: return false
        }
    }

    /// 该名字是否**确定不是枚举**（内建标量，或本模块已登记的具名类型）。
    private func isDefinitelyNonEnumType(_ name: String) -> Bool {
        if Self.scalarTypeNames.contains(name) { return true }
        return isNominalTypeName(name)
    }

    /// 表达式 → 类型名；判不出返回 ""。
    /// 覆盖：标识符（登记表，其次裸枚举用例）、成员（限定用例 `形.甲`，其次字段声明）、
    /// 构造调用（`形.甲(...)` / `箱(...)`）、四类字面量。
    private func typeNameOf(_ expr: PiniSyntax.Expression) -> String {
        switch expr {
        case .identifier(let name, _):
            if let recorded = declaredTypes[name], !recorded.isEmpty { return recorded }
            // 裸用例构造 `red`：符号是枚举用例 ⇒ 父枚举（仅单父时可判）
            if let symbol = symbolTable.resolve(name), symbol.kind == .enumCase {
                let parents = enumCaseParents[name] ?? []
                if parents.count == 1 { return parents[0] }
            }
            return ""

        case .member(let obj, let field, _):
            if case .identifier(let owner, _) = obj, enumAllCases[owner]?.contains(field) == true {
                return owner
            }
            let ownerType = typeNameOf(obj)
            if let decl = typeFields[ownerType]?.first(where: { $0.name == field }) {
                return typeNameOfAnnotation(decl.typeAnnotation)
            }
            return ""

        case .call(let callee, _, _):
            if case .member(let obj, let field, _) = callee, case .identifier(let owner, _) = obj,
                enumAllCases[owner]?.contains(field) == true
            {
                return owner
            }
            if case .identifier(let ctor, _) = callee, constantEnumNames.contains(ctor) { return ctor }
            if case .identifier(let ctor, _) = callee, isNominalTypeName(ctor) { return ctor }
            return ""

        case .integerLiteral: return "I32"
        case .floatLiteral: return "F64"
        case .stringLiteral: return "String"
        case .boolLiteral: return "Bool"
        default: return ""
        }
    }

    /// 声明的类型名：注解优先，其次按初始化式推断；都没结果返回 ""（⇒ 不留登记）。
    private func declaredTypeName(annotation: TypeAnnotation?, initializer: PiniSyntax.Expression?) -> String {
        if let annotation = annotation {
            let annotated = typeNameOfAnnotation(annotation)
            if !annotated.isEmpty { return annotated }
        }
        if let initializer = initializer { return typeNameOf(initializer) }
        return ""
    }

    /// 写入 / 清除一条声明的类型名（判不出即清除，避免同名旧值残留）。
    private func recordDeclaredType(_ name: String, _ typeName: String) {
        if typeName.isEmpty {
            declaredTypes.removeValue(forKey: name)
        } else {
            declaredTypes[name] = typeName
        }
    }

    // MARK: - 穷尽性 / 可达性检查

    /// 穷尽性 / 可达性校验，总是开启，`case _:` 通配兜底豁免。父枚举的唯一判据是被匹配值的类型
    /// （`typeNameOf`）——按 case 名全局反查会把裸值误判成某枚举的 match。已知枚举则逐臂校验可达性
    /// 并查穷尽；确定非枚举则能解析到枚举的臂永不匹配；判不出类型则跳过。另查已知与未知 case 并存。
    private func checkMatchExhaustive(
        value: PiniSyntax.Expression, cases: [MatchCase], location: SourceLocation
    ) throws {
        var resolvedPatterns: [String] = []
        var unresolvedEnumCases: [MatchCase] = []
        var hasWildcardPattern = false

        for mc in cases {
            switch mc.pattern {
            case .enumCase(let name):
                // 模式位同样算「注入被用到」：跨包用例只以裸 `.用例` 出现，漏记会把这类行判成死行。
                markInjectionUsed(case: name)
                if (enumCaseParents[name] ?? []).isEmpty {
                    unresolvedEnumCases.append(mc)
                } else {
                    resolvedPatterns.append(name)
                }
            case .wildcard:
                hasWildcardPattern = true
            case .intLiteral, .floatLiteral, .stringLiteral, .boolLiteral:
                break  // 字面量臂不计入覆盖统计；枚举 match 上由 checkEnumMatch 拒绝
            }
        }

        // 合法性：已知 enum case 与未知 enum case 并存 → 未知项大概率是拼写错误
        if !resolvedPatterns.isEmpty && !unresolvedEnumCases.isEmpty {
            let bad = unresolvedEnumCases[0]
            if case .enumCase(let name) = bad.pattern {
                throw SemanticError.unknownMatchCase(caseName: name, location: bad.patternLocation)
            }
        }

        let scrutineeType = typeNameOf(value)
        if enumAllCases[scrutineeType] != nil {
            try checkEnumMatch(
                cases: cases, enumName: scrutineeType, resolved: resolvedPatterns,
                hasWildcard: hasWildcardPattern, location: location)
            return
        }

        // 主体确定不是枚举：任何枚举项都不属于它，`nil` 也不例外。只按叶名查表会漏掉
        // 拼写错误与内建 some/none/ok/err，让 check 与 emit 分叉。
        if isDefinitelyNonEnumType(scrutineeType) {
            for mc in cases {
                guard case .enumCase(let name) = mc.pattern else { continue }
                let shown = (mc.spelling == .nilKeyword) ? "nil" : name
                throw SemanticError.unknownMatchCase(caseName: shown, location: mc.patternLocation)
            }
        }
    }

    /// 枚举 match 的两项校验：臂可达性（枚举用例须属本枚举；字面量臂无匹配可能）与穷尽覆盖。
    private func checkEnumMatch(
        cases: [MatchCase], enumName: String, resolved: [String], hasWildcard: Bool,
        location: SourceLocation
    ) throws {
        for mc in cases {
            switch mc.pattern {
            case .wildcard:
                continue
            case .enumCase(let name):
                // 限定名自带父枚举：与主体类型不符即报。限定词可能是注入别名而非枚举名
                // （`case _语法.圆:`）——别名指向哪个模块由 import 定，故别名前缀放行，归属看下表。
                if case .qualified(let owner) = mc.spelling, owner != enumName,
                    !currentInjections.contains(where: { $0.alias == owner })
                {
                    throw SemanticError.unknownMatchCase(
                        caseName: owner + "." + name, location: mc.patternLocation)
                }
                if !(enumCaseParents[name] ?? []).contains(enumName) {
                    throw SemanticError.unknownMatchCase(caseName: name, location: mc.patternLocation)
                }
                if let dup = duplicateBinding(mc.bindings) {
                    throw SemanticError.redeclaredSymbol(name: dup, location: mc.patternLocation)
                }
            case .intLiteral, .floatLiteral, .stringLiteral, .boolLiteral:
                // 被匹配值是枚举 ⇒ 字面量与任何用例都不相等
                throw SemanticError.unknownMatchCase(caseName: mc.pattern.description, location: mc.patternLocation)
            }
        }
        let allCases = enumAllCases[enumName] ?? []
        let covered = Set(resolved)
        let missing = allCases.filter { !covered.contains($0) }
        if missing.isEmpty { return }
        // 常量枚举按声明用例集强制穷尽：`case _` 只作未知值兜底，不抵缺失用例。
        if hasWildcard && !constantEnumNames.contains(enumName) { return }
        throw SemanticError.nonExhaustiveMatch(missingCases: missing, location: location)
    }

    /// 臂内绑定重名：`_` 是占位不查，返回首个重复的名字。
    private func duplicateBinding(_ bindings: [MatchBinding]) -> String? {
        var seen = Set<String>()
        for binding in bindings where binding.varName != "_" {
            if !seen.insert(binding.varName).inserted { return binding.varName }
        }
        return nil
    }

    private func checkBlock(_ block: Block) throws {
        let savedTypes = declaredTypes
        symbolTable.enterScope(name: "block")
        defer {
            emitUnusedWarnings()  // B2：块作用域结束检测未使用局部变量（参数/顶层/字段/for 模式变量不在本作用域，天然排除）
            declaredTypes = savedTypes
            symbolTable.exitScope()
        }
        for stmt in block.statements {
            try checkStatement(stmt)
        }
    }

    // MARK: - 未使用变量检测

    /// 块作用域退出时：对当前作用域内 `kind == .variable` 且未被读取、非 `_`/`_xxx` 前缀的局部变量发 warning。
    private func emitUnusedWarnings() {
        for (name, symbol) in symbolTable.current.symbols {
            guard case .variable = symbol.kind else { continue }
            if name.hasPrefix("_") { continue }
            if usedSymbols.contains(name) { continue }
            warnings.append(.unusedVariable(name: name, location: symbol.location))
        }
    }

    // MARK: - 表达式检查

    /// 写目标根标识符：沿成员与下标链回溯到名字；不是名字起头答 nil。
    private func rootIdentifier(of expr: PiniSyntax.Expression) -> String? {
        switch expr {
        case .identifier(let name, _): return name
        case .member(let base, _, _): return rootIdentifier(of: base)
        case .subscript(let base, _, _): return rootIdentifier(of: base)
        case .tupleIndex(let base, _, _): return rootIdentifier(of: base)
        default: return nil
        }
    }

    /// 写目标根：标识符目标自身不算写穿（重绑由类型层拒），成员与下标目标回溯到根名字。
    private func writeRootIdentifier(_ target: AssignTarget) -> String? {
        switch target {
        case .identifier: return nil
        case .member(let object, _): return rootIdentifier(of: object)
        case .subscript(let container, _): return rootIdentifier(of: container)
        }
    }

    private func usingParameterRoot(_ name: String?) -> String? {
        guard let name, let symbol = symbolTable.resolve(name),
            case .parameter(let isUsing) = symbol.kind, isUsing
        else { return nil }
        return name
    }

    private func recordUsingWrite(target: AssignTarget, location: SourceLocation) {
        guard let root = usingParameterRoot(writeRootIdentifier(target)) else { return }
        warnings.append(.usingParameterWrite(parameterName: root, location: location))
    }

    private func recordUsingMethodWrite(
        object: PiniSyntax.Expression, methodName: String, location: SourceLocation
    ) {
        guard let root = usingParameterRoot(rootIdentifier(of: object)),
            let declared = declaredTypes[root],
            writeSelfAnalysis.writesSelf(typeName: declared, methodName: methodName)
        else { return }
        warnings.append(.usingParameterWrite(parameterName: root, location: location))
    }

    private func checkExpression(_ expr: PiniSyntax.Expression) throws {
        switch expr {
        case .identifier(let name, let location):
            try requireDefined(name, location, isFunction: false)

        case .integerLiteral, .floatLiteral, .stringLiteral, .boolLiteral:
            break

        case .stringInterpolation(let segments, _):
            for seg in segments {
                if case .expression(let e) = seg {
                    try checkExpression(e)
                }
            }

        case .binary(let left, _, let right, _):
            try checkExpression(left)
            try checkExpression(right)

        case .unary(_, let operand, _):
            try checkExpression(operand)

        case .tryExpression(let operand, let errorVar, let handler, _):
            // 递归检查 operand；handler 内 errorVar 绑定到子作用域。
            try checkExpression(operand)
            symbolTable.enterScope(name: "try-handler")
            symbolTable.define(Symbol(name: errorVar, kind: .variable(isMutable: true), location: handler.location))
            try checkBlock(handler)
            symbolTable.exitScope()

        case .call(let callee, let arguments, _):
            if case .member(let objExpr, let memberName, let memberLocation) = callee {
                recordUsingMethodWrite(object: objExpr, methodName: memberName, location: memberLocation)
            }
            // 检查是否是未定义的函数调用
            if case .identifier(let name, let location) = callee {
                // 裸名枚举用例构造 `圆(1.0)`：case 名与函数共用标识符命名空间，但用例不进
                // 符号声明表，走包级/注入用例索引单独判定；否则跨包用例构造被报成未定义函数。
                if symbolTable.resolve(name) == nil, packageDeclaresCase(name) {
                } else {
                    try requireDefined(name, location, isFunction: true)
                }
            }
            // `别名.符号(...)` 跨模块限定调用——符号存在性 + public 门槛
            if case .member(let objExpr, let memberName, _) = callee,
                case .identifier(let aliasName, let aliasLoc) = objExpr,
                let info = importAliasInfos[aliasName]
            {
                // 成员也可能是枚举用例（`_语法.圆(1.0)`）：case 名不进声明符号表，
                // 按别名自己的用例表单独判；显式别名不注入裸名，故不能查全局那份。
                let isAliasCase = importAliasCaseNames[aliasName]?.contains(memberName) ?? false
                guard info.allSymbols.contains(memberName) || isAliasCase else {
                    throw SemanticError.undefinedVariable(name: "\(aliasName).\(memberName)", location: aliasLoc)
                }
                guard info.publicSymbols.contains(memberName) || isAliasCase else {
                    throw SemanticError.crossModuleAccessDenied(symbol: "\(aliasName).\(memberName)", location: aliasLoc)
                }
                // 限定访问同样算「这个注入被用到」：只认裸名会把仍在 `_别名.符号` 调用的行判成死行。
                usedInjectionAliases.insert(aliasName)
            } else if case .member(let receiver, _, _) = callee {
                // 成员调用的**接收者**必须被检查，否则「只作为
                // 接收者被读」的变量不会被登记为已使用，误报未使用变量。非限定的接收者
                // 是本文件内的表达式，须与独立成员表达式走同一条检查路径。
                try checkExpression(receiver)
            }
            for arg in arguments {
                try checkExpression(arg.expression)
            }

        case .member(let object, _, _):
            // 别名 base 走跨模块通道；其余接收者一律递归。只对 identifier 递归会漏掉
            // `f(x).字段` 这类接收者，实参 x 不会被记为已使用，误报未使用变量。
            if case .identifier(let aliasName, _) = object, importAliasInfos[aliasName] != nil {
                usedInjectionAliases.insert(aliasName)
                break
            }
            try checkExpression(object)

        case .tupleIndex(let object, _, _):
            // `.0` 位置访问——递归检查 object 内的标识符定义。
            try checkExpression(object)

        case .tuple(_, let elements, _):
            for elem in elements {
                try checkExpression(elem)
            }

        case .arrayLiteral(let elements, _):
            for elem in elements { try checkExpression(elem) }

        case .dictionaryLiteral(let entries, _):
            for entry in entries { try checkExpression(entry.key); try checkExpression(entry.value) }

        case .setLiteral(let elements, _):
            for elem in elements { try checkExpression(elem) }

        case .subscript(let container, let index, _):
            try checkExpression(container)
            try checkExpression(index)

        case .funcLiteral(let decl, _):
            symbolTable.enterScope(name: "funcLiteral")
            for param in decl.params {
                symbolTable.define(Symbol(name: param.name, kind: .parameter(isUsing: param.isUsing), location: decl.location))
            }
            // 作用域边界：此之后解析命中点若在边界之外，即为「外层局部」。
            // captured 集**按语句序增量**填充（checkStatement 的 captureStatement 分支），
            // 使「先用后 capture」（①）在语句序上可判定。
            let captureBoundary = symbolTable.current
            if let body = decl.body {
                captureContexts.append((boundary: captureBoundary, captured: []))
                for stmt in body.statements {
                    try checkStatement(stmt)
                }
                captureContexts.removeLast()
            }
            symbolTable.exitScope()

        case .selfKeyword, .selfTypeKeyword:
            break

        case .dotCaseRef(let name, let location):
            // 点号用例构造（成员意图）：名字须为某枚举的用例；本地位遮蔽不影响成员解析
            // （前导点已声明成员归属，期望类型决议在类型层完成，不经 requireDefined）。
            // 用例归属按包级索引判：枚举声明在别的文件时本单元的名字集里没有它。
            if !enumCaseNames.contains(name), !packageDeclaresCase(name),
                !importedDotCaseNames.contains(name)
            {
                throw SemanticError.undefinedVariable(name: ".\(name)", location: location)
            }

        case .atBuiltin(let name, let arguments, _):
            // `@field` 的接收者位是普通表达式；其余实参是类型名 / 编译期名字，名字解析层不查
            // （未知 `@` 名、位置与实参合法性统一归类型层，避免先报未定义变量掩盖真诊断）。
            if name == "field", let receiver = arguments.first {
                try checkExpression(receiver.expression)
            }

        case .genericConstruct(let typeName, let typeArgs, let arguments, let location):
            // 名字面与普通调用同规：内建类型构造名没有源码声明，其余按未定义函数报。
            // 判据与 `.call` 共用 requireDefined，词法遮蔽、跨包可见性与注入名因此不必各判一次。
            if !Self.builtinConstructorNames.contains(typeName) {
                try requireDefined(typeName, location, isFunction: true)
            }
            // 类型实参须是类型：只有落到已知的非类型声明才报；判不出的名字不校验。
            for typeArg in typeArgs {
                guard case .simple(let argName, let argLocation) = typeArg else { continue }
                if activeGenericTypeParams.contains(argName) { continue }
                guard let symbol = symbolTable.resolve(argName), !Self.isTypeSymbol(symbol.kind) else { continue }
                throw SemanticError.undefinedType(name: argName, location: argLocation)
            }
            for argument in arguments { try checkExpression(argument.expression) }

        case .join(let inner, _, _):
            try checkExpression(inner)

        case .unsafe(let operand, _):
            // 不安全消耗点——递归检查操作数。
            try checkExpression(operand)
        case .weakRef(let operand, _):
            // 弱引用：操作数递归检查；对象约束与结果类型由类型检查阶段判。
            try checkExpression(operand)
        case .addressOf(let operand, _):
            // 取地址——递归检查操作数。
            try checkExpression(operand)
        case .cast(let operand, _, _):
            // 显式转换：递归检查操作数；可转类型对由类型检查阶段判。
            try checkExpression(operand)
        }
    }

    /// 可捕获的符号种类：外层局部变量（含外层函数参数）。
    /// 函数/类型/枚举用例等按名字即可引用，不属于「捕获的外部对象」。
    private static func isCapturableKind(_ kind: SymbolKind) -> Bool {
        switch kind {
        case .variable, .parameter: return true
        default: return false
        }
    }

    /// 静态互斥：局部符号不得与 import 别名同名。
    private func checkAliasNameConflict(_ name: String, _ location: SourceLocation) throws {
        if importAliasInfos[name] != nil {
            throw SemanticError.redeclaredSymbol(name: name, location: location)
        }
    }
}
