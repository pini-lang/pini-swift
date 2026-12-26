import Foundation
import Testing
import PiniIR
import PiniSyntax

/// 可恢复体结构规则的阴性夹具：每条规则各造一份违约 IR，判它真的会响。
/// 正例一份：成形后的最小异步体零违约，证明规则不会见成形就误伤。
struct IRValidatorFormedTests: Sendable {

    private var 结果类型: IRType { .result(ok: .i32, error: .i32) }
    private var 句柄类型: IRType { .future(ok: .i32) }

    private func 成形模块(
        语句: [IRStmt],
        槽表: [IRFrameSlot]? = nil,
        续跑表: [IRResumeEntry]? = nil,
        isAsync: Bool = true
    ) -> IRModule {
        let 默认槽表 = [
            IRFrameSlot(slot: 1, name: "句柄", type: 句柄类型),
            IRFrameSlot(slot: 2, name: "结果", type: 结果类型),
        ]
        let 默认续跑表 = [IRResumeEntry(site: 1, block: 1)]
        let 函数 = IRFunction(
            name: "主体",
            params: [],
            returnType: 结果类型,
            body: IRBlock(语句),
            isAsync: isAsync,
            frameSlots: 槽表 ?? 默认槽表,
            resumeEntries: 续跑表 ?? 默认续跑表
        )
        return IRModule(functions: [函数])
    }

    /// 最小合法成形体：入口块起句柄、等待、返回；续跑块取回后再返回。
    private func 合法语句() -> [IRStmt] {
        [
            .markBlock(id: 0),
            .allocVar(name: "句柄", type: 句柄类型, mutable: false, initializer: nil, adopt: .none),
            .allocVar(name: "结果", type: 结果类型, mutable: false, initializer: nil, adopt: .none),
            .suspend(
                site: 1, future: .load(name: "句柄", type: 句柄类型),
                handleVar: "句柄", resultVar: "结果", resultType: 结果类型),
            .returnStmt(value: .load(name: "结果", type: 结果类型), adopt: .none),
            .markBlock(id: 1),
            .resumeBind(site: 1, handleVar: "句柄", resultVar: "结果", resultType: 结果类型),
            .returnStmt(value: .load(name: "结果", type: 结果类型), adopt: .none),
        ]
    }

    private func 规则集(_ module: IRModule) -> Set<IRValidator.Rule> {
        Set(IRValidator.validate(module).map(\.rule))
    }

    @Test("合法成形体零违约")
    func 合法成形体零违约() {
        let issues = IRValidator.validate(成形模块(语句: 合法语句()))
        #expect(issues.isEmpty, "\(issues)")
    }

    @Test("帧槽号不连续报 frame-slot-table")
    func 帧槽号不连续() {
        let 槽表 = [
            IRFrameSlot(slot: 1, name: "句柄", type: 句柄类型),
            IRFrameSlot(slot: 3, name: "结果", type: 结果类型),
        ]
        #expect(规则集(成形模块(语句: 合法语句(), 槽表: 槽表)).contains(.frameSlotTable))
    }

    @Test("形参不在帧槽表报 frame-slot-table")
    func 形参缺帧槽() {
        let 函数 = IRFunction(
            name: "主体", params: [.init(name: "入参", type: .i32)],
            returnType: 结果类型, body: IRBlock(合法语句()), isAsync: true,
            frameSlots: [
                IRFrameSlot(slot: 1, name: "句柄", type: 句柄类型),
                IRFrameSlot(slot: 2, name: "结果", type: 结果类型),
            ],
            resumeEntries: [IRResumeEntry(site: 1, block: 1)])
        #expect(规则集(IRModule(functions: [函数])).contains(.frameSlotTable))
    }

    @Test("续跑表块号对不上报 resume-entry")
    func 续跑表块号对不上() {
        let module = 成形模块(语句: 合法语句(), 续跑表: [IRResumeEntry(site: 1, block: 0)])
        #expect(规则集(module).contains(.resumeEntry))
    }

    @Test("终结语句之后有同块语句报 block-shape")
    func 终结后仍有语句() {
        var 语句 = 合法语句()
        语句.insert(.panicStmt(message: "多余"), at: 5)
        #expect(规则集(成形模块(语句: 语句)).contains(.blockShape))
    }

    @Test("成形体内出现 await 形态 join 报 async-form")
    func 成形体含await() {
        var 语句 = 合法语句()
        语句.insert(
            .exprStmt(
                .join(
                    future: .load(name: "句柄", type: 句柄类型), type: 结果类型, form: .awaits)),
            at: 4)
        #expect(规则集(成形模块(语句: 语句)).contains(.asyncForm))
    }

    @Test("同步体出现块标号报 async-form")
    func 同步体含块标号() {
        let 函数 = IRFunction(
            name: "同步体", params: [], returnType: nil,
            body: IRBlock([.markBlock(id: 0), .returnStmt(value: nil, adopt: .none)]),
            isAsync: false)
        #expect(规则集(IRModule(functions: [函数])).contains(.asyncForm))
    }

    @Test("无挂起的结构化语句允许留在成形体里")
    func 无挂起结构化语句保留() {
        let 语句: [IRStmt] = [
            .markBlock(id: 0),
            .ifStmt(
                label: nil, condition: .boolConst(value: true),
                thenBody: IRBlock([
                    .returnStmt(value: .load(name: "结果", type: 结果类型), adopt: .none)
                ]),
                elseBody: nil),
            .returnStmt(value: .load(name: "结果", type: 结果类型), adopt: .none),
        ]
        let issues = IRValidator.validate(成形模块(语句: 语句, 续跑表: []))
        #expect(issues.isEmpty, "\(issues)")
    }

    @Test("结构化语句子块里出现挂起报 async-form")
    func 结构化子块含挂起() {
        let 语句: [IRStmt] = [
            .markBlock(id: 0),
            .ifStmt(
                label: nil, condition: .boolConst(value: true),
                thenBody: IRBlock([
                    .suspend(
                        site: 1, future: .load(name: "句柄", type: 句柄类型),
                        handleVar: "句柄", resultVar: "结果", resultType: 结果类型)
                ]),
                elseBody: nil),
            .returnStmt(value: .load(name: "结果", type: 结果类型), adopt: .none),
        ]
        #expect(规则集(成形模块(语句: 语句)).contains(.asyncForm))
    }

    @Test("句柄槽不是任务句柄报 suspend-site")
    func 句柄槽类型不符() {
        let 槽表 = [
            IRFrameSlot(slot: 1, name: "句柄", type: 结果类型),
            IRFrameSlot(slot: 2, name: "结果", type: 结果类型),
        ]
        #expect(规则集(成形模块(语句: 合法语句(), 槽表: 槽表)).contains(.suspendSite))
    }

    @Test("wait 对已结算 Result 报 join-shape")
    func 等待已结算值报joinShape() {
        let 函数 = IRFunction(
            name: "同步体", params: [], returnType: nil,
            body: IRBlock([
                .allocVar(name: "值", type: 结果类型, mutable: false, initializer: nil, adopt: .none),
                .exprStmt(
                    .join(
                        future: .load(name: "值", type: 结果类型), type: 结果类型, form: .waits)),
                .returnStmt(value: nil, adopt: .none),
            ]),
            isAsync: false)
        #expect(规则集(IRModule(functions: [函数])).contains(.joinShape))
    }

    @Test("await 对已结算 Result 报 join-shape")
    func 等待异步体非句柄() {
        let 函数 = IRFunction(
            name: "异步体", params: [], returnType: 结果类型,
            body: IRBlock([
                .allocVar(name: "值", type: 结果类型, mutable: false, initializer: nil, adopt: .none),
                .exprStmt(
                    .join(
                        future: .load(name: "值", type: 结果类型), type: 结果类型, form: .awaits)),
                .returnStmt(value: .load(name: "值", type: 结果类型), adopt: .none),
            ]),
            isAsync: true)
        #expect(规则集(IRModule(functions: [函数])).contains(.joinShape))
    }

    @Test("join 站点 ok 载荷与句柄不符报 join-shape")
    func 载荷不符报joinShape() {
        let 长句柄类型 = IRType.future(ok: .i64)
        let 函数 = IRFunction(
            name: "同步体", params: [], returnType: nil,
            body: IRBlock([
                .allocVar(name: "值", type: 长句柄类型, mutable: false, initializer: nil, adopt: .none),
                .exprStmt(
                    .join(
                        future: .load(name: "值", type: 长句柄类型), type: 结果类型, form: .waits)),
                .returnStmt(value: nil, adopt: .none),
            ]),
            isAsync: false)
        #expect(规则集(IRModule(functions: [函数])).contains(.joinShape))
    }
}
