import Testing
import PiniHost
import PiniSemantics
import PiniSyntax

/// 指针实例创建：`&` 只在 unsafe 上下文成立，目标限白名单，object 与含 object 复合类型一律拒。
struct PointerInstanceTests: Sendable {

    private func 检查(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    private func 首条不匹配(_ errors: [TypeError]) -> (expected: String, got: String)? {
        guard case .mismatch(let expected, let got, _) = errors.first else { return nil }
        return (expected.key, got.key)
    }

    @Test("取址放行：标量、常量枚举、嵌套指针、形参与外部数据符号")
    func 取址放行() throws {
        let errors = try 检查(
            """
            [颜色]
            红: I32 = 1

            [[颜色::impl Raw]]

            [libc::foreign]
            errno::readonly: I64

            取址::unsafe() -> (*I32,):
                var 数: I32 = 3
                return &数

            取参::func(参: I64,) -> (I64,):
                let p = unsafe (&参)
                return unsafe load(p)

            main::func() -> ():
                var 值: I64 = 7
                var 色: 颜色 = 颜色.红
                var 指针: *I32 = unsafe 取址()
                let _甲 = unsafe (&值)
                let _乙 = unsafe (&色)
                let _丙 = unsafe (&指针)
                let _丁 = unsafe (&errno)
                print(unsafe load(_乙))
                return
            """
        )
        #expect(errors.isEmpty)
    }

    @Test("直接 object 目标按 ARC 隔离拒绝")
    func 直接对象拒绝() throws {
        let errors = try 检查(
            """
            {盒}
            值: I32 = 7

            main::func() -> ():
                var 盒体 = 盒()
                let _针 = unsafe (&盒体)
                return
            """
        )
        #expect(errors.map(\.diagnosticCode) == ["E4-001"])
        #expect(首条不匹配(errors)?.expected == "E4-001_t15")
        #expect(首条不匹配(errors)?.got == "E4-001_r05")
    }

    @Test("含 object 的复合类型按 ARC 隔离拒绝")
    func 含对象复合拒绝() throws {
        let 包装 = try 检查(
            """
            {盒}
            值: I32 = 7

            (包装)
            内: 盒 = 盒()

            main::func() -> ():
                var 包 = 包装()
                let _针 = unsafe (&包)
                return
            """
        )
        #expect(首条不匹配(包装)?.got == "E4-001_r09")
        #expect(包装.first?.diagnosticCode == "E4-001")

        let 数组 = try 检查(
            """
            {盒}
            值: I32 = 7

            main::func() -> ():
                var 群: Array<盒> = [盒(),]
                let _针 = unsafe (&群)
                return
            """
        )
        #expect(首条不匹配(数组)?.got == "E4-001_r09")

        let 元组 = try 检查(
            """
            {盒}
            值: I32 = 7

            main::func() -> ():
                var 合 = (盒(), 1)
                let _针 = unsafe (&合)
                return
            """
        )
        #expect(首条不匹配(元组)?.got == "E4-001_r09")

        let 可选 = try 检查(
            """
            {盒}
            值: I32 = 7

            main::func() -> ():
                var 可: ?盒 = .some(盒())
                let _针 = unsafe (&可)
                return
            """
        )
        #expect(首条不匹配(可选)?.got == "E4-001_r09")
        #expect(可选.first?.diagnosticCode == "E4-001")

        let 结果 = try 检查(
            """
            {盒}
            值: I32 = 7

            main::func() -> ():
                var 结: ^盒 = .ok(盒())
                let _针 = unsafe (&结)
                return
            """
        )
        #expect(首条不匹配(结果)?.got == "E4-001_r09")

        let 泛型 = try 检查(
            """
            {盒}
            值: I32 = 7

            [格子<T>::struct]
            值: T

            main::func() -> ():
                var 格: 格子<盒> = 格子<盒>()
                let _针 = unsafe (&格)
                return
            """
        )
        #expect(首条不匹配(泛型)?.got == "E4-001_r09")
    }

    @Test("字符串与未落地聚合目标按既有理由拒绝")
    func 既有目标规则拒绝() throws {
        let 字符串 = try 检查(
            """
            main::func() -> ():
                var 文 = "hi"
                let _针 = unsafe (&文)
                return
            """
        )
        #expect(字符串.first?.diagnosticCode == "E4-001")
        #expect(首条不匹配(字符串)?.got == "E4-028_r06")

        let 聚合 = try 检查(
            """
            (点)
            x: I32 = 0

            [[点::impl Raw]]

            main::func() -> ():
                var 点值 = 点()
                let _针 = unsafe (&点值)
                return
            """
        )
        #expect(首条不匹配(聚合)?.got == "E4-001_r06")
    }

    @Test("非变量操作数与 unsafe 外取址在语义层拒绝")
    func 操作数与上下文拒绝() throws {
        let 表达式 = try 检查(
            """
            main::func() -> ():
                let _针 = unsafe &(1 + 2)
                return
            """
        )
        #expect(表达式.map(\.diagnosticCode) == ["E4-001"])
        #expect(首条不匹配(表达式)?.got == "E4-001_t41")

        let 成员 = try 检查(
            """
            (点)
            x: I32 = 1

            main::func() -> ():
                var 点值 = 点()
                let _针 = unsafe &点值.x
                return
            """
        )
        #expect(成员.map(\.diagnosticCode) == ["E4-001"])
        #expect(首条不匹配(成员)?.got == "E4-001_t41")

        let 非安全 = try 检查(
            """
            main::func() -> ():
                var 值: I32 = 1
                let _针 = &值
                return
            """
        )
        #expect(非安全.map(\.diagnosticCode) == ["E4-001"])
        #expect(首条不匹配(非安全)?.got == "E4-001_t29")
    }

    @Test("局部指针标注仍按声明级判据拒绝 object")
    func 局部标注拒绝() throws {
        let errors = try 检查(
            """
            {盒}
            值: I32 = 7

            main::func() -> ():
                var _针: *盒 = nil
                return
            """
        )
        #expect(errors.contains { $0.diagnosticCode == "E4-001" })
        #expect(errors.contains { 首条不匹配([$0])?.got == "E4-001_r05" })
    }
}
