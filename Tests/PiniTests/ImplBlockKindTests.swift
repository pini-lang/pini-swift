import Foundation
import PiniSemantics
import PiniSyntax
import Testing

/// 实现块形与目标类别的互斥面：`(( ))` 只接结构、`{{ }}` 只接对象、`<< >>` 只接特征，
/// `[[ ]]` 是通用形（结构 / 对象 / 枚举 / 给定 / 内建 / 特征都收）。
/// 抽象签名只在特征目标上成立；其余目标的成员必须带体。
struct ImplBlockKindTests: Sendable {

    private func typeErrors(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    private func parserErrors(_ source: String) throws -> [ParserError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        return Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors().errors
    }

    @Test("结构实现块指向对象：E4-048")
    func structImplRejectsObjectTarget() throws {
        let errors = try typeErrors(
            """
            {计数器}
            数值: I32 = 0

            ((计数器))
            加::self() -> ():
                return

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("对象实现块指向结构：E4-048")
    func objectImplRejectsStructTarget() throws {
        let errors = try typeErrors(
            """
            (点)
            x: I32 = 0

            {{点}}
            取::self() -> (I32,):
                return self.x

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("特征实现块指向结构：E4-048")
    func traitImplRejectsStructTarget() throws {
        let errors = try typeErrors(
            """
            (点)
            x: I32 = 0

            <<点>>
            取::self() -> (I32,):
                return self.x

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("实现块指向未登记的名字：E4-002")
    func implRejectsUnregisteredTarget() throws {
        let traitForm = try typeErrors(
            """
            <<不存在>>
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(traitForm.map(\.diagnosticCode) == ["E4-002"])

        let universalForm = try typeErrors(
            """
            [[不存在]]
            取::self() -> (I32,):
                return 0

            main::func() -> ():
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
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(errors.isEmpty)
    }

    @Test("结构实现块指向枚举与给定块：E4-048")
    func structImplRejectsEnumAndGivenTargets() throws {
        let enumErrors = try typeErrors(
            """
            [形状]
            圆(I32,)

            ((形状))
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(enumErrors.map(\.diagnosticCode) == ["E4-048"])

        let givenErrors = try typeErrors(
            """
            [配置::given]
                名称: String = "默认"

            ((配置))
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(givenErrors.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("通用实现块指向结构只写签名：E4-049")
    func universalImplRejectsAbstractMemberOnStruct() throws {
        let errors = try typeErrors(
            """
            (盒)
            值: I32 = 0

            [[盒]]
            取::self() -> (I32,)

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-049"])
    }

    @Test("通用实现块指向特征：签名合法，且并入特征后约束实现方")
    func universalImplOnTraitAddsAbstractSignature() throws {
        let errors = try typeErrors(
            """
            <可比较>
            比::self(x: I32) -> (Bool,)

            [[可比较]]
            等于::self(x: I32) -> (Bool,)

            (甲)
            值: I32 = 0
            实现: 可比较

            [[甲]]
            比::self(x: I32) -> (Bool,):
                return true

            main::func() -> ():
                return
            """)
        // 甲 未补 `等于`：并入的那条抽象签名要求实现方补齐。
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])
    }

    @Test("通用实现块指向内建与枚举：带体成员一律放行")
    func universalImplAcceptsBuiltinAndEnumTargets() throws {
        let errors = try typeErrors(
            """
            [形状]
            圆(I32,)

            [[String]]
            取::self() -> (I32,):
                return 0

            [[形状]]
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(errors.isEmpty)
    }

    @Test("((值)) 实现块头不接受 : 类型注解")
    func structImplRejectsHeaderAnnotation() throws {
        let errors = try parserErrors(
            """
            (点)
            x: I32 = 0

            ((点: 可比较))
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(!errors.isEmpty)
    }

    @Test("{{引用}} 实现块头不接受 : 类型注解")
    func objectImplRejectsHeaderAnnotation() throws {
        let errors = try parserErrors(
            """
            {计}
            数: I32 = 0

            {{计: 可比较}}
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(!errors.isEmpty)
    }

    @Test("通用实现块头改用 | 关键字与特征遵循列表")
    func universalImplHeaderKeywordsAndConformance() throws {
        let oldAnnotation = try parserErrors(
            """
            (点)
            x: I32 = 0

            [[点: 可比较]]
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(!oldAnnotation.isEmpty)

        let errors = try typeErrors(
            """
            <可比较>
            比较::self(其他: own,) -> (I32,)

            (盒<T>)
            值: T = 0

            [[盒<T>::impl 可比较, T: 可比较]]
            比较::self(其他: 盒,) -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(errors.isEmpty)
    }

    @Test("通用块头按关键字映射实现块形")
    func universalHeaderMapsImplForm() throws {
        let structOnObject = try typeErrors(
            """
            {计数器}
            数值: I32 = 0

            [[计数器::struct]]
            取::self() -> (I32,):
                return self.数值

            main::func() -> ():
                return
            """)
        #expect(structOnObject.map(\.diagnosticCode) == ["E4-048"])

        let objectOnStruct = try typeErrors(
            """
            (点)
            x: I32 = 0

            [[点::object]]
            取::self() -> (I32,):
                return self.x

            main::func() -> ():
                return
            """)
        #expect(objectOnStruct.map(\.diagnosticCode) == ["E4-048"])

        let traitOnStruct = try typeErrors(
            """
            (点)
            x: I32 = 0

            [[点::trait]]
            取::self() -> (I32,):
                return self.x

            main::func() -> ():
                return
            """)
        #expect(traitOnStruct.map(\.diagnosticCode) == ["E4-048"])
    }

    @Test("通用实现块头遵循缺方法：E4-007")
    func universalHeaderConformanceMissingMethod() throws {
        let errors = try typeErrors(
            """
            <可描述>
            描述::self() -> (String,)

            (点)
            x: I32 = 0

            [[点::impl 可描述]]
            取::self() -> (I32,):
                return 0

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])
    }

    @Test("特征遵循列表只许写在通用实现块上")
    func conformanceListOnlyOnUniversalImpl() throws {
        let errors = try parserErrors(
            """
            (点)
            x: I32 = 0

            [[点::struct 可比较]]
            取::self() -> (I32,):
                return 0
            """)
        #expect(!errors.isEmpty)
    }

    @Test("特征遵循方法写在 ((值)) 实现块不满足遵循：E4-007")
    func conformanceMethodInStructImplRejected() throws {
        let errors = try typeErrors(
            """
            <可描述>
            描述::self() -> (String,)

            (甲)
            值: I32 = 0
            实现: 可描述

            ((甲))
            描述::self() -> (String,):
                return "甲"

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])
    }

    @Test("特征遵循方法写在 {{引用}} 实现块不满足遵循：E4-007")
    func conformanceMethodInObjectImplRejected() throws {
        let errors = try typeErrors(
            """
            <可描述>
            描述::self() -> (String,)

            [乙::object]
            值: I32 = 0
            实现: 可描述

            {{乙}}
            描述::self() -> (String,):
                return "乙"

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])
    }
}
