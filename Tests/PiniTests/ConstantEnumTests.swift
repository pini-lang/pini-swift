import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// 常量枚举：声明规则、构造/转换与四条通道共用的运行时行为。
struct ConstantEnumTests: Sendable {

    private func typeErrors(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/const-enum.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test("常量枚举构造、转整数、显式构造与 match 打印")
    func constructCastMatchAndPrint() throws {
        let source = """
            [颜色]
            红: I32 = 1
            绿: I32 = 2
            蓝: I32 = 4

            [[颜色|impl Raw]]

            色名|func(_色: 颜色,) -> (String,):
                match _色:
                    case .红:
                        return "red"
                    case .绿:
                        return "green"
                    case .蓝:
                        return "blue"

            main|func() -> ():
                let 选: 颜色 = .绿
                print(选)
                print(选 as I32)
                print(红 as I32)
                print(选 == 颜色.绿)
                print(颜色(4) == 蓝)
                print(颜色(99))
                print(色名(颜色.蓝))
                let 外: 颜色 = 颜色(2)
                print(色名(外))
                return
            """
        #expect(try 跑(source) == ["绿", "2", "1", "true", "true", "<unknown>", "blue", "green"])
    }

    @Test("U8 底层与未知值经兜底分支")
    func unsignedUnderlyingAndWildcardFallback() throws {
        let source = """
            [旗]
            亮: U8 = 1
            暗: U8 = 2

            [[旗|impl Raw]]

            取名|func(_旗: 旗,) -> (String,):
                match _旗:
                    case .亮:
                        return "on"
                    case .暗:
                        return "off"
                    case _:
                        return "?"

            main|func() -> ():
                print(旗(3 as U8))
                print(取名(旗(1 as U8)))
                print(取名(旗(7 as U8)))
                return
            """
        #expect(try 跑(source) == ["<unknown>", "on", "?"])
    }

    @Test("声明规则负例同码 E4-056")
    func declarationRulesRejectInvalidCases() throws {
        let duplicate = try typeErrors(
            """
            [颜色]
            红: I32 = 1
            绿: I32 = 1
            """)
        #expect(duplicate.map(\.diagnosticCode) == ["E4-056"])

        let half = try typeErrors(
            """
            [颜色]
            红: I32 = 1
            绿
            """)
        #expect(half.map(\.diagnosticCode) == ["E4-056"])

        let payloadMix = try typeErrors(
            """
            [颜色]
            红: I32 = 1
            圆(I32,)
            """)
        #expect(payloadMix.map(\.diagnosticCode) == ["E4-056"])

        let nonRawScalar = try typeErrors(
            """
            [颜色]
            红: String = "红"
            """)
        #expect(nonRawScalar.map(\.diagnosticCode) == ["E4-056"])

        let mixedTypes = try typeErrors(
            """
            [颜色]
            红: I32 = 1
            绿: U64 = 2
            """)
        #expect(mixedTypes.map(\.diagnosticCode) == ["E4-056"])

        let outOfRange = try typeErrors(
            """
            [颜色]
            红: U8 = 300
            """)
        #expect(outOfRange.map(\.diagnosticCode) == ["E4-056"])

        let generic = try typeErrors(
            """
            [盒<T>]
            空: I32 = 0
            """)
        #expect(generic.map(\.diagnosticCode) == ["E4-056"])
    }

    @Test("常量枚举 match 写 case _ 仍须覆盖全部声明用例")
    func wildcardDoesNotExemptExhaustiveness() throws {
        let lexer = Lexer(
            source: """
                [颜色]
                红: I32 = 1
                绿: I32 = 2

                取|func(c: 颜色,) -> (I32,):
                    match c:
                        case .红:
                            return 1
                        case _:
                            return 0
                """, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        #expect(parsed.errors.isEmpty)
        let module = try FrontEnd.passes(module: parsed.module)
        #expect(throws: SemanticError.self) {
            try SemanticAnalyzer().analyze(module: module)
        }
    }
}
