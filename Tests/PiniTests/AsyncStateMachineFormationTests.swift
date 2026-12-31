import Foundation
import Testing
import PiniIR
import PiniSyntax

/// 异步成形道次的结构判据：降载后调用成形，逐条核验帧槽表、续跑表与校验器零违约。
struct AsyncStateMachineFormationTests: Sendable, PiniSourceLowering {

    private func 成形(_ source: String) throws -> IRModule {
        let lowered = try lowered(source)
        let module = AsyncStateMachine.form(module: lowered)
        let issues = IRValidator.validate(module)
        #expect(issues.isEmpty, "成形后应零违约：\(issues)")
        return module
    }

    private func 找函数(_ module: IRModule, _ name: String) -> IRFunction? {
        module.function(named: name)
    }

    @Test("顶层 await 成形：帧槽表、续跑表与块节点")
    func 顶层await成形() throws {
        let module = try 成形(
            """
            f::func(_n: I32,) => (I32,):
                sleep(1)
                return ok(_n)

            g::func(_n: I32,) => (I32,):
                var r = await f(_n)
                match r:
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        return err(e)

            main::func() -> ():
                return
            """)
        let g = 找函数(module, "g")
        #expect(g != nil)
        #expect(g?.frameSlots.count ?? 0 >= 2)
        #expect(g?.resumeEntries.count == 1)
        #expect(g?.body.statements.contains { if case .markBlock = $0 { return true }; return false } == true)
        #expect(g?.body.statements.contains { if case .suspend = $0 { return true }; return false } == true)
    }

    @Test("无挂起的结构化语句留在成形体里")
    func 无挂起结构保留() throws {
        let module = try 成形(
            """
            g::func(_n: I32,) => (I32,):
                var x = _n
                if x > 0:
                    x = x + 1
                return ok(x)

            main::func() -> ():
                return
            """)
        let g = 找函数(module, "g")
        #expect(g?.body.statements.contains { if case .ifStmt = $0 { return true }; return false } == true)
        #expect(g?.body.statements.contains { if case .suspend = $0 { return true }; return false } == false)
    }

    @Test("嵌套位置的 await 成形后零违约")
    func 嵌套位置成形() throws {
        let module = try 成形(
            """
            f::func(_n: I32,) => (I32,):
                sleep(1)
                return ok(_n)

            g::func(_n: I32,) => (I32,):
                var total = 0
                if _n > 0:
                    let r = await f(_n)
                    match r:
                        case .ok(v,):
                            total = total + v
                        case .err(e,):
                            return err(e)
                var i = 0
                while i < 2:
                    i = i + 1
                return ok(total)

            main::func() -> ():
                return
            """)
        let g = 找函数(module, "g")
        #expect(g?.resumeEntries.count == 1)
    }

    @Test("表达式位置与循环/匹配/错误处理里的 await 成形后零违约")
    func 表达式与结构化位置成形() throws {
        let module = try 成形(
            """
            f::func(_n: I32,) => (I32,):
                sleep(1)
                return ok(_n)

            flip::func(_n: I32,) => (Bool,):
                sleep(1)
                return ok(_n > 0)

            isOk::func(_r: Result<I32, ErrorValue>,) -> (Bool,):
                match _r:
                    case .ok(v,):
                        return true
                    case .err(e,):
                        return false

            mix::func(_a: I32, _b: Result<I32, ErrorValue>,) -> (I32,):
                match _b:
                    case .ok(v,):
                        return _a + v
                    case .err(e,):
                        return _a

            side::func(_n: I32,) -> (I32,):
                return _n + 1

            g::func(_xs: Array<I32>,) => (I32,):
                defer:
                    print("done")
                var total = 0
                for (x,) in _xs:
                    let r = await f(x)
                    match r:
                        case .ok(v,):
                            total = total + v
                        case .err(e,):
                            return err(e)
                let b = true && isOk(await f(total))
                if b:
                    let v = mix(side(total), await f(total))
                    total = total + v
                try await f(total) else e:
                    return err(e)
                return ok(total)

            main::func() -> ():
                return
            """)
        let g = 找函数(module, "g")
        #expect((g?.resumeEntries.count ?? 0) == 4)
    }

    @Test("嵌套位置 await 在宿主两通道输出一致")
    func 宿主两通道输出一致() throws {
        let cli = PiniTestEnvironment.cliPath()
        guard PiniTestEnvironment.requireToolchain(available: cli != nil, missing: "PINI_CLI_BIN") else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "await-nested")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("nested.pini")
        try """
        f::func(_n: I32,) => (I32,):
            sleep(2)
            return ok(_n)

        g::func(_n: I32,) => (I32,):
            defer:
                print("done")
            var total = 0
            if _n > 0:
                let r = await f(_n)
                match r:
                    case .ok(v,):
                        total = total + v
                    case .err(e,):
                        return err(e)
            for (i,) in [1, 2]:
                let r = await f(i)
                match r:
                    case .ok(v,):
                        total = total + v
                    case .err(e,):
                        return err(e)
            return ok(total)

        main::func() -> ():
            let r = wait g(4)
            match r:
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
        #expect(发射.stdout == "done\n7\n")
    }
}
