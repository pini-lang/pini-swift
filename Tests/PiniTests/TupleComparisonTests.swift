import Foundation
import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// 元组比较：逐分量相等与字典序、字符序，以及字典默认算法在元组元素上的读数。
struct TupleComparisonTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/tuple.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test("元组相等、字典序与字符序")
    func tupleComparisonResults() throws {
        let output = try 跑("""
            main::func() -> ():
                let a = (1, 2)
                let b = (1, 3)
                print(a == a)
                print(a != b)
                print(a < b)
                print(a <= b)
                print(b > a)
                print(b >= b)
                print((1, "b") < (1, "c"))
                print(((1, 2), 3) < ((1, 2), 4))
                print("cab".sorted())
                print("cab".minElement())
                return
            """)
        #expect(output == ["true", "true", "true", "true", "true", "true", "true", "true",
            "[a, b, c]", "a"])
    }

    @Test("字典默认算法在元组元素上可比")
    func dictionaryDefaultsOnTupleElements() throws {
        let output = try 跑("""
            main::func() -> ():
                let d: Dictionary<String, I32> = {"b" = 2, "a" = 1, "c" = 3}
                print(d.sorted())
                print(d.minElement())
                print(d.maxElement())
                print(len(d.unique()))
                return
            """)
        #expect(output == ["[[a, 1], [b, 2], [c, 3]]", "[a, 1]", "[c, 3]", "3"])
    }

    @Test("元组分量不可排序给类型错误")
    func tupleComponentMustBeOrderable() throws {
        let lexer = Lexer(source: "main::func() -> ():\n    print((true, 1) < (false, 2))\n    return\n", fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        let errors = TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
        #expect(errors.contains(where: { $0.diagnosticCode == "E4-001" }))
    }

    @Test("比较两侧类型不符按完整拼写报错")
    func comparisonMismatchNamesBothTypes() throws {
        let cases: [(source: String, expected: String, got: String)] = [
            ("print(1 == \"x\")", "I32", "String"),
            ("print([1] == \"x\")", "Array<I32>", "String"),
            ("print([1] == [true])", "Array<I32>", "Array<Bool>"),
        ]
        for item in cases {
            let lexer = Lexer(
                source: "main::func() -> ():\n    \(item.source)\n    return\n",
                fileName: "inline.pini")
            let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
                .parseModuleCollectingErrors()
            guard parsed.errors.isEmpty else { throw parsed.errors[0] }
            let module = try FrontEnd.passes(module: parsed.module)
            try SemanticAnalyzer().analyze(module: module)
            let errors = TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
            let mismatch = errors.compactMap { error -> (DiagnosticText, DiagnosticText)? in
                if case .mismatch(let expected, let got, _) = error { return (expected, got) }
                return nil
            }.first
            #expect(mismatch?.0.literal == item.expected)
            #expect(mismatch?.1.literal == item.got)
        }
    }
}
