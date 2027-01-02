/// 原子格成员名：降载侧拼 `function`，发射侧按它分派，字符串字面量只在本表写一次。
/// `loadBool` 是布尔格的读法，由降载按元素类型选定，语言面不直接写出。
public enum IRAtomicMember: String, CaseIterable, Sendable {
    case load
    case loadBool
    case store
    case add
    case cas
}

/// 通道成员名：调用名由 `Chan.<成员>` 拼出，降载与发射两侧共用同一张表。
public enum IRChanMember: String, CaseIterable, Sendable {
    case send
    case sendWithin
    case trySend
    case recv
    case recvWithin
    case tryRecv
    case close
    case isClosed
    case len
}

/// 条件变量成员名：调用名由 `Condvar.<成员>` 拼出，降载与发射两侧共用同一张表。
public enum IRCondvarMember: String, CaseIterable, Sendable {
    case wait
    case waitWithin
    case notify
    case notifyAll
}

/// 内建容器类型名：含用户元素的容器在降载侧按名解析，`Dictionary` 是 `Dict` 的表层别名。
/// 新增容器先加表，再补降载解析分支；表外的名字按未解析类型处理。
public enum IRGenericContainer: String, CaseIterable, Sendable {
    case array = "Array"
    case slice = "Slice"
    case optional = "Optional"
    case set = "Set"
    case dict = "Dict"
    case dictionary = "Dictionary"
    case weakRef = "WeakRef"
    case unownedRef = "UnownedRef"
    case lazyRef = "LazyRef"
    case chan = "Chan"
    case result = "Result"
}
