import Testing

@testable import PiniSyntax

/// 打印器的版面约定：块内空行至多一行，块间按原文行数，缩进步长落到 2 / 4 / 8 三档。
struct FormatterLayoutTests: Sendable {

    /// 走 `fmt` 的同一条链路：只到语法、带注释表与位置旁路，不跑 pass。
    private func 格式化(_ 源码: String) -> String {
        let 扫描 = FrontEnd.syntaxOnly(source: 源码, fileName: "t.pini")
        guard case .parsed(let 模块) = 扫描.outcome else {
            Issue.record("样例应当解析通过")
            return ""
        }
        return Printer.print(module: 模块, comments: 扫描.comments, hints: 扫描.hints)
    }

    @Test func 块内空行压成一行() {
        let 源码 = """
            甲::func() -> ():
                let a = 1


                return

            """
        let 期望 = """
            甲::func() -> ():
                let a = 1

                return

            """
        #expect(格式化(源码) == 期望)
    }

    @Test func 块间空行按原文保留() {
        let 源码 = """
            甲::func() -> ():
                return



            乙::func() -> ():
                return

            """
        #expect(格式化(源码) == 源码)
    }

    @Test func 三格步长落二档() {
        let 源码 = """
            甲::func() -> ():
               let a = 1
               return

            """
        let 期望 = """
            甲::func() -> ():
              let a = 1
              return

            """
        #expect(格式化(源码) == 期望)
    }

    @Test func 六格步长落四档() {
        let 源码 = """
            甲::func() -> ():
                  let a = 1
                  return

            """
        let 期望 = """
            甲::func() -> ():
                let a = 1
                return

            """
        #expect(格式化(源码) == 期望)
    }

    @Test func 类型体保持顶格() {
        let 源码 = """
            (点)
                x: I32 = 0
                y: I32 = 0

            """
        let 期望 = """
            (点)
            x: I32 = 0
            y: I32 = 0

            """
        #expect(格式化(源码) == 期望)
    }

    @Test func 实现块体随文件步长() {
        let 源码 = """
            (点)
            x: I32 = 0

            ((点))
                取::self() -> (I32,):
                    return self.x

            """
        let 期望 = """
            (点)
            x: I32 = 0

            ((点))
            取::self() -> (I32,):
                return self.x

            """
        #expect(格式化(源码) == 期望)
    }

    @Test func 块首空行丢弃() {
        let 源码 = """
            甲::func() -> ():
            
                ; 首行注释
                return

            """
        let 期望 = """
            甲::func() -> ():
                ; 首行注释
                return

            """
        #expect(格式化(源码) == 期望)
    }

    @Test func 二次打印不变() {
        let 源码 = """
            (点)
            x: I32 = 0


            甲::func() -> ():
                let a = 1

                return

            """
        let 一次 = 格式化(源码)
        #expect(格式化(一次) == 一次)
    }

    @Test func 限定类型名原样打印() {
        let 源码 = """
            取点::func(p: 几何.点,) -> (几何.点,):
                return p

            """
        #expect(格式化(源码) == 源码)
    }

    /// 转换落在行尾是规范形；作二元左子时套括号，作右子树时右侧即行尾，不套。
    @Test func 转换按落位加括号() {
        let 源码 = """
            甲::func(a: I32, n: I32, wide: I64,) -> (Bool,):
                let up: I64 = a as I64
                return n as I64 == wide

            """
        let 期望 = """
            甲::func(a: I32, n: I32, wide: I64,) -> (Bool,):
                let up: I64 = a as I64
                return (n as I64) == wide

            """
        #expect(格式化(源码) == 期望)
        #expect(格式化(期望) == 期望)
    }

    /// 右子树位置的转换不套括号：它的右侧就是行尾，套了反而不是规范形。
    @Test func 转换作右子树不套括号() {
        let 源码 = """
            丙::func(x: I64, y: I64,) -> (Bool,):
                return y == x as I32

            """
        #expect(格式化(源码) == 源码)
    }

    /// 转换作一元操作数时套括号：不套会让 `-` 落进转换的操作数里，读成「先取负再转」。
    @Test func 转换作一元操作数加括号() {
        let 源码 = """
            甲::func(x: I64,) -> (I32,):
                return -(x as I32)

            """
        #expect(格式化(源码) == 源码)
    }

    /// 嵌套泛型并写 `>>` 收尾：字段、形参、返回与构造调用四个位都不插空格，补空格的旧写法归形。
    @Test func 嵌套泛型并写尖号() {
        let 源码 = """
            (外层)
            内: Array<Array<I32> > = []

            取::func(参: Array<Array<I32> >) -> (Array<Array<I32> >,):
                let 深 = 容器<Array<Array<I32> > >()
                return 参

            """
        let 期望 = """
            (外层)
            内: Array<Array<I32>> = []

            取::func(参: Array<Array<I32>>,) -> (Array<Array<I32>>,):
                let 深 = 容器<Array<Array<I32>>>()
                return 参

            """
        #expect(格式化(源码) == 期望)
        #expect(格式化(期望) == 期望)
    }

    /// 参数换行：超过五个参数逐项换行，尾逗号跟在项后，收尾括号回函数列再接返回子句。
    @Test func 六参函数签名逐项换行() {
        let 源码 = """
            六::func(a: I32, b: I32, c: I32, d: I32, e: I32, f: I32,) -> (I32,):
                return a

            """
        let 期望 = """
            六::func(
                a: I32,
                b: I32,
                c: I32,
                d: I32,
                e: I32,
                f: I32,
            ) -> (I32,):
                return a

            """
        #expect(格式化(源码) == 期望)
        #expect(格式化(期望) == 期望)
    }

    /// 五个参数及以内保持单行；换行后的续行落在步长列，收尾括号与函数同列。
    @Test func 五参函数签名保持单行() {
        let 源码 = """
            五::func(a: I32, b: I32, c: I32, d: I32, e: I32,) -> (I32,):
                return a

            """
        #expect(格式化(源码) == 源码)
    }

    /// 类型块方法的签名同样按参数个数换行，收尾括号回方法所在列。
    @Test func 方法签名六参逐项换行() {
        let 源码 = """
            ((盒))
            加::self(a: I32, b: I32, c: I32, d: I32, e: I32, f: I32,) -> (I32,):
                return a

            """
        let 期望 = """
            ((盒))
            加::self(
                a: I32,
                b: I32,
                c: I32,
                d: I32,
                e: I32,
                f: I32,
            ) -> (I32,):
                return a

            """
        #expect(格式化(源码) == 期望)
        #expect(格式化(期望) == 期望)
    }

    /// 导入块注释按源序留在块内：块头上方的留在块头前，首条目上方的留在条目上方。
    @Test func 导入块注释不被提到块头之前() {
        let 源码 = """
            # 块头说明
            [t::import]
            # 别名说明
            辅助 = "../lib"

            """
        #expect(格式化(源码) == 源码)
    }
}
