import Foundation
import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// Slice 落地：独立类型、共享视图、写时分离、物化与 Collection 遵循。
struct SliceLandingTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/slice.pini")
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

    @Test("数组切片得 Slice<T>，不能赋给 Array<T> 或传给 Array 形参")
    func sliceTypeIsDistinctFromArray() throws {
        let errors = try 类型错误("""
            首项::func(a: Array<I32>,) -> (I32,):
                return a[0]

            main::func() -> ():
                let xs = [1, 2, 3]
                let bad: Array<I32> = xs.slice(0, 2)
                print(首项(a = xs[0:2]))
                return
            """)
        #expect(errors.count == 2)
        #expect(errors.allSatisfy { $0.diagnosticCode == "E4-001" })
    }

    @Test("String.slice 仍返回 String，Slice<T>() 得独立空切片")
    func stringSliceStaysStringAndEmptySlice() throws {
        let output = try 跑("""
            main::func() -> ():
                let s: String = "hello".slice(1, 4)
                print(s)
                let empty = Slice<I32>()
                print(empty)
                print(len(empty))
                print(empty.isEmpty())
                return
            """)
        #expect(output == ["ell", "[]", "0", "true"])
    }

    @Test("切片视图只读、再切与写时分离")
    func viewReadAndCopyOnWrite() throws {
        let output = try 跑("""
            main::func() -> ():
                var a = [10, 20, 30, 40, 50]
                let s = a[1:4]
                print(s)
                print(len(s))
                print(s[0])
                print(s[-1])
                print(s.slice(1, 2))
                print(s.toArray())
                var t = a.slice(2, 4)
                t[0] = 99
                print(a)
                print(t)
                a[0] = 7
                print(a)
                print(t)
                return
            """)
        #expect(
            output == [
                "[20, 30, 40]", "3", "20", "40", "[30]", "[20, 30, 40]",
                "[10, 20, 30, 40, 50]", "[99, 40]",
                "[7, 20, 30, 40, 50]", "[99, 40]",
            ])
    }

    @Test("切片 append/pop 分离且结果仍是 Slice<T>，可遍历与受 Collection 约束")
    func sliceAppendPopAndTraversal() throws {
        let output = try 跑("""
            总数::func<T, C: Collection<T>>(c: C,) -> (I32,):
                return len(c)

            main::func() -> ():
                var t = [1, 2, 3, 4].slice(1, 3)
                var u = t.append(5)
                print(u)
                print(t)
                let pair = u.pop()
                print(pair.0)
                print(pair.1)
                print(总数<I32, Slice<I32>>(c = t))
                for (x,) in t:
                    print(x)
                return
            """)
        #expect(output == ["[2, 3, 5]", "[2, 3]", "[2, 3]", "5", "2", "2", "3"])
    }
}
