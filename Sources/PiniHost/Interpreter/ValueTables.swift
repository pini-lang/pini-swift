import Foundation
import PiniIR

/// 名义实例的条目：类型名、种类码、份额计数、字段表与是否有析构体。
struct RecordEntry {
    let typeName: String
    let isObject: Bool
    var count: Int
    var fields: [String: Value]
    /// 声明序的字段名：下标读写按它换算，展示也按它排。
    var fieldNames: [String]
    var hasDeinit: Bool
}

/// 容器盒的条目：种类码（一数组、二字典、三集合）、份额计数与元素表。
/// 字典的元素表按「键、值」成对平铺，与数组、集合共用一张表。
struct ContainerEntry {
    let kind: Int
    var count: Int
    var items: [Value]
}

/// 闭包条目：函数下标、捕获的捕获盒列表与份额计数。
struct ClosureEntry {
    let function: Int
    var cells: [Int]
    var count: Int
}

/// 捕获盒条目：被捕获的局部量与共享计数 —— 同一变量的多个闭包共用一只盒。
struct CellEntry {
    var value: Value
    var count: Int
}

/// 弱引用条目：目标记录下标，负一表示目标已释放。
struct WeakEntry {
    var target: Int
    var count: Int
}

/// 惰性引用条目：初始化闭包下标、是否已求值与缓存。
struct LazyEntry {
    let initializer: Int
    var initialized: Bool
    var cached: Value
    var count: Int
}

/// 给定实例的条目：按类型物化过的那一份，取用点各复制一份。
struct GivenEntry {
    var value: Value
}

/// 值表：计数族各一张表，值里只存下标；份额只在这里改，析构只在这里排队。
/// 表只增不回收 —— 回收是内存表示的取舍，不参与份额语义的判据。
final class ValueTables {
    /// 跨任务共用一份：每个公开入口都在同一把递归锁下读写。
    /// 递归是必要的 —— `release` 会递归到成员的归还，而 `drain` 在锁内跑析构帧。
    private let lock = NSRecursiveLock()

    private(set) var records: [RecordEntry] = []
    private(set) var containers: [ContainerEntry] = []
    private(set) var closures: [ClosureEntry] = []
    private(set) var cells: [CellEntry] = []
    private(set) var weaks: [WeakEntry] = []
    private(set) var lazies: [LazyEntry] = []
    private(set) var givens: [GivenEntry] = []

    /// 计数归零的记录按投递序排队，等语句边界一次排空。
    private var deinitQueue: [Int] = []
    /// 排空过的记录下标：判据读它证明投递发生过，且次序与投递一致。
    private(set) var drained: [Int] = []

    /// 容器种类码：数组、字典、集合各一档，与遍历语句的种类同源。
    static let kindList = 1
    static let kindDict = 2
    static let kindSet = 3

    // MARK: - 造值

    func makeRecord(
        typeName: String, isObject: Bool, fields: [String: Value], fieldNames: [String] = [],
        hasDeinit: Bool
    ) -> Value {
        lock.lock()
        defer { lock.unlock() }
        records.append(
            RecordEntry(
                typeName: typeName, isObject: isObject, count: 1, fields: fields,
                fieldNames: fieldNames, hasDeinit: hasDeinit))
        return .record(records.count - 1)
    }

    func makeContainer(kind: Int, items: [Value]) -> Value {
        lock.lock()
        defer { lock.unlock() }
        containers.append(ContainerEntry(kind: kind, count: 1, items: items))
        return .collection(containers.count - 1)
    }

    /// 造闭包：捕获盒各加一份共享计数，盒在最后一个闭包退场时才放值。
    func makeClosure(function: Int, cells captured: [Int]) -> Value {
        lock.lock()
        defer { lock.unlock() }
        for cell in captured where cells.indices.contains(cell) {
            cells[cell].count += 1
        }
        closures.append(ClosureEntry(function: function, cells: captured, count: 1))
        return .closure(closures.count - 1)
    }

    /// 造捕获盒：捕获时把槽里的值搬进盒，槽里改写成本下标。
    /// 计数默认一；闭包构造另给零，好让闭包自己那一份成为第一份。
    func makeCell(_ value: Value, count: Int = 1) -> Int {
        lock.lock()
        defer { lock.unlock() }
        cells.append(CellEntry(value: value, count: count))
        return cells.count - 1
    }

    func closureFunction(_ index: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard closures.indices.contains(index) else { return nil }
        return closures[index].function
    }

    func closureCells(_ index: Int) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        guard closures.indices.contains(index) else { return [] }
        return closures[index].cells
    }

    func lazyInitializer(_ index: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard lazies.indices.contains(index) else { return nil }
        return lazies[index].initializer
    }

    /// 已求值就答缓存，未求值答空 —— 调用方据此决定是否起帧跑初始化闭包。
    func lazyCached(_ index: Int) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard lazies.indices.contains(index), lazies[index].initialized else { return nil }
        return lazies[index].cached
    }

    func storeLazy(_ index: Int, _ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        guard lazies.indices.contains(index) else { return }
        lazies[index].cached = value
        lazies[index].initialized = true
    }

    /// 对外加一份：缓存与读取点各持一份，任一方退场都不影响另一方。
    func retainShare(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        retain(value)
    }

    func makeWeak(target: Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        guard case .record(let index) = target else { return .null }
        weaks.append(WeakEntry(target: index, count: 1))
        return .weakRef(weaks.count - 1)
    }

    func makeLazy(initializer: Int) -> Value {
        lock.lock()
        defer { lock.unlock() }
        lazies.append(LazyEntry(initializer: initializer, initialized: false, cached: .null, count: 1))
        return .lazyRef(lazies.count - 1)
    }

    /// 登记给定实例：缓存一份，取用点经 `given(at:)` 各复制一份。
    func putGiven(_ value: Value) -> Int {
        lock.lock()
        defer { lock.unlock() }
        givens.append(GivenEntry(value: value))
        return givens.count - 1
    }

    /// 默认实例的按名缓存：一次运行一份，任务之间共用，「恰一次」由此成立。
    private var givenByName: [String: Int] = [:]

    /// 已物化的默认实例下标；未物化答 nil，调用方据此决定是否求值构造体。
    func cachedGiven(named name: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return givenByName[name]
    }

    /// 记下刚物化的默认实例，答它在下标表里的位置。
    func rememberGiven(named name: String, value: Value) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = givens.count
        givens.append(GivenEntry(value: value))
        givenByName[name] = index
        return index
    }

    func given(at index: Int) -> Value {
        lock.lock()
        defer { lock.unlock() }
        guard givens.indices.contains(index) else { return .null }
        // 隐式 `using` 位交出的是默认实例本身：同一份记录，取用点写它就是写缓存。
        // 只 retain 不复制 —— 复制会让每个调用点各拿一份，那是显式自备实例的语义。
        retain(givens[index].value)
        return givens[index].value
    }

    // MARK: - 读表

    func fields(of value: Value) -> [String: Value]? {
        lock.lock()
        defer { lock.unlock() }
        guard case .record(let index) = value, records.indices.contains(index) else { return nil }
        return records[index].fields
    }

    func setField(_ name: String, to value: Value, of record: Value) {
        lock.lock()
        defer { lock.unlock() }
        guard case .record(let index) = record, records.indices.contains(index) else { return }
        records[index].fields[name] = value
    }

    func fieldNames(of value: Value) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard case .record(let index) = value, records.indices.contains(index) else { return [] }
        return records[index].fieldNames
    }

    func typeName(of value: Value) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard case .record(let index) = value, records.indices.contains(index) else { return nil }
        return records[index].typeName
    }

    func items(of value: Value) -> [Value]? {
        lock.lock()
        defer { lock.unlock() }
        guard case .collection(let index) = value, containers.indices.contains(index) else { return nil }
        return containers[index].items
    }

    /// 容器盒的引用计数：不是容器或下标失效答 0。
    func containerRefCount(of value: Value) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard case .collection(let index) = value, containers.indices.contains(index) else { return 0 }
        return containers[index].count
    }

    /// 就地追加：盒独占且是列表时把元素接到末尾，答真；否则答假，调用方走复制。
    func containerAppendInPlace(_ value: Value, element: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .collection(let index) = value, containers.indices.contains(index),
            containers[index].count == 1, containers[index].kind == ValueTables.kindList
        else { return false }
        containers[index].items.append(element)
        return true
    }

    func containerKind(_ index: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard containers.indices.contains(index) else { return ValueTables.kindList }
        return containers[index].kind
    }

    func replaceItems(of value: Value, with items: [Value]) {
        lock.lock()
        defer { lock.unlock() }
        guard case .collection(let index) = value, containers.indices.contains(index) else { return }
        containers[index].items = items
    }

    func cellValue(_ index: Int) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard cells.indices.contains(index) else { return nil }
        return cells[index].value
    }

    func setCellValue(_ index: Int, _ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        guard cells.indices.contains(index) else { return }
        cells[index].value = value
    }

    func weakTarget(_ index: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard weaks.indices.contains(index), weaks[index].target >= 0 else { return nil }
        return weaks[index].target
    }

    /// 份额读数：计数族答表里那一份，其余答零。
    func strongCount(_ value: Value) -> Int {
        lock.lock()
        defer { lock.unlock() }
        switch value {
        case .record(let index): return records.indices.contains(index) ? records[index].count : 0
        case .collection(let index): return containers.indices.contains(index) ? containers[index].count : 0
        case .closure(let index): return closures.indices.contains(index) ? closures[index].count : 0
        case .weakRef(let index): return weaks.indices.contains(index) ? weaks[index].count : 0
        case .lazyRef(let index): return lazies.indices.contains(index) ? lazies[index].count : 0
        case .cell(let index): return cells.indices.contains(index) ? cells[index].count : 0
        default: return 0
        }
    }

    // MARK: - 份额

    /// 存储点的接收动作：移交与不接不加计数，保留加一，值拷贝为结构体开出独立的一份。
    func adopt(_ action: IRAdopt, on value: Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        switch action {
        case .none, .take: return value
        case .retain:
            retain(value)
            return value
        case .copyStruct: return copyValue(value)
        }
    }

    /// 归还一份份额：计数归零的记录投递析构，容器与闭包在此递归归还成员。
    func release(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        switch value {
        case .record(let index): releaseRecord(index)
        case .collection(let index): releaseContainer(index)
        case .closure(let index): releaseClosure(index)
        case .weakRef(let index): releaseWeak(index)
        case .lazyRef(let index): releaseLazy(index)
        case .cell(let index): releaseCell(index)
        case .tagged(_, let payloads, _): for payload in payloads { release(payload) }
        case .enumValue(_, _, let payloads): for payload in payloads { release(payload) }
        case .tuple(_, let elements): for element in elements { release(element) }
        default: break
        }
    }

    /// 语句边界排空：按投递序交出记录，析构体跑完再放字段。
    /// 返回真表示调用方接下这条记录（要跑析构体），字段留给它，这里不再清。
    func drain(_ body: (Value) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        while !deinitQueue.isEmpty {
            let index = deinitQueue.removeFirst()
            guard records.indices.contains(index), records[index].count == 0 else { continue }
            drained.append(index)
            let taken = body(.record(index))
            guard !taken else { continue }
            let fields = records[index].fields
            records[index].fields.removeAll()
            for (_, field) in fields { release(field) }
        }
    }

    // MARK: - 内部

    private func retain(_ value: Value) {
        switch value {
        case .record(let index): if records.indices.contains(index) { records[index].count += 1 }
        case .collection(let index): if containers.indices.contains(index) { containers[index].count += 1 }
        case .closure(let index): if closures.indices.contains(index) { closures[index].count += 1 }
        case .weakRef(let index): if weaks.indices.contains(index) { weaks[index].count += 1 }
        case .lazyRef(let index): if lazies.indices.contains(index) { lazies[index].count += 1 }
        case .cell(let index): if cells.indices.contains(index) { cells[index].count += 1 }
        case .tagged(_, let payloads, _): for payload in payloads { retain(payload) }
        case .enumValue(_, _, let payloads): for payload in payloads { retain(payload) }
        case .tuple(_, let elements): for element in elements { retain(element) }
        default: break
        }
    }

    private func releaseRecord(_ index: Int) {
        guard records.indices.contains(index), records[index].count > 0 else { return }
        records[index].count -= 1
        guard records[index].count == 0 else { return }
        for weak in weaks.indices where weaks[weak].target == index {
            weaks[weak].target = -1
        }
        if records[index].hasDeinit {
            deinitQueue.append(index)
            return
        }
        let fields = records[index].fields
        records[index].fields.removeAll()
        for (_, field) in fields { release(field) }
    }

    private func releaseContainer(_ index: Int) {
        guard containers.indices.contains(index), containers[index].count > 0 else { return }
        containers[index].count -= 1
        guard containers[index].count == 0 else { return }
        let items = containers[index].items
        containers[index].items.removeAll()
        for item in items { release(item) }
    }

    private func releaseClosure(_ index: Int) {
        guard closures.indices.contains(index), closures[index].count > 0 else { return }
        closures[index].count -= 1
        guard closures[index].count == 0 else { return }
        let captured = closures[index].cells
        for cell in captured {
            guard cells.indices.contains(cell), cells[cell].count > 0 else { continue }
            cells[cell].count -= 1
            guard cells[cell].count == 0 else { continue }
            let value = cells[cell].value
            cells[cell].value = .null
            release(value)
        }
    }

    private func releaseWeak(_ index: Int) {
        guard weaks.indices.contains(index), weaks[index].count > 0 else { return }
        weaks[index].count -= 1
        guard weaks[index].count == 0 else { return }
        weaks[index].target = -1
    }

    /// 盒退场：最后一份才放盒里的值 —— 帧出口与闭包退场各持一份。
    private func releaseCell(_ index: Int) {
        guard cells.indices.contains(index), cells[index].count > 0 else { return }
        cells[index].count -= 1
        guard cells[index].count == 0 else { return }
        let value = cells[index].value
        cells[index].value = .null
        release(value)
    }

    private func releaseLazy(_ index: Int) {
        guard lazies.indices.contains(index), lazies[index].count > 0 else { return }
        lazies[index].count -= 1
        guard lazies[index].count == 0 else { return }
        let cached = lazies[index].cached
        lazies[index].cached = .null
        lazies[index].initialized = false
        release(cached)
    }

    /// 结构体值拷贝：字段递归复制；对象与计数族按份额共享，只加一份。
    private func copyValue(_ value: Value) -> Value {
        guard case .record(let index) = value, records.indices.contains(index),
            !records[index].isObject
        else {
            retain(value)
            return value
        }
        var fields: [String: Value] = [:]
        for (name, field) in records[index].fields {
            fields[name] = copyValue(field)
        }
        return makeRecord(
            typeName: records[index].typeName, isObject: false, fields: fields,
            fieldNames: records[index].fieldNames, hasDeinit: records[index].hasDeinit)
    }
}
