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
            f|func(_n: I32,) => (I32,):
                sleep(1)
                return ok(_n)

            g|func(_n: I32,) => (I32,):
                var r = await f(_n)
                match r:
                    case .ok(v,):
                        return ok(v)
                    case .err(e,):
                        return err(e)

            main|func() -> ():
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
            g|func(_n: I32,) => (I32,):
                var x = _n
                if x > 0:
                    x = x + 1
                return ok(x)

            main|func() -> ():
                return
            """)
        let g = 找函数(module, "g")
        #expect(g?.body.statements.contains { if case .ifStmt = $0 { return true }; return false } == true)
        #expect(g?.body.statements.contains { if case .suspend = $0 { return true }; return false } == false)
    }
}
