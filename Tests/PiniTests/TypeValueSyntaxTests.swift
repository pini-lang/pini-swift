import Testing

@testable import PiniSyntax

/// `@` 内建的语法层契约：解析承载 `@名字(位置实参)`、保真打印、未知名与位置留给语义层。
struct TypeValueSyntaxTests: Sendable {

    private func 扫描(_ 源码: String) -> FrontEnd.Scan {
        FrontEnd.syntaxOnly(source: 源码, fileName: "typevalue.pini")
    }

    private func 打印(_ 源码: String) -> String? {
        let 结果 = 扫描(源码)
        guard case .parsed(let 模块) = 结果.outcome else { return nil }
        return Printer.print(module: 模块, comments: 结果.comments, hints: 结果.hints)
    }

    @Test func 解析并保真打印成员表与按名取字段() {
        let 源码 = """
            字段相等::func(T: Type, a: T, b: T,) -> (Bool,):
                unroll (名,) in @members(T):
                    if @field(a, 名) != @field(b, 名):
                        return false
                return true

            """
        guard let 产物 = 打印(源码) else {
            Issue.record("含 @ 内建的源码应当解析通过")
            return
        }
        #expect(产物.contains("@members(T)"))
        #expect(产物.contains("@field(a, 名)"))
        #expect(产物.contains("@field(b, 名)"))
        #expect(产物 == 源码)
    }

    @Test func 未知内建名与位置由语义层判() {
        let 源码 = """
            main::func() -> ():
                let 值 = @未知(1, 2)
                return

            """
        guard case .parsed(let 模块) = 扫描(源码).outcome else {
            Issue.record("未知 @ 名不应在解析期报错")
            return
        }
        guard case .funcDecl(let 函数) = 模块.declarations.first,
            case .varDecl(_, _, let 初值, _, _) = 函数.body?.statements.first,
            case .atBuiltin(let 名字, let 实参, _) = 初值
        else {
            Issue.record("顶层应为函数声明，体内应为带 @ 内建的变量声明")
            return
        }
        #expect(名字 == "未知")
        #expect(实参.count == 2)
        #expect(实参.allSatisfy { $0.label == nil })
    }

    @Test func 缺名或缺括号在解析期拒绝() {
        let 缺括号 = """
            main::func() -> ():
                let 值 = @members T
                return

            """
        if case .parsed = 扫描(缺括号).outcome {
            Issue.record("`@members` 后缺括号应当解析失败")
        }
        let 缺名 = """
            main::func() -> ():
                let 值 = @(T)
                return

            """
        if case .parsed = 扫描(缺名).outcome {
            Issue.record("`@` 后缺名字应当解析失败")
        }
    }
}
