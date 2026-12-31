import Foundation
import Testing
import PiniSemantics
import PiniSyntax

/// await/wait 操作数严格化：只收 Future，非 Future 报 E4-001；上下文与位置约束不变。
/// 另含 joinAll 直接消费在宿主两通道的端到端对照。
struct AwaitWaitStrictnessTests: Sendable, PiniSourceLowering {

    private func 类型错误(_ source: String) throws -> [TypeError] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        return TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
    }

    private func 错误码(_ source: String) throws -> [String] {
        try 类型错误(source).map(\.diagnosticCode)
    }

    @Test("wait 与 await 作用于 joinAll 结果报 E4-001")
    func 等待聚合结果报类型不匹配() throws {
        let 码 = try 错误码(
            """
            任务::func(_n: I32,) => (I32,):
                return ok(_n)

            同步::func() -> ():
                var 句柄 = 任务(1)
                var 结果 = joinAll([句柄])
                let 一等 = wait 结果
                let 直等 = wait joinAll([句柄])
                return

            异步::func() => ():
                var 句柄 = 任务(1)
                var 结果 = joinAll([句柄])
                let 一等 = await 结果
                return
            """)
        #expect(码 == ["E4-001", "E4-001", "E4-001"], "实得 \(码)")
    }

    @Test("wait 作用于标量、聚合与类型形参报 E4-001")
    func 等待非句柄值报类型不匹配() throws {
        let 码 = try 错误码(
            """
            等泛::func<T>(x: T,) -> ():
                let r = wait x
                return

            主::func() -> ():
                let a = wait 1
                let b = wait [1, 2]
                return
            """)
        #expect(码 == ["E4-001", "E4-001", "E4-001"], "实得 \(码)")
    }

    @Test("wait 作用于已知 Result 变量报 E4-001")
    func 等待已结算变量报类型不匹配() throws {
        let 码 = try 错误码(
            """
            主::func() -> ():
                let 已结算: Result<I32, ErrorValue> = ok(1)
                let r = wait 已结算
                return
            """)
        #expect(码 == ["E4-001"], "实得 \(码)")
    }

    @Test("上下文越界仍报 E6-009")
    func 上下文越界保持原码() throws {
        let 码 = try 错误码(
            """
            任务::func(_n: I32,) => (I32,):
                return ok(_n)

            同步::func() -> ():
                let r = await 任务(1)
                return

            异步::func() => ():
                var 句柄 = 任务(1)
                let r = wait 句柄
                return
            """)
        #expect(码 == ["E6-009", "E6-009"], "实得 \(码)")
    }

    @Test("合法 Future 操作数各形态通过检查")
    func 合法句柄各形态通过检查() throws {
        _ = try typeChecked(
            """
            任务::func(_n: I32,) => (I32,):
                return ok(_n * 2)

            (盒子)
            未来: Future<I32, ErrorValue>

            主::func() -> ():
                let 直呼 = wait 任务(1)
                let 标识 = 任务(2)
                let 再等 = wait 标识
                var 数组 = [任务(3), 任务(4)]
                let 取下标 = wait 数组[0]
                let 高阶 = func () -> (Future<I32, ErrorValue>,): return 任务(5)
                let 闭包调用 = wait 高阶()
                let 元组 = (任务(6), 7)
                let 取元组 = wait 元组.0
                let 盒 = 盒子()
                let 取成员 = wait 盒.未来
                print(直呼)
                print(再等)
                print(取下标)
                print(闭包调用)
                print(取元组)
                print(取成员)
                return

            异步::func() => (I32,):
                let 直呼 = await 任务(1)
                var 数组 = [任务(3), 任务(4)]
                let 取下标 = await 数组[0]
                let 盒 = 盒子()
                let 取成员 = await 盒.未来
                print(直呼)
                print(取下标)
                print(取成员)
                return ok(0)
            """, fileName: "/tmp/await-operand-forms.pini")
    }

    @Test("合法 Future 操作数各形态通过降载")
    func 合法句柄各形态通过降载() throws {
        _ = try lowered(
            """
            任务::func(_n: I32,) => (I32,):
                return ok(_n * 2)

            main::func() -> ():
                let 直呼 = wait 任务(1)
                let 标识 = 任务(2)
                let 再等 = wait 标识
                var 数组 = [任务(3), 任务(4)]
                let 取下标 = wait 数组[0]
                let 元组 = (任务(6), 7)
                let 取元组 = wait 元组.0
                let 收尾 = 再等
                return

            异步::func() => (I32,):
                let 直呼 = await 任务(1)
                var 数组 = [任务(3), 任务(4)]
                let 取下标 = await 数组[0]
                let 收尾 = 直呼
                return ok(0)
            """, fileName: "/tmp/await-operand-lowering.pini")
    }

    @Test("闭包调用返回 Future 时等待通过检查")
    func 闭包调用推断为句柄() throws {
        _ = try typeChecked(
            """
            任务::func(_n: I32,) => (I32,):
                return ok(_n * 2)

            主::func() -> ():
                let 高阶 = func () -> (Future<I32, ErrorValue>,): return 任务(5)
                let 闭包调用 = wait 高阶()
                print(闭包调用)
                return
            """, fileName: "/tmp/await-closure-operand.pini")
    }

    @Test("直达 joinAll 在宿主两通道输出一致")
    func 直达聚合两通道一致() throws {
        let cli = PiniTestEnvironment.cliPath()
        guard PiniTestEnvironment.requireToolchain(available: cli != nil, missing: "PINI_CLI_BIN")
        else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "joinall-direct")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("joinall.pini")
        try """
        双倍::func(_n: I32,) => (I32,):
            sleep(2)
            return ok(_n * 2)

        失败::func() => (I32,):
            return err(MessageError("坏了"))

        main::func() -> ():
            var 空 = joinAll([])
            match 空:
                case .ok(v,):
                    print(len(v))
                case .err(e,):
                    print(e)
            var a = 双倍(1)
            var b = 双倍(2)
            var 聚 = joinAll([a, b])
            match 聚:
                case .ok(v,):
                    print(v)
                case .err(e,):
                    print(e)
            var 坏 = 失败()
            var 折 = joinAll([a, 坏, b])
            match 折:
                case .ok(v,):
                    print(v)
                case .err(e,):
                    print(e)
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 解释 = try PiniTestEnvironment.runCLI(cli, arguments: ["run", 脚本.path], cwd: 目录)
        let 发射 = try PiniTestEnvironment.runCLI(cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
        #expect(解释.status == 0, "解释通道失败：\(解释.stderr.prefix(200))")
        #expect(发射.status == 0, "LLVM 通道失败：\(发射.stderr.prefix(200))")
        #expect(解释.stdout == 发射.stdout)
        #expect(发射.stdout == "0\n[2, 4]\n坏了\n")
    }
}
