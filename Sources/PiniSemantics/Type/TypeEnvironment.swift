import Foundation
import PiniSyntax

/// 类型环境
/// 管理作用域栈，追踪变量类型、函数签名、类型字段与方法
public final class TypeEnvironment {
    private struct Scope {
        var variables: [String: TypeAnnotation] = [:]
        var variableMutable: [String: Bool] = [:]
        var variableIsParameter: [String: Bool] = [:]
        var variableIsUsing: [String: Bool] = [:]
        var functions: [String: FunctionSignature] = [:]
    }

    /// 形参的调用面信息：名字、是否要求标签与声明位置。
    /// 声明位置随诊断带出，供调用方定位形参；内建与函数值没有声明，留空串与 0。
    public struct ParamCallInfo: Equatable, Sendable {
        public let name: String
        public let takesLabel: Bool
        public let declFile: String
        public let declLine: Int

        public init(name: String, takesLabel: Bool, declFile: String = "", declLine: Int = 0) {
            self.name = name
            self.takesLabel = takesLabel
            self.declFile = declFile
            self.declLine = declLine
        }
    }

    public struct FunctionSignature {
        public let params: [TypeAnnotation]
        public let returns: [TypeAnnotation]
        public let isVariadic: Bool
        /// `using` 形参在 `params` 里的位置（0 基）。存位置而非布尔数组：调用点既要判实参个数是否
        /// 等于形参个数 − using 个数，又要用同一个集合把实参按非 using 形参逐位对上。
        /// 空集 = 无 `using` 形参，判据退化为全显式一式的原样。
        public let usingParamIndices: Set<Int>
        /// 多值返回各分量的**声明标签**（`-> (商: I32, 余: I32,)` 的 `["商", "余"]`）；
        /// 位置返回为 `[]`。调用点据此构造带标签的元组类型——标签既决定 `.名称` 能否
        /// 命中，也决定 `print` 是否呈现它，丢在这里等于静态层读不到自己签名里写过的名字。
        public let returnLabels: [String?]
        /// 形参的调用面：名字与是否要求标签。空数组 = 不判标签（内建、函数值、未登记声明）。
        public let paramCalls: [ParamCallInfo]

        public init(
            params: [TypeAnnotation],
            returns: [TypeAnnotation],
            isVariadic: Bool = false,
            returnLabels: [String?] = [],
            usingParamIndices: Set<Int> = [],
            paramCalls: [ParamCallInfo] = []
        ) {
            self.params = params
            self.returns = returns
            self.isVariadic = isVariadic
            self.returnLabels = returnLabels
            self.usingParamIndices = usingParamIndices
            self.paramCalls = paramCalls
        }

        /// 把「实参个数」映射到「形参位置」；两种合法形态，其余一律 nil（= arity 错）。
        /// 全显式（个数 == 形参个数）⇒ 恒等映射，`using` 位由调用点自己给；省略式（个数 == 形参个数 − using
        /// 个数）⇒ 实参只落在非 using 形参上。两式右端不等，故无歧义形态；空 using 集只剩第一式。
        public func argumentToParamIndices(argumentCount: Int) -> [Int]? {
            if argumentCount == params.count { return Array(params.indices) }
            guard !usingParamIndices.isEmpty,
                argumentCount == params.count - usingParamIndices.count
            else { return nil }
            return params.indices.filter { !usingParamIndices.contains($0) }
        }
    }

    private var scopes: [Scope] = [Scope()]
    private var typeFields: [String: [String: TypeAnnotation]] = [:]
    private var typeMethods: [String: [String: FunctionSignature]] = [:]
    private var ownMethodSignatures: [String: [String: FunctionSignature]] = [:]

    /// 持久变量类型表：供 codegen 事后 re-infer 使用。`defineVariable` 写入且作用域 pop 不清除——
    /// `TypeChecker.check` 退出函数体时 pop 子作用域，局部变量离开作用域栈，codegen 重推就取不到。
    /// 作为 `lookupVariable` 的兜底：check 期间作用域栈优先，本表仅在栈中查不到时生效。
    private var persistentVarTypes: [String: TypeAnnotation] = [:]
    /// 外部数据符号的声明类型：模块级常量，不进作用域栈，也不参与遮蔽裁决（同名冲突在语义期已拒）。
    private var foreignDataTypes: [String: TypeAnnotation] = [:]

    /// codegen 重推的局部变量覆盖：降载一个函数体时，调用方把**该函数**已定型的变量放进来。
    /// 作用域栈在检查结束后已收敛，持久表按裸名共享、跨函数同名会互相顶替；这一层让本函数的
    /// 声明先于那张表被查到。非降载期恒为空，不参与类型检查。
    public var codegenLocals: [String: TypeAnnotation] = [:]

    // 持久表兜底开关。**默认 false**——保持「作用域弹出后变量不可见」语义
    // （`TypeCheckerTests.testTypeEnvVariableDefineAndLookup` 等单测依赖），不污染类型检查。
    // 仅在 LLVM codegen 重推阶段由 CLI / run-llvm 测试显式置 true（check 结束后作用域栈已收敛）。
    public var persistAcrossScopesForCodegen = false

    public init() {}

    // MARK: - 作用域管理

    public func pushScope() {
        scopes.append(Scope())
    }

    public func popScope() {
        guard scopes.count > 1 else { return }
        scopes.removeLast()
    }

    // MARK: - 变量

    /// 登记一个名字的类型。`persistent` 决定是否进跨作用域 re-infer 兜底表：形参、局部绑定、
    /// 模块级值都要靠它，类型作用域注入的名字必须传 `false`——那张表按裸名索引且模块内共享，
    /// 而字段名是每个类型各自的成员，混入会让同名局部变量被别的类型的字段类型顶替。
    public func defineVariable(
        name: String, type: TypeAnnotation, isMutable: Bool = true, persistent: Bool = true,
        isParameter: Bool = false, isUsing: Bool = false
    ) {
        let idx = scopes.count - 1
        let type = type.unqualified
        scopes[idx].variables[name] = type
        scopes[idx].variableMutable[name] = isMutable
        scopes[idx].variableIsParameter[name] = isParameter
        scopes[idx].variableIsUsing[name] = isUsing
        if persistent {
            persistentVarTypes[name] = type
        }
    }

    public func lookupVariable(name: String) -> TypeAnnotation? {
        for scope in scopes.reversed() {
            if let t = scope.variables[name] {
                return t
            }
        }
        // 仅当作用域栈已收敛到根（check 结束后 codegen 事后 re-infer）且开关开启时兜底查持久表；
        // 检查进行中（count>1）或开关关闭时不启用，避免屏蔽「变量未声明/越作用域」错误、
        // 也不破坏「作用域弹出后变量不可见」的既有单测语义。
        if scopes.count == 1, persistAcrossScopesForCodegen {
            // 本函数的局部先于那张全局表：持久表按裸名索引，同名变量跨函数互相顶替。
            if let local = codegenLocals[name] { return local }
            return persistentVarTypes[name]
        }
        return nil
    }

    /// 查询变量是否可变（对应 `var`/`let`）。`let` 声明返回 false；未记录（理论上不应发生）返回 true 以示不阻止。
    public func lookupVariableMutability(name: String) -> Bool? {
        for scope in scopes.reversed() {
            if let m = scope.variableMutable[name] {
                return m
            }
        }
        return nil
    }

    /// 查询变量是否形参；未记录按局部变量处理。
    public func lookupVariableIsParameter(name: String) -> Bool {
        for scope in scopes.reversed() {
            if let parameter = scope.variableIsParameter[name] { return parameter }
        }
        return false
    }

    /// 查询变量是否 `using` 形参；仅形参位有意义。
    public func lookupVariableIsUsing(name: String) -> Bool {
        for scope in scopes.reversed() {
            if let using = scope.variableIsUsing[name] { return using }
        }
        return false
    }

    /// 登记一个外部数据符号的类型。模块级、不属于任何作用域：它没有声明处，只有符号名。
    public func defineForeignData(name: String, type: TypeAnnotation) {
        foreignDataTypes[name] = type.unqualified
    }

    /// 外部数据符号的声明类型；不是外部符号则为 nil。
    public func lookupForeignData(name: String) -> TypeAnnotation? {
        foreignDataTypes[name]
    }

    // MARK: - 函数

    public func defineFunction(
        name: String,
        params: [TypeAnnotation],
        returns: [TypeAnnotation],
        isVariadic: Bool = false,
        returnLabels: [String?] = [],
        usingParamIndices: Set<Int> = [],
        paramCalls: [ParamCallInfo] = []
    ) {
        let sig = FunctionSignature(
            params: params.map { $0.unqualified }, returns: returns.map { $0.unqualified },
            isVariadic: isVariadic,
            returnLabels: returnLabels, usingParamIndices: usingParamIndices,
            paramCalls: paramCalls
        )
        scopes[scopes.count - 1].functions[name] = sig
    }

    public func lookupFunction(name: String) -> FunctionSignature? {
        for scope in scopes.reversed() {
            if let sig = scope.functions[name] {
                return sig
            }
        }
        return nil
    }

    // MARK: - 类型字段与方法

    public func defineStruct(name: String, fields: [(name: String, type: TypeAnnotation)]) {
        var fieldMap: [String: TypeAnnotation] = [:]
        for f in fields {
            fieldMap[f.name] = f.type.unqualified
        }
        typeFields[name] = fieldMap
    }

    public func lookupField(typeName: String, fieldName: String) -> TypeAnnotation? {
        return typeFields[typeName]?[fieldName]
    }

    /// 取某类型的**全部字段类型**。任务隔离用它递归下钻，识别「引用藏在 struct 字段里」的偷渡。
    /// 返回 nil 表示该名字不是已登记的聚合类型（如内建类型或未知类型）。
    public func lookupFieldTypes(typeName: String) -> [TypeAnnotation]? {
        guard let fields = typeFields[typeName] else { return nil }
        // 按字段名排序，保证递归下钻时命中的"首个引用类型"稳定可复现（Dictionary 遍历顺序不定）
        return fields.sorted { $0.key < $1.key }.map { $0.value }
    }

    /// 取某类型的字段名与类型（按字段名排序）。`Raw` 的结构判据按字段名报首个不满足项。
    public func lookupNamedFields(typeName: String) -> [(name: String, type: TypeAnnotation)]? {
        guard let fields = typeFields[typeName] else { return nil }
        return fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    public func defineMethod(
        typeName: String,
        methodName: String,
        params: [TypeAnnotation],
        returns: [TypeAnnotation],
        returnLabels: [String?] = [],
        usingParamIndices: Set<Int> = [],
        paramCalls: [ParamCallInfo] = []
    ) {
        let sig = FunctionSignature(
            params: params.map { $0.unqualified }, returns: returns.map { $0.unqualified },
            returnLabels: returnLabels, usingParamIndices: usingParamIndices, paramCalls: paramCalls
        )
        if typeMethods[typeName] == nil {
            typeMethods[typeName] = [:]
        }
        typeMethods[typeName]?[methodName] = sig
    }

    public func lookupMethod(typeName: String, methodName: String) -> FunctionSignature? {
        return typeMethods[typeName]?[methodName]
    }

    public func defineOwnMethod(
        typeName: String,
        methodName: String,
        params: [TypeAnnotation],
        returns: [TypeAnnotation],
        returnLabels: [String?] = [],
        usingParamIndices: Set<Int> = [],
        paramCalls: [ParamCallInfo] = []
    ) {
        let sig = FunctionSignature(
            params: params.map { $0.unqualified }, returns: returns.map { $0.unqualified },
            returnLabels: returnLabels, usingParamIndices: usingParamIndices, paramCalls: paramCalls
        )
        if ownMethodSignatures[typeName] == nil {
            ownMethodSignatures[typeName] = [:]
        }
        ownMethodSignatures[typeName]?[methodName] = sig
    }

    public func lookupOwnMethod(typeName: String, methodName: String) -> FunctionSignature? {
        return ownMethodSignatures[typeName]?[methodName]
    }

    // MARK: - 特征

    /// trait 声明注册表：traitName -> TraitDecl（含方法签名，body 非空即默认实现）。
    private var traits: [String: TraitDecl] = [:]

    public func defineTrait(name: String, trait: TraitDecl) {
        traits[name] = trait
    }

    public func lookupTrait(name: String) -> TraitDecl? {
        return traits[name]
    }

    /// 按特征的泛型实参实例化一条方法签名：剥掉前导 self 接收者，返回调用点可比对的签名。
    public func lookupTraitMethodSignature(
        traitName: String,
        typeArgs: [TypeAnnotation],
        methodName: String
    ) -> FunctionSignature? {
        guard let trait = traits[traitName] else { return nil }
        guard let sig = trait.signatures.first(where: { $0.name == methodName }) else { return nil }
        var bindings: [String: TypeAnnotation] = [:]
        if trait.genericParams.count == typeArgs.count {
            for (index, param) in trait.genericParams.enumerated() {
                bindings[param.name] = typeArgs[index]
            }
        }
        let substitutor = TypeSubstitutor(bindings: bindings)
        let kept = sig.params.first?.name == "self" ? Array(sig.params.dropFirst()) : sig.params
        let params = kept.map {
            substitutor.substitute(
                type: $0.typeAnnotation ?? TypeAnnotation.simple(name: "_", location: sig.location))
        }
        let returns = sig.returnTypes.map { substitutor.substitute(type: $0) }
        return FunctionSignature(params: params, returns: returns, paramCalls: [])
    }

    // MARK: - 内建类型 conformance 标记（内建特征化 步骤 A）

    /// 内建类型的特征遵循标记（typeName -> trait 集合）。仅承载声明：用户源码的 `实现: 特征`
    /// 仍走 verifyTraitConformance 严格校验；内建方法经 registerBuiltinTypes 的 defineMethod 供给。
    private var builtinConformances: [String: Set<String>] = [:]

    public func markConformance(typeName: String, traits: [String]) {
        builtinConformances[typeName, default: []].formUnion(traits)
    }

    public func conformsTo(typeName: String, traitName: String) -> Bool {
        return builtinConformances[typeName]?.contains(traitName) ?? false
    }

    public func conformanceTraits(typeName: String) -> Set<String> {
        return builtinConformances[typeName] ?? []
    }

    // MARK: - 泛型类型

    private struct GenericTypeTemplate {
        let genericParams: [String]
        let fields: [(name: String, type: TypeAnnotation)]
        let methods: [(name: String, params: [TypeAnnotation], returns: [TypeAnnotation], paramCalls: [ParamCallInfo])]
    }

    private var genericTypes: [String: GenericTypeTemplate] = [:]

    public func defineGenericStruct(
        name: String,
        genericParams: [String],
        fields: [(name: String, type: TypeAnnotation)],
        methods: [(name: String, params: [TypeAnnotation], returns: [TypeAnnotation], paramCalls: [ParamCallInfo])] = []
    ) {
        genericTypes[name] = GenericTypeTemplate(
            genericParams: genericParams,
            fields: fields.map { ($0.name, $0.type.unqualified) },
            methods: methods.map {
                ($0.name, $0.params.map { $0.unqualified }, $0.returns.map { $0.unqualified }, $0.paramCalls)
            }
        )
    }

    /// 返回已注册泛型类型的类型形参个数；未注册返回 nil（用于实例化实参个数校验）。
    public func genericParamCount(name: String) -> Int? {
        return genericTypes[name]?.genericParams.count
    }

    public func lookupSpecializedField(
        typeName: String,
        typeArgs: [TypeAnnotation],
        fieldName: String
    ) -> TypeAnnotation? {
        guard let template = genericTypes[typeName] else { return nil }
        guard typeArgs.count == template.genericParams.count else { return nil }

        var bindings: [String: TypeAnnotation] = [:]
        for i in 0..<template.genericParams.count {
            bindings[template.genericParams[i]] = typeArgs[i]
        }
        let substitutor = TypeSubstitutor(bindings: bindings)

        for field in template.fields {
            if field.name == fieldName {
                return substitutor.substitute(type: field.type)
            }
        }
        return nil
    }

    public func lookupSpecializedMethod(
        typeName: String,
        typeArgs: [TypeAnnotation],
        methodName: String
    ) -> FunctionSignature? {
        guard let template = genericTypes[typeName] else { return nil }
        guard typeArgs.count == template.genericParams.count else { return nil }

        var bindings: [String: TypeAnnotation] = [:]
        for i in 0..<template.genericParams.count {
            bindings[template.genericParams[i]] = typeArgs[i]
        }
        let substitutor = TypeSubstitutor(bindings: bindings)

        for method in template.methods {
            if method.name == methodName {
                let subParams = method.params.map { substitutor.substitute(type: $0) }
                let subReturns = method.returns.map { substitutor.substitute(type: $0) }
                // 泛型方法模板把方法存成普通元组，特化时没有标签可搬——
                // 特化出的泛型方法其命名返回值按位置呈现，不带标签。
                // 要补标签须在 `defineGenericStruct` 的模板元组里一并存下。
                return FunctionSignature(params: subParams, returns: subReturns, paramCalls: method.paramCalls)
            }
        }
        return nil
    }

    /// 统一成员查询：泛型模板特化优先，其后是内建容器的类型实参回填。
    /// 内建容器（`Array<I32>` / `Dictionary<String, I32>`）没有泛型声明，模板查不到；这条按占位表
    /// 把接收者实参填进签名，对不含占位的成员（`join`）是恒等。两个类型检查消费方都走这里。
    public func lookupAnyMethod(
        typeName: String,
        typeArgs: [TypeAnnotation]?,
        methodName: String
    ) -> FunctionSignature? {
        guard let typeArgs else {
            if let direct = lookupMethod(typeName: typeName, methodName: methodName) {
                return direct
            }
            return lookupBuiltinTraitMethod(
                typeName: typeName, typeArgs: nil, methodName: methodName)
        }
        if let specialized = lookupSpecializedMethod(
            typeName: typeName, typeArgs: typeArgs, methodName: methodName)
        {
            return specialized
        }
        if let placeholders = BuiltinRegistry.containerPlaceholders[typeName],
            placeholders.count == typeArgs.count,
            let template = typeMethods[typeName]?[methodName]
        {
            let substitutor = TypeSubstitutor(
                bindings: Swift.Dictionary(uniqueKeysWithValues: zip(placeholders, typeArgs)))
            return FunctionSignature(
                params: template.params.map { substitutor.substitute(type: $0) },
                returns: template.returns.map { substitutor.substitute(type: $0) },
                returnLabels: template.returnLabels,
                usingParamIndices: template.usingParamIndices,
                paramCalls: template.paramCalls)
        }
        return lookupBuiltinTraitMethod(
            typeName: typeName, typeArgs: typeArgs, methodName: methodName)
    }

    /// 内置集合的 Collection 默认成员：按接收者类型实参把特征泛型形参实例化后查特征方法。
    public func lookupBuiltinTraitMethod(
        typeName: String,
        typeArgs: [TypeAnnotation]?,
        methodName: String
    ) -> FunctionSignature? {
        guard let traitNames = builtinConformances[typeName], !traitNames.isEmpty else { return nil }
        let loc = SourceLocation(line: 0, column: 0, fileName: "<builtin>")
        for traitName in traitNames {
            guard let trait = traits[traitName] else { continue }
            var traitArgs: [TypeAnnotation] = []
            if trait.genericParams.count == 1 {
                if typeName == "String" {
                    traitArgs = [.simple(name: "Char", location: loc)]
                } else if (typeName == "Array" || typeName == "Set" || typeName == "Slice"),
                    let args = typeArgs, args.count == 1
                {
                    traitArgs = [args[0]]
                } else if typeName == "Dictionary", let args = typeArgs, args.count == 2 {
                    traitArgs = [.tuple(labels: [], elements: args, location: loc)]
                } else if let toArray = typeMethods[typeName]?["toArray"],
                    let ret = toArray.returns.first,
                    case .generic(let head, let args, _) = ret, head == "Array",
                    let element = args.first
                {
                    traitArgs = [element]
                } else {
                    continue
                }
            }
            if let sig = lookupTraitMethodSignature(
                traitName: traitName, typeArgs: traitArgs, methodName: methodName)
            {
                return sig
            }
        }
        return nil
    }

    // MARK: - 泛型函数

    private struct GenericFunctionTemplate {
        let genericParams: [String]
        let constraints: [String: TypeAnnotation]
        let params: [TypeAnnotation]
        let returns: [TypeAnnotation]
        let paramCalls: [ParamCallInfo]
    }

    private var genericFunctions: [String: GenericFunctionTemplate] = [:]

    public func defineGenericFunction(
        name: String,
        genericParams: [String],
        constraints: [String: TypeAnnotation] = [:],
        params: [TypeAnnotation],
        returns: [TypeAnnotation],
        paramCalls: [ParamCallInfo] = []
    ) {
        genericFunctions[name] = GenericFunctionTemplate(
            genericParams: genericParams,
            constraints: constraints,
            params: params.map { $0.unqualified },
            returns: returns.map { $0.unqualified },
            paramCalls: paramCalls
        )
    }

    public func genericFunctionParamCount(name: String) -> Int? {
        return genericFunctions[name]?.genericParams.count
    }

    public func genericFunctionParamNames(name: String) -> [String]? {
        return genericFunctions[name]?.genericParams
    }

    public func genericFunctionConstraints(name: String) -> [String: TypeAnnotation] {
        return genericFunctions[name]?.constraints ?? [:]
    }

    /// 把泛型函数签名中的类型形参 T 按实参 bindings 替换，得到特化 FunctionSignature。
    /// 供 TypeChecker 做端到端调用点比对：调用点把 T 绑定为实参类型后再比对。
    public func lookupSpecializedFunctionSignature(
        name: String,
        typeArgs: [TypeAnnotation]
    ) -> FunctionSignature? {
        guard let tmpl = genericFunctions[name] else { return nil }
        guard typeArgs.count == tmpl.genericParams.count else { return nil }

        var bindings: [String: TypeAnnotation] = [:]
        for i in 0..<tmpl.genericParams.count {
            bindings[tmpl.genericParams[i]] = typeArgs[i]
        }
        let substitutor = TypeSubstitutor(bindings: bindings)

        let subParams = tmpl.params.map { substitutor.substitute(type: $0) }
        let subReturns = tmpl.returns.map { substitutor.substitute(type: $0) }
        return FunctionSignature(params: subParams, returns: subReturns, paramCalls: tmpl.paramCalls)
    }

    // MARK: - 枚举

    /// 判别联合注册表：enumName -> caseName -> 关联参数类型（只存类型，不存载荷名）。
    /// 供 TypeChecker 实现「枚举变体 → 联合类型」可赋值性（判别联合子类型）与 match 模式绑定类型注入。
    private var enumCases: [String: [String: [TypeAnnotation]]] = [:]
    private var enumCaseToParent: [String: String] = [:]
    /// 裸名 case 消歧（静态收敛版）：case 名 → 全部声明枚举（含歧义），与单值反查并行维护
    private var caseParentMulti: [String: [String]] = [:]
    /// 常量枚举登记表：枚举名 → 底层标量与全部用例常量。
    private var constantEnums: [String: ConstantEnumInfo] = [:]

    public func defineConstantEnum(_ info: ConstantEnumInfo) {
        constantEnums[info.name] = info
    }

    public func constantEnumInfo(name: String) -> ConstantEnumInfo? {
        return constantEnums[name]
    }

    public func isConstantEnum(name: String) -> Bool {
        return constantEnums[name] != nil
    }

    public func defineEnum(
        name: String,
        cases: [String: [TypeAnnotation]]
    ) {
        enumCases[name] = cases.mapValues { params in
            params.map { $0.unqualified }
        }
        for (caseName, _) in cases {
            enumCaseToParent[caseName] = name
            caseParentMulti[caseName, default: []].append(name)
        }
    }

    public func isEnum(name: String) -> Bool {
        return enumCases[name] != nil
    }

    /// 名字是否为已登记的名义类型（结构体 / 对象 / 枚举 / 泛型模板）。
    /// 限定构造 `别名.类型(...)` 靠它区分「成员是类型」与「成员是函数」——类型名不进函数签名表。
    public func isNominalType(name: String) -> Bool {
        typeFields[name] != nil || enumCases[name] != nil
            || genericTypes[name] != nil || genericEnums[name] != nil
    }

    /// 某枚举登记的全部用例名；未登记返回 nil。`match` 穷尽性判定据此认「无兜底也完整」。
    public func caseNames(of enumName: String) -> [String]? {
        if let nonGeneric = enumCases[enumName] { return Array(nonGeneric.keys) }
        if let template = genericEnums[enumName] { return Array(template.cases.keys) }
        return nil
    }

    public func lookupEnumCase(enumName: String, caseName: String) -> [TypeAnnotation]? {
        return enumCases[enumName]?[caseName]
    }

    /// 取枚举用例的关联值类型，同时覆盖非泛型（`defineEnum`）与泛型（`defineGenericEnum`）两种注册。
    /// 泛型枚举返回的是**未特化**的原始字段（占位类型 `T` 等），仅供「仅校验 arity / 不依赖
    /// 期望类型的基础比对」使用；需要特化类型比对请改用 `lookupSpecializedEnumCase`。
    public func lookupEnumCaseFields(
        enumName: String, caseName: String
    ) -> [TypeAnnotation]? {
        if let nonGeneric = enumCases[enumName] {
            return nonGeneric[caseName]
        }
        if let template = genericEnums[enumName] {
            return template.cases[caseName]
        }
        return nil
    }

    public func parentEnum(of caseName: String) -> String? {
        return enumCaseToParent[caseName]
    }

    /// 裸名 case 消歧（静态收敛版）：同名 case 的全部声明枚举（候选集）。
    /// 歧义消歧（期望类型/实参类型）由此取候选，单值反查仅用于全局唯一场景。
    public func parentEnums(of caseName: String) -> [String] {
        let direct = enumCaseToParent[caseName].map { [$0] } ?? []
        var merged = direct
        for e in enumCaseNameParents(where: caseName) where !merged.contains(e) {
            merged.append(e)
        }
        return merged.sorted()
    }

    private func enumCaseNameParents(where caseName: String) -> [String] {
        return caseParentMulti[caseName] ?? []
    }

    // MARK: - 泛型枚举（特化）

    private struct GenericEnumTemplate {
        let genericParams: [String]
        let cases: [String: [TypeAnnotation]]
    }

    private var genericEnums: [String: GenericEnumTemplate] = [:]

    public func defineGenericEnum(
        name: String,
        genericParams: [String],
        cases: [String: [TypeAnnotation]]
    ) {
        genericEnums[name] = GenericEnumTemplate(
            genericParams: genericParams,
            cases: cases.mapValues { params in params.map { $0.unqualified } })
        for (caseName, _) in cases {
            enumCaseToParent[caseName] = name
            caseParentMulti[caseName, default: []].append(name)
        }
    }

    public func genericEnumParamCount(name: String) -> Int? {
        return genericEnums[name]?.genericParams.count
    }

    public func lookupSpecializedEnumCase(
        typeName: String,
        typeArgs: [TypeAnnotation],
        caseName: String
    ) -> [TypeAnnotation]? {
        guard let template = genericEnums[typeName] else { return nil }
        guard typeArgs.count == template.genericParams.count else { return nil }
        guard let rawCases = template.cases[caseName] else { return nil }

        var bindings: [String: TypeAnnotation] = [:]
        for i in 0..<template.genericParams.count {
            bindings[template.genericParams[i]] = typeArgs[i]
        }
        let substitutor = TypeSubstitutor(bindings: bindings)
        return rawCases.map { substitutor.substitute(type: $0) }
    }
}
