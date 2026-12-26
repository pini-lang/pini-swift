/// 诊断内嵌句（载荷）的键与参数：键是资源表段名（形如 `E4-026.exportBothCFaces`），
/// 渲染期按诊断语言查表填参；嵌套内嵌句先按同一种语言解析再填入外层槽。
public struct DiagnosticText: Equatable, Sendable {
    public let key: String
    public let args: [String: String]
    public let nested: [String: DiagnosticText]

    public init(_ key: String, _ args: [String: String] = [:], nested: [String: DiagnosticText] = [:]) {
        self.key = key
        self.args = args
        self.nested = nested
    }
}
