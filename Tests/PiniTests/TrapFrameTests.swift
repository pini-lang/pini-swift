import XCTest

@testable import PiniRuntime
import PiniRuntimeC

/// 陷阱帧：任务体里任一处陷阱长跳回任务体出口，按 err 收场而不是退出进程。
/// 判据三条：状态答 0、标签为 err、错误字非零；无帧时开口答「没接住」。
final class TrapFrameTests: XCTestCase {
    /// 体里直接踩陷阱：这条体只有「调用一个不返回的入口」这一件事。
    private static let poisonedBody:
        @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32 =
            { _, _, _ in
                let message = strdup("除以零")
                pini_panic(message)
            }

    func testTrapBecomesErrInsteadOfExit() {
        var slots: [Int64] = [7, 7, 7]
        let status: Int32 = slots.withUnsafeMutableBytes { buf in
            pini_trap_run(TrapFrameTests.poisonedBody, nil, nil, buf.baseAddress)
        }
        XCTAssertEqual(status, 0, "陷阱收场该按跑完交回，不是让出")
        XCTAssertEqual(slots[0], 1, "标签该是 err")
        XCTAssertNotEqual(slots[2], 0, "错误字该由消息造出来")
    }

    func testRaiseWithoutFrameAnswersZero() {
        let answered: Int32 = "无帧".withCString { pini_trap_raise($0) }
        XCTAssertEqual(answered, 0, "不在任务体里时该交给调用方走原退出路径")
    }

    func testBodyRunsNormallyWithoutTrap() {
        let plain:
            @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32 =
                { _, _, _ in 1 }
        var slots: [Int64] = [0, 0, 0]
        let status: Int32 = slots.withUnsafeMutableBytes { buf in
            pini_trap_run(plain, nil, nil, buf.baseAddress)
        }
        XCTAssertEqual(status, 1, "让出与否该原样透给运行时")
        XCTAssertEqual(slots[0], 0, "没有陷阱时不碰三槽")
    }
}
