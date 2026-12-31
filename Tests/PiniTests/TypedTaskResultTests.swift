import Testing
import Foundation
import PiniRuntime

nonisolated(unsafe) private var 聚合保留次数 = 0
nonisolated(unsafe) private var 聚合归还次数 = 0
nonisolated(unsafe) private var 体进入次数 = 0

/// 标量结果：`Result<I32, ErrorValue>`，布局 `{ i64, i32, pad, ptr }` 共 24 字节。
private let 标量体: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32 = {
    _, _, out in
    guard let out else { return 0 }
    out.storeBytes(of: Int64(0), toByteOffset: 0, as: Int64.self)
    out.storeBytes(of: Int32(42), toByteOffset: 8, as: Int32.self)
    return 0
}

/// 聚合结果：只写判别式，载荷不计份额；保留与归还次数由钩子记。
private let 聚合体: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32 = {
    _, _, out in
    guard let out else { return 0 }
    out.storeBytes(of: Int64(0), toByteOffset: 0, as: Int64.self)
    return 0
}

/// 可让出体：首次进入返回一（挂起），续跑时写结果并返零。
private let 可让出体: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32 = {
    _, _, out in
    体进入次数 += 1
    if 体进入次数 == 1 { return 1 }
    if let out {
        out.storeBytes(of: Int64(0), toByteOffset: 0, as: Int64.self)
        out.storeBytes(of: Int32(7), toByteOffset: 8, as: Int32.self)
    }
    return 0
}

private let 保留钩子: @convention(c) (UnsafeMutableRawPointer) -> Void = { _ in 聚合保留次数 += 1 }
private let 归还钩子: @convention(c) (UnsafeMutableRawPointer) -> Void = { _ in 聚合归还次数 += 1 }

private func 等到(_ 条件: () -> Bool, 时限: TimeInterval = 3.0) -> Bool {
    let 截止 = Date().addingTimeInterval(时限)
    while Date() < 截止 {
        if 条件() { return true }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return 条件()
}

@Suite(.serialized)
struct TypedTaskResultTests: Sendable {

    @Test("类型化任务标量结果往返")
    func 标量往返() {
        let 入口 = unsafeBitCast(标量体, to: UnsafeMutableRawPointer.self)
        let h = pini_task_spawn_typed(入口, nil, nil, 24, 8, 4, 0, 16, 8, nil, nil, nil, nil)
        let 输出 = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        defer { 输出.deallocate() }
        _ = 输出.initializeMemory(as: UInt8.self, repeating: 0, count: 24)
        #expect(pini_task_join_typed(h, 输出) == 0)
        #expect(输出.load(fromByteOffset: 0, as: Int64.self) == 0)
        #expect(输出.load(fromByteOffset: 8, as: Int32.self) == 42)
        pini_handle_release(h)
    }

    @Test("类型化结果：消费时保留一份、盒销毁时归还一次")
    func 聚合份额平衡() {
        聚合保留次数 = 0
        聚合归还次数 = 0
        let 入口 = unsafeBitCast(聚合体, to: UnsafeMutableRawPointer.self)
        let h = pini_task_spawn_typed(
            入口, nil, nil, 24, 8, 8, 8, 16, 8,
            unsafeBitCast(保留钩子, to: UnsafeMutableRawPointer.self),
            unsafeBitCast(归还钩子, to: UnsafeMutableRawPointer.self), nil, nil)
        let 输出 = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        defer { 输出.deallocate() }
        _ = 输出.initializeMemory(as: UInt8.self, repeating: 0, count: 24)
        #expect(pini_task_join_typed(h, 输出) == 0)
        #expect(聚合保留次数 == 1)
        #expect(聚合归还次数 == 0)
        pini_handle_release(h)
        #expect(等到 { 聚合归还次数 == 1 }, "释放句柄后应由盒销毁归还一次")
    }

    @Test("类型化结果无人取走时由盒销毁归还")
    func 结果无人取走() {
        聚合保留次数 = 0
        聚合归还次数 = 0
        let 入口 = unsafeBitCast(聚合体, to: UnsafeMutableRawPointer.self)
        let h = pini_task_spawn_typed(
            入口, nil, nil, 24, 8, 8, 8, 16, 8,
            unsafeBitCast(保留钩子, to: UnsafeMutableRawPointer.self),
            unsafeBitCast(归还钩子, to: UnsafeMutableRawPointer.self), nil, nil)
        #expect(pini_task_join_typed(h, nil) == 0)
        #expect(聚合保留次数 == 0)
        pini_handle_release(h)
        #expect(等到 { 聚合归还次数 == 1 }, "无人取走的结果释放句柄时应由盒销毁归还一次")
    }

    @Test("挂起态取消：入队续跑离场体，等待方得取消错误")
    func 挂起态取消入队续跑() {
        体进入次数 = 0
        let 入口 = unsafeBitCast(可让出体, to: UnsafeMutableRawPointer.self)
        let h = pini_task_spawn_typed(入口, nil, nil, 24, 8, 4, 0, 16, 8, nil, nil, nil, nil)
        #expect(等到 { pini_task_state(h) == 2 }, "任务应进入等待中")
        pini_task_cancel(h)
        #expect(等到 { 体进入次数 == 2 }, "取消应把挂起任务入队续跑")
        let 输出 = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        defer { 输出.deallocate() }
        _ = 输出.initializeMemory(as: UInt8.self, repeating: 0, count: 24)
        #expect(pini_task_join_typed(h, 输出) == 1)
        #expect(输出.load(fromByteOffset: 0, as: Int64.self) == 1)
        #expect(输出.load(fromByteOffset: 16, as: UnsafeMutableRawPointer?.self) != nil)
        pini_handle_release(h)
    }
}
