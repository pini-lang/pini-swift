import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// 同型 `as` 告警：两侧标量相同给 E7-012，跨标量、常量枚举取底层与带错误输入不误报。
struct SameTypeCastWarningTests: Sendable {

    private func check(_ source: String) throws -> (errors: [TypeError], warnings: [SemanticWarning]) {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        let analyzer = SemanticAnalyzer()
        try analyzer.analyze(module: module)
        let checker = TypeChecker()
        let errors = checker.checkCollecting(module: module, foreignConstantFailures: [:])
        return (errors, analyzer.warnings + checker.warnings)
    }

    private func warningCodes(_ warnings: [SemanticWarning]) -> [String] {
        warnings.map { ($0 as any DiagnosticProviding).diagnosticCode as String }
    }

    @Test func 同型标量转换发警告() throws {
        let result = try check(
            """
            取::func(x: I32,) -> (I32,):
                return x as I32
            """)
        #expect(result.errors.isEmpty)
        #expect(warningCodes(result.warnings) == ["E7-012"])
    }

    @Test func 整数字面量转默认标量发警告() throws {
        let result = try check(
            """
            取::func() -> (I32,):
                return 1 as I32
            """)
        #expect(result.errors.isEmpty)
        #expect(warningCodes(result.warnings) == ["E7-012"])
    }

    @Test func 跨标量转换不告警() throws {
        let result = try check(
            """
            取::func(x: I32,) -> (I64,):
                return x as I64
            """)
        #expect(result.errors.isEmpty)
        #expect(result.warnings.isEmpty)
    }

    @Test func 常量枚举取底层标量不告警() throws {
        let result = try check(
            """
            [色]
            红: I32 = 1

            [[色::impl Raw]]

            取::func(c: 色,) -> (I32,):
                return c as I32
            """)
        #expect(result.errors.isEmpty)
        #expect(result.warnings.isEmpty)
    }
}
