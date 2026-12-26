import Foundation
import PiniHost
import PiniSyntax
import PiniSemantics
import Testing

/// 诊断语言：默认英语，显式切中文；资源表缺条目时退回诊断码，不跨语言借用中文文案。
struct DiagnosticsLanguageTests {

    private func 位置(_ 行: Int = 1) -> PiniSyntax.SourceLocation {
        PiniSyntax.SourceLocation(line: 行, column: 1, fileName: "test.pini")
    }

    @Test("默认语言为英语且无标签词法载荷已填入模板")
    func 默认语言为英语且无标签词法载荷已填入模板() {
        #expect(DiagnosticResources.shared.currentLanguage == .en)
        let 错误 = LexerError.invisibleCharacter("U+200B", 位置())
        let 消息 = ErrorFormatter.message(of: 错误)
        #expect(消息.contains("invisible character"))
        #expect(消息.contains("U+200B"))
        #expect(!消息.contains("{"))
        #expect(!消息.contains("不可见字符"))
    }

    @Test("中文输出与建议随语言切换")
    func 中文输出与建议随语言切换() {
        let 错误 = LexerError.invisibleCharacter("U+200B", 位置())
        let 中文 = ErrorFormatter.formatDiagnostic(错误, source: "let x = 1", language: .zh)
        #expect(中文.contains("词法错误"))
        #expect(中文.contains("源码含不可见字符 'U+200B'"))
        #expect(中文.contains("help: 删除它"))
        let 英文 = ErrorFormatter.formatDiagnostic(错误, source: "let x = 1", language: .en)
        #expect(英文.contains("Lexer Error"))
        #expect(英文.contains("invisible character 'U+200B'"))
        #expect(英文.contains("help: remove it"))
        #expect(!英文.contains("删除它"))
    }

    @Test("语法与运行时缺码从资源表取词")
    func 语法与运行时缺码从资源表取词() {
        let 语法错误 = ParserError.expectedToken(token: ")", location: 位置())
        #expect(ErrorFormatter.message(of: 语法错误) == "expected token )")
        #expect(ErrorFormatter.message(of: 语法错误, language: .zh) == "期望记号 )")
        let 运行时错误 = RuntimeError.argumentCountMismatch(
            name: "load", expected: 2, got: 1, location: 位置())
        #expect(ErrorFormatter.message(of: 运行时错误)
            == "native function load: argument count mismatch (expected 2, got 1)")
    }

    @Test("清单错误走统一资源表并保留中文原文")
    func 清单错误走统一资源表并保留中文原文() {
        let 错误 = LoaderError.invalidManifest(path: "/tmp/demo/pini.toml")
        #expect(ErrorFormatter.message(of: 错误, language: .zh) == "非法的 pini.toml：/tmp/demo/pini.toml")
        #expect(ErrorFormatter.message(of: 错误, language: .en) == "invalid pini.toml: /tmp/demo/pini.toml")
        #expect(ErrorFormatter.typeLabel(of: 错误, language: .zh) == "清单错误")
        #expect(ErrorFormatter.typeLabel(of: 错误, language: .en) == "Manifest Error")
    }

    @Test("语义警告经统一入口渲染且建议来自资源表")
    func 语义警告经统一入口渲染且建议来自资源表() {
        let 警告 = SemanticWarning.unusedVariable(name: "x", location: 位置())
        let 英文 = ErrorFormatter.formatDiagnostic(警告, source: "let x = 1", language: .en)
        #expect(英文.contains("Semantic Warning"))
        #expect(英文.contains("unused variable 'x'"))
        #expect(英文.contains("help: remove it"))
        let 中文 = ErrorFormatter.formatDiagnostic(警告, source: "let x = 1", language: .zh)
        #expect(中文.contains("语义警告"))
        #expect(中文.contains("未使用变量 'x'"))
        #expect(中文.contains("help: 删除它"))
    }

    @Test("拼写纠错建议随语言切换")
    func 拼写纠错建议随语言切换() {
        let 错误 = SemanticError.undefinedVariable(name: "zz", location: 位置())
        let 英文 = ErrorFormatter.formatDiagnostic(错误, source: "let zy = 1", language: .en)
        #expect(英文.contains("Did you mean 'zy'?"))
        let 中文 = ErrorFormatter.formatDiagnostic(错误, source: "let zy = 1", language: .zh)
        #expect(中文.contains("你是想说 'zy' 吗？"))
    }

    @Test("无参键句与嵌套载荷按语言解析")
    func 无参键句与嵌套载荷按语言解析() {
        let 无参 = DiagnosticText.key("E4-001_r03")
        #expect(DiagnosticResources.shared.render(无参, language: .en) == "function type")
        #expect(DiagnosticResources.shared.render(无参, language: .zh) == "函数类型")
        let 嵌套 = DiagnosticText(
            "E4-001_r07",
            nested: ["a0": .raw("box"), "a1": DiagnosticText.key("E4-001_r03"), "a2": .raw("no layout")])
        #expect(DiagnosticResources.shared.render(嵌套, language: .en)
            == "`function type` inside `box` cannot be the target of `*T`: no layout")
        #expect(DiagnosticResources.shared.render(嵌套, language: .zh)
            == "`box` 里的 `函数类型` 不能作 `*T` 的目标：no layout")
    }

    @Test("缺条目退回诊断码而不借中文")
    func 缺条目退回诊断码而不借中文() {
        let 缺码 = "E9-999"
        #expect(DiagnosticResources.shared.message(
            code: 缺码, args: [:], language: .en, fallback: 缺码) == 缺码)
        #expect(DiagnosticResources.shared.message(
            code: 缺码, args: [:], language: .zh, fallback: 缺码) == 缺码)
        #expect(DiagnosticResources.shared.suggestion(code: 缺码, args: [:], language: .en) == nil)
        #expect(DiagnosticResources.shared.label(key: 缺码, language: .en, fallback: "Fallback") == "Fallback")
    }
}
