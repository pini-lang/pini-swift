import Testing
import PiniSyntax
@testable import PiniHost

/// 带标签值的二元判等：按标签与载荷逐项比，与 `Value` 的 `==` 同一判据。
/// 编译通道对同一份源码给出相同结果，两条通道因此不会在枚举比较上分叉。
struct RuntimeEqualityTests: Sendable {

    private func 甲(_ 标签: Int, _ 载荷: [Value] = []) -> Value {
        .tagged(tag: 标签, payloads: 载荷, name: nil)
    }

    @Test func 标签相等比标签() throws {
        #expect(try RuntimeOps.binaryValue(甲(0), .equal, 甲(0)) == .bool(true))
        #expect(try RuntimeOps.binaryValue(甲(0), .equal, 甲(1)) == .bool(false))
        #expect(try RuntimeOps.binaryValue(甲(0), .notEqual, 甲(1)) == .bool(true))
    }

    @Test func 标签相等比载荷() throws {
        let 甲一 = 甲(0, [.int(1)])
        let 乙一 = 甲(0, [.int(1)])
        let 丙二 = 甲(0, [.int(2)])
        #expect(try RuntimeOps.binaryValue(甲一, .equal, 乙一) == .bool(true))
        #expect(try RuntimeOps.binaryValue(甲一, .equal, 丙二) == .bool(false))
    }
}
