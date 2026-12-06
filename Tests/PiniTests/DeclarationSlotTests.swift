import Testing
import PiniIR
@testable import PiniHost

/// 声明槽预扫：临时槽起点取自这个数，漏算子块就会让临时槽与声明槽重叠。
struct DeclarationSlotTests: Sendable {

    private var 声明: IRStmt {
        .allocVar(name: "甲", type: .i32, mutable: true, initializer: nil, adopt: .none)
    }

    @Test func 预扫覆盖遍历体() {
        let 遍历 = IRStmt.forInStmt(
            pattern: ["项"], elementTypes: [.i32], kind: .array,
            iterable: .intConst(value: 0, type: .i32), body: [声明], step: nil)
        #expect(countDeclarationSlots(IRBlock([遍历])) == 1)
    }

    @Test func 预扫覆盖匹配臂() {
        let 臂 = IRMatchCase(caseName: "_", bindings: [], body: [声明])
        let 匹配 = IRStmt.matchStmt(
            scrutinee: .intConst(value: 0, type: .i32), cases: [臂], scrutineeType: .i32)
        #expect(countDeclarationSlots(IRBlock([匹配])) == 1)
    }
}
