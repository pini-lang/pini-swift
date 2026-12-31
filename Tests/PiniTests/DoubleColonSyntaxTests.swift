import Foundation
import PiniSemantics
import PiniSyntax
import Testing

/// 声明与标签分隔符 `::`：词法最长匹配、各类语法位、旧写法过渡警告与标签错误面。
struct DoubleColonSyntaxTests: Sendable {

    private func scan(_ source: String) -> FrontEnd.Scan {
        FrontEnd.syntaxOnly(source: source, fileName: "inline.pini")
    }

    private func parsed(_ source: String) -> Bool {
        if case .parsed(_) = scan(source).outcome { return true }
        return false
    }

    private func errors(_ source: String) -> [ParserError] {
        if case .parseFailed(_, let list) = scan(source).outcome { return list }
        return []
    }

    private func tokens(_ source: String) throws -> [Token] {
        try Lexer(source: source, fileName: "inline.pini").tokenize()
    }

    @Test func 词法最长匹配双冒号() throws {
        let list = try tokens("a::b : : c ::: d")
        let kinds = list.map(\.typeName).filter {
            $0 == "doubleColon" || $0 == "colon" || $0 == "identifier"
        }
        #expect(
            kinds == [
                "identifier", "doubleColon", "identifier", "colon", "colon", "identifier",
                "doubleColon", "colon", "identifier",
            ])
        #expect(list.contains { $0.lexeme == "::" })
    }

    @Test func 词法运算符边界保持原样() throws {
        let list = try tokens("a | b |= c || d")
        #expect(list.contains { $0.typeName == "pipe" })
        #expect(list.contains { $0.typeName == "orAssign" })
        #expect(list.contains { $0.typeName == "logicalOr" })
        #expect(!list.contains { $0.typeName == "doubleColon" })
    }

    @Test func 顶层函数与修饰符接受双冒号() {
        let source = """
            main::func() -> ():
                return
            写入::unsafe(目标: *I8,) -> ():
                return
            核对::test() -> ():
                return
            距离::func(a: I32,) -> (I32,):
                return a
            """
        let 扫描 = scan(source)
        guard case .parsed(let module) = 扫描.outcome else {
            Issue.record("新写法应可解析")
            return
        }
        #expect(module.declarations.count == 4)
        #expect(扫描.parserWarnings.isEmpty)
    }

    @Test func 类型块实现块成员与特征接受双冒号() {
        let source = """
            [点::struct]
            x: I32 = 0

            [颜色::enum]
            红::case: U8 = 1
            绿: U8 = 2

            [可比较::trait]
            比较::self(其他: own,) -> (I32,)

            [libc::foreign]
            printf::varargs: (String,) -> (I32,)
            EOF::macro: I32

            [[点::impl]]
            比较::self(其他: 点,) -> (I32,):
                return 0

            [[可比较::trait]]
            比较::self(其他: own,) -> (I32,):
                return 1
            """
        let 扫描 = scan(source)
        guard case .parsed(_) = 扫描.outcome else {
            Issue.record("类型块与实现块新写法应可解析，错误：\(扫描.outcome)")
            return
        }
        #expect(扫描.parserWarnings.isEmpty)
    }

    @Test func 导出块条目目标接受双冒号() {
        let source = """
            [calc::export]
            对外名::c = 加法
            公开名::pini = 原符号
            加法::func(a: I32, b: I32,) -> (I32,):
                return a + b
            原符号::func() -> (I32,):
                return 1
            """
        let 扫描 = FrontEnd.syntaxOnly(source: source, fileName: "calc.pini")
        guard case .parsed(_) = 扫描.outcome else {
            Issue.record("导出目标新写法应可解析")
            return
        }
        #expect(扫描.parserWarnings.isEmpty)
    }

    @Test func 控制流标签接受双冒号() {
        let source = """
            main::func() -> ():
                outer::while 条件:
                    inner::for (项,) in 列表:
                        if 项 == 0:
                            break outer
                        else:
                            continue inner
                guard::if 条件:
                    break guard
                return
            """
        let 扫描 = scan(source)
        guard case .parsed(_) = 扫描.outcome else {
            Issue.record("标签新写法应可解析")
            return
        }
        #expect(扫描.parserWarnings.isEmpty)
    }

    @Test func 标签双冒号后非控制流关键字报错() {
        let list = errors("main::func() -> ():\n    a::let = 1\n    return\n")
        #expect(!list.isEmpty)
    }

    @Test func 旧写法可编译但逐处产出警告() {
        let source = """
            main|func() -> ():
                outer|while 假:
                    break outer
                return
            """
        let 扫描 = scan(source)
        guard case .parsed(_) = 扫描.outcome else {
            Issue.record("警告期旧写法应仍可解析")
            return
        }
        #expect(扫描.parserWarnings.count == 2)
        let first = 扫描.parserWarnings[0]
        #expect(first.old == "main|func")
        #expect(first.new == "main::func")
        #expect(first.location.line == 1)
        let second = 扫描.parserWarnings[1]
        #expect(second.old == "outer|while")
        #expect(second.new == "outer::while")
    }

    @Test func 旧写法警告覆盖类型块与实现块头() {
        let source = """
            [点|struct]
            x: I32 = 0

            [[点|impl]]
            操作|self() -> ():
                return
            """
        let 扫描 = scan(source)
        guard case .parsed(_) = 扫描.outcome else {
            Issue.record("旧类型块与实现块应仍可解析")
            return
        }
        let olds = 扫描.parserWarnings.map(\.old)
        #expect(olds.contains("点|struct"))
        #expect(olds.contains(">|impl") || olds.contains("点|impl"))
        #expect(扫描.parserWarnings.contains { $0.new.contains("::") })
    }

    @Test func 函数体行尾冒号规则不变() {
        let list = errors("main::func() -> ()\n    return\n")
        #expect(!list.isEmpty)
    }

    @Test func 闭包行尾冒号规则不变() {
        let 好 = """
            main::func() -> ():
                let 加倍 = func (n: I32,) -> (I32,):
                    return n * 2
                return
            """
        #expect(parsed(好))
        let 坏 = """
            main::func() -> ():
                let 加倍 = func (n: I32,) -> (I32,)
                    return n * 2
                return
            """
        #expect(!errors(坏).isEmpty)
    }

    @Test func 泛型约束处双冒号报错() {
        let list = errors("映射::func<T::约束>(x: T,) -> (T,):\n    return x\n")
        #expect(list.contains { $0.diagnosticCode == "E2-008" })
    }
}
