import Foundation

/// 诊断内嵌句（载荷）的键与参数：键是资源表段名（形如 `E2-005_r01`），
/// 渲染期按诊断语言查表填参；嵌套内嵌句先按同一种语言解析再填入外层槽。
/// `literal` 非空时是原样输出的文本（类型名等与语言无关的片段），不查表。
public struct DiagnosticText: Equatable, Sendable, Codable {
    public let key: String
    public let args: [String: String]
    public let nested: [String: DiagnosticText]
    public let literal: String?

    public init(_ key: String, _ args: [String: String] = [:], nested: [String: DiagnosticText] = [:]) {
        self.key = key
        self.args = args
        self.nested = nested
        self.literal = nil
    }

    /// 原样文本构造：类型拼写、符号名等不随诊断语言变化的载荷。
    public init(raw: String) {
        self.key = ""
        self.args = [:]
        self.nested = [:]
        self.literal = raw
    }

    /// 无参数的键句构造：避开字符串字面量构造（`DiagnosticText("字面")` 走原样文本）。
    public static func key(_ key: String) -> DiagnosticText {
        DiagnosticText(key, [:])
    }

    /// 原样文本的简写，调用点写作 `.raw(expr)`。
    public static func raw(_ value: String) -> DiagnosticText {
        DiagnosticText(raw: value)
    }
}

extension DiagnosticText: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self.init(raw: value)
    }
}


extension DiagnosticText {
    /// 计划文件里的可逆文本：非 ASCII 一律进 base64，单行无引号。
    public func encodedForPlan() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "lit:" }
        return "dt1:" + data.base64EncodedString()
    }

    /// 解码计划里的文本；不是新格式就按原样文本接收（旧计划里的裸理由）。
    public static func decodedFromPlan(_ raw: String) -> DiagnosticText {
        if raw.hasPrefix("dt1:"),
            let data = Data(base64Encoded: String(raw.dropFirst(4))),
            let text = try? JSONDecoder().decode(DiagnosticText.self, from: data)
        {
            return text
        }
        return .raw(raw)
    }
}
