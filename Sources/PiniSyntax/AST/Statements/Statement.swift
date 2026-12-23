import Foundation

/// 语句 AST 节点
public indirect enum Statement: Equatable, Sendable {
    case varDecl(name: String, typeAnnotation: TypeAnnotation?, initializer: Expression?, isMutable: Bool, location: SourceLocation)
    /// 元组解构 `var (t, e) = rhs`：左值模式元组逐分量绑定右值元组；
    /// `_` 为占位（不定义变量）。names 与右值元组分量一一对应。
    case varDestructure(names: [String], typeAnnotation: TypeAnnotation?, initializer: Expression?, isMutable: Bool, location: SourceLocation)
    case assign(target: AssignTarget, value: Expression, location: SourceLocation)
    case returnStatement(value: Expression?, location: SourceLocation)
    case breakStatement(label: String?, location: SourceLocation)
    case continueStatement(label: String?, location: SourceLocation)
    case ifStatement(condition: Expression, thenBlock: Block, elifs: [ElifBranch], elseBlock: Block?, label: String?, location: SourceLocation)
    case whileStatement(condition: Expression, body: Block, step: Block?, label: String?, location: SourceLocation)
    case forStatement(pattern: [String], iterable: Expression, body: Block, step: Block?, label: String?, location: SourceLocation)
    /// 展开 `unroll (名, …) in <表>:`：表只认写在场上的字面量集合，模式名按行替换。
    /// 展开器在类型检查前把本节点换成若干轮语句，故下游看不到它；`table` 刻意留成表达式，
    /// 「不是字面量集合」才能报到作者写的那一处。
    case unrollStatement(pattern: [String], table: Expression, body: Block, location: SourceLocation)
    /// match 子块结构：case 缩进进 match 子块，通配写作 `case _:`，没有独立的 default 或通配子块。
    case matchStatement(value: Expression, cases: [MatchCase], location: SourceLocation)
    case scopedBlock(label: String?, body: Block, location: SourceLocation)
    /// 错误传播由 `Expression.tryExpression` 单点承载，语句位只是 expressionStmt 包装，没有独立的 try/except 语句。
    /// detach 语句 `detach <expr>` 把子任务从父 scope 剪枝、不再由父任务收回（fire-and-forget 的唯一合法出口），
    /// expr 求值为 Future。
    case detachStatement(expression: Expression, location: SourceLocation)
    case expressionStmt(expr: Expression, location: SourceLocation)
    case deferStatement(statement: Statement, location: SourceLocation)
    case passStatement(location: SourceLocation)
    /// capture 声明：匿名函数体内部、每行恰一个外部标识符，显式声明闭包捕获。
    /// 仅在匿名函数体顶层语句位合法（解析器强制）；须先于所列名字在体内的首次使用（语义层强制）。
    case captureStatement(name: String, location: SourceLocation)
}

extension Statement {
    /// 语句根位置上被允许的可让出 `await` 的位置（`nil` = 没有）。四类：裸表达式语句、
    /// `var` 初值、`match` 判别式、`try-else` 的 operand；`try` 透明，剥掉包装再判。
    public var allowedAwaitJoinLocation: SourceLocation? {
        var root: Expression?
        switch self {
        case .expressionStmt(let expr, _):
            root = expr
        case .varDecl(_, _, let initializer, _, _):
            root = initializer
        case .matchStatement(let value, _, _):
            root = value
        default:
            root = nil
        }
        while case .tryExpression(let operand, _, _, _)? = root {
            root = operand
        }
        if case .join(_, let location, .awaits)? = root { return location }
        return nil
    }
}
