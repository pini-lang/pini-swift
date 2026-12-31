import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// 参数只读口径：默认形参不可重绑、值类型不可写、object 宽容写、using 写豁免告警。
struct ParameterReadonlyTests: Sendable {

    private func check(_ source: String) throws -> (errors: [TypeError], warnings: [SemanticWarning]) {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        let analyzer = SemanticAnalyzer()
        try analyzer.analyze(module: module)
        let errors = TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
        return (errors, analyzer.warnings)
    }

    private func codes(_ errors: [TypeError]) -> [String] {
        errors.map { ($0 as any DiagnosticProviding).diagnosticCode as String }
    }

    private func warningCodes(_ warnings: [SemanticWarning]) -> [String] {
        warnings.map { ($0 as any DiagnosticProviding).diagnosticCode as String }
    }

    @Test func 形参重绑报只读错误() throws {
        let result = try check(
            """
            改::func(x: I32,) -> (I32,):
                x = x + 1
                return x

            main::func() -> ():
                print(改(x = 1))
                return
            """)
        #expect(codes(result.errors) == ["E4-051"])
    }

    @Test func 值类型形参写被拒() throws {
        let result = try check(
            """
            (点)
            x: I32 = 0

            改点::func(p: 点,) -> ():
                p.x = 1
                return

            改列::func(a: [I32,],) -> ():
                a[0] = 9
                return
            """)
        #expect(codes(result.errors) == ["E4-052", "E4-052"])
    }

    @Test func 对象形参字段写放行但不可重绑() throws {
        let ok = try check(
            """
            {盒}
            值: I32 = 1

            改::func(b: 盒,) -> ():
                b.值 = 7
                return

            main::func() -> ():
                var a = 盒()
                改(b = a)
                return
            """)
        #expect(ok.errors.isEmpty)
        let rebind = try check(
            """
            {盒}
            值: I32 = 1

            改绑::func(b: 盒,) -> ():
                b = 盒()
                return
            """)
        #expect(codes(rebind.errors) == ["E4-051"])
    }

    @Test func 闭包捕获形参不可改写() throws {
        let result = try check(
            """
            改::func(计数: I32,) -> (I32,):
                var 加 = func () -> (I32,):
                    capture 计数
                    计数 = 计数 + 1
                    return 计数
                return 加()
            """)
        #expect(codes(result.errors) == ["E4-051"])
    }

    @Test func using形参写放行并告警() throws {
        let result = try check(
            """
            [计数::given]
            次数: I32 = 0

            取用::func(加: I32, using 配: 计数,) -> (I32,):
                配.次数 = 配.次数 + 加
                return 配.次数

            main::func() -> ():
                print(取用(加 = 1))
                return
            """)
        #expect(result.errors.isEmpty)
        #expect(warningCodes(result.warnings) == ["E7-011"])
    }

    @Test func 只读值类型接收者不可调用写自身方法() throws {
        let result = try check(
            """
            (点)
            x: I32 = 0

            ((点))
            改::self() -> ():
                self.x = self.x + 1
                return
            读::self() -> (I32,):
                return self.x

            调读::func(p: 点,) -> (I32,):
                return p.读()

            main::func() -> ():
                let s = 点()
                s.改()
                return
            """)
        #expect(codes(result.errors) == ["E4-053"])
    }

    @Test func 参数位不接受var与using组合() throws {
        let lexer = Lexer(source: "改::func(var x: I32,) -> ():\n    return\n", fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini").parseModuleCollectingErrors()
        #expect(!parsed.errors.isEmpty)
    }

    @Test func 对象形参字段写运行期可见() throws {
        let source = """
            {盒}
            值: I32 = 1

            改::func(b: 盒,) -> ():
                b.值 = 7
                return

            main::func() -> ():
                var a = 盒()
                改(b = a)
                print(a.值)
                return
            """
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/param.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        #expect(lines == ["7"])
    }
}
