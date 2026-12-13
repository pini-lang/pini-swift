import Testing

@testable import PiniIR

/// 结果聚合的份额规则：ok 与错误成员都进收发名单，纯标量结果不进。
struct ResultShareTests {
    @Test func 结果的错误成员进聚合收发() {
        let error = IRType.enumeration(name: "ErrorValue")
        let type = IRType.result(ok: .string, error: error)
        #expect(type.holdsAShare)
        let members = type.ownedAggregateMembers
        #expect(members.contains { $0.slot == 1 && $0.type == .string })
        #expect(members.contains { $0.slot == 2 && $0.type == error && $0.tagValue == 1 })
    }

    @Test func 纯标量结果无份额() {
        let type = IRType.result(ok: .i32, error: .i32)
        #expect(!type.holdsAShare)
        #expect(type.ownedAggregateMembers.isEmpty)
    }
}
