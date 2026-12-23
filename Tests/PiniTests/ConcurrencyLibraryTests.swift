import Foundation
import Testing
import PiniBackendLLVM
@testable import PiniHost
import PiniIR
import PiniSemantics
import PiniSyntax

/// 通道与条件变量：语法检查、解释执行、取消唤醒、元素边界与 LLVM 声明。
struct ConcurrencyLibraryTests: Sendable, PiniSourceLowering {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/concurrency.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    private func 发射(_ source: String) throws -> String {
        let module = try lowered(source, fileName: "/tmp/concurrency.pini")
        return try IREmitter().emit(module: module)
    }

    private func 诊断(_ source: String) throws -> [String] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        let errors = TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
        return errors.map { ($0 as any DiagnosticProviding).diagnosticCode as String }
    }

    @Test("通道收发、有界与关闭排空")
    func 通道收发与关闭() throws {
        let 输出 = try 跑(
            """
            main|func() -> ():
                let 信道 = Chan<I32>(capacity = 2)
                print(信道.trySend(1))
                print(信道.trySend(2))
                print(信道.trySend(3))
                print(信道.len())
                match 信道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                信道.close()
                信道.close()
                print(信道.isClosed())
                print(信道.trySend(4))
                match 信道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                match 信道.recv():
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                return
            """)
        #expect(输出 == ["true", "true", "false", "2", "1", "true", "false", "2", "false"])
    }

    @Test("零毫秒时限只试一次并答取消错")
    func 零毫秒时限() throws {
        let 输出 = try 跑(
            """
            main|func() -> ():
                let 信道 = Chan<I32>()
                match 信道.recvWithin(ms = 0):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 满信道 = Chan<I32>(capacity = 1)
                满信道.send(1)
                match 满信道.sendWithin(value = 2, ms = 0):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                return
            """)
        #expect(输出 == ["true", "true"])
    }

    @Test("取消唤醒阻塞接收与限时归约")
    func 取消唤醒阻塞接收() throws {
        let 输出 = try 跑(
            """
            阻塞接收|func(信道: Chan<I32>,) => (I32,):
                match 信道.recv():
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        if isCancel(e):
                            return err(MessageError("cancelled"))
                        return err(e)

            main|func() -> ():
                let 信道 = Chan<I32>()
                let 任务 = 阻塞接收(信道 = 信道)
                sleep(20)
                任务.cancel()
                match wait 任务:
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 慢任务 = 阻塞接收(信道 = 信道)
                match joinWithin(慢任务, 20):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 常任务 = 阻塞接收(信道 = 信道)
                let 发送任务 = 发送一条(信道 = 信道)
                match wait 常任务:
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                wait 发送任务
                return

            发送一条|func(信道: Chan<I32>,) => ():
                sleep(20)
                信道.send(9)
                return
            """)
        #expect(输出 == ["true", "true", "9"])
    }

    @Test("结构体元素跨任务与失败发送不消费")
    func 结构体元素与份额回退() throws {
        let 输出 = try 跑(
            """
            (消息)
            名字: String = ""
            数值: I32 = 0

            发送消息|func(信道: Chan<消息>,) => ():
                var 内容 = 消息()
                内容.名字 = "阿平"
                内容.数值 = 7
                match 信道.send(内容):
                    case .ok(v,):
                        print("sent")
                    case .err(e,):
                        print("bad")
                信道.close()
                match 信道.send(内容):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                return

            main|func() -> ():
                let 信道 = Chan<消息>()
                let 任务 = 发送消息(信道 = 信道)
                wait 任务
                match 信道.recv():
                    case .ok(v,):
                        print(v.名字)
                        print(v.数值)
                    case .err(e,):
                        print("err")
                return
            """)
        #expect(输出 == ["sent", "false", "阿平", "7"])
    }

    @Test("select 下标最小与关闭排空与超时")
    func 多路等待() throws {
        let 输出 = try 跑(
            """
            main|func() -> ():
                let 第一信道 = Chan<String>()
                let 第二信道 = Chan<String>()
                第二信道.send("乙")
                第一信道.send("甲")
                match select([第一信道, 第二信道], 50):
                    case .ok(v,):
                        print(v.0)
                        match v.1:
                            case .some(文本,):
                                print(文本)
                            case .none:
                                print("none")
                    case .err(e,):
                        print("err")
                第一信道.close()
                第二信道.close()
                第一信道.recv()
                第二信道.recv()
                match select([第一信道, 第二信道], 50):
                    case .ok(v,):
                        print(v.0)
                        match v.1:
                            case .some(文本,):
                                print(文本)
                            case .none:
                                print("none")
                    case .err(e,):
                        print("err")
                let 空信道 = Chan<I32>()
                match select([空信道], 0):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 空表: Array<Chan<I32>> = []
                match select(空表, 10):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                return
            """)
        #expect(输出 == ["0", "甲", "0", "none", "true", "false"])
    }

    @Test("条件变量限时等待与唤醒")
    func 条件变量等待() throws {
        let 输出 = try 跑(
            """
            等待者|func(锁: Mutex, 条件: Condvar,) => ():
                锁.withLock(func () -> ():
                    capture 锁
                    capture 条件
                    条件.wait(mutex = 锁)
                )
                print("woke")
                return

            main|func() -> ():
                let 锁 = Mutex()
                let 条件 = Condvar()
                let 任务 = 等待者(锁 = 锁, 条件 = 条件)
                sleep(20)
                锁.withLock(func () -> ():
                    capture 锁
                    capture 条件
                    print(条件.waitWithin(mutex = 锁, ms = 0))
                    print(条件.waitWithin(mutex = 锁, ms = 10))
                    条件.notifyAll()
                )
                wait 任务
                print(条件.waitWithin(mutex = 锁, ms = -5))
                return
            """)
        #expect(输出 == ["false", "false", "woke", "false"])
    }

    @Test("元素含 object 在类型标注与发送实参处报 E4-054")
    func 元素边界诊断() throws {
        let 标注 = try 诊断(
            """
            {物件}
            数值: I32 = 0

            (盒子)
            载荷: 物件 = 物件()

            main|func() -> ():
                let a = Chan<物件>()
                let b = Chan<盒子>()
                let c = Chan<[物件,]>(capacity = 1)
                return
            """)
        #expect(标注 == ["E4-054", "E4-054", "E4-054"])
        let 实参 = try 诊断(
            """
            {物件}
            数值: I32 = 0

            main|func() -> ():
                let c = Chan()
                c.send(物件())
                return
            """)
        #expect(实参 == ["E4-054"])
    }

    @Test("LLVM 发射按需声明通道与条件变量符号")
    func 发射器按需声明() throws {
        let 同步程序 = try 发射(
            """
            main|func() -> ():
                let 信道 = Chan<I32>(capacity = 1)
                信道.send(1)
                match 信道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                信道.close()
                let 第二信道 = Chan<I32>()
                match select([信道, 第二信道], 10):
                    case .ok(v,):
                        print(v.0)
                    case .err(e,):
                        print("err")
                let 锁 = Mutex()
                let 条件 = Condvar()
                锁.withLock(func () -> ():
                    capture 锁
                    capture 条件
                    print(条件.waitWithin(mutex = 锁, ms = 1))
                )
                return
            """)
        for 声明 in [
            "declare ptr @pini_chan_create(i32, i32, i32)",
            "declare i32 @pini_chan_send(ptr, ptr, i32, ptr)",
            "declare i32 @pini_cond_timedwait(i64, i64, i32)",
        ] {
            #expect(同步程序.contains(声明), "缺声明：\(声明)")
        }
        let 干净程序 = try 发射(
            """
            main|func() -> ():
                print("ok")
                return
            """)
        #expect(!干净程序.contains("pini_chan_"))
        #expect(!干净程序.contains("pini_cond_"))
    }

    @Test("通道与条件变量在宿主两通道输出逐字节一致")
    func 双通道输出一致() throws {
        let cli = PiniTestEnvironment.cliPath()
        let llvm = PiniTestEnvironment.llvmBinDirectory()
        guard PiniTestEnvironment.requireToolchain(
            available: cli != nil && llvm != nil, missing: "PINI_CLI_BIN/PINI_LLVM_BIN"
        ) else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "chan")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("prog.pini")
        try """
        发送者|func(信道: Chan<String>,) => ():
            信道.send("甲")
            信道.send("乙")
            信道.close()
            return

        main|func() -> ():
            let 信道 = Chan<String>(capacity = 1)
            let 任务 = 发送者(信道 = 信道)
            while true:
                match 信道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        break
            wait 任务
            let 锁 = Mutex()
            let 条件 = Condvar()
            锁.withLock(func () -> ():
                capture 锁
                capture 条件
                print(条件.waitWithin(mutex = 锁, ms = 0))
            )
            print(信道.isClosed())
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 解释 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run", 脚本.path], cwd: 目录)
        let 发射 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
        #expect(解释.status == 0, "解释通道失败：\(解释.stderr.prefix(200))")
        #expect(发射.status == 0, "LLVM 通道失败：\(发射.stderr.prefix(200))")
        #expect(解释.stdout == 发射.stdout)
        #expect(解释.stdout == "甲\n乙\nfalse\ntrue\n")
    }

    /// 检查期收集 await / wait 位置类诊断码（E6-009 / E6-010），其余诊断不参与计数。
    private func 位置诊断码(_ source: String) throws -> [String] {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let parsed = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard parsed.errors.isEmpty else { throw parsed.errors[0] }
        let module = try FrontEnd.passes(module: parsed.module)
        try SemanticAnalyzer().analyze(module: module)
        let errors = TypeChecker().checkCollecting(module: module, foreignConstantFailures: [:])
        return errors.map { ($0 as any DiagnosticProviding).diagnosticCode }
            .filter { $0 == "E6-009" || $0 == "E6-010" }
    }

    @Test("await/wait 的上下文与位置在检查期即报 E6-009 / E6-010")
    func 位置诊断检查期拦截() throws {
        let 同步体await = try 位置诊断码(
            """
            f|func() => (I32,):
                return ok(1)

            g|func() -> (I32,):
                match await f():
                    case .ok(v,):
                        return v
                    case .err(e,):
                        return 0

            main|func() -> ():
                return
            """)
        #expect(同步体await == ["E6-009"])
        let 异步体wait = try 位置诊断码(
            """
            f|func() => (I32,):
                return ok(1)

            g|func() => (I32,):
                match wait f():
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        return err(e)

            main|func() -> ():
                return
            """)
        #expect(异步体wait == ["E6-009"])
        let 嵌套await = try 位置诊断码(
            """
            f|func() => (I32,):
                return ok(1)

            g|func() => (I32,):
                if true:
                    let r = await f()
                    match r:
                        case .ok(v,):
                            return ok(v)
                        case .err(e,):
                            return err(e)
                return ok(0)

            main|func() -> ():
                return
            """)
        #expect(嵌套await == ["E6-010"])
        let 闭包不继承 = try 位置诊断码(
            """
            f|func() => (I32,):
                return ok(1)

            g|func() => (I32,):
                let h = func () -> (I32,):
                    match await f():
                        case .ok(v,):
                            return v
                        case .err(e,):
                            return 0
                return ok(h())

            main|func() -> ():
                return
            """)
        #expect(闭包不继承 == ["E6-009"])
        let 合法形态 = try 位置诊断码(
            """
            f|func() => (I32,):
                return ok(1)

            g|func() => (I32,):
                await f()
                let a = await f()
                match await f():
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        return err(e)

            main|func() -> ():
                match wait g():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print(e)
                return
            """)
        #expect(合法形态.isEmpty)
    }

    @Test("check 命令对越界 await 报 E6-010 并非零退出")
    func 检查命令拦截位置诊断() throws {
        let cli = PiniTestEnvironment.cliPath()
        guard PiniTestEnvironment.requireToolchain(
            available: cli != nil, missing: "PINI_CLI_BIN"
        ) else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "await-check")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("bad-await.pini")
        try """
        f|func() => (I32,):
            return ok(1)

        g|func() => (I32,):
            if true:
                let r = await f()
                match r:
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        return err(e)
            return ok(0)

        main|func() -> ():
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 结果 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["check", 脚本.path], cwd: 目录)
        #expect(结果.status != 0, "check 应拒绝越界 await")
        #expect(结果.stderr.contains("E6-010"), "应报 E6-010：\(结果.stderr.prefix(200))")
        #expect(!结果.stdout.contains("检查通过"))
    }

    @Test("显式零或负容量在宿主两通道都走陷阱")
    func 零容量陷阱() throws {
        let cli = PiniTestEnvironment.cliPath()
        let llvm = PiniTestEnvironment.llvmBinDirectory()
        guard PiniTestEnvironment.requireToolchain(
            available: cli != nil && llvm != nil, missing: "PINI_CLI_BIN/PINI_LLVM_BIN"
        ) else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "chan-cap")
        defer { try? FileManager.default.removeItem(at: 目录) }
        for 容量 in [0, -1] {
            let 脚本 = 目录.appendingPathComponent("cap\(容量).pini")
            try """
            main|func() -> ():
                let 信道 = Chan<I32>(capacity = \(容量))
                print(信道.trySend(1))
                return
            """.write(to: 脚本, atomically: true, encoding: .utf8)
            let 解释 = try PiniTestEnvironment.runCLI(
                cli, arguments: ["run", 脚本.path], cwd: 目录)
            let 发射 = try PiniTestEnvironment.runCLI(
                cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
            #expect(解释.status != 0, "解释通道对容量 \(容量) 应走陷阱")
            #expect(发射.status != 0, "LLVM 通道对容量 \(容量) 应走陷阱")
            #expect(!解释.stdout.contains("true"), "解释通道不应把非正容量当无界通道")
            #expect(!发射.stdout.contains("true"), "LLVM 通道不应把非正容量当无界通道")
        }
    }

    @Test("空通道表 select 两通道同答非取消 err")
    func 空表多路等待() throws {
        let cli = PiniTestEnvironment.cliPath()
        let llvm = PiniTestEnvironment.llvmBinDirectory()
        guard PiniTestEnvironment.requireToolchain(
            available: cli != nil && llvm != nil, missing: "PINI_CLI_BIN/PINI_LLVM_BIN"
        ) else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "select-empty")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("empty.pini")
        try """
        main|func() -> ():
            let 空表: Array<Chan<I32>> = []
            match select(空表, 10):
                case .ok(v,):
                    print("ok")
                case .err(e,):
                    print(isCancel(e))
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 解释 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run", 脚本.path], cwd: 目录)
        let 发射 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
        #expect(解释.status == 0, "解释通道失败：\(解释.stderr.prefix(200))")
        #expect(发射.status == 0, "LLVM 通道失败：\(发射.stderr.prefix(200))")
        #expect(解释.stdout == "false\n")
        #expect(发射.stdout == "false\n")
    }

    @Test("通道等待结束即注销取消回调")
    func 取消回调不累积() throws {
        let 未来 = FutureValue()
        let 信道 = ChanValue(capacity: 1)
        for _ in 0..<32 {
            if case .sent = 信道.send(.int(1), future: 未来, timeoutMs: -1, blocking: true) {
            } else {
                Issue.record("发送应成功")
            }
            if case .received = 信道.recv(future: 未来, timeoutMs: -1, blocking: true) {
            } else {
                Issue.record("接收应成功")
            }
        }
        #expect(未来.cancelHandlerCount == 0, "收发结束后不应残留取消回调")
        let 结果 = ChanValue.select([信道], timeoutMs: 0, future: 未来)
        if case .timeout = 结果 {
        } else {
            Issue.record("空通道 select 应超时")
        }
        #expect(未来.cancelHandlerCount == 0, "select 结束后不应残留取消回调")
    }
}
