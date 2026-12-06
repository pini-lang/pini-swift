import Testing
import PiniHost
import PiniSyntax

/// 名义面首段：可选的构造与宽容读、`match` 的标签分派与载荷绑定。
/// 枚举构造尚未接，故这里只压可选与裸值两支。
struct NominalRuntimeTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/nom.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test func 宽容读命中越界与负下标() throws {
        let source = """
            main|func() -> ():
                var w = [1, 2, 3]
                match w.get(1):
                    case .some(v,):
                        print(v)
                    case .none:
                        print(0)
                match w.get(5):
                    case .some(v,):
                        print(v)
                    case .none:
                        print(-1)
                match w.get(-1):
                    case .some(v,):
                        print(v)
                    case .none:
                        print(-2)
                return
            """
        #expect(try 跑(source) == ["2", "-1", "3"])
    }

    @Test func 字符串宽容读按字素() throws {
        let source = """
            main|func() -> ():
                let s = "hello"
                match s.get(1):
                    case .some(c,):
                        print(c)
                    case .none:
                        print("none")
                match s.get(9):
                    case .some(c,):
                        print(c)
                    case .none:
                        print("none")
                return
            """
        #expect(try 跑(source) == ["e", "none"])
    }

    @Test func 枚举构造匹配与打印() throws {
        let source = """
            [形状]
            圆(F64,)
            方(F64,)

            main|func() -> ():
                let a: 形状 = .圆(2.0)
                print(a)
                match a:
                    case .圆(r,):
                        print(r)
                    case _:
                        print(0.0)
                return
            """
        #expect(try 跑(source) == ["圆(2.0)", "2.0"])
    }

    @Test func 可选值打印带用例名() throws {
        let source = """
            main|func() -> ():
                let x: Optional<I32> = .some(7)
                print(x)
                let y: Optional<I32> = .none
                print(y)
                return
            """
        #expect(try 跑(source) == ["some(7)", "none"])
    }

    @Test func 结构体构造与字段读写() throws {
        let source = """
            {点}
            x: I32 = 0
            y: I32 = 0

            main|func() -> ():
                var p = 点()
                p.x = 3
                p.y = p.x + 4
                print(p.x)
                print(p.y)
                print(p)
                return
            """
        #expect(try 跑(source) == ["3", "7", "点{x: 3, y: 7}"])
    }

    @Test func 对象按声明序打印() throws {
        let source = """
            (计数)
            名: String = ""
            数: I32 = 0

            main|func() -> ():
                var c = 计数()
                c.名 = "甲"
                c.数 = 2
                print(c)
                return
            """
        #expect(try 跑(source) == ["计数{名: 甲, 数: 2}"])
    }

    @Test func 析构体在语句边界排空() throws {
        let source = """
            {资源}
            名: String = ""

            ((资源))
            deinit|self() -> ():
                print("析构")
                return

            main|func() -> ():
                var a = 资源()
                a.名 = "甲"
                a = 资源()
                print("体")
                return
            """
        #expect(try 跑(source) == ["析构", "体", "析构"])
    }

    @Test func 裸值匹配按字面量与通配() throws {
        let source = """
            main|func() -> ():
                match 2:
                    case 1:
                        print("one")
                    case 2:
                        print("two")
                    case _:
                        print("other")
                match "b":
                    case "a":
                        print("A")
                    case _:
                        print("?")
                return
            """
        #expect(try 跑(source) == ["two", "?"])
    }
}
