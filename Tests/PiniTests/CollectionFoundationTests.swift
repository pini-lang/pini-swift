import Foundation
import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// Collection 特征底座：内置集合的默认成员、约束泛型、用户类型遵循与通用默认体。
/// 判据落在类型错误与解释器输出上；示例门禁同时覆盖 LLVM 通道的同结果。
struct CollectionFoundationTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/collection.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    private func 类型错误(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    @Test("用户类型遵循 Collection 可用默认 isEmpty 与 len")
    func userTypeConformanceUsesDefaults() throws {
        let output = try 跑("""
            (袋)
            数: I32 = 7
            实现: Collection

            [[袋]]
            len::self() -> (I32,):
                return 1
            toArray::self() -> (Array<I32>,):
                return [self.数,]

            main::func() -> ():
                let b = 袋()
                print(len(b))
                print(b.isEmpty())
                print(b.toArray())
                return
            """)
        #expect(output == ["1", "false", "[7]"])
    }

    @Test("约束泛型按实参检查遵循与元素类型")
    func genericConstraintsRejectMismatch() throws {
        let errors = try 类型错误("""
            个数::func<T, C: Collection<T>>(c: C,) -> (I32,):
                return len(c)

            main::func() -> ():
                print(个数<I32, I32>(c = 1))
                print(个数<String, Array<I32>>(c = [1, 2]))
                return
            """)
        #expect(errors.count == 2)
        #expect(errors.allSatisfy { $0.diagnosticCode == "E4-001" })
    }

    @Test("len 拒绝非集合实参（含元组）")
    func lenRejectsTuple() throws {
        let errors = try 类型错误("""
            main::func() -> ():
                let pair = (1, 2)
                print(len(pair))
                return
            """)
        #expect(errors.count == 1)
        #expect(errors[0].diagnosticCode == "E4-001")
    }

    @Test("Collection 缺少必需方法给特征诊断")
    func missingCollectionMemberIsRejected() throws {
        let errors = try 类型错误("""
            (袋)
            数: I32 = 7
            实现: Collection

            [[袋]]
            len::self() -> (I32,):
                return 1

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])
    }

    @Test("特征实现块的方法签名作为遵循要求被检查与调用")
    func traitImplSignatureActsAsRequirement() throws {
        let errors = try 类型错误("""
            <可写>
            读数::self() -> (I32,)

            <<可写>>
            写数::self(x: I32,) -> (I32,)

            (甲)
            值: I32 = 1
            实现: 可写

            [[甲]]
            读数::self() -> (I32,):
                return self.值

            main::func() -> ():
                return
            """)
        #expect(errors.map(\.diagnosticCode) == ["E4-007"])

        let output = try 跑("""
            <可写>
            读数::self() -> (I32,)

            <<可写>>
            写数::self(x: I32,) -> (I32,)

            (甲)
            值: I32 = 1
            实现: 可写

            [[甲]]
            读数::self() -> (I32,):
                return self.值
            写数::self(x: I32,) -> (I32,):
                return x + 1

            main::func() -> ():
                print(甲().写数(x = 4))
                return
            """)
        #expect(output == ["5"])
    }

    @Test("字符串字素遍历、字典单字段遍历与 Array<T>() 泛型构造")
    func traversalAndGenericEmptyArray() throws {
        let output = try 跑("""
            建::func<T>(x: T,) -> (Array<T>,):
                var out = Array<T>()
                out = out.append(x)
                return out

            main::func() -> ():
                for (c,) in "甲a":
                    print(c)
                for (e,) in {"k" = 9}:
                    print(e)
                print(建<I32>(x = 5))
                return
            """)
        #expect(output == ["甲", "a", "[k, 9]", "[5]"])
    }
}
