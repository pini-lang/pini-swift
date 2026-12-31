import Foundation
import PiniSyntax
import Testing

/// 字符串插值词法：`${表达式}` 触发、`$x` 按普通字符、`\$` 字面、旧 `\(` 报非法转义。
struct InterpolationSyntaxTests: Sendable {

    private func 记号(_ 源码: String) throws -> [Token] {
        try Lexer(source: 源码, fileName: "inline.pini").tokenize()
    }

    private func 插值段(_ 源码: String) throws -> [StringSegment] {
        let tokens = try 记号(源码)
        for token in tokens {
            if case .interpolatedString(let segments, _) = token { return segments }
        }
        Issue.record("未产出插值字符串记号：\(源码)")
        return []
    }

    private func 解析(_ 源码: String) throws -> Module {
        let lexer = Lexer(source: 源码, fileName: "inline.pini")
        let result = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini").parseModuleCollectingErrors()
        guard result.errors.isEmpty else { throw result.errors[0] }
        return result.module
    }

    @Test("${} 内是任意表达式，配平花括号不提前收尾")
    func 插值内任意表达式() throws {
        let segments = try 插值段(#"print("前${f("x")}后")"#)
        #expect(segments.count == 3)
        #expect(segments[0] == .literal("前"))
        #expect(segments[1] == .expression(#"f("x")"#))
        #expect(segments[2] == .literal("后"))
    }

    @Test("$x 不是插值，$ 后仅 { 触发")
    func 美元后非花括号按字面() throws {
        let segments = try 插值段(#"print("价格 $x 和 ${x}")"#)
        #expect(segments == [.literal("价格 $x 和 "), .expression("x")])
    }

    @Test("\\$ 输出字面美元并可写出字面 ${")
    func 美元转义() throws {
        let tokens = try 记号(#"print("\${x}")"#)
        let 字面 = tokens.first { token in
            if case .stringLiteral = token { return true }
            return false
        }
        guard case .stringLiteral(let 值, _)? = 字面 else {
            Issue.record("应为普通字符串字面记号")
            return
        }
        #expect(值 == "${x}")
    }

    @Test("旧 \\( 插值按非法转义报错")
    func 旧插值报非法转义() {
        #expect(throws: LexerError.self) {
            _ = try 记号(#"print("a \(x)")"#)
        }
    }

    @Test("\\0 截断后不再产出插值段")
    func 终止符后不取插值() throws {
        let tokens = try 记号(#"print("a\0${x}b")"#)
        let 字面 = tokens.first { token in
            if case .stringLiteral = token { return true }
            return false
        }
        guard case .stringLiteral(let 值, _)? = 字面 else {
            Issue.record("截断后退化为普通字符串字面")
            return
        }
        #expect(值 == "a")
    }

    @Test("插值打印为 ${} 形")
    func 插值打印为美元花括号() throws {
        let 源码 = #"""
            main::func() -> ():
                print("值=${x}")
                return
            """#
        let 打印 = Printer.print(module: try 解析(源码))
        #expect(打印.contains("值=${x}"))
    }

    @Test("字面 ${ 打印时转义并可回读")
    func 字面插值起点打印转义() throws {
        let 源码 = #"""
            main::func() -> ():
                print("a\${b}")
                return
            """#
        let 打印 = Printer.print(module: try 解析(源码))
        #expect(打印.contains(#"a\${b}"#))
    }
}
