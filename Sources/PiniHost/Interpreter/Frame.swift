import Foundation

/// 槽表预算：容量、每帧预留与由此推出的帧数上限。三个数同源，改预算时一起改。
/// 帧数上限 = 容量 ÷ 每帧预留，不另拍一个孤立数值。
enum FrameLimits {
    static let slots = 1 << 20
    static let slotsPerFrame = 8
    static let frames = slots / slotsPerFrame
}

/// 帧：一次函数调用的执行状态，七个字段里骨架用四个。
/// 槽号是帧内偏移而非槽表绝对下标：实际位置由基址加偏移算出，故字段宽度只限单帧，不限槽表总量。
struct Frame {
    /// 程序里的函数下标。
    var function: Int
    /// 本帧执行到哪条指令；返回地址不另存 —— 它由调用方帧的 pc 承担。
    var pc: Int
    /// 结果写回调用方的哪个槽；顶层帧为 -1。
    var returnSlot: Int
    /// 本帧槽区的起始下标。
    var slotBase: Int
    /// 本帧的捕获盒表：闭包调用时从闭包条目抄来，盒位次即闭包体的捕获序。
    var captures: [Int] = []
    /// 惰性引用的表下标：非负表示本帧是初始化闭包的帧，返回时把结果存进缓存。
    var lazyIndex: Int = -1
    /// 本帧新鲜账的起点：语句边界与出口只销自己这一段，调用方的账不动。
    var freshBase: Int = 0
}

/// 槽表：所有帧共用一条，按基址加偏移访问。
/// 物理数组只增不减，逻辑长度靠 `top` 划界；返回时截回基址，槽因此被下一帧复用。
/// 被捕获的局部量必须搬进盒，正是为了离开这条复用规则。
struct SlotTable {
    private var storage: [Value] = []
    private(set) var top: Int = 0

    /// 按帧大小预留一段槽，返回该段的基址。
    mutating func pushFrame(size: Int) -> Int {
        let base = top
        let want = top + size
        if want > storage.count {
            storage.append(contentsOf: Array(repeating: Value.null, count: want - storage.count))
        }
        top = want
        return base
    }

    /// 截回基址：本帧的槽交还给下一次调用复用。
    mutating func popFrame(base: Int) {
        top = base
    }

    /// 读槽：越界答空值，不猜。
    func read(_ address: Int) -> Value {
        guard address >= 0 && address < top else { return .null }
        return storage[address]
    }

    /// 写槽：越过物理长度时扩表，写高即抬高逻辑栈顶。
    mutating func write(_ address: Int, _ value: Value) {
        guard address >= 0 else { return }
        if address >= storage.count {
            storage.append(contentsOf: Array(repeating: Value.null, count: address + 1 - storage.count))
        }
        storage[address] = value
        if address >= top { top = address + 1 }
    }

    mutating func reset() {
        top = 0
    }
}
