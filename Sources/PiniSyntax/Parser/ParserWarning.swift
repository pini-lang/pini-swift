import Foundation

/// 过渡期解析警告：旧 `|` 声明与标签写法仍被接受，每处产出一条迁移提示，不阻断编译。
public struct ParserWarning: Error, Equatable, Sendable {
    /// 旧写法片段（如 `名::func`）。
    public let old: String
    /// 对应的新写法片段（如 `名::func`）。
    public let new: String
    public let location: SourceLocation

    public init(old: String, new: String, location: SourceLocation) {
        self.old = old
        self.new = new
        self.location = location
    }
}
