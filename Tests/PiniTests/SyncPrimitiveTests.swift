import Foundation
import Testing
import PiniBackendLLVM
import PiniHost
import PiniIR
import PiniSyntax

/// 宿主同步原语：`withLock` 三段展开、锁互斥与释放、原子四法按需声明与双通道一致。
struct SyncPrimitiveTests: Sendable, PiniSourceLowering {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/sync.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    private func 发射(_ source: String) throws -> String {
        let module = try lowered(source, fileName: "/tmp/sync.pini")
        return try IREmitter().emit(module: module)
    }

    @Test("闭包各正常出口都在释锁前收口，defer 先于释锁展开")
    func 闭包各出口释锁与defer顺序() throws {
        let 输出 = try 跑(
            """
            main::func() -> ():
                let 锁 = Mutex()
                锁.withLock(func () -> ():
                    defer print("d1")
                    print("b1")
                    return
                )
                锁.withLock(func () -> ():
                    if true:
                        defer print("d2")
                        print("b2")
                        return
                    print("never")
                )
                print("after")
                return
            """)
        #expect(输出 == ["b1", "d1", "b2", "d2", "after"])
    }

    @Test("两任务争同一把锁时不交错，锁释放后都可进入")
    func 锁互斥() throws {
        let 输出 = try 跑(
            """
            临界::func(锁: Mutex, 标记: String,) => ():
                锁.withLock(func () -> ():
                    capture 标记
                    print(标记 + "-in")
                    sleep(30)
                    print(标记 + "-out")
                )
                return

            main::func() -> ():
                let 锁 = Mutex()
                let a = 临界(锁 = 锁, 标记 = "A")
                let b = 临界(锁 = 锁, 标记 = "B")
                wait a
                wait b
                print(锁)
                return
            """)
        #expect(输出.count == 5)
        #expect(输出.last == "Mutex")
        var 进入过: Set<String> = []
        for 起 in stride(from: 0, to: 4, by: 2) {
            let 首 = 输出[起]
            let 次 = 输出[起 + 1]
            #expect(首.hasSuffix("-in"))
            #expect(次.hasSuffix("-out"))
            let 标记 = String(首.prefix { $0 != "-" })
            #expect(次 == "\(标记)-out")
            进入过.insert(标记)
        }
        #expect(进入过 == ["A", "B"])
    }

    @Test("原子四法与窄类型收发")
    func 原子四法语义() throws {
        let 输出 = try 跑(
            """
            main::func() -> ():
                let 格 = AtomicI32(3)
                print(格.load())
                print(格.cas(3, 9))
                print(格.load())
                print(格.cas(3, 4))
                格.store(7)
                print(格.load())
                print(格.add(3))
                print(格)
                let 旗 = AtomicBool(false)
                print(旗.load())
                旗.store(true)
                print(旗.load())
                print(旗.cas(true, false))
                print(旗.load())
                return
            """)
        #expect(
            输出 == [
                "3", "true", "9", "false", "7", "10", "Atomic",
                "false", "true", "true", "false",
            ])
    }

    @Test("原子争用加不丢更新")
    func 原子争用不丢更新() throws {
        let 输出 = try 跑(
            """
            加::func(格: AtomicI64, 次数: I32,) => ():
                var i = 0
                while i < 次数:
                    格.add(1)
                    i = i + 1
                return

            main::func() -> ():
                let 计数 = AtomicI64(0)
                var f1 = 加(格 = 计数, 次数 = 1000)
                var f2 = 加(格 = 计数, 次数 = 1000)
                var f3 = 加(格 = 计数, 次数 = 1000)
                var f4 = 加(格 = 计数, 次数 = 1000)
                var f5 = 加(格 = 计数, 次数 = 1000)
                var f6 = 加(格 = 计数, 次数 = 1000)
                var f7 = 加(格 = 计数, 次数 = 1000)
                var f8 = 加(格 = 计数, 次数 = 1000)
                var r = joinAll([f1, f2, f3, f4, f5, f6, f7, f8])
                match r:
                    case .ok(v,):
                        print("joined")
                    case .err(e,):
                        print(e)
                print(计数.load())
                return
            """)
        #expect(输出 == ["joined", "8000"])
    }

    @Test("原子格并发加不丢计数")
    func 原子格并发加() throws {
        let 格 = AtomicCellValue(0)
        let 轮数 = 20_000
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0 ..< 轮数 {
                _ = 格.add(1)
            }
        }
        #expect(格.load() == Int64(8 * 轮数))
    }

    @Test("发射器按需声明同步符号，未触碰的程序不带")
    func 发射器按需声明() throws {
        let 同步 = try 发射(
            """
            main::func() -> ():
                let 锁 = Mutex()
                var 计数: I32 = 0
                锁.withLock(func () -> ():
                    capture 计数
                    计数 = 计数 + 1
                )
                let a = AtomicI32(1)
                a.store(2)
                print(a.load())
                print(a.add(1))
                print(a.cas(3, 4))
                let b = AtomicI64(1)
                b.store(2)
                print(b.load())
                print(b.add(1))
                print(b.cas(3, 4))
                let c = AtomicBool(false)
                c.store(true)
                print(c.load())
                print(c.cas(true, false))
                return
            """)
        for 声明 in [
            "declare i64 @pini_mutex_new()",
            "declare i32 @pini_mutex_lock(i64)",
            "declare i32 @pini_mutex_unlock(i64)",
            "declare i64 @pini_atomic_new(i64)",
            "declare i64 @pini_atomic_load_i64(ptr)",
            "declare void @pini_atomic_store_i64(ptr, i64)",
            "declare i64 @pini_atomic_add_i64(ptr, i64)",
            "declare i32 @pini_atomic_cas_i64(ptr, i64, i64)",
        ] {
            #expect(同步.contains(声明), "缺声明：\(声明)")
        }
        let 净 = try 发射(
            """
            main::func() -> ():
                print("ok")
                return
            """)
        #expect(!净.contains("pini_mutex_"))
        #expect(!净.contains("pini_atomic_"))
    }

    @Test("锁与原子在宿主两通道输出逐字节一致")
    func 双通道输出一致() throws {
        let cli = PiniTestEnvironment.cliPath()
        let llvm = PiniTestEnvironment.llvmBinDirectory()
        guard PiniTestEnvironment.requireToolchain(
            available: cli != nil && llvm != nil, missing: "PINI_CLI_BIN/PINI_LLVM_BIN"
        ) else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "sync")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("prog.pini")
        try """
        main::func() -> ():
            let 锁 = Mutex()
            var 次数: I32 = 0
            锁.withLock(func () -> ():
                capture 次数
                defer print("defer")
                print("in")
                次数 = 次数 + 1
            )
            print(次数)
            print(锁)
            let 格 = AtomicI64(5)
            print(格.load())
            格.store(9)
            print(格.add(4))
            print(格.cas(13, 20))
            print(格.load())
            print(格)
            let 旗 = AtomicBool(false)
            旗.store(true)
            print(旗.load())
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 解释 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run", 脚本.path], cwd: 目录)
        let 发射 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
        #expect(解释.status == 0, "解释通道失败：\(解释.stderr.prefix(200))")
        #expect(发射.status == 0, "LLVM 通道失败：\(发射.stderr.prefix(200))")
        #expect(解释.stdout == 发射.stdout)
        #expect(
            解释.stdout == "in\ndefer\n1\nMutex\n5\n13\ntrue\n20\nAtomic\ntrue\n")
    }
}
