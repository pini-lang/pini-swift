import Testing
import PiniIR
import PiniSemantics
import PiniSyntax
@testable import PiniHost

/// 同族加宽：返回位、实参位与比较 / 二元 / 移位操作数都按上下文定宽，整数字面量随槽位取宽。
/// 跨族数值仍拒绝；收窄仍要显式 `as` —— 本文件钉住的是加宽这一半。
struct NumericWideningTests: Sendable {

    private func module(_ source: String) throws -> Module {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        return try FrontEnd.passes(module: parsed.module)
    }

    private func errors(_ source: String) throws -> [TypeError] {
        let module = try module(source)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    private func lowered(_ source: String) throws -> IRModule {
        let module = try module(source)
        try SemanticAnalyzer().analyze(module: module)
        let checker = TypeChecker()
        checker.typeInference.environment?.persistAcrossScopesForCodegen = true
        return try IRLowerer.lower(
            module: module, typeInference: checker.typeInference, foreignConstants: [])
    }

    @Test func 返回位收窄值() throws {
        let 源码 = """
            取::func(value: I64,) -> (I64,):
                return value

            回::func(n: I32,) -> (I64,):
                return n

            传::func(n: I32,) -> (I64,):
                return 取(value = n)

            main::func() -> ():
                return

            """
        #expect(try errors(源码).isEmpty)
        let ir = try lowered(源码)
        #expect(ir.functions.first { $0.name == "回" }?.returnType == .i64)
    }

    @Test func 字面量随槽位定宽() throws {
        let 源码 = """
            比::func(big: I64,) -> (Bool,):
                return big == 0

            移::func(big: I64,) -> (I64,):
                return big >> 8

            返::func() -> (I64,):
                return 16383

            装::func(items: Array<I64>,) -> (Array<I64>,):
                return items.append(0)

            main::func() -> ():
                return

            """
        #expect(try errors(源码).isEmpty)
        _ = try lowered(源码)
    }

    @Test func 混合宽度按较宽端收拢() throws {
        let 源码 = """
            混::func(n: I32, mask: I64,) -> (I64,):
                return n & mask

            main::func() -> ():
                return

            """
        #expect(try errors(源码).isEmpty)
        let ir = try lowered(源码)
        #expect(ir.functions.first { $0.name == "混" }?.returnType == .i64)
    }

    @Test func 跨族数值仍拒绝() throws {
        let 源码 = """
            跨::func(n: I32, x: F64,) -> (Bool,):
                return x > n

            main::func() -> ():
                return

            """
        let 诊断 = try errors(源码)
        #expect(!诊断.isEmpty)
    }
}
