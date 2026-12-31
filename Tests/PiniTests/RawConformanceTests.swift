import Foundation
import PiniSemantics
import PiniSyntax
import Testing

/// `Raw` 的结构判据：遵循声明 `[[类型::impl Raw]]` 只是入口，编译器逐字段 / 成员校验。
/// 内建形状（标量 / 指针 / 元组 / Optional / Result）无须声明即满足 `<T: Raw>`。
struct RawConformanceTests: Sendable {

    private func typeErrors(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    @Test("标量与全字段 Raw 的纯值 struct 满足 <T: Raw>")
    func scalarAndRawStructSatisfyConstraint() throws {
        let errors = try typeErrors(
            """
            (点)
            x: I32 = 0
            y: U8 = 0

            [[点::impl Raw]]

            接受::func<T: Raw>(_值: T,) -> (I32,):
                return 0

            调用::func() -> ():
                接受<I32>(1)
                接受<点>(点())
                return
            """)
        #expect(errors.isEmpty)
    }

    @Test("未声明实现 Raw 的 struct 不满足 <T: Raw>")
    func undeclaredStructRejectedByConstraint() throws {
        let errors = try typeErrors(
            """
            (点)
            x: I32 = 0

            接受::func<T: Raw>(_值: T,) -> (I32,):
                return 0

            调用::func() -> ():
                接受<点>(点())
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-001"])
    }

    @Test("含非 Raw 字段的 struct 声明实现 Raw：E4-055")
    func structWithStringFieldRejected() throws {
        let errors = try typeErrors(
            """
            (文)
            x: I32 = 0
            s: String = "x"

            [[文::impl Raw]]

            调用::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-055"])
        guard case .rawConformanceViolation(let typeName, let detail, _)? = errors.first else {
            Issue.record("期望 rawConformanceViolation，实际 \(String(describing: errors.first))")
            return
        }
        #expect(typeName == "文")
        #expect(detail.key == "E4-055_d02")
        #expect(detail.nested["a0"]?.literal == "s")
        #expect(detail.nested["a1"]?.literal == "String")
    }

    @Test("嵌套 Non-Raw：Optional<String> 字段按成员路径报错")
    func nestedNonRawFieldRejected() throws {
        let errors = try typeErrors(
            """
            (盒)
            o: Optional<String> = nil

            [[盒::impl Raw]]

            调用::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-055"])
        guard case .rawConformanceViolation(_, let detail, _)? = errors.first else {
            Issue.record("期望 rawConformanceViolation")
            return
        }
        #expect(detail.key == "E4-055_d02")
        #expect(detail.nested["a0"]?.nested["a0"]?.literal == "o")
        #expect(detail.nested["a0"]?.nested["a1"]?.args["a0"] == "Optional")
        #expect(detail.nested["a1"]?.literal == "String")
    }

    @Test("指针 / 元组 / Optional / Result 字段全 Raw 时 struct 通过")
    func pointerTupleOptionalResultFieldsPass() throws {
        let errors = try typeErrors(
            """
            (全)
            p: *I32 = nil
            t: (I32, U8) = (1, 2)
            o: Optional<I32> = nil
            r: Result<I32, I32> = Result<I32, I32>.ok(1)

            [[全::impl Raw]]

            调用::func() -> ():
                return
            """)
        #expect(errors.isEmpty)
    }

    @Test("对象声明实现 Raw：E4-055")
    func objectRejected() throws {
        let errors = try typeErrors(
            """
            {点}
            x: I32 = 0

            [[点::impl Raw]]

            调用::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-055"])
    }

    @Test("普通枚举声明实现 Raw：E4-055")
    func ordinaryEnumRejected() throws {
        let errors = try typeErrors(
            """
            [方向]
            北
            南

            [[方向::impl Raw]]

            调用::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-055"])
    }
}
