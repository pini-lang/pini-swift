import Foundation

/// 一次 join 站点由哪个关键字引入，是语法对两种形态所作的唯一区分。
/// `await` 出现在异步函数体内、可让出当前任务；`wait` 在任意上下文占用当前线程直至 `Future` 决。
/// 关键字必须在 AST 上留住：丢掉它，运行时就没有任何东西能分辨这两种形态。
public enum JoinForm: String, Sendable, Equatable {
    /// `await` —— 异步函数体内，允许挂起等待。
    case awaits = "await"
    /// `wait` —— 任意上下文，阻塞直至决。
    case waits = "wait"

    /// 关键字字面量（诊断与打印用）。
    public var keyword: String { rawValue }
}

/// 函数调用参数（支持命名参数）
public struct CallArgument: Equatable, Sendable {
    public let label: String?
    public let expression: Expression
    /// 实参起点（括号参数指向 `(`）。缺标签诊断与批量改码按它落点；
    /// 表达式自身的 `location` 可能是运算符或内层记号的，不能当实参起点用。
    public let location: SourceLocation?

    public init(label: String? = nil, expression: Expression, location: SourceLocation? = nil) {
        self.label = label
        self.expression = expression
        self.location = location
    }
}

/// 字典字面量条目（用于规避元组类型不支持 Equatable 的限制）。
/// `valueType` 承载 `{键: 类型 = 值,}` 的显式约束；它只供类型检查读取，降载与运行期忽略。
public struct DictEntry: Equatable, Sendable {
    public let key: Expression
    public let value: Expression
    public let valueType: TypeAnnotation?

    public init(key: Expression, value: Expression, valueType: TypeAnnotation? = nil) {
        self.key = key
        self.value = value
        self.valueType = valueType
    }
}

/// 字符串插值段（literal 为普通文本，expression 为待求值子表达式）
public enum InterpolationSegment: Equatable, Sendable {
    case literal(String)
    case expression(Expression)
}

/// 表达式 AST 节点
public indirect enum Expression: Equatable, Sendable {
    case identifier(name: String, location: SourceLocation)
    case integerLiteral(value: Int, location: SourceLocation)
    case floatLiteral(value: Double, location: SourceLocation)
    case stringLiteral(value: String, location: SourceLocation)
    case stringInterpolation(segments: [InterpolationSegment], location: SourceLocation)
    case boolLiteral(value: Bool, location: SourceLocation)
    case binary(left: Expression, op: BinaryOperator, right: Expression, location: SourceLocation)
    case unary(op: UnaryOperator, operand: Expression, location: SourceLocation)
    case call(callee: Expression, arguments: [CallArgument], location: SourceLocation)
    case member(object: Expression, name: String, location: SourceLocation)
    /// 元组位置访问 `.0` / `.1`：`object.index` 取元组第 index 个元素。
    /// 与 `member` 的区分：`.名称` 走 member（字段 / 方法 / 命名元组标签），`.数字` 走 tupleIndex。
    case tupleIndex(object: Expression, index: Int, location: SourceLocation)
    /// 元组字面量。labels[i] 对应 elements[i] 的可选标签（nil = 位置元素）；
    /// 命名元组 `(a: 1, b: 2,)` 的 labels = ["a", "b"]。
    case tuple(labels: [String?], elements: [Expression], location: SourceLocation)
    case arrayLiteral(elements: [Expression], location: SourceLocation)
    case dictionaryLiteral(entries: [DictEntry], location: SourceLocation)
    case setLiteral(elements: [Expression], location: SourceLocation)
    /// 括号分组 `paren` 已在语法边界（Parser.parseTupleOrParen）消解，不再作为核心节点：
    /// 语义为零的纯语法构造，不进入类型检查 / 解释 / 代码生成。
    case `subscript`(expr: Expression, index: Expression, location: SourceLocation)
    /// 匿名函数（统一为 `func` 关键字 + 块体，与具名函数 FuncDecl 同构）。
    /// `decl.name` 为占位（无名字），`decl.params` / `decl.returnTypes` / `decl.isAsync` / `decl.body` 完整复用。
    case funcLiteral(decl: FuncDecl, location: SourceLocation)
    case selfKeyword(location: SourceLocation)
    case selfTypeKeyword(location: SourceLocation)
    case genericConstruct(typeName: String, typeArgs: [TypeAnnotation], arguments: [CallArgument], location: SourceLocation)
    /// `@` 内建表达式：`@members(实参)` / `@field(实参)`。名字是否已知、位置与实参是否合法都归
    /// 语义层判定，解析层原样承载（未知 `@` 名也进这里，由语义统一报）。
    case atBuiltin(name: String, arguments: [CallArgument], location: SourceLocation)
    /// `join` 运算符：由 `await`/`wait` 关键字前缀产生；`<=` 前缀写法不被接受。
    /// 阻塞当前线程直至操作数 Future 完成，求值为 `Result<T, ErrorValue>`（错误即数据，不抛出）。
    /// `form` 记录**是哪个关键字写的** —— 它决定该站点可否让出（见 `JoinForm`）。
    case join(Expression, SourceLocation, JoinForm)
    /// try-else：错误传播的唯一原语，语句位与表达式位双形态（语句位由 Parser 包装为 expressionStmt）。
    /// operand 静态要求 `Result<T, E>`：`ok(v)` 得值 v；`err(e)` 绑定 errorVar 后执行 handler
    /// （限控制流：return/break/continue/pass，pass 仅语句位吞错）。`^e` 是定义性脱糖，Parser 层展开。
    case tryExpression(operand: Expression, errorVar: String, handler: Block, location: SourceLocation)
    /// 不安全消耗点前缀 `unsafe`。
    /// 标记紧随其后的单次函数调用或指针操作；复合表达式须括号 `unsafe (加载(p) + 1)`。
    case unsafe(operand: Expression, location: SourceLocation)
    /// 不安全取地址前缀 `&`。
    /// 仅在 unsafe 上下文可用（`::unsafe` 函数体或 `unsafe (...)` 消耗点内）。
    case addressOf(operand: Expression, location: SourceLocation)
    /// 弱引用前缀 `weak 对象`：求值为 `WeakRef<T>`，不增加对象的强计数。
    /// 操作数必须是对象类型；读取 `.value` 得 `Optional<T>`，对象销毁后为 `nil`。
    case weakRef(operand: Expression, location: SourceLocation)
    /// 点号用例构造：前导点 `.caseName` 是成员意图标记，与 Swift `UnresolvedMemberExpr` 同构。
    /// 解析期只携带名字，决议在类型检查按期望类型完成（命中则该枚举；唯一父枚举则回退；歧义或缺期望则报错）。
    /// `.caseName(args)` 解为 `.call(.dotCaseRef, args)`，无实参解为裸 `dotCaseRef`（零关联值即直接构造）。
    case dotCaseRef(name: String, location: SourceLocation)
    /// `as` 显式转换：`操作数 as 目标类型`。`as` 是上下文关键字，只在操作数完整之后按转换解释。
    /// 可转类型对与结果语义见参考件类型系统的显式转换一节；连写左结合。
    case cast(operand: Expression, target: TypeAnnotation, location: SourceLocation)
}

extension Expression {
    /// 起始位置：调用点缺标签等按实参定位的诊断取它。
    public var location: SourceLocation {
        switch self {
        case .identifier(_, let loc), .integerLiteral(_, let loc), .floatLiteral(_, let loc),
            .stringLiteral(_, let loc), .stringInterpolation(_, let loc), .boolLiteral(_, let loc),
            .binary(_, _, _, let loc), .unary(_, _, let loc), .call(_, _, let loc),
            .member(_, _, let loc), .tupleIndex(_, _, let loc), .tuple(_, _, let loc),
            .arrayLiteral(_, let loc), .dictionaryLiteral(_, let loc), .setLiteral(_, let loc),
            .subscript(_, _, let loc), .funcLiteral(_, let loc), .selfKeyword(let loc),
            .selfTypeKeyword(let loc), .genericConstruct(_, _, _, let loc), .join(_, let loc, _),
            .tryExpression(_, _, _, let loc), .unsafe(_, let loc), .addressOf(_, let loc),
            .weakRef(_, let loc), .dotCaseRef(_, let loc), .cast(_, _, let loc),
            .atBuiltin(_, _, let loc):
            return loc
        }
    }
}
