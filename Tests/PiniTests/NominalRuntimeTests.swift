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
