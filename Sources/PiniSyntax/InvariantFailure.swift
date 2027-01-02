/// 不可达断言的唯一入口：前提由上层保证，路径不该到达时按原消息崩溃。
/// 发射与降载路径不能抛错，裸 `fatalError` 由门禁拦截，只留这一处定义。
@inline(__always)
public func invariantFailure(_ message: String) -> Never {
    fatalError(message)
}
