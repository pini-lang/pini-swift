import Testing
import PiniHost
import PiniSyntax

/// 调试面：语句起点询问一次、上下文带位置与可见变量、调用栈按帧、`.quit` 终止整个运行。
/// 断点与单步的判定逻辑在 `Debugger` 自己那一层，这里只压执行器给出的上下文。
struct DebugHookTests: Sendable {

    private func 解析(_ source: String) throws -> Module {
        try FrontEnd.parse(source: source, fileName: "/tmp/dbg.pini")
    }

    @Test func 每条语句起点询问一次并带位置与变量() throws {
        let source = """
            main::func() -> ():
                var a = 1
                var b = a + 1
                print(b)
                return
            """
        let runner = ProgramRunner()
        var 停点: [(line: Int, 变量: [String])] = []
        runner.debugHook = { context in
            停点.append(
                (context.location.line, context.variables.map { "\($0.name)=\($0.value)" }))
            return .run
        }
        try runner.run(module: try 解析(source))
        #expect(停点.count == 4)
        #expect(停点.map { $0.line } == [2, 3, 4, 5])
        #expect(!停点[0].变量.contains("a=1"))
        #expect(停点[1].变量.contains("a=1"))
        #expect(停点[2].变量.contains("b=2"))
    }

    @Test func 调用栈按帧由内向外() throws {
        let source = """
            内::func() -> (I32,):
                return 1

            外::func() -> (I32,):
                var v = 内()
                return v

            main::func() -> ():
                var n = 外()
                print(n)
                return
            """
        let runner = ProgramRunner()
        var 栈表: [String] = []
        runner.debugHook = { context in
            栈表.append(context.callStack.joined(separator: ","))
            return .run
        }
        try runner.run(module: try 解析(source))
        #expect(栈表.contains("main"))
        #expect(栈表.contains("外,main"))
        #expect(栈表.contains("内,外,main"))
    }

    @Test func 退出动作终止运行() throws {
        let source = """
            main::func() -> ():
                print("一")
                print("二")
                return
            """
        let runner = ProgramRunner()
        var 输出: [String] = []
        runner.outputSink = { 输出.append($0) }
        runner.debugHook = { _ in .quit }
        #expect(throws: DebuggerError.self) {
            try runner.run(module: try 解析(source))
        }
        #expect(输出.isEmpty)
    }

    @Test func 没有钩子时不询问也不报错() throws {
        let source = """
            main::func() -> ():
                print(7)
                return
            """
        let runner = ProgramRunner()
        var 输出: [String] = []
        runner.outputSink = { 输出.append($0) }
        try runner.run(module: try 解析(source))
        #expect(输出 == ["7"])
    }
}
