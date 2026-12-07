import Foundation
import PiniSemantics
import PiniSyntax
import Testing

/// 扩展块形与目标类别的互斥面：`(( ))` 只接结构、`{{ }}` 只接对象、`<< >>` 只接特征，
/// `[[ ]]` 是通用形（结构 / 对象 / 枚举 / 给定 / 内建 / 特征都收）。
/// 抽象签名只在特征目标上成立；其余目标的成员必须带体。
struct ExtensionBlockKindTests: Sendable {

    private func typeErrors(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    @Test("结构扩展指向对象：E4-048")
    func structExtensionRejectsObjectTarget() throws {
        let errors = try typeErrors(
            """
            {计数器}
            数值: I32 = 0

            ((计数器))
            加|self() -> ():
                return

            main|func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("对象扩展指向结构：E4-048")
    func objectExtensionRejectsStructTarget() throws {
        let errors = try typeErrors(
            """
            (点)
            x: I32 = 0

            {{点}}
            取|self() -> (I32,):
                return self.x

            main|func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("特征扩展指向结构：E4-048")
    func traitExtensionRejectsStructTarget() throws {
        let errors = try typeErrors(
            """
            (点)
            x: I32 = 0

            <<点>>
            取|self() -> (I32,):
                return self.x

            main|func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("扩展指向未登记的名字：E4-002")
    func extensionRejectsUnregisteredTarget() throws {
        let traitForm = try typeErrors(
            """
            <<不存在>>
            取|self() -> (I32,):
                return 0

            main|func() -> ():
                return
            """)
        #expect(traitForm.map(\.diagnosticCode) == ["E4-002"])

        let universalForm = try typeErrors(
            """
            [[不存在]]
            取|self() -> (I32,):
                return 0

            main|func() -> ():
                return
            """)
        #expect(universalForm.map(\.diagnosticCode) == ["E4-002"])
    }

    @Test("通用形收泛型枚举模板：泛型模板不算未登记")
    func universalFormAdmitsGenericEnumTemplate() throws {
        let errors = try typeErrors(
            """
            [可选<T>]
            有(T,)
            无

            [[可选]]
            取|self() -> (I32,):
                return 0

            main|func() -> ():
                return
            """)
        #expect(errors.isEmpty)
    }

    @Test("结构扩展指向枚举与给定块：E4-048")
    func structExtensionRejectsEnumAndGivenTargets() throws {
        let enumErrors = try typeErrors(
            """
            [形状]
            圆(I32,)

            ((形状))
            取|self() -> (I32,):
                return 0

            main|func() -> ():
                return
            """)
        #expect(enumErrors.map(\.diagnosticCode) == ["E4-048"])

        let givenErrors = try typeErrors(
            """
            [配置|given]
                名称: String = "默认"

            ((配置))
            取|self() -> (I32,):
                return 0

            main|func() -> ():
                return
            """)
        #expect(givenErrors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("通用扩展指向结构只写签名：E4-049")
    func universalExtensionRejectsAbstractMemberOnStruct() throws {
        let errors = try typeErrors(
            """
            (盒)
            值: I32 = 0

            [[盒]]
            取|self() -> (I32,)

            main|func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-049"])
    }

    @Test("通用扩展指向特征：签名合法，且并入特征后约束实现方")
    func universalExtensionOnTraitAddsAbstractSignature() throws {
        let errors = try typeErrors(
            """
            <可比较>
            比|self(x: I32) -> (Bool,)

            [[可比较]]
            等于|self(x: I32) -> (Bool,)

            (甲)
            值: I32 = 0
            实现: 可比较

            [[甲]]
            比|self(x: I32) -> (Bool,):
                return true

            main|func() -> ():
                return
            """)
        // 甲 未补 `等于`：并入的那条抽象签名要求实现方补齐。
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])
    }

    @Test("通用扩展指向内建与枚举：带体成员一律放行")
    func universalExtensionAcceptsBuiltinAndEnumTargets() throws {
        let errors = try typeErrors(
            """
            [形状]
            圆(I32,)

            [[String]]
            取|self() -> (I32,):
                return 0

            [[形状]]
            取|self() -> (I32,):
                return 0

            main|func() -> ():
                return
            """)
        #expect(errors.isEmpty)
    }
}
