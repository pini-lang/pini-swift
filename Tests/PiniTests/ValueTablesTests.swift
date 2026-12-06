import Testing
import PiniIR
@testable import PiniHost

/// 值表的直测：下标往返、份额加代、旧值归还与队列排空次序。
/// 这些判据不经指令面 —— 聚合与名义的指令还没接线，值表是它们唯一的地基。
struct ValueTablesTests: Sendable {

    @Test func 下标往返() {
        let 表 = ValueTables()
        let 记录 = 表.makeRecord(
            typeName: "资源", isObject: true, fields: ["名": .string("甲")], hasDeinit: true)
        #expect(表.typeName(of: 记录) == "资源")
        #expect(表.fields(of: 记录)?["名"] == .string("甲"))

        let 数组 = 表.makeContainer(kind: ValueTables.kindList, items: [.int(1), .int(2)])
        #expect(表.items(of: 数组) == [.int(1), .int(2)])
        #expect(表.containerKind(1) == ValueTables.kindList)
    }

    @Test func 份额加代与归还() {
        let 表 = ValueTables()
        let 记录 = 表.makeRecord(typeName: "甲", isObject: true, fields: [:], hasDeinit: false)
        #expect(表.strongCount(记录) == 1)

        _ = 表.adopt(.retain, on: 记录)
        #expect(表.strongCount(记录) == 2)

        _ = 表.adopt(.take, on: 记录)
        #expect(表.strongCount(记录) == 2)

        表.release(记录)
        #expect(表.strongCount(记录) == 1)

        表.release(记录)
        #expect(表.strongCount(记录) == 0)
    }

    @Test func 队列按投递序排空() {
        let 表 = ValueTables()
        let 甲 = 表.makeRecord(typeName: "甲", isObject: true, fields: [:], hasDeinit: true)
        let 乙 = 表.makeRecord(typeName: "乙", isObject: true, fields: [:], hasDeinit: true)

        表.release(甲)
        表.release(乙)
        #expect(表.drained.isEmpty)

        var 次序: [String] = []
        表.drain { 记录 in
            次序.append(表.typeName(of: 记录) ?? "?")
            return false
        }
        #expect(次序 == ["甲", "乙"])
        #expect(表.drained.count == 2)
    }

    @Test func 结构体值拷贝开出独立一份() {
        let 表 = ValueTables()
        let 甲 = 表.makeRecord(
            typeName: "点", isObject: false, fields: ["x": .int(1)], hasDeinit: false)
        let 乙 = 表.adopt(.copyStruct, on: 甲)
        #expect(乙 != 甲)
        #expect(表.strongCount(甲) == 1)
        #expect(表.strongCount(乙) == 1)

        表.setField("x", to: .int(9), of: 乙)
        #expect(表.fields(of: 甲)?["x"] == .int(1))
        #expect(表.fields(of: 乙)?["x"] == .int(9))
    }

    @Test func 容器归零时归还元素() {
        let 表 = ValueTables()
        let 元素 = 表.makeRecord(typeName: "元素", isObject: true, fields: [:], hasDeinit: true)
        let 数组 = 表.makeContainer(kind: ValueTables.kindList, items: [元素])

        表.release(数组)
        #expect(表.strongCount(数组) == 0)
        #expect(表.strongCount(元素) == 0)

        var 排空: [String] = []
        表.drain { 记录 in 排空.append(表.typeName(of: 记录) ?? "?"); return false }
        #expect(排空 == ["元素"])
    }

    @Test func 弱引用在目标归零后失效() {
        let 表 = ValueTables()
        let 目标 = 表.makeRecord(typeName: "甲", isObject: true, fields: [:], hasDeinit: false)
        guard case .weakRef(let 下标) = 表.makeWeak(target: 目标) else {
            Issue.record("弱引用未按表下标落值")
            return
        }
        #expect(表.weakTarget(下标) == 0)

        表.release(目标)
        #expect(表.weakTarget(下标) == nil)
    }
}
