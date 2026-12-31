import Testing

@testable import PiniSyntax

/// 枚举措辞的拼写在打印器里原样往返：拼写是语法事实，语义层只认叶名。
struct MatchCaseSpellingTests: Sendable {

    /// 走 `fmt` 的同一条链路：只到语法、带注释表与位置旁路，不跑 pass。
    private func 格式化(_ 源码: String) -> String {
        格式化(源码, 文件名: "t.pini")
    }

    private func 格式化(_ 源码: String, 文件名: String) -> String {
        let 扫描 = FrontEnd.syntaxOnly(source: 源码, fileName: 文件名)
        guard case .parsed(let 模块) = 扫描.outcome else {
            Issue.record("样例应当解析通过")
            return ""
        }
        return Printer.print(module: 模块, comments: 扫描.comments, hints: 扫描.hints)
    }

    @Test func 限定名与点号各自保真() {
        let 源码 = """
            [形状]
            圆(F64,)

            甲::func(s: 形状,) -> (F64,):
                match s:
                    case 形状.圆(r,):
                        return r
                    case .圆(r,):
                        return r

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("case 形状.圆(r,):"))
        #expect(一次.contains("case .圆(r,):"))
        #expect(格式化(一次) == 一次)
    }

    @Test func 裸名模式被拒() {
        let 源码 = """
            [形状]
            圆(F64,)

            甲::func(s: 形状,) -> (F64,):
                match s:
                    case 圆(r,):
                        return r

            """
        let 扫描 = FrontEnd.syntaxOnly(source: 源码, fileName: "t.pini")
        guard case .parseFailed(_, let 诊断) = 扫描.outcome else {
            Issue.record("裸名应当解析失败")
            return
        }
        // 块内解析错会连带后续分支一起报，判据只看首条：它必须指出裸名这个成因。
        guard case .invalidStatement(let 理由, _) = 诊断.first else {
            Issue.record("首条诊断应为无效语句，实际 \(String(describing: 诊断.first))")
            return
        }
        #expect(理由 == DiagnosticText("E2-007_r01", ["a0": "圆"]))
    }

    @Test func 显式case与省略写法等价() {
        let 源码 = """
            [形状]
            圆(F64,)
            方::case(F64,)
            点::case

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("圆(F64,)"))
        #expect(一次.contains("方(F64,)"))
        #expect(一次.contains("点"))
        #expect(!一次.contains("::case"))
        #expect(格式化(一次) == 一次)
    }

    @Test func 具名载荷被拒() {
        let 源码 = """
            [形状]
            圆(半径: F64,)

            """
        let 扫描 = FrontEnd.syntaxOnly(source: 源码, fileName: "t.pini")
        guard case .parseFailed(_, let 诊断) = 扫描.outcome else {
            Issue.record("具名载荷应当解析失败")
            return
        }
        guard case .invalidStatement(let 理由, _) = 诊断.first else {
            Issue.record("首条诊断应为无效语句，实际 \(String(describing: 诊断.first))")
            return
        }
        #expect(理由 == DiagnosticText("E2-007_r16", ["a0": "半径"]))
    }

    @Test func given是关键字() {
        let 源码 = """
            甲::func() -> ():
                let given = 1
                return

            """
        let 扫描 = FrontEnd.syntaxOnly(source: 源码, fileName: "t.pini")
        guard case .parseFailed = 扫描.outcome else {
            Issue.record("given 不应可作变量名")
            return
        }
    }

    @Test func 空返回省略与显式写法都保真() {
        let 源码 = """
            (盒)
            值: I32 = 0

            ((盒))
            置::self(v: I32,):
                self.值 = v
                return
            取::self() -> ():
                return

            <动作>
            做::self()

            空::func():
                return
            带::func() -> ():
                return

            主::func():
                let f = func (): return
                let g = func () -> (): return
                return

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("置::self(v: I32,):"))
        #expect(一次.contains("取::self() -> ():"))
        #expect(一次.contains("做::self()"))
        #expect(一次.contains("空::func():"))
        #expect(一次.contains("带::func() -> ():"))
        #expect(一次.contains("func (): return"))
        #expect(一次.contains("func () -> (): return"))
        #expect(格式化(一次) == 一次)
    }

    @Test func 类型标注不省略返回子句() {
        let 源码 = """
            (盒)
            元组: (I32,)
            回调: (I32,) -> ()

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("元组: (I32,)"))
        #expect(一次.contains("回调: (I32,) -> ()"))
    }


    @Test func 关键字作名字须反引号转义() {
        let 源码 = """
            [`given`::foreign]
            读: () -> (I32,)

            甲::func() -> (I32,):
                let `if` = 1
                let `given` = `if`
                return `given`

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("[`given`::foreign]"))
        #expect(一次.contains("let `if` = 1"))
        #expect(一次.contains("let `given` = `if`"))
        #expect(格式化(一次) == 一次)

        let 导入 = 格式化("[`given`::import]\nx = \"../x\"\n", 文件名: "given.pini")
        #expect(导入.contains("[`given`::import]"))
        #expect(格式化(导入, 文件名: "given.pini") == 导入)

        for 裸 in [
            ("[foreign::import]\nx = \"../x\"\n", "foreign.pini"),
            ("(foreign)\nx: I32\n", "t.pini"),
            ("甲::func(foreign: I32,) -> ():\n    return\n", "t.pini"),
            ("甲::func() -> ():\n    x.foreign = 1\n    return\n", "t.pini"),
        ] {
            let 扫描 = FrontEnd.syntaxOnly(source: 裸.0, fileName: 裸.1)
            guard case .parseFailed = 扫描.outcome else {
                Issue.record("关键字作名字漏写反引号应被拒绝：\(裸.0)")
                continue
            }
        }
    }

    @Test func 特征接收者self保持裸写() {
        let 源码 = """
            <可描述>
            描述(self,) -> (String,):
                return "默认描述"

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("描述(self,) -> (String,):"))
        #expect(格式化(一次) == 一次)
    }

    @Test func 类型块通用形与糖形保真() {
        let 源码 = """
            [点::struct]
            x: I32 = 0

            (点糖)
            y: I32 = 0

            [计数::object]
            数: I32 = 0

            {对象糖}
            值: I32 = 0

            [颜色::enum]
            红

            [状态]
            开

            [可比较::trait]
            比较::self(其他: own,) -> (I32,)

            <可描述>
            描述::self() -> (String,)

            """
        let 一次 = 格式化(源码)
        #expect(一次 == 源码)
        #expect(格式化(一次) == 一次)
    }

    @Test func 实现块通用形与遵循保真() {
        let 源码 = """
            (盒<T>)
            值: T = 0

            [[盒<T>::impl]]
            取::self() -> (T,):
                return self.值

            [[盒<T>::impl 可比较+可描述, T: 可比较]]
            取::self() -> (T,):
                return self.值

            [[盒<T>::struct]]
            取::self() -> (T,):
                return self.值

            [[盒<T>::object]]
            取::self() -> (T,):
                return self.值

            [[常::trait]]
            比较::self(其他: own,) -> (I32,)

            """
        let 一次 = 格式化(源码)
        #expect(一次 == 源码)
        #expect(格式化(一次) == 一次)
    }

    @Test func 实现块头约束须是本块泛型形参() {
        for 源码 in [
            "[[点::impl 可比较, T: 可比较]]\n取::self() -> (I32,):\n    return 0\n",
            "[[盒<T>::impl A, U: B]]\n取::self() -> (T,):\n    return 0\n",
            "((盒<T>::impl))\n取::self() -> (T,):\n    return 0\n",
        ] {
            let 扫描 = FrontEnd.syntaxOnly(source: 源码, fileName: "t.pini")
            guard case .parseFailed = 扫描.outcome else {
                Issue.record("非法实现块头应被拒绝：\(源码)")
                continue
            }
        }
    }

    @Test func 关键字nil形态保真() {
        let 源码 = """
            甲::func(x: Optional<I32>,) -> (I32,):
                match x:
                    case nil:
                        return 0
                    case .some(v,):
                        return v

            """
        let 一次 = 格式化(源码)
        #expect(一次.contains("case nil:"))
        #expect(!一次.contains("case none:"))
        #expect(格式化(一次) == 一次)
    }
}
