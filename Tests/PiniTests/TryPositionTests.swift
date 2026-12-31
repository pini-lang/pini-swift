import Testing
import PiniIR
import PiniSemantics
import PiniSyntax

/// try-else 的位置判据：三处白名单在检查期放行，其余位置在检查期即拒。
/// 拒的位置必须早于降载，否则 `check` 放过、`emit` 报成能力缺口，两条通道各给一种说法。
struct TryPositionTests: Sendable {

    private func errors(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    /// 位置判据只数自己那一类，别的诊断（未使用变量之类）不参与计数。
    private func 位置错误数(_ errors: [TypeError]) -> Int {
        errors.filter { error in
            if case .tryPositionInvalid = error { return true }
            return false
        }.count
    }

    @Test func 实参位在检查期即拒() throws {
        let 错 = try errors(
            """
            取::func(值: I32,) -> (I32,):
                return 值

            主::func() -> ():
                let 甲: Result<I32, ErrorValue> = ok(7)
                取(值 = try 甲 else 错误:
                    return
                )
                return
            """)
        #expect(位置错误数(错) == 1)
    }

    @Test func 初值位只认根形() throws {
        // 初值是二元表达式、try 在里面：不是「初值位」本身，按白名单外拒。
        let 错 = try errors(
            """
            主::func() -> ():
                let 甲: Result<I32, ErrorValue> = ok(7)
                let 乙: I32 = 1 + try 甲 else 错误:
                    return
                print(乙)
                return
            """)
        #expect(位置错误数(错) == 1)
    }

    @Test func 三处白名单在检查期放行() throws {
        let 错 = try errors(
            """
            取::func(输入: Result<I32, ErrorValue>,) -> (I32,):
                try 输入 else 错误:
                    return 9
                let 值: I32 = try 输入 else 错误二:
                    return 9
                print(值)
                return try 输入 else 错误三:
                    return 9

            主::func() -> ():
                let 甲: Result<I32, ErrorValue> = ok(7)
                print(取(输入 = 甲))
                return
            """)
        #expect(位置错误数(错) == 0)
    }
}
