import Foundation

/// 任务派发：有界线程池。派发只入队、从不在调用线程等线程空出；池线程按需起，到硬上限后排队。
/// 宽度与宿主运行时的 `_PiniWorkerPool` 同口径：常驻档 `max(4, 核数×2)`、硬上限 `max(64, 核数×8)`。
/// 阻塞等待占 OS 线程，同时阻塞的任务数在硬上限内；超过硬上限的阻塞并发不在承诺内。
final class TaskScheduler: @unchecked Sendable {
    /// 全进程一份：并发度是整台机器的读数，不随一次运行重置。
    static let shared = TaskScheduler()

    private let condition = NSCondition()
    private var queue: [() -> Void] = []
    private var head = 0
    private var started = 0
    private var idle = 0
    private let residentWidth: Int
    private let hardWidth: Int

    /// 硬上限：阻塞并发与诊断面都按它计。
    var poolSize: Int { hardWidth }

    init() {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        residentWidth = max(4, cores * 2)
        hardWidth = max(64, cores * 8)
    }

    /// 派发一次任务体：返回即交给队列，不等待它跑完。
    /// 有线程空着时只叫醒它；都忙且未到硬上限时新起一条，到上限后只排队。
    func spawn(_ work: @escaping @Sendable () -> Void) {
        condition.lock()
        queue.append(work)
        if idle == 0 && started < hardWidth {
            started += 1
            let worker = Thread { [weak self] in self?.drain() }
            worker.stackSize = 8 << 20
            worker.start()
        }
        condition.signal()
        condition.unlock()
    }

    /// 取活：空队列即等；取到就解锁再跑，跑完回来取下一条。
    private func drain() {
        while true {
            condition.lock()
            while head >= queue.count {
                idle += 1
                condition.wait()
                idle -= 1
            }
            let work = queue[head]
            head += 1
            if head >= 64 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            condition.unlock()
            work()
        }
    }
}

/// 一次任务交接：执行机与实参都是单线程对象，编译期证不出所有权已转移。
/// 本盒把「这一趟归工作者」写在派发点，由调用方署名；盒只跑一次，交出后调用方不得再动其中对象。
struct TaskHandoff: @unchecked Sendable {
    let run: () -> Void
}
