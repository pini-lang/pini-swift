import Testing
import PiniSemantics
import PiniSyntax

/// 延迟体的出口判据：`return` / `break` / `continue` 在检查期即拒，正常清理不误报。
/// 判据落在语句上，闭包体里的 `return` 属于闭包自己，不计入延迟体。
struct DeferExitTests: Sendable {

    private func 语义错误(_ source: String) throws -> SemanticError? {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        do {
            try SemanticAnalyzer().analyze(module: module)
            return nil
        } catch let error as SemanticError {
            return error
        }
    }

    private func 出口理由(_ error: SemanticError?) -> DiagnosticText? {
        guard case .deferBodyExit(let reason, _) = error else { return nil }
        return reason
    }

    @Test func 延迟体里的返回被拒() throws {
        let 错 = try 语义错误(
            """
            主::func() -> ():
                defer:
                    return
                return
            """)
        #expect(出口理由(错) == DiagnosticText("E2-007_r27", ["a0": "return"]))
    }

    @Test func 嵌套分支里的返回同样被拒() throws {
        let 错 = try 语义错误(
            """
            主::func(条件: Bool,) -> ():
                defer:
                    if 条件:
                        return
                return
            """)
        #expect(出口理由(错) == DiagnosticText("E2-007_r27", ["a0": "return"]))
    }

    @Test func 延迟体里的跳出被拒() throws {
        let 跳出 = try 语义错误(
            """
            主::func() -> ():
                defer:
                    break
                return
            """)
        #expect(出口理由(跳出) == DiagnosticText("E2-007_r27", ["a0": "break"]))
        let 继续 = try 语义错误(
            """
            主::func() -> ():
                defer:
                    continue
                return
            """)
        #expect(出口理由(继续) == DiagnosticText("E2-007_r27", ["a0": "continue"]))
    }

    @Test func 正常清理与闭包体不误报() throws {
        let 错 = try 语义错误(
            """
            主::func() -> ():
                let 清理 = func() -> ():
                    return
                defer 清理()
                return
            """)
        #expect(错 == nil)
    }
}
