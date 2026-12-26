import Foundation
import PiniSyntax

/// TOML 资源驱动的诊断消息：`Resources/Diagnostics.{en,zh}.toml` 经 `Bundle.module` 加载，
/// 模板占位 `{param}` 取错误 case 关联值 label 或格式化器的显式映射。默认 en；所选语言缺条目时
/// 返回调用方兜底文本，不跨语言回退。错误码表 append-only，TOML 为权威映射；新增码只须登记 TOML。

public enum DiagnosticLanguage: String {
    case zh
    case en
}

/// `tables` 在 `init` 内一次建满、此后只读；`language` 只在启动期由 `--lang` 写入，编译与运行期只读。
public final class DiagnosticResources: @unchecked Sendable {

    public static let shared = DiagnosticResources()

    public struct MessageEntry {
        public let message: String
        public let suggestion: String?
    }

    private var language: DiagnosticLanguage = .en
    private var tables: [DiagnosticLanguage: [String: MessageEntry]] = [:]

    private init() {
        load(.zh)
        load(.en)
    }

    /// 切换诊断语言（`--lang` CLI 参数入口）。查表只按所选语言，缺条目由调用方兜底。
    public func setLanguage(_ lang: DiagnosticLanguage) {
        language = lang
    }

    public var currentLanguage: DiagnosticLanguage { language }

    /// 解析生效语言：显式 language 优先，缺省回退全局当前语言（CLI --lang）。
    public func resolveLanguage(_ lang: DiagnosticLanguage?) -> DiagnosticLanguage {
        lang ?? language
    }

    /// 取消息：所选语言查表，缺条目返回 fallback（不跨语言回退）。`language` 缺省用全局当前语言。
    public func message(code: String, args: [String: String], language: DiagnosticLanguage? = nil, fallback: String) -> String {
        guard let tpl = entry(code: code, language: resolveLanguage(language))?.message else { return fallback }
        return fill(tpl, args: args)
    }

    /// 取建议模板（无则 nil；B1 did-you-mean 接入后可动态传入）。占位未满足（残留 `{...}`）时丢弃。
    public func suggestion(code: String, args: [String: String], language: DiagnosticLanguage? = nil) -> String? {
        guard let tpl = entry(code: code, language: resolveLanguage(language))?.suggestion else { return nil }
        let filled = fill(tpl, args: args)
        guard !filled.contains("{") else { return nil }
        return filled
    }

    /// 渲染一条内嵌句：原样文本直接返回；键句先解析嵌套内嵌句再填参查表，缺条目退回键。
    public func render(_ text: DiagnosticText, language: DiagnosticLanguage? = nil) -> String {
        if let literal = text.literal { return literal }
        var args = text.args
        for (name, inner) in text.nested {
            args[name] = render(inner, language: language)
        }
        return message(code: text.key, args: args, language: language, fallback: text.key)
    }

    /// 错误类型标签（`language` 缺省用全局当前语言；缺条目返回 fallback）。
    public func label(key: String, language: DiagnosticLanguage? = nil, fallback: String) -> String {
        let lang = resolveLanguage(language)
        return tables[lang]?[key]?.message ?? fallback
    }

    // MARK: - 内部

    private func entry(code: String, language: DiagnosticLanguage) -> MessageEntry? {
        tables[language]?[code]
    }

    private func load(_ lang: DiagnosticLanguage) {
        let base = lang == .zh ? "Diagnostics.zh" : "Diagnostics.en"
        guard let url = Bundle.module.url(forResource: base, withExtension: "toml") else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        tables[lang] = parse(text)
    }

    /// 轻量 TOML 解析（子集）：`[段]` + `key = "value"`（`#` 注释行跳过）。
    /// 仅覆盖诊断资源所需文法；完整 TOML 属 P6+ 依赖加载范畴（现有 `parseManifest` 同款取舍）。
    private func parse(_ text: String) -> [String: MessageEntry] {
        var result: [String: MessageEntry] = [:]
        var current: String?
        var message: String?
        var suggestion: String?
        var isLabels = false

        func flush() {
            if let code = current, let msg = message {
                result[code] = MessageEntry(message: msg, suggestion: suggestion)
            }
            current = nil
            message = nil
            suggestion = nil
            isLabels = false
        }

        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                flush()
                current = String(line.dropFirst().dropLast())
                isLabels = current == "labels"
            } else if let eq = line.firstIndex(of: "=") {
                let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                let rawValue = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                let value = unescape(String(rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\""))))
                if isLabels {
                    // [labels] 段：label 名 → 文案（typeLabel 查表用）。
                    result[key] = MessageEntry(message: value, suggestion: nil)
                } else {
                    switch key {
                    case "message": message = value
                    case "suggestion": suggestion = value
                    default: break
                    }
                }
            }
        }
        flush()
        return result
    }

    /// 资源值里的转义：只认 `\\` `\"` `\n` `\t` 四个，其余原样保留。
    private func unescape(_ raw: String) -> String {
        var out = ""
        var iterator = raw.makeIterator()
        while let ch = iterator.next() {
            guard ch == "\\", let next = iterator.next() else {
                out.append(ch)
                continue
            }
            switch next {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "\"": out.append("\"")
            case "\\": out.append("\\")
            default:
                out.append("\\")
                out.append(next)
            }
        }
        return out
    }

    private func fill(_ template: String, args: [String: String]) -> String {
        var out = template
        for (key, value) in args {
            out = out.replacingOccurrences(of: "{\(key)}", with: value)
        }
        return out
    }
}
