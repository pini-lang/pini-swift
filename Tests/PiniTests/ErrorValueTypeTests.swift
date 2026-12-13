import Testing
import PiniSemantics
import PiniSyntax

/// 错误值类型面：`^T` 与 `Result<T, ErrorValue>` 同型，两个方向都能赋值。
/// 错误值的类型由标准库声明成枚举，编译期只按名驻留；判据因此看类型错，不看表示。
struct ErrorValueTypeTests: Sendable {

    private func 类型错误(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    /// 只数类型不匹配，别的诊断（未使用变量之类）不参与计数。
    private func 不匹配数(_ errors: [TypeError]) -> Int {
        errors.filter { error in
            if case .mismatch = error { return true }
            return false
        }.count
    }

    @Test func 结果糖与全写同型() throws {
        let 错 = try 类型错误(
            """
            取|func() -> (^I32,):
                return ok(7)

            收|func(输入: Result<I32, ErrorValue>,) -> (I32,):
                match 输入:
                    case .ok(值,):
                        return 值
                    case .err(错,):
                        return 0

            主|func() -> ():
                let 甲: Result<I32, ErrorValue> = 取()
                let 乙: ^I32 = 甲
                print(收(输入 = 乙))
                return
            """)
        #expect(不匹配数(错) == 0)
    }

    /// 点号构造走期望类型下推：`^T` 的 `E` 是 `ErrorValue`，写全 `Result<T, E>` 时按 `E` 定型。
    /// 这两条同时盯住「点号调用被通用 call 分支截走」这类回归。
    @Test func 点号构造按期望的错误实参定型() throws {
        let 全写 = try 类型错误(
            """
            收|func(输入: Result<I32, String>,) -> (I32,):
                match 输入:
                    case .ok(值,):
                        return 值
                    case .err(错,):
                        return 0

            主|func() -> ():
                let 甲: Result<I32, String> = .err("失败")
                let 乙: Result<I32, I32> = .err(42)
                let 丙: ^I32 = .ok(1)
                let 丁: ^I32 = .err(MessageError("失败"))
                print(收(输入 = 甲))
                return
            """)
        #expect(不匹配数(全写) == 0)

        let 糖位错 = try 类型错误(
            """
            取|func() -> (^I32,):
                return .err("失败")
            """)
        #expect(不匹配数(糖位错) == 1)

        let 全写位错 = try 类型错误(
            """
            取|func() -> (Result<I32, I32>,):
                return .err("失败")
            """)
        #expect(不匹配数(全写位错) == 1)
    }
}
