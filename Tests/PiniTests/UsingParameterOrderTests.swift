import PiniSemantics
import PiniSyntax
import Testing

/// `using` 形参顺序：必须排在位置参数（`_` 前缀）与具名参数（非 `_` 前缀）之后。
/// 违反时在首个 `using` 关键字处报 E2-025；闭包参数表同规。
struct UsingParameterOrderTests: Sendable {

    /// 抛错式解析：只取首个错误，避开收集模式的级联诊断。
    private func 首错(_ 源码: String) throws -> ParserError? {
        let lexer = Lexer(source: 源码, fileName: "inline.pini")
        do {
            _ = try Parser(tokens: try lexer.tokenize(), fileName: "inline.pini").parseModule()
            return nil
        } catch let error as ParserError {
            return error
        }
    }

    @Test func 取用形参排在具名参数前被拒() throws {
        let 错 = try 首错(
            """
            f::func(using 配: I32, 加: I32,) -> (I32,):
                return 加
            """)
        #expect(错?.diagnosticCode == "E2-025")
        #expect(错?.diagnosticLocation.line == 1)
        #expect(错?.diagnosticLocation.column == 9)
    }

    @Test func 取用形参排在位置参数前被拒() throws {
        let 错 = try 首错(
            """
            f::func(using 配: I32, _加: I32,) -> (I32,):
                return _加
            """)
        #expect(错?.diagnosticCode == "E2-025")
    }

    @Test func 尾部取用形参放行() throws {
        let 错 = try 首错(
            """
            f::func(_甲: I32, 乙: I32, using 配: I32, using 配二: I32,) -> (I32,):
                return _甲
            """)
        #expect(错 == nil)
    }

    @Test func 闭包参数表同规() throws {
        let 错 = try 首错(
            """
            f::func() -> (I32,):
                let g = func (using 配: I32, 加: I32,) -> (I32,):
                    return 加
                return g(加 = 1)
            """)
        #expect(错?.diagnosticCode == "E2-025")
    }
}
