import Foundation
import PiniSyntax

/// 类型推断
/// 负责推断表达式的类型
public final class TypeInference {
    public let environment: TypeEnvironment?

    /// 本文件的 import 别名（含 `_` 前缀的注入别名）。限定调用 `别名.函数(...)` 与裸名共用
    /// 同一份签名表，别名只是查找前缀；少了这份集合，限定调用的返回类型会推不出来。
    public var importAliasNames: Set<String> = []

    /// 当前泛型函数体的形参约束：接收者为受约束形参时，成员调用按特征方法签名推返回类型。
    public var activeGenericConstraints: [String: TypeAnnotation] = [:]

    /// 类型检查前置展开产出的模块（已展开 `unroll`、已生成实例函数）；降载与 `pini expand` 取这一份。
    public var elaboratedModule: Module?
    /// 展开前的原始模块：降载只在入参未经过合并包装时按它换用展开结果。
    public var elaboratedOriginalModule: Module?
    /// 多文件包按文件名索引的展开后模块；单文件时与 `elaboratedModule` 同份。
    public var elaboratedModulesByFile: [String: Module] = [:]

    public init(environment: TypeEnvironment? = nil) {
        self.environment = environment
    }

    /// 推断表达式类型
    /// - Parameter expected: 调用点提供的期望类型（仅对 `.lambda` 生效，用于自顶向下推断）。
    public func infer(
        expression: Expression,
        expected: TypeAnnotation? = nil,
        scopedParams: [String: TypeAnnotation]? = nil
    ) -> TypeAnnotation? {
        switch expression {
        case .integerLiteral(_, let loc):
            return .simple(name: "I32", location: loc)

        case .floatLiteral(_, let loc):
            return .simple(name: "F64", location: loc)

        case .stringLiteral(_, let loc):
            return .simple(name: "String", location: loc)

        case .stringInterpolation(_, let loc):
            return .simple(name: "String", location: loc)

        case .boolLiteral(_, let loc):
            return .simple(name: "Bool", location: loc)

        case .binary(let left, let op, let right, _):
            let leftType = infer(expression: left, scopedParams: scopedParams)
            // 算术运算符返回操作数类型；两侧同族且宽度不同时取较宽的一侧。
            switch op {
            case .plus:
                // `Char` 参与 `+` ⇒ 结果是 `String` 面：任一操作数为 `Char` 时拼接都可能超过一个字素
                // （`c + c` / `c + s` / `s + c`），若仍按「结果 = 左操作数类型」算成 `Char`，
                // `Char` 的「恰含 1 个字素」不变式就会被绕开。其余组合沿用下面的规则。
                if isCharTyped(leftType)
                    || isCharTyped(infer(expression: right, scopedParams: scopedParams))
                {
                    return .simple(name: "String", location: SourceLocation(line: 0, column: 0, fileName: ""))
                }
                return promotedType(leftType, other: infer(expression: right, scopedParams: scopedParams))
            case .minus, .multiply, .divide, .modulo,
                .bitwiseAnd, .bitwiseOr, .bitwiseXor:
                return promotedType(leftType, other: infer(expression: right, scopedParams: scopedParams))
            case .leftShift, .rightShift,
                .assign, .plusAssign, .minusAssign, .multiplyAssign, .divideAssign,
                .moduloAssign, .andAssign, .orAssign, .xorAssign,
                .leftShiftAssign, .rightShiftAssign:
                return leftType
            case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual,
                .and, .or:
                return .simple(name: "Bool", location: SourceLocation(line: 0, column: 0, fileName: ""))
            }

        case .unary(let op, let operand, _):
            let operandType = infer(expression: operand)
            switch op {
            case .not:
                return .simple(name: "Bool", location: SourceLocation(line: 0, column: 0, fileName: ""))
            case .forceUnwrap:
                // 后缀 `!` 的类型 = Optional<T> 的内部类型 T；非 Optional / 不可推断时回退 nil（交由 TypeChecker 报错）。
                if case .generic(let name, let params, _) = operandType, name == "Optional", !params.isEmpty {
                    return params[0]
                }
                return nil
            default:
                return operandType
            }

        case .genericConstruct(let typeName, let typeArgs, _, let loc):
            // 泛型函数调用点：表达式的类型是特化签名的返回面（多值成元组），不是类型构造名。
            // 先按名字认函数再做类型构造回退，`map<I32>(...)` 才不会把 `map<I32>` 当成值类型。
            if let paramCount = environment?.genericFunctionParamCount(name: typeName),
                paramCount == typeArgs.count,
                let sig = environment?.lookupSpecializedFunctionSignature(name: typeName, typeArgs: typeArgs)
            {
                if sig.returns.count == 1 { return sig.returns[0] }
                let labels: [String?] =
                    sig.returnLabels.count == sig.returns.count
                    ? sig.returnLabels : Array(repeating: nil, count: sig.returns.count)
                return .tuple(labels: labels, elements: sig.returns, location: loc)
            }
            // 泛型构造返回特化类型 Box<T> 等，供成员方法调用点推断对象类型。
            return .generic(name: typeName, params: typeArgs, location: loc)

        case .tuple(let labels, let elements, let loc):
            var elemTypes: [TypeAnnotation] = []
            for elem in elements {
                if let t = infer(expression: elem) {
                    elemTypes.append(t)
                }
            }
            // 字面量命名元组的标签随类型推断一并保留。
            return .tuple(labels: labels, elements: elemTypes, location: loc)

        case .tupleIndex(let object, let index, let loc):
            // `.0` 位置访问的类型 = 元组类型的第 index 个分量；
            // 非元组对象或越界返回 nil，交由 TypeChecker 报错（此处仅做推断）。
            guard let t = infer(expression: object) else { return nil }
            if case .tuple(_, let elements, _) = t, index >= 0 && index < elements.count {
                return elements[index]
            }
            return nil

        case .identifier(let name, let location):
            // 内建 Optional 枚举类型：静态层作为已知类型引用（裸 Optional / Optional.none 成员访问），
            // 与解释器对 Optional.some / Optional.none 的特判对齐。
            if name == "Optional" {
                return .generic(name: "Optional", params: [.simple(name: "Any", location: location)], location: location)
            }
            if let sp = scopedParams, let t = sp[name] { return t }
            if let bound = environment?.lookupVariable(name: name) { return bound }
            // 外部数据符号：模块级，读它是取符号当前值，类型即声明类型。
            if let foreign = environment?.lookupForeignData(name: name) { return foreign }
            // 无实参枚举用例的裸名形态（`名`，不带括号）：`名(...)` 的识别只写在 `.call` 分支，故本支返 nil。
            // nil 在无期望类型处（局部变量初值位最典型）会被 `varDecl` 落成 `Any`，错误迟发在最后用它的地方。
            // 口径同 `.call`：父枚举唯一 ⇒ 取父枚举类型；歧义 ⇒ 返 nil，交期望类型路径处置（不猜）。
            if let env = environment {
                let caseParents = env.parentEnums(of: name)
                if caseParents.count == 1 {
                    return .simple(name: caseParents[0], location: location)
                }
            }
            return nil

        case .call(let callee, let arguments, let loc):
            if case .member(let object, let memberName, _) = callee,
                case .identifier(let typeName, _) = object,
                typeName == "Optional" && memberName == "some",
                !arguments.isEmpty
            {
                let argType = infer(expression: arguments[0].expression)
                if let t = argType {
                    return .generic(name: "Optional", params: [t], location: loc)
                }
                return .generic(name: "Optional", params: [.simple(name: "Any", location: loc)], location: loc)
            }

            if case .member(let object, let memberName, _) = callee,
                case .identifier(let typeName, _) = object,
                typeName == "Optional" && memberName == "none"
            {
                return .generic(name: "Optional", params: [.simple(name: "Any", location: loc)], location: loc)
            }

            // match 按 scrutinee 解析：限定枚举用例构造 Enum.case(args) 推断为父枚举类型，
            // 使以其为 scrutinee 的 match 按正确父枚举解析 case 字段。
            if case .member(let object, let caseName, _) = callee,
                case .identifier(let typeName, _) = object,
                let env = environment,
                env.lookupEnumCase(enumName: typeName, caseName: caseName) != nil
            {
                return .simple(name: typeName, location: loc)
            }

            // 点号用例构造：推断优先级为期望类型命中候选 > 唯一父枚举（与裸名构造相反——前导点已声明
            // 「这是某枚举的成员」）。期望不可知且歧义时返回例名占位，报错交 TypeChecker；
            // 用户枚举候选为空时内建 some / none 直达 Optional（与 `nil` 的推断对齐）。
            if case .dotCaseRef(let caseName, _) = callee, let env = environment {
                let caseParents = env.parentEnums(of: caseName)
                if let exp = expected {
                    switch exp {
                    case .simple(let en, _):
                        if caseParents.contains(en) { return .simple(name: en, location: loc) }
                    case .generic(let en, _, _):
                        if caseParents.contains(en) { return .simple(name: en, location: loc) }
                    default:
                        break
                    }
                }
                if caseParents.count == 1 {
                    return .simple(name: caseParents[0], location: loc)
                }
                if caseName == "some", !arguments.isEmpty,
                    let t = infer(expression: arguments[0].expression, scopedParams: scopedParams)
                {
                    return .generic(name: "Optional", params: [t], location: loc)
                }
                if caseName == "some" || caseName == "none" {
                    return .generic(name: "Optional", params: [.simple(name: "Any", location: loc)], location: loc)
                }
                return .simple(name: caseName, location: loc)
            }

            // 成员方法调用返回类型推断（obj.method(args)）。
            // Optional.some / .none 已在上方特判并返回，此处仅处理普通成员方法。
            if case .member(let object, let memberName, _) = callee, let env = environment {
                // 无主引用透传：方法与字段按元素类型找，unsafe 门禁在检查面。
                var objType = infer(expression: object)
                if case .generic(let name, let args, _)? = objType, name == "UnownedRef", args.count == 1 {
                    objType = args[0]
                }
                switch objType {
                case .simple(let typeName, _):
                    if let sig = env.lookupAnyMethod(typeName: typeName, typeArgs: nil, methodName: memberName) {
                        return methodReturn(for: sig, loc: loc)
                    }
                    if let constraint = activeGenericConstraints[typeName] {
                        let parts: (traitName: String, args: [TypeAnnotation])
                        switch constraint {
                        case .simple(let name, _): parts = (name, [])
                        case .generic(let name, let args, _): parts = (name, args)
                        default: parts = ("", [])
                        }
                        if !parts.traitName.isEmpty,
                            let sig = env.lookupTraitMethodSignature(
                                traitName: parts.traitName, typeArgs: parts.args, methodName: memberName)
                        {
                            return methodReturn(for: sig, loc: loc)
                        }
                    }
                case .generic(let typeName, let typeArgs, _):
                    if let sig = env.lookupAnyMethod(typeName: typeName, typeArgs: typeArgs, methodName: memberName) {
                        return methodReturn(for: sig, loc: loc)
                    }
                default:
                    break
                }
                // 模块别名限定调用：接收者是 import 别名而不是值，故 `infer` 必然给 nil。
                // 目标模块的 public 签名已在合并/注入时按裸名登记，这里换成裸名再查一次即可；
                // 不做这一步，限定调用的返回值类型未知，以其为 scrutinee 的 match 会整臂判不可达。
                if objType == nil, case .identifier(let aliasName, _) = object,
                    importAliasNames.contains(aliasName)
                {
                    if let sig = env.lookupFunction(name: memberName) {
                        return methodReturn(for: sig, loc: loc)
                    }
                    // 别名限定的用例构造 `别名.圆(2.0)`：用例不是函数，签名表里没有它；
                    // 父枚举按裸名表查，别名只说明它在哪个模块。缺这条 match 会整臂判不可达。
                    let caseParents = env.parentEnums(of: memberName)
                    if caseParents.count == 1 {
                        return .simple(name: caseParents[0], location: loc)
                    }
                    // 别名限定的名义类型构造 `别名.类型()`：类型名不进函数签名表，
                    // 结果类型就是该类型本身；缺这条构造出来的值会被推成 Any。
                    if env.isNominalType(name: memberName) {
                        return .simple(name: memberName, location: loc)
                    }
                }
                return nil
            }

            if case .identifier(let name, _) = callee, let env = environment {
                // 指针读：`load(p)` 的元素类型由实参的 `*T` 给出，静态签名只登记了 Any 参数。
                // 不在这里定，`print("x", load(p))` 的第二参会按 void 判成类型不符。
                if name == "load", arguments.count == 1,
                    case .pointer(let element, _)? = infer(expression: arguments[0].expression)
                {
                    return element
                }
                // 高阶函数：被调者是函数类型参数/变量（f(x)）——局部作用域优先于同名顶层函数，
                // 返回其声明返回类型；退化为 .simple(name) 会把 return f(x) 的类型误判成「类型 f」。
                if case .function(_, let returns, _, _, _)? = env.lookupVariable(name: name) {
                    if returns.count == 1 {
                        return returns[0]
                    } else if returns.isEmpty {
                        return nil
                    } else {
                        return .tuple(labels: [], elements: returns, location: loc)
                    }
                }
                // `Chan()` / `Chan(capacity:)`：元素类型取期望标注，无期望时留通配。
                if name == "Chan" {
                    if case .generic(let expectedName, let params, _)? = expected,
                        expectedName == "Chan", let element = params.first
                    {
                        return .generic(name: "Chan", params: [element], location: loc)
                    }
                    return .generic(name: "Chan", params: [.simple(name: "_", location: loc)], location: loc)
                }
                // `select(channels, timeoutMs)`：元素类型取通道数组实参的 Chan 元素，推不出留通配。
                if name == "select", arguments.count == 2 {
                    var element: TypeAnnotation = .simple(name: "_", location: loc)
                    if case .generic(let container, let params, _)? = infer(
                        expression: arguments[0].expression, scopedParams: scopedParams),
                        container == "Array", params.count == 1,
                        case .generic(let inner, let innerParams, _) = params[0],
                        inner == "Chan", let first = innerParams.first
                    {
                        element = first
                    }
                    return .generic(
                        name: "Result",
                        params: [
                            .tuple(
                                labels: [nil, nil],
                                elements: [
                                    .simple(name: "I32", location: loc),
                                    .generic(name: "Optional", params: [element], location: loc),
                                ],
                                location: loc),
                            .simple(name: "ErrorValue", location: loc),
                        ],
                        location: loc)
                }
                // `joinAll([Future<T>,])`：结果 `Result<Array<T>, ErrorValue>`，载荷取成员 Future 的 ok 载荷；
                // 载荷是元组时取首分量（与 joinAll 聚合口径一致）。实参推不出 Future 时留通配。
                if name == "joinAll", arguments.count == 1 {
                    var payload: TypeAnnotation = .simple(name: "_", location: loc)
                    if case .generic(let container, let params, _)? = infer(
                        expression: arguments[0].expression, scopedParams: scopedParams),
                        container == "Array", params.count == 1,
                        case .generic(let inner, let futureParams, _) = params[0],
                        inner == "Future", let first = futureParams.first
                    {
                        payload = first
                        if case .tuple(_, let elements, _) = payload, let head = elements.first {
                            payload = head
                        }
                    }
                    return .generic(
                        name: "Result",
                        params: [
                            .generic(name: "Array", params: [payload], location: loc),
                            .simple(name: "ErrorValue", location: loc),
                        ],
                        location: loc)
                }
                // 常量枚举的显式构造 `颜色(整数)`：结果是该枚举类型。
                if env.isConstantEnum(name: name) {
                    return .simple(name: name, location: loc)
                }
                // `LazyRef(closure)`：元素类型取自初值闭包的返回，省略的类型实参在此补齐。
                if name == "LazyRef", arguments.count == 1,
                    case .function(_, let returns, _, _, _)? = infer(expression: arguments[0].expression),
                    returns.count == 1
                {
                    return .generic(name: "LazyRef", params: [returns[0]], location: loc)
                }
                // `UnownedRef(对象)`：元素类型取自实参；它是不加计数的裸指针，类型只为承载 unsafe 门禁。
                if name == "UnownedRef", arguments.count == 1,
                    let inner = infer(expression: arguments[0].expression)
                {
                    return .generic(name: "UnownedRef", params: [inner], location: loc)
                }
                if let sig = env.lookupFunction(name: name) {
                    if sig.returns.count == 1 {
                        return sig.returns[0]
                    } else if sig.returns.isEmpty {
                        return nil
                    } else {
                        return .tuple(labels: sig.returnLabels, elements: sig.returns, location: loc)
                    }
                }
                // case 值类型身份（缩窄版）：裸名 case 构造且父枚举唯一 → 推断为父枚举类型，
                // 使 case 值可在期望父枚举的位置（return / 关联值）通过检查。
                let caseParents = env.parentEnums(of: name)
                if caseParents.count == 1 {
                    return .simple(name: caseParents[0], location: loc)
                }
                // 裸名 case 消歧（静态收敛版）（实参位补全）：歧义 case 名且期望类型命中候选 → 按期望解析。
                // 实参位若不下推期望类型，跨枚举同名 case（如两个 none）在实参位无法构造 ——
                // 而那是宿主对等改名的前置。
                if let exp = expected {
                    switch exp {
                    case .simple(let en, _):
                        if caseParents.contains(en) { return .simple(name: en, location: loc) }
                    case .generic(let en, _, _):
                        if caseParents.contains(en) { return .simple(name: en, location: loc) }
                    default:
                        break
                    }
                }
                return .simple(name: name, location: loc)
            }
            return nil

        case .member(let object, let name, let loc):
            // 裸 Optional.none 成员访问（无调用）→ 视为 Optional<Any> 值，与解释器对齐。
            if case .identifier(let typeName, _) = object, typeName == "Optional", name == "none" {
                return .generic(name: "Optional", params: [.simple(name: "Any", location: loc)], location: loc)
            }
            if case .identifier(let typeName, _) = object,
                environment?.isConstantEnum(name: typeName) == true,
                environment?.constantEnumInfo(name: typeName)?.cases.contains(where: { $0.name == name }) == true
            {
                return .simple(name: typeName, location: loc)
            }
            // 别名限定的枚举用例 `别名.用例`（不带调用）：归属按裸名用例表查，别名只说明它在
            // 哪个模块。少了这条，以其为 scrutinee 的 match 会整臂判不可达。
            if case .identifier(let aliasName, _) = object, importAliasNames.contains(aliasName),
                let parents = environment?.parentEnums(of: name), parents.count == 1
            {
                return .simple(name: parents[0], location: loc)
            }
            // 命名元组 `.名称` 标签访问——object 推断为元组且 labels 含 name
            // 时返回对应元素类型；未知标签返回 nil，交由 TypeChecker 报错。
            if let objType = infer(expression: object),
                case .tuple(let labels, let elements, _) = objType,
                let idx = labels.firstIndex(of: name)
            {
                return elements[idx]
            }
            guard let env = environment else { return nil }
            let objType = infer(expression: object)
            guard var t = objType else { return nil }
            // 无主引用透传：字段按元素类型解析；`UnownedRef` 自己没有字段表。
            if case .generic(let wrapName, let wrapArgs, _) = t, wrapName == "UnownedRef", wrapArgs.count == 1 {
                t = wrapArgs[0]
            }
            switch t {
            case .simple(let typeName, _):
                return env.lookupField(typeName: typeName, fieldName: name)
            case .generic(let typeName, let typeArgs, _):
                // `LazyRef<T>.value` 是句柄内建读，元素类型就是类型实参；它不在名义字段表里。
                if typeName == "LazyRef", name == "value", typeArgs.count == 1 {
                    return typeArgs[0]
                }
                // `WeakRef<T>.value` 是内建读，结果是 `Optional<T>`；对象销毁后读到 `nil`。
                if typeName == "WeakRef", name == "value", typeArgs.count == 1 {
                    return .generic(name: "Optional", params: [typeArgs[0]], location: loc)
                }
                return env.lookupSpecializedField(
                    typeName: typeName,
                    typeArgs: typeArgs,
                    fieldName: name
                )
            default:
                return nil
            }

        case .funcLiteral(let decl, let loc):
            return inferFuncLiteral(decl: decl, expected: expected, location: loc)

        case .selfKeyword:
            // self 调用类型传播：self 在方法体内已登记为接收对象类型（checkBody 的 defineVariable），
            // 与外部标识符接收者同路径解析，合绑定不再退化成 Any。
            return environment?.lookupVariable(name: "self")

        case .selfTypeKeyword:
            return nil

        case .dotCaseRef(let name, let loc):
            // 点号用例构造（无实参形态，成员意图）：推断优先级 = 期望类型命中候选 > 唯一
            // 父枚举；用户枚举候选为空时内建 none 直达 Optional<Any>（与 `nil` 对齐）。
            guard let env = environment else { return nil }
            let caseParents = env.parentEnums(of: name)
            if let exp = expected {
                switch exp {
                case .simple(let en, _):
                    if caseParents.contains(en) { return .simple(name: en, location: loc) }
                case .generic(let en, _, _):
                    if caseParents.contains(en) { return .simple(name: en, location: loc) }
                default:
                    break
                }
            }
            if caseParents.count == 1 {
                return .simple(name: caseParents[0], location: loc)
            }
            if name == "none" {
                return .generic(name: "Optional", params: [.simple(name: "Any", location: loc)], location: loc)
            }
            return .simple(name: name, location: loc)

        case .atBuiltin(let name, let arguments, _):
            // `@field(value, "name")`：结果类型即该字段类型；其余 `@` 内建不产运行期值。
            guard name == "field", arguments.count == 2,
                case .stringLiteral(let fieldName, _) = arguments[1].expression,
                let receiver = infer(expression: arguments[0].expression)
            else { return nil }
            switch receiver {
            case .simple(let typeName, _):
                return environment?.lookupField(typeName: typeName, fieldName: fieldName)
            case .generic(let typeName, let typeArgs, _):
                return environment?.lookupSpecializedField(
                    typeName: typeName, typeArgs: typeArgs, fieldName: fieldName)
            default:
                return nil
            }

        case .arrayLiteral(let elements, let loc):
            guard let element = collectionElementType(
                elements,
                expected: expectedGenericArgument(expected, "Array", at: 0),
                defaultElement: .simple(name: "I32", location: loc),
                scopedParams: scopedParams,
                location: loc
            ) else { return nil }
            return .generic(name: "Array", params: [element], location: loc)

        case .dictionaryLiteral(let entries, let loc):
            guard let key = collectionElementType(
                entries.map(\.key),
                expected: expectedGenericArgument(expected, "Dictionary", at: 0),
                scopedParams: scopedParams,
                location: loc
            ) else { return nil }
            // 值类型：显式条目类型优先（`{k: T = v,}`），其余按值推断；
            // 候选不等价 ⇒ `Any`，交由调用点按 `Dictionary<K, Any>` 报不匹配。
            let valueExpected = expectedGenericArgument(expected, "Dictionary", at: 1)
            var value: TypeAnnotation?
            for entry in entries {
                let candidate: TypeAnnotation?
                if let declared = entry.valueType {
                    candidate = declared
                } else {
                    candidate = infer(
                        expression: entry.value, expected: valueExpected, scopedParams: scopedParams)
                }
                guard let candidate else { return nil }
                if let unified = value, !unified.isStructurallyEquivalent(to: candidate) {
                    value = .simple(name: "Any", location: loc)
                    break
                }
                value = value ?? candidate
            }
            guard let value else { return nil }
            return .generic(name: "Dictionary", params: [key, value], location: loc)

        case .setLiteral(let elements, let loc):
            guard let element = collectionElementType(
                elements,
                expected: expectedGenericArgument(expected, "Set", at: 0),
                scopedParams: scopedParams,
                location: loc
            ) else { return nil }
            return .generic(name: "Set", params: [element], location: loc)

        case .subscript(let container, let index, let loc):
            // 下标是**安全断言通道**——静态类型 = 元素类型 `T`（越界 panic，
            // E5-005），不是 Optional<T>。容错通道为 `.get(i)`（Optional<T>）。
            // 仅当容器类型可静态解析时给出精确元素类型；否则回退 nil（未知），不报错。
            guard let containerType = infer(expression: container, scopedParams: scopedParams) else { return nil }
            switch containerType {
            case .generic(let name, let params, _) where name == "Array" || name == "Slice":
                return params.first ?? .simple(name: "Any", location: loc)
            case .generic(let name, let params, _) where name == "Dictionary":
                return params.last ?? .simple(name: "Any", location: loc)
            case .simple(let name, _) where name == "String":
                // `String` 的下标结果是 `Char`（不再是 `String`）。这是窄化的三个入口之一
                // （`s[i]` / `chars` / `chr`），`Char` 与 `String` 同构的不变式靠它守：
                // 想拿回 `String` 由 `Char → String` 单向加宽承接，不必在此留住宽类型。
                return .simple(name: "Char", location: loc)
            default:
                return nil
            }

        case .join(let inner, _, _):
            // `await`/`wait` fut 归约为 `Result<T, E>`（fut : Future<T, E>）。
            // 操作数类型不可解析或非 Future 时返回 nil，交由 TypeChecker 报错（此处仅做推断）。
            guard let operand = infer(expression: inner) else { return nil }
            if case .generic(let name, let params, let loc) = operand,
                name == "Future",
                params.count == 2
            {
                return .generic(name: "Result", params: params, location: loc)
            }
            return nil

        case .tryExpression(let operand, _, _, _):
            // try-else 的类型 = Result 的第一个泛型参数（载荷 T）。
            guard let t = infer(expression: operand) else { return nil }
            if case .generic(let name, let params, _) = t, name == "Result", !params.isEmpty {
                return params[0]
            }
            return nil

        case .unsafe(let operand, _):
            // `unsafe expr` 的类型 = 操作数类型（类型不变，仅加不安全上下文）。
            return infer(expression: operand)
        case .weakRef(let operand, let loc):
            // `weak 对象` 的结果是 `WeakRef<T>`，T 取操作数的对象类型；对象约束在检查阶段判。
            guard let inner = infer(expression: operand) else { return nil }
            return .generic(name: "WeakRef", params: [inner], location: loc)
        case .addressOf(let operand, let loc):
            // `&x` 的类型 = `*T`（指向操作数类型的指针）。
            guard let inner = infer(expression: operand) else { return nil }
            return .pointer(element: inner, location: loc)
        case .cast(let operand, let target, _):
            // 显式转换：结果类型就是目标标注，不参与推断；操作数仍递归推断，
            // 其可转性由检查阶段判（推断只答「是什么」，不答「许不许」）。
            _ = infer(expression: operand)
            return target
        }
    }

    /// 归约方法签名的返回类型注解。
    private func methodReturn(for sig: TypeEnvironment.FunctionSignature, loc: SourceLocation) -> TypeAnnotation? {
        if sig.returns.count == 1 {
            return sig.returns[0]
        } else if sig.returns.isEmpty {
            return nil
        } else {
            return .tuple(labels: sig.returnLabels, elements: sig.returns, location: loc)
        }
    }

    /// 集合字面量的共同元素类型：逐元素推断，全部结构等价才算收敛。空字面量按期望元素类型，
    /// 其次按容器默认元素类型（数组为 I32，与降载器同口径）；不一致时取 `Any`，让调用点
    /// 按 `Array<Any>` 报不匹配，而不是退回「未知」把整段检查跳过。
    private func collectionElementType(
        _ elements: [Expression],
        expected: TypeAnnotation?,
        defaultElement: TypeAnnotation? = nil,
        scopedParams: [String: TypeAnnotation]?,
        location: SourceLocation
    ) -> TypeAnnotation? {
        guard !elements.isEmpty else { return expected ?? defaultElement }
        var unified: TypeAnnotation?
        for element in elements {
            guard let inferred = infer(
                expression: element, expected: expected, scopedParams: scopedParams
            ) else { return nil }
            if let unified, !unified.isStructurallyEquivalent(to: inferred) {
                return .simple(name: "Any", location: location)
            }
            unified = unified ?? inferred
        }
        return unified
    }

    /// 期望类型是 `Array<T>` / `Dictionary<K, V>` / `Set<T>` 时取第 `index` 个实参。
    /// 形状不符或越界一律 `nil`：没有期望就不猜元素类型。
    private func expectedGenericArgument(
        _ expected: TypeAnnotation?, _ name: String, at index: Int
    ) -> TypeAnnotation? {
        guard case .generic(let expectedName, let params, _)? = expected,
            expectedName == name, params.indices.contains(index)
        else { return nil }
        return params[index]
    }

    /// 推断出的类型是否为 `Char`。
    /// `nil`（推断不出）一律为假——推断不出时**不接管**结果类型，交回既有路径。
    private func isCharTyped(_ type: TypeAnnotation?) -> Bool {
        guard let type, case .simple(let name, _) = type else { return false }
        return name == "Char"
    }

    /// 同族数值取较宽的一侧：结果是 `I32 + I64 → I64` 这样的提升类型。
    /// 推不出、不是简单类型名、跨族或同宽时回退左侧，交由检查器按原口径报错。
    private func promotedType(_ left: TypeAnnotation?, other: TypeAnnotation?) -> TypeAnnotation? {
        guard case .some(.simple(let leftName, let leftLocation)) = left,
            case .some(.simple(let rightName, _)) = other,
            let wider = NumericPromotion.widerName(leftName, rightName)
        else { return left }
        return .simple(name: wider, location: leftLocation)
    }

    // MARK: - 匿名函数（funcLiteral）双向类型推断

    /// 推断匿名函数（funcLiteral）类型：参数标注优先、返回类型标注优先。
    /// 优先级：参数 = `p.typeAnnotation` > 体运算符反推 > 期望函数类型 > 返回类型标注(单一具体) > 通配 `_`；
    /// 返回 = `decl.returnTypes` > 块体 return 语句反推 > 期望 > 通配 `_`。
    private func inferFuncLiteral(
        decl: FuncDecl,
        expected: TypeAnnotation?,
        location: SourceLocation
    ) -> TypeAnnotation? {
        let params = decl.params

        // 自顶向下：期望函数类型灌入参数与返回
        var expectedParamTypes: [TypeAnnotation?] = Array(repeating: nil, count: params.count)
        var expectedReturns: [TypeAnnotation?] = []
        if case .function(let ep, let er, _, _, _) = expected, ep.count == params.count {
            expectedParamTypes = ep.map { $0 }
            expectedReturns = er.map { $0 }
        }

        // 自底向上：参数出现在运算符且另一操作数是字面量时反推类型
        let paramNames = Set(params.map { $0.name })
        var bottomUp: [String: TypeAnnotation] = [:]
        if let body = decl.body {
            collectLambdaParamConstraints(in: body, paramNames: paramNames, into: &bottomUp)
        }

        // 返回类型标注（单一具体、非通配）→ 作为未标注参数的回退，与顶层函数「参数无标注则从返回
        // 类型推断」一致。仅当无标注、无体反推、无期望时生效：否则 `n * n` 这类两操作数皆变量、
        // 无字面量的体收不到约束，`n` 会被推成 `_`，与调用点的 `(I32)->(I32)` 比对时报 mismatch。
        let fallbackReturnType: TypeAnnotation?
        if decl.returnTypes.count == 1,
            case .simple(let rn, _) = decl.returnTypes[0], rn != "_"
        {
            fallbackReturnType = decl.returnTypes[0]
        } else {
            fallbackReturnType = nil
        }

        // 参数类型：标注 > 体反推 > 期望 > 返回类型回退 > 通配
        let paramTypes: [TypeAnnotation] = params.enumerated().map { (i, p) in
            if let ann = p.typeAnnotation { return ann }
            if let bt = bottomUp[p.name] { return bt }
            if i < expectedParamTypes.count, let et = expectedParamTypes[i] { return et }
            if let fr = fallbackReturnType { return fr }
            return .simple(name: "_", location: location)
        }

        let paramMap = Dictionary(uniqueKeysWithValues: zip(params.map { $0.name }, paramTypes))

        // 返回类型：标注 > 块体 return 反推 > 期望 > 通配
        let returnTypes: [TypeAnnotation]
        if !decl.returnTypes.isEmpty {
            returnTypes = decl.returnTypes
        } else if let body = decl.body, let rt = inferBlockReturnType(of: body, scopedParams: paramMap) {
            returnTypes = [rt]
        } else if !expectedReturns.isEmpty {
            returnTypes = expectedReturns.compactMap { $0 }
        } else if let body = decl.body, !hasValueReturn(in: body) {
            // 体无带值返回：返回表记空元组，与 `(T,) -> ()` 的空返回表对齐；
            // 落到通配 `_` 会让 `forEach([...], 闭包)` 这类调用在可赋值判定时报不匹配。
            returnTypes = []
        } else {
            returnTypes = [.simple(name: "_", location: location)]
        }

        // 捕获（自由变量）类型分析：闭包体标识符 − (参数 ∪ 局部 var)，余下即在创建点作用域可见、
        // 被闭包捕获的外层变量，取其当前类型填入 captured。与 IRGenerator 的 free-variable 分析同算法。
        // 仅取类型可解析者，不可解析的哨兵 / 未知名跳过，不误报。
        var capturedTypes: [TypeAnnotation] = []
        if let body = decl.body {
            let used = collectIdentifiers(in: decl)
            let localBound = Set(params.map { $0.name })
                .union(declaredVars(in: body.statements))
            for name in used where !localBound.contains(name) {
                if let t = environment?.lookupVariable(name: name) {
                    capturedTypes.append(t)
                }
            }
        }

        return .function(params: paramTypes, returns: returnTypes, captured: capturedTypes, usingIndices: Set(params.enumerated().filter { $0.element.isUsing }.map { $0.offset }), location: location)
    }

    // MARK: - 自由变量分析（捕获集计算）

    /// 收集闭包体内引用的全部标识符名（含 callee 名）；funcLiteral 子表达式视为不透明、不再下探。
    private func collectIdentifiers(in decl: FuncDecl) -> Set<String> {
        collectIdentifiers(in: decl.body?.statements ?? [])
    }
    private func collectIdentifiers(in statements: [Statement]) -> Set<String> {
        statements.reduce(into: Set<String>()) { $0.formUnion(collectIdentifiers(in: $1)) }
    }
    private func collectIdentifiers(in stmt: Statement) -> Set<String> {
        switch stmt {
        case .varDecl(let name, _, let init_, _, _):
            var s = init_.map { collectIdentifiers(in: $0) } ?? []
            s.insert(name); return s
        case .assign(let target, let value, _):
            return collectIdentifiers(in: target).union(collectIdentifiers(in: value))
        case .expressionStmt(let e, _): return collectIdentifiers(in: e)
        case .returnStatement(let e, _): return e.map { collectIdentifiers(in: $0) } ?? []
        case .ifStatement(let c, let thenB, let elifs, let elseB, _, _):
            var s = collectIdentifiers(in: c); s.formUnion(collectIdentifiers(in: thenB.statements))
            for el in elifs { s.formUnion(collectIdentifiers(in: el.condition)); s.formUnion(collectIdentifiers(in: el.block.statements)) }
            if let b = elseB { s.formUnion(collectIdentifiers(in: b.statements)) }
            return s
        case .whileStatement(let c, let body, let step, _, _):
            var s = collectIdentifiers(in: c); s.formUnion(collectIdentifiers(in: body.statements)); if let step = step { s.formUnion(collectIdentifiers(in: step.statements)) }; return s
        case .forStatement(_, let iterable, let body, let step, _, _):
            var s = collectIdentifiers(in: iterable); s.formUnion(collectIdentifiers(in: body.statements)); if let step = step { s.formUnion(collectIdentifiers(in: step.statements)) }; return s
        case .matchStatement(let v, let cases, _):
            var s = collectIdentifiers(in: v)
            for c in cases { s.formUnion(collectIdentifiers(in: c.block.statements)) }
            return s
        case .deferStatement(let st, _): return collectIdentifiers(in: st)
        default: return []
        }
    }
    private func collectIdentifiers(in target: AssignTarget) -> Set<String> {
        switch target {
        case .identifier: return []
        case .member(let o, _): return collectIdentifiers(in: o)
        case .subscript(let e, let i): return collectIdentifiers(in: e).union(collectIdentifiers(in: i))
        }
    }
    private func collectIdentifiers(in expr: Expression) -> Set<String> {
        switch expr {
        case .identifier(let name, _): return [name]
        case .binary(let l, _, let r, _): return collectIdentifiers(in: l).union(collectIdentifiers(in: r))
        case .unary(_, let o, _): return collectIdentifiers(in: o)
        case .call(let callee, let args, _):
            var s = collectIdentifiers(in: callee)
            for a in args { s.formUnion(collectIdentifiers(in: a.expression)) }
            return s
        case .member(let base, _, _): return collectIdentifiers(in: base)
        case .tupleIndex(let base, _, _): return collectIdentifiers(in: base)
        case .tuple(_, let els, _): return els.reduce(into: Set<String>()) { $0.formUnion(collectIdentifiers(in: $1)) }
        case .arrayLiteral(let els, _): return els.reduce(into: Set<String>()) { $0.formUnion(collectIdentifiers(in: $1)) }
        case .join(let inner, _, _): return collectIdentifiers(in: inner)
        case .genericConstruct(_, _, let args, _):
            return args.reduce(into: Set<String>()) { $0.formUnion(collectIdentifiers(in: $1.expression)) }
        case .stringInterpolation(let segs, _):
            return segs.reduce(into: Set<String>()) {
                if case .expression(let e) = $1 { $0.formUnion(collectIdentifiers(in: e)) }
            }
        default: return []
        }
    }
    private func declaredVars(in statements: [Statement]) -> Set<String> {
        statements.reduce(into: Set<String>()) {
            if case .varDecl(let name, _, _, _, _) = $1 { $0.insert(name) }
        }
    }

    /// 体是否含带值 `return`（含嵌套块）。无带值返回的闭包返回表记空元组。
    private func hasValueReturn(in block: Block) -> Bool {
        block.statements.contains { hasValueReturn(in: $0) }
    }
    private func hasValueReturn(in stmt: Statement) -> Bool {
        switch stmt {
        case .returnStatement(let value, _):
            return value != nil
        case .ifStatement(_, let thenBlock, let elifs, let elseBlock, _, _):
            if hasValueReturn(in: thenBlock) { return true }
            if elifs.contains(where: { hasValueReturn(in: $0.block) }) { return true }
            if let elseBlock, hasValueReturn(in: elseBlock) { return true }
            return false
        case .whileStatement(_, let body, let step, _, _):
            if hasValueReturn(in: body) { return true }
            if let step, hasValueReturn(in: step) { return true }
            return false
        case .forStatement(_, _, let body, let step, _, _):
            if hasValueReturn(in: body) { return true }
            if let step, hasValueReturn(in: step) { return true }
            return false
        case .unrollStatement(_, _, let body, _):
            return hasValueReturn(in: body)
        case .scopedBlock(_, let body, _):
            return hasValueReturn(in: body)
        case .matchStatement(_, let cases, _):
            return cases.contains { hasValueReturn(in: $0.block) }
        case .deferStatement(let inner, _):
            return hasValueReturn(in: inner)
        default:
            return false
        }
    }

    /// 从块体推断返回类型：取第一条带值 `return` 表达式的推断类型。
    private func inferBlockReturnType(
        of block: Block,
        scopedParams: [String: TypeAnnotation]? = nil
    ) -> TypeAnnotation? {
        for stmt in block.statements {
            if case .returnStatement(let value, _) = stmt, let v = value {
                return infer(expression: v, scopedParams: scopedParams)
            }
        }
        return nil
    }

    /// 从一条语句里收集 lambda 参数的类型约束（自底向上）。
    private func collectLambdaParamConstraints(
        in stmt: Statement,
        paramNames: Set<String>,
        into constraints: inout [String: TypeAnnotation]
    ) {
        switch stmt {
        case .expressionStmt(let expr, _):
            collectLambdaParamConstraints(in: expr, paramNames: paramNames, into: &constraints)
        case .returnStatement(let value, _):
            if let v = value { collectLambdaParamConstraints(in: v, paramNames: paramNames, into: &constraints) }
        case .varDecl(_, _, let init_, _, _):
            if let i = init_ { collectLambdaParamConstraints(in: i, paramNames: paramNames, into: &constraints) }
        case .assign(_, let value, _):
            collectLambdaParamConstraints(in: value, paramNames: paramNames, into: &constraints)
        case .ifStatement(let cond, let then, let elifs, let elseB, _, _):
            collectLambdaParamConstraints(in: cond, paramNames: paramNames, into: &constraints)
            collectLambdaParamConstraints(in: then, paramNames: paramNames, into: &constraints)
            for e in elifs {
                collectLambdaParamConstraints(in: e.condition, paramNames: paramNames, into: &constraints)
                collectLambdaParamConstraints(in: e.block, paramNames: paramNames, into: &constraints)
            }
            if let eb = elseB { collectLambdaParamConstraints(in: eb, paramNames: paramNames, into: &constraints) }
        case .whileStatement(let cond, let body, let step, _, _):
            collectLambdaParamConstraints(in: cond, paramNames: paramNames, into: &constraints)
            collectLambdaParamConstraints(in: body, paramNames: paramNames, into: &constraints)
            if let step = step { collectLambdaParamConstraints(in: step, paramNames: paramNames, into: &constraints) }
        case .forStatement(_, let iterable, let body, let step, _, _):
            collectLambdaParamConstraints(in: iterable, paramNames: paramNames, into: &constraints)
            collectLambdaParamConstraints(in: body, paramNames: paramNames, into: &constraints)
            if let step = step { collectLambdaParamConstraints(in: step, paramNames: paramNames, into: &constraints) }
        case .matchStatement(let value, let cases, _):
            collectLambdaParamConstraints(in: value, paramNames: paramNames, into: &constraints)
            for c in cases { collectLambdaParamConstraints(in: c.block, paramNames: paramNames, into: &constraints) }
        default:
            break
        }
    }

    /// 遍历代码块收集约束。
    private func collectLambdaParamConstraints(
        in block: Block,
        paramNames: Set<String>,
        into constraints: inout [String: TypeAnnotation]
    ) {
        for s in block.statements {
            collectLambdaParamConstraints(in: s, paramNames: paramNames, into: &constraints)
        }
    }

    /// 从一条表达式里收集 lambda 参数的类型约束（自底向上）。
    private func collectLambdaParamConstraints(
        in expr: Expression,
        paramNames: Set<String>,
        into constraints: inout [String: TypeAnnotation]
    ) {
        switch expr {
        case .binary(let left, _, let right, _):
            if case .identifier(let ln, _) = left, paramNames.contains(ln) {
                if let rt = infer(expression: right) { constraints[ln] = rt }
            }
            if case .identifier(let rn, _) = right, paramNames.contains(rn) {
                if let lt = infer(expression: left) { constraints[rn] = lt }
            }
            collectLambdaParamConstraints(in: left, paramNames: paramNames, into: &constraints)
            collectLambdaParamConstraints(in: right, paramNames: paramNames, into: &constraints)
        case .unary(_, let operand, _):
            collectLambdaParamConstraints(in: operand, paramNames: paramNames, into: &constraints)
        case .call(let callee, let args, _):
            collectLambdaParamConstraints(in: callee, paramNames: paramNames, into: &constraints)
            for a in args { collectLambdaParamConstraints(in: a.expression, paramNames: paramNames, into: &constraints) }
        case .member(let obj, _, _):
            collectLambdaParamConstraints(in: obj, paramNames: paramNames, into: &constraints)
        case .tupleIndex(let obj, _, _):
            collectLambdaParamConstraints(in: obj, paramNames: paramNames, into: &constraints)
        default:
            break
        }
    }

    /// 推断 lambda 体的返回类型（自底向上）；scopedParams 提供 lambda 形参类型以解析形参标识符。
    private func inferLambdaReturnType(
        of stmt: Statement,
        scopedParams: [String: TypeAnnotation]? = nil
    ) -> TypeAnnotation? {
        switch stmt {
        case .expressionStmt(let expr, _):
            return infer(expression: expr, scopedParams: scopedParams)
        case .returnStatement(let value, _):
            guard let v = value else { return nil }
            return infer(expression: v, scopedParams: scopedParams)
        case .varDecl(_, _, let init_, _, _):
            guard let i = init_ else { return nil }
            return infer(expression: i, scopedParams: scopedParams)
        case .varDestructure(_, _, let init_, _, _):
            // 解构初始值参与返回类型反推。
            guard let i = init_ else { return nil }
            return infer(expression: i, scopedParams: scopedParams)
        default:
            return nil
        }
    }
}
