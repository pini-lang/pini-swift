import PiniIR
import PiniSemantics
import PiniSyntax
import PiniHost
import Testing

/// 型值窄口：`Type`、`T: Type`、`<T>` 类型值绑定、`@members`、`@field` 与语义期 `unroll` 展开。
struct TypeValueSemanticsTests: Sendable {

    private func 模块(_ source: String, fileName: String = "typevalue.pini") throws -> Module {
        let lexer = Lexer(source: source, fileName: fileName)
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: fileName)
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return module
    }

    private func 错误码(_ source: String) throws -> [String] {
        let module = try 模块(source)
        let errors = TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
        return errors.map(\.diagnosticCode)
    }

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/typevalue.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    private static let 点定义 = """
        [点::struct]
        x: I32 = 0
        y: I32 = 0

        """

    private static let 双写法字段相等 = """
        字段相等::func(T: Type, a: T, b: T,) -> (Bool,):
            unroll (名,) in @members(T):
                if @field(a, 名) != @field(b, 名):
                    return false
            return true

        字段相等二::func<T>(a: T, b: T,) -> (Bool,):
            unroll (名,) in @members(T):
                if @field(a, 名) != @field(b, 名):
                    return false
            return true

        """

    @Test func 局部变量遮蔽同名类型不按类型值判() throws {
        let source = Self.点定义 + """
            main::func() -> ():
                let 点: I32 = 1
                print(点 + 1)
                return
            """
        #expect(try 错误码(source).isEmpty)
    }

    @Test func 双写法字段相等检查与运行一致() throws {
        let source = Self.点定义 + Self.双写法字段相等 + """
            main::func() -> ():
                let p: 点 = 点()
                let q: 点 = 点()
                print(字段相等(T = 点, a = p, b = q))
                print(字段相等二<点>(a = p, b = q))
                return

            """
        #expect(try 错误码(source).isEmpty)
        #expect(try 跑(source) == ["true", "true"])
    }

    @Test func 枚举用例名表与类型值转发() throws {
        let source = """
            [颜色::enum]
            红: U8 = 1
            绿: U8 = 2
            蓝: U8 = 4

            成员数::func(T: Type,) -> (I32,):
                var 数: I32 = 0
                unroll (名,) in @members(T):
                    数 = 数 + 1
                return 数

            转发::func(T: Type,) -> (I32,):
                return 成员数(T = T)

            用例名表::func(T: Type,) -> (Array<String>,):
                var 名: Array<String> = Array<String>()
                unroll (用例,) in @members(T):
                    名 = 名.append(用例)
                return 名

            main::func() -> ():
                print(成员数(T = 颜色))
                print(转发(T = 颜色))
                let 表: Array<String> = 用例名表(T = 颜色)
                print(len(表))
                return

            """
        #expect(try 错误码(source).isEmpty)
        #expect(try 跑(source) == ["3", "3", "3"])
    }

    @Test func 对象字段表与按名取字段() throws {
        let source = """
            [计数器::object]
            值: I32 = 0
            名: String = "号"

            字段和::func(T: Type, a: T,) -> (I32,):
                unroll (名,) in @members(T):
                    if @field(a, 名) == 0:
                        return 1
                return 0

            读值::func(对象: 计数器,) -> (I32,):
                return @field(对象, "值")

            main::func() -> ():
                let 计: 计数器 = 计数器()
                print(读值(对象 = 计))
                return

            """
        #expect(try 错误码(source).isEmpty)
        #expect(try 跑(source) == ["0"])
    }

    @Test func 既有字节语法与给定块构造保持原义() throws {
        let source = """
            [点::struct]
            x: I32 = 0

            [[点::impl]]
            零点::own() -> (点,):
                return 点()

            取点::func() -> (点,):
                return 点.零点()

            main::func() -> ():
                let 原点: 点 = 取点()
                print(原点.x)
                return

            """
        #expect(try 错误码(source).isEmpty)
        #expect(try 跑(source) == ["0"])
    }

    @Test func 类型值运行期位报E4057() throws {
        let source = Self.点定义 + """
            main::func() -> ():
                let t: Type = 点
                print(t)
                return

            """
        let codes = try 错误码(source)
        #expect(codes.contains("E4-057"))
    }

    @Test func 编译期形参实参非类型值报E4058() throws {
        let source = """
            成员数::func(T: Type,) -> (I32,):
                return 1

            错传::func(x: I32,) -> (I32,):
                return 成员数(T = x)

            """
        let codes = try 错误码(source)
        #expect(codes.contains("E4-058"))
    }

    @Test func 成员表越界使用与实参不合法报E4059E4060E4061() throws {
        let 越界 = """
            取成员::func(T: Type,) -> (Array<String>,):
                return @members(T)

            """
        #expect(try 错误码(越界).contains("E4-059"))

        let 非类型值 = """
            标量成员::func(x: I32,) -> ():
                unroll (名,) in @members(x):
                    print(名)
                return

            """
        #expect(try 错误码(非类型值).contains("E4-060"))

        let 无成员表 = """
            标量成员::func() -> ():
                unroll (名,) in @members(I32):
                    print(名)
                return

            """
        #expect(try 错误码(无成员表).contains("E4-061"))

        let 零成员 = """
            [空::struct]

            空遍历::func() -> ():
                unroll (名,) in @members(空):
                    print(名)
                return

            """
        #expect(try 错误码(零成员).contains("E4-061"))
    }

    @Test func 按名取字段三条拒绝路径与实参计数() throws {
        let 缺字段 = Self.点定义 + """
            错字段::func(a: 点,) -> (I32,):
                return @field(a, "z")

            """
        #expect(try 错误码(缺字段).contains("E4-063"))

        let 非编译期名 = """
            main::func() -> ():
                let 名: String = "x"
                let 值: I32 = @field(1, 名)
                print(值)
                return

            """
        #expect(try 错误码(非编译期名).contains("E4-062"))

        let 非结构接收者 = """
            main::func() -> ():
                print(@field("abc", "x"))
                return

            """
        #expect(try 错误码(非结构接收者).contains("E4-064"))

        let 未知内建 = """
            main::func() -> ():
                print(@foo(1))
                return

            """
        #expect(try 错误码(未知内建).contains("E4-065"))

        let 实参计数 = Self.点定义 + """
            少一参::func(a: 点,) -> (I32,):
                return @field(a)

            """
        #expect(try 错误码(实参计数).contains("E4-066"))
    }

    @Test func 展开诊断沿用E3码() throws {
        let 非字面量 = """
            main::func() -> ():
                let 表: Array<I32> = [1, 2]
                unroll (值,) in 表:
                    print(值)
                return

            """
        #expect(try 错误码(非字面量).contains("E3-014"))

        let 空表 = """
            main::func() -> ():
                unroll (值,) in []:
                    print(值)
                return

            """
        #expect(try 错误码(空表).contains("E3-017"))

        let 分量不符 = """
            main::func() -> ():
                unroll (甲, 乙,) in [(1,),]:
                    print(甲)
                return

            """
        #expect(try 错误码(分量不符).contains("E3-015"))

        let 重名 = """
            main::func() -> ():
                unroll (名,) in @members(I32):
                    print(名)
                return

            """
        #expect(try 错误码(重名).contains("E4-061"))
    }

    @Test func expand打印展开后的源码() throws {
        let source = Self.点定义 + Self.双写法字段相等 + """
            main::func() -> ():
                let p: 点 = 点()
                let q: 点 = 点()
                print(字段相等(T = 点, a = p, b = q))
                return

            """
        let module = try FrontEnd.parse(source: source, fileName: "expand.pini")
        let checker = TypeChecker()
        let errors = checker.checkCollecting(module: module, foreignConstantFailures: [:])
        #expect(errors.isEmpty)
        let expanded = checker.elaboratedModule ?? module
        let text = Printer.print(module: expanded)
        #expect(!text.contains("unroll"))
        #expect(!text.contains("@members"))
        #expect(text.contains("@field(a, \"x\")"))
        #expect(text.contains("字段相等__tv_点"))
    }
}
