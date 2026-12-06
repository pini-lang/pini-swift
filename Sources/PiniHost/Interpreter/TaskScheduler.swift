import Foundation

/// 任务派发：有界并发池。池满时派发方阻塞，形成背压 —— 生产者不会跑赢执行者。
/// 任务体各自持有槽表与帧栈，值表一次运行共用一份，故并发度只由池大小决定。
final class TaskScheduler: @unchecked Sendable {
    /// 全进程一份：并发度是整台机器的读数，不随一次运行重置。
    static let shared = TaskScheduler()

    private let semaphore: DispatchSemaphore
    private let queue: DispatchQueue

    /// 池大小：四起步、按核数两倍上浮，与运行时段的任务族同一口径。
    let poolSize: Int

    init() {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let size = max(4, cores * 2)
        self.poolSize = size
        self.semaphore = DispatchSemaphore(value: size)
        self.queue = DispatchQueue(label: "pini.tasks", qos: .default, attributes: .concurrent)
    }

    /// 派发一次任务体：返回即交给池，不等待它跑完。
    func spawn(_ work: @escaping @Sendable () -> Void) {
        semaphore.wait()
        queue.async { [self] in
            defer { semaphore.signal() }
            work()
        }
    }
}

/// 一次任务交接：执行机与实参都是单线程对象，编译期证不出所有权已转移。
/// 本盒把「这一趟归工作者」写在派发点，由调用方署名；盒只跑一次，交出后调用方不得再动其中对象。
struct TaskHandoff: @unchecked Sendable {
    let run: () -> Void
}
