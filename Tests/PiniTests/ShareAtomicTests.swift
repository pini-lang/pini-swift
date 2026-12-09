import Testing
import Foundation
import PiniRuntime

/// 份额与名义箱引用计数的原子性。
/// 判据取「争用下不丢更新」：裸自增在八条线程各加五万次时必现丢计数，原子加必须精确命中。
/// 句柄值经 `Int` 地址转递：闭包按 `@Sendable` 检查，指针类型过不去，而地址是可捕获的标量。
struct ShareAtomicTests: Sendable {

    private static let 线程数 = 8
    private static let 次数 = 50_000

    @Test func 并发加份额不丢计数() throws {
        let 句柄 = pini_array_create(0)
        let 地址 = Int(bitPattern: 句柄)
        let 次数 = Self.次数

        DispatchQueue.concurrentPerform(iterations: Self.线程数) { _ in
            guard let 手 = UnsafeMutableRawPointer(bitPattern: 地址) else { return }
            for _ in 0..<次数 {
                pini_handle_retain(手)
            }
        }

        try #require(pini_handle_shares(句柄) == Int32(1 + Self.线程数 * 次数))

        for _ in 0..<(Self.线程数 * 次数) {
            pini_handle_release(句柄)
        }
        #expect(pini_handle_shares(句柄) == 1)
        pini_array_destroy(句柄)
    }

    @Test func 并发加名义箱计数不丢() throws {
        guard let 箱 = pini_nominal_alloc(32, 1) else {
            Issue.record("名义箱分配失败")
            return
        }
        let 地址 = Int(bitPattern: 箱)
        let 次数 = Self.次数

        DispatchQueue.concurrentPerform(iterations: Self.线程数) { _ in
            guard let 手 = UnsafeMutableRawPointer(bitPattern: 地址) else { return }
            for _ in 0..<次数 {
                pini_nominal_retain(手)
            }
        }

        try #require(箱.load(fromByteOffset: 0, as: Int32.self) == Int32(1 + Self.线程数 * 次数))

        for _ in 0..<(Self.线程数 * 次数) {
            _ = pini_nominal_release(箱)
        }
        #expect(箱.load(fromByteOffset: 0, as: Int32.self) == 1)
        // 最后一份归零：减一与判零同一次原子操作，故只有这里答 1
        #expect(pini_nominal_release(箱) == 1)
        free(箱)
    }
}
