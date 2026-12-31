import Testing
import PiniHost
import PiniIR
import PiniBackends
import PiniSemantics
import PiniSyntax

/// 常量枚举：声明规则、构造/转换与四条通道共用的运行时行为。
struct ConstantEnumTests: Sendable {

    private func typeErrors(_ source: String, fileName: String = "inline.pini") throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: fileName)
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: fileName)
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

            [[颜色::impl Raw]]

            色名::func(_色: 颜色,) -> (String,):
                match _色:
                    case .红:
                        return "red"
                    case .绿:
                        return "green"
                    case .蓝:
                        return "blue"

            main::func() -> ():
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

            [[旗::impl Raw]]

            取名::func(_旗: 旗,) -> (String,):
                match _旗:
                    case .亮:
                        return "on"
                    case .暗:
                        return "off"
                    case _:
                        return "?"

            main::func() -> ():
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

                取::func(c: 颜色,) -> (I32,):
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

    private func checkedModule(_ source: String, fileName: String = "inline.pini") throws -> Module {
        let lexer = Lexer(source: source, fileName: fileName)
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: fileName)
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return module
    }

    @Test("常量枚举可作外来签名、数据符号与 C 导出并落到其底层标量")
    func cBoundaryAcceptsConstantEnum() throws {
        let module = try checkedModule(
            """
            [颜色]
            红: I32 = 1
            绿: I32 = 2

            [[颜色::impl Raw]]

            [libc::foreign]
            toupper: (颜色,) -> (颜色,)
            optind: 颜色
            apply: (颜色, (颜色,) -> (颜色,),) -> (颜色,)

            [api::export]
            取色::c = 取色
            配置::c = 配置

            取色::func(c: 颜色,) -> (颜色,):
                return c

            回色::func(a: 颜色,) -> (颜色,):
                return a

            用回调::func() -> (颜色,):
                return unsafe apply(红, 回色)

            [配置::given]
            当前: 颜色 = 红

            main::func() -> ():
                return
            """,
            fileName: "api.pini")
        let checker = TypeChecker()
        let errors = checker.checkCollecting(module: module, foreignConstantFailures: [:])
        #expect(errors.isEmpty)
        checker.typeInference.environment?.persistAcrossScopesForCodegen = true
        let ir = try IRLowerer.lower(
            module: module, typeInference: checker.typeInference, foreignConstants: [])
        #expect(ir.foreigns.contains { block in
            block.funcs.contains { $0.name == "toupper" && $0.params == [.i32] && $0.returnType == .i32 }
        })
        #expect(ir.foreigns.contains { block in
            block.data.contains { $0.name == "optind" && $0.type == .i32 }
        })
        #expect(ir.export?.storages.first?.fields.first?.type == .i32)
        let header = try CHeaderBackend().emit(module: ir)
        #expect(header.contains("int32_t"))
    }

    @Test("C 边界按 Raw 与表示判据拒绝常量枚举与聚合指针")
    func cBoundaryRejections() throws {
        let missingRaw = try typeErrors(
            """
            [颜色]
            红: I32 = 1

            [libc::foreign]
            toupper: (颜色,) -> (颜色,)
            """)
        #expect(missingRaw.map(\.diagnosticCode) == ["E4-028"])

        let exportMissingRaw = try typeErrors(
            """
            [颜色]
            红: I32 = 1

            [api::export]
            取色::c = 取色

            取色::func(c: 颜色,) -> (I32,):
                return c as I32
            """, fileName: "api.pini")
        #expect(exportMissingRaw.map(\.diagnosticCode) == ["E4-026"])

        let rawStructPointer = try typeErrors(
            """
            (点)
            x: I32 = 0

            [[点::impl Raw]]

            用点::func(p: *点,) -> (I32,):
                return 0
            """)
        #expect(rawStructPointer.map(\.diagnosticCode) == ["E4-001"])
        guard case .mismatch(_, let got, _)? = rawStructPointer.first else {
            Issue.record("期望指针目标不匹配，实际 \(String(describing: rawStructPointer.first))")
            return
        }
        #expect(got.key == "E4-001_r06")

        let boolCallback = try typeErrors(
            """
            [开关]
            开: Bool = true
            关: Bool = false

            [[开关::impl Raw]]

            [libc::foreign]
            apply: (开关, (开关,) -> (开关,),) -> (开关,)
            """)
        #expect(boolCallback.map(\.diagnosticCode) == ["E4-032"])

        let enumMacro = try typeErrors(
            """
            [颜色]
            红: I32 = 1

            [[颜色::impl Raw]]

            [libc::foreign]
            N::macro: 颜色
            """)
        #expect(enumMacro.map(\.diagnosticCode) == ["E4-045"])
    }

    @Test("常量枚举跨外来调用、指针读写与数据符号按底层标量运行")
    func runtimeForeignAndPointer() throws {
        let source = """
            [颜色]
            红: I32 = 1
            绿: I32 = 2

            [字节]
            小写: I32 = 97
            大写: I32 = 98

            [[颜色::impl Raw]]
            [[字节::impl Raw]]

            [libc::foreign]
            toupper: (字节,) -> (字节,)
            optind: 颜色

            main::func() -> ():
                print(unsafe toupper(小写) as I32)
                print(unsafe optind)
                var c: 颜色 = .绿
                let p: *颜色 = unsafe (&c)
                print(unsafe load(p) as I32)
                unsafe store(p, 红)
                print(c as I32)
                return
            """
        #expect(try 跑(source) == ["65", "红", "2", "1"])
    }
}
