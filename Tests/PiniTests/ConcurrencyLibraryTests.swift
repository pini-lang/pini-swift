import Foundation
import Testing
import PiniBackendLLVM
import PiniHost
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
                let 道 = Chan<I32>(capacity = 2)
                print(道.trySend(1))
                print(道.trySend(2))
                print(道.trySend(3))
                print(道.len())
                match 道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                道.close()
                道.close()
                print(道.isClosed())
                print(道.trySend(4))
                match 道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                match 道.recv():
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
                let 道 = Chan<I32>()
                match 道.recvWithin(ms = 0):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 满 = Chan<I32>(capacity = 1)
                满.send(1)
                match 满.sendWithin(value = 2, ms = 0):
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
            阻塞收|func(道: Chan<I32>,) => (I32,):
                match 道.recv():
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        if isCancel(e):
                            return err(MessageError("cancelled"))
                        return err(e)

            main|func() -> ():
                let 道 = Chan<I32>()
                let 手 = 阻塞收(道 = 道)
                sleep(20)
                手.cancel()
                match wait 手:
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 慢 = 阻塞收(道 = 道)
                match joinWithin(慢, 20):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                let 常 = 阻塞收(道 = 道)
                let 发 = 发一(道 = 道)
                match wait 常:
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                wait 发
                return

            发一|func(道: Chan<I32>,) => ():
                sleep(20)
                道.send(9)
                return
            """)
        #expect(输出 == ["true", "true", "9"])
    }

    @Test("结构体元素跨任务与失败发送不消费")
    func 结构体元素与份额回退() throws {
        let 输出 = try 跑(
            """
            (信)
            名: String = ""
            数: I32 = 0

            送|func(道: Chan<信>,) => ():
                var a = 信()
                a.名 = "阿平"
                a.数 = 7
                match 道.send(a):
                    case .ok(v,):
                        print("sent")
                    case .err(e,):
                        print("bad")
                道.close()
                match 道.send(a):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                return

            main|func() -> ():
                let 道 = Chan<信>()
                let 手 = 送(道 = 道)
                wait 手
                match 道.recv():
                    case .ok(v,):
                        print(v.名)
                        print(v.数)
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
                let 甲 = Chan<String>()
                let 乙 = Chan<String>()
                乙.send("乙")
                甲.send("甲")
                match select([甲, 乙], 50):
                    case .ok(v,):
                        print(v.0)
                        match v.1:
                            case .some(s,):
                                print(s)
                            case .none:
                                print("none")
                    case .err(e,):
                        print("err")
                甲.close()
                乙.close()
                甲.recv()
                乙.recv()
                match select([甲, 乙], 50):
                    case .ok(v,):
                        print(v.0)
                        match v.1:
                            case .some(s,):
                                print(s)
                            case .none:
                                print("none")
                    case .err(e,):
                        print("err")
                let 空 = Chan<I32>()
                match select([空], 0):
                    case .ok(v,):
                        print("unexpected")
                    case .err(e,):
                        print(isCancel(e))
                return
            """)
        #expect(输出 == ["0", "甲", "0", "none", "true"])
    }

    @Test("条件变量限时等待与唤醒")
    func 条件变量等待() throws {
        let 输出 = try 跑(
            """
            等|func(m: Mutex, cv: Condvar,) => ():
                m.withLock(func () -> ():
                    capture m
                    capture cv
                    cv.wait(mutex = m)
                )
                print("woke")
                return

            main|func() -> ():
                let m = Mutex()
                let cv = Condvar()
                let f = 等(m = m, cv = cv)
                sleep(20)
                m.withLock(func () -> ():
                    capture m
                    capture cv
                    print(cv.waitWithin(mutex = m, ms = 0))
                    print(cv.waitWithin(mutex = m, ms = 10))
                    cv.notifyAll()
                )
                wait f
                print(cv.waitWithin(mutex = m, ms = -5))
                return
            """)
        #expect(输出 == ["false", "false", "woke", "false"])
    }

    @Test("元素含 object 在类型标注与发送实参处报 E4-054")
    func 元素边界诊断() throws {
        let 标注 = try 诊断(
            """
            {物}
            值: I32 = 0

            (盒)
            物: 物 = 物()

            main|func() -> ():
                let a = Chan<物>()
                let b = Chan<盒>()
                let c = Chan<[物,]>(capacity = 1)
                return
            """)
        #expect(标注 == ["E4-054", "E4-054", "E4-054"])
        let 实参 = try 诊断(
            """
            {物}
            值: I32 = 0

            main|func() -> ():
                let c = Chan()
                c.send(物())
                return
            """)
        #expect(实参 == ["E4-054"])
    }

    @Test("LLVM 发射按需声明通道与条件变量符号")
    func 发射器按需声明() throws {
        let 同步 = try 发射(
            """
            main|func() -> ():
                let 道 = Chan<I32>(capacity = 1)
                道.send(1)
                match 道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        print("err")
                道.close()
                let 二 = Chan<I32>()
                match select([道, 二], 10):
                    case .ok(v,):
                        print(v.0)
                    case .err(e,):
                        print("err")
                let m = Mutex()
                let cv = Condvar()
                m.withLock(func () -> ():
                    capture m
                    capture cv
                    print(cv.waitWithin(mutex = m, ms = 1))
                )
                return
            """)
        for 声明 in [
            "declare ptr @pini_chan_create(i32, i32, i32)",
            "declare i32 @pini_chan_send(ptr, ptr, i32, ptr)",
            "declare i32 @pini_cond_timedwait(i64, i64, i32)",
        ] {
            #expect(同步.contains(声明), "缺声明：\(声明)")
        }
        let 净 = try 发射(
            """
            main|func() -> ():
                print("ok")
                return
            """)
        #expect(!净.contains("pini_chan_"))
        #expect(!净.contains("pini_cond_"))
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
        产|func(道: Chan<String>,) => ():
            道.send("甲")
            道.send("乙")
            道.close()
            return

        main|func() -> ():
            let 道 = Chan<String>(capacity = 1)
            let 手 = 产(道 = 道)
            while true:
                match 道.recv():
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        break
            wait 手
            let m = Mutex()
            let cv = Condvar()
            m.withLock(func () -> ():
                capture m
                capture cv
                print(cv.waitWithin(mutex = m, ms = 0))
            )
            print(道.isClosed())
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
}
