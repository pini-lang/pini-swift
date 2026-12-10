import Testing
import Foundation
import PiniRuntime

/// 计数：进出各记一次，读最高并发与累计跑过；一把锁护三个数。
private final class 池计数: @unchecked Sendable {
    private let 锁 = NSLock()
    private var 在跑 = 0
    private var 最高 = 0
    private var 跑过 = 0

    func 进() {
        锁.lock()
        在跑 += 1
        跑过 += 1
        if 在跑 > 最高 {
            最高 = 在跑
        }
        锁.unlock()
    }

    func 出() {
        锁.lock()
        在跑 -= 1
        锁.unlock()
    }

    func 读() -> (在跑: Int, 最高: Int, 跑过: Int) {
        锁.lock()
        defer { 锁.unlock() }
        return (在跑, 最高, 跑过)
    }
}

/// 探针共享量：入口是 C 函数指针，不能捕获上下文，故状态与闸门放文件级。
nonisolated(unsafe) private let 池探针计数 = 池计数()
private let 池闸门 = DispatchSemaphore(value: 0)

/// 探针入口：进来记一笔、等闸门、出去记一笔；闸门由用例统一放行。
private let 池探针入口: @convention(c) (Int64) -> Void = { _ in
    池探针计数.进()
    池闸门.wait()
    池探针计数.出()
}

/// 工作线程池：派发只入队不阻塞、线程数有界、队列不丢、join 等到跑完。
/// 池按需扩宽到硬上限，故判据取「派发数远高于上限」：最高并发仍须低于派发数，
/// 否则就是每条任务各起一条线程。读数另取跑过总数等于派发数、跑完在跑归零。
struct ThreadPoolTests: Sendable {

    @Test func 派发入队与线程封顶() throws {
        let 总数 = 200
        let 入口 = unsafeBitCast(池探针入口, to: UnsafeMutableRawPointer.self)
        var 句柄: [Int64] = []
        for _ in 0 ..< 总数 {
            句柄.append(pini_thread_spawn(入口, 0))
        }
        for 一 in 句柄 {
            #expect(一 != 0)
        }
        Thread.sleep(forTimeInterval: 0.2)
        let 填满 = 池探针计数.读()
        #expect(填满.最高 >= 4)
        #expect(填满.最高 < 总数)
        for _ in 0 ..< 总数 {
            池闸门.signal()
        }
        for 一 in 句柄 {
            #expect(pini_thread_join(一) == 0)
        }
        let 收尾 = 池探针计数.读()
        #expect(收尾.跑过 == 总数)
        #expect(收尾.在跑 == 0)
    }
}
