import Testing
import PiniIR

/// 函数段判据：按段装配与直接构造的模块相等，声明面与段集合可相互还原。
struct IRFunctionSegmentTests: Sendable {

    private func 样例函数(_ 名: String) -> IRFunction {
        IRFunction(name: 名, params: [], returnType: nil, body: IRBlock([]))
    }

    @Test func 段装配与原模块相等() {
        let 原 = IRModule(functions: [样例函数("甲"), 样例函数("乙")])
        let 装 = IRModule.assemble(surface: 原.surface, segments: 原.segments)
        #expect(装 == 原)
        #expect(装.segments.map(\.name) == ["甲", "乙"])
        #expect(装.surface == 原.surface)
    }
}
