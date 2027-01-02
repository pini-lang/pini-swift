/// 通道与条件变量内建名：解释器专属分支按它分派，名字名单由本表派生。
/// 新增名字先加表，再补 `chanBuiltin` 分支；表外名字按未登记内建拒收。
enum ChannelBuiltinName: String, CaseIterable, Sendable {
    case chan = "Chan"
    case condvar = "Condvar"
    case select
    case chanSend = "Chan.send"
    case chanSendWithin = "Chan.sendWithin"
    case chanTrySend = "Chan.trySend"
    case chanRecv = "Chan.recv"
    case chanRecvWithin = "Chan.recvWithin"
    case chanTryRecv = "Chan.tryRecv"
    case chanClose = "Chan.close"
    case chanIsClosed = "Chan.isClosed"
    case chanLen = "Chan.len"
    case condvarWait = "Condvar.wait"
    case condvarWaitWithin = "Condvar.waitWithin"
    case condvarNotify = "Condvar.notify"
    case condvarNotifyAll = "Condvar.notifyAll"
}
