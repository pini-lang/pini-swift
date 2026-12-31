import Foundation
import PiniSyntax

/// 类型错误
public enum TypeError: Error, Equatable {
    case mismatch(expected: DiagnosticText, got: DiagnosticText, location: SourceLocation)
    case undefined(name: String, location: SourceLocation)
    case cannotInfer(location: SourceLocation)
    case invalidOperation(op: String, type: String, location: SourceLocation)
    case argumentCountMismatch(expected: Int, got: Int, location: SourceLocation)
    case genericArgumentCountMismatch(typeName: String, expected: Int, got: Int, location: SourceLocation)
    /// 类型声明实现某 trait 但未提供其抽象方法（body 为空的方法签名）。
    case traitRequirementNotSatisfied(typeName: String, traitName: String, methodName: String, location: SourceLocation)
    /// 类型提供的方法签名与 trait 抽象方法要求不匹配（参数个数/类型或返回类型不符）。
    case traitMethodSignatureMismatch(typeName: String, traitName: String, methodName: String, detail: DiagnosticText, location: SourceLocation)
    /// 类型声明实现 `Raw` 但结构校验未过（字段 / 成员不是 Raw 类型或不是合法指针目标）。
    case rawConformanceViolation(typeName: String, detail: DiagnosticText, location: SourceLocation)
    /// 常量枚举声明不合法：底层类型、用例标注、常量表达式或取值不合规。
    case invalidConstantEnum(typeName: String, detail: DiagnosticText, location: SourceLocation)
    /// 已知内建类型（String / Array）上调用未注册的成员方法（内建成员方法的静态校验）。
    /// 运行时本就会对未知成员抛 undefinedVariable，此处提前到静态检查捕获（如拼写错误 `s.uppr()`）。
    case unknownMember(typeName: DiagnosticText, memberName: String, location: SourceLocation)
    /// 对 `let` 声明的不可变变量重新赋值。
    /// 运行时 `Environment.assign` 本就会抛 `immutableVariable`，此处提前到静态检查捕获。
    case reassignmentToImmutable(variableName: String, location: SourceLocation)
    /// 跨文件可见性违规：引用了定义在其他文件中、按 4 级可见性不可见的符号。
    /// `definedIn` 为定义所在源文件，`level` 为该符号的可见性级别。
    case inaccessibleSymbol(name: String, definedIn: String, level: VisibilityLevel, location: SourceLocation)
    /// 字段级 type-private 违规：访问了以 `_` 前缀声明的字段，
    /// 但访问点不在该字段**声明类型自身的方法**内（同文件普通函数 / 跨类型方法 / 跨文件均不可访问）。
    /// `typeName` 为字段声明所在类型，`fieldName` 为被访问的 `_` 字段。
    case inaccessibleField(typeName: String, fieldName: String, location: SourceLocation)
    /// 任务隔离违规：引用类型（object）作为实参越过 `=>` 并发进程边界，两线程会共持同一
    /// `ObjectReference` 并发改写字段，属内存不安全（实测 SIGABRT），非仅计数不准。
    /// `typeName` 为递归找到的引用类型，`paramName` 为并发函数形参名，`functionName` 为被调并发进程。
    case sharedReferenceAcrossTasks(typeName: String, paramName: String, functionName: String, location: SourceLocation)
    /// 给定块的类型名出现在值位（`取(配置)` / `配置.方法()`）：类型名不是值，默认实例只能经
    /// `using` 形参取得；此诊断在静态层拒绝，避免落到 IRGen 报出误导性的「未声明变量 '配置'」。
    /// 同一通路本就不可行，故这不是新增约束，只是把报错提前并把做法写进文案。
    case givenBlockTypeInValuePosition(typeName: String, location: SourceLocation)
    /// export 块 `::c` 条目：引用的声明不合格，或两个条目转写后撞成同一个 C 名。
    /// `reason` 是一句自成句子的说明，诊断头由格式化层加。
    case exportCInvalid(reason: DiagnosticText, location: SourceLocation)
    /// 错误码申报不合格：`码()` 的载体、函数体或码值越界。不合格的申报一旦被忽略，
    /// 作者会以为码已固定，实际发出去的是自动码 —— 那正是这一层要拦的沉默。
    case errorCodeInvalid(reason: DiagnosticText, location: SourceLocation)
    /// C 边界类型不在闭合表里：未知名、对象、元组、集合，或指针目标不合格。
    /// 放行会产生「能过 check、换个通道就换行为」的声明，故一律在语义期挡住。
    case foreignTypeNotRepresentable(type: DiagnosticText, reason: DiagnosticText, location: SourceLocation)
    /// 语言层有这个宽度，IR 没有对应类型（I16 / U16 / U32 / F32）。
    case foreignTypeWidthNotInIR(type: String, location: SourceLocation)
    /// `String` 出现在外部函数的返回位：C 返回的指针归属不明，取回必须显式复制。
    case foreignStringInReturnPosition(location: SourceLocation)
    /// 回调实参不合格：不是裸标识符、解析不到顶层自由函数，或签名与形参声明不是逐位相同。
    /// 三种情况都指向同一件事——传出去的地址必须真的能被 C 按那个签名调用。
    case foreignCallbackNotFreeFunction(reason: DiagnosticText, location: SourceLocation)
    /// 回调签名里的 `Bool`：`i1` 与 C `_Bool` 的寄存器约定不同，回调方向没有转发层可替它转。
    case foreignCallbackBoolean(location: SourceLocation)
    /// `::varargs` 写在数据条目上：变参是调用点的性质，数据符号没有调用点。
    case foreignVarargsOnNonFunction(symbol: String, location: SourceLocation)
    /// 变参尾的实参不是 C 标量 / 指针：C 的默认实参提升覆盖不到它，传过去 C 侧读到的宽度是错的。
    case foreignVariadicArgument(position: Int, type: DiagnosticText, reason: DiagnosticText, location: SourceLocation)
    /// 宏常量用到时仍没有值：求值失败已随声明记下，只有读到它才转成诊断。
    /// `reason` 里带声明位置，读者不必自己回头找；未求值不影响其他代码。
    case foreignMacroUnavailable(name: String, reason: DiagnosticText, location: SourceLocation)
    /// `::macro` 的类型不是标量：与头文件无关，声明处当场报，不降级为未求值。
    case foreignMacroTypeNotScalar(name: String, type: String, location: SourceLocation)
    /// `StringHandle` 出现在 C 面之外：它不是 Pini 的通用类型，只在 `[..::foreign]` 的符号与
    /// 被 `::c` 引用的函数签名里成立。普通变量 / 字段 / 方法收下它，就等于开出第四条字符串路径。
    case stringHandleOutsideCFace(type: String, location: SourceLocation)
    /// 调用点缺标签：形参没写 `_`，实参却按位置给。`callee` 与 `param` 进诊断文案；
    /// `paramIndex` 与声明位置随诊断携带，供调用方定位形参；消息模板不展开这两项。
    case missingArgumentLabel(
        callee: DiagnosticText, param: String, paramIndex: Int,
        declFile: String, declLine: Int, location: SourceLocation)
    /// 调用点写了标签，但该形参已声明为 `_名`：退出标签面的参数只能按位置传。
    case unexpectedArgumentLabel(callee: DiagnosticText, param: String, location: SourceLocation)
    /// 同一个形参收到两个标签实参：标签按名对位，重复即为调用点写错。
    case duplicateArgumentLabel(callee: DiagnosticText, param: String, location: SourceLocation)
    /// 析构声明不合格：形状不是零形参零返回、挂在非对象类型上，或同一类型声明了两次。
    /// 放行的后果是释放胶水按错的原型调用它，比拒绝更难看懂。
    case lifecycleShapeInvalid(reason: DiagnosticText, location: SourceLocation)
    /// 值返回体的出口不完整：有路径既没 `return`，末句也不是交出值的表达式语句。
    /// 放行的后果是编译侧读到未定义值、解释侧读到 null，两条通道给出两个答案。
    case missingReturn(function: DiagnosticText, location: SourceLocation)
    /// `weak` 的操作数不是对象：结构、枚举、标量与函数值都没有弱引用旁表。
    case weakOperandNotObject(type: String, location: SourceLocation)
    /// `UnownedRef` 的操作数不是对象：无主引用指向 ARC 对象，结构 / 枚举 / 标量没有可借的箱。
    case unownedOperandNotObject(type: String, location: SourceLocation)
    /// 目标落在实现块形的收受面之外：`(( ))` 只收结构、`{{ }}` 只收对象、`<< >>` 只收特征。
    /// 放行的后果是方法落到目标名下却与块形宣称的类别无关，读者无从判断该用哪种写法。
    case implFormRejectsTarget(block: String, location: SourceLocation)
    /// 抽象签名出现在非特征目标的实现块里：只有特征能用「只写签名」推迟到实现方补体。
    /// 放行的后果是方法表里留一条没有体的条目，调用点在运行期才撞空。
    case abstractMemberOutsideTrait(targetType: String, methodName: String, location: SourceLocation)
    /// try-else 落在三处白名单之外：实参、条件、集合元素等都归此类（§8.4）。
    /// 放行的后果是降载层把它报成能力缺口，`check` 与 `emit` 各给一种说法。
    case tryPositionInvalid(location: SourceLocation)
    /// 对只读形参名重新赋值：形参默认不可重绑。
    case readonlyParameterReassignment(parameterName: String, location: SourceLocation)
    /// 经只读值类型形参写字段、下标或嵌套写：值类型形参只读，不提供 var 形参。
    case readonlyParameterWrite(parameterName: String, location: SourceLocation)
    /// 在只读值类型接收者上调用写自身的方法：接收者须可写或改用返回值。
    case readonlyReceiverMethodCall(typeName: String, methodName: String, variableName: String, location: SourceLocation)
    /// 通道元素类型含引用类型（object，含嵌套于字段 / 容器 / 元组 / 泛型实参）：
    /// inert 通道句柄不得成为跨任务共享可变引用的旁路，与 E4-013 同规拒收。
    case chanElementNotShareable(type: String, element: String, location: SourceLocation)
    /// `await` / `wait` 与所在函数体不匹配：码沿用规范 §8.2 的 E6-009，检查期即拒。
    case joinContextMismatch(location: SourceLocation)
    /// 类型值出现在运行期位：`Type` 值只在编译期位成立，运行期没有表示。
    case typeValueInRuntimePosition(location: SourceLocation)
    /// `T: Type` 形参的实参不是类型值（类型名或作用域内类型值）。
    case typeValueArgumentNotTypeValue(param: String, location: SourceLocation)
    /// `@members` 不在 `unroll` 表位。
    case atMembersOutsideUnrollTable(location: SourceLocation)
    /// `@members` 的实参不是类型值。
    case atMembersArgumentNotTypeValue(location: SourceLocation)
    /// 类型没有成员表（标量、集合、非结构 / 对象 / 枚举，或零成员、过滤后为空）。
    case typeHasNoMemberTable(typeName: String, location: SourceLocation)
    /// `@field` 的字段名不是编译期已知字符串。
    case atFieldNameNotCompileTime(location: SourceLocation)
    /// 类型没有该字段。
    case typeHasNoField(typeName: String, fieldName: String, location: SourceLocation)
    /// `@field` 的接收者不是结构或对象。
    case atFieldReceiverNotStructOrObject(typeName: String, location: SourceLocation)
    /// 未知的 `@` 内建名。
    case unknownAtBuiltin(name: String, location: SourceLocation)
    /// `@` 内建实参个数不符。
    case atBuiltinArgumentCountMismatch(name: String, expected: Int, got: Int, location: SourceLocation)
    /// `unroll` 展开迁入语义层后的 E3 诊断：码与文案沿用既有 E3-014..018。
    case unrollTableNotLiteral(location: SourceLocation)
    case unrollRowMismatch(row: Int, expected: Int, actual: Int, location: SourceLocation)
    case unrollBodyNameConflict(name: String, reason: DiagnosticText, location: SourceLocation)
    case unrollEmptyTable(location: SourceLocation)
    case unrollTooManyRows(count: Int, limit: Int, location: SourceLocation)
}
