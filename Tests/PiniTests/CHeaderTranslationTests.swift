import Foundation
import Testing
import PiniSemantics
@testable import PiniHost

/// 头文件翻译：可翻枚举生成常量枚举块并排在 foreign 块之前，跳过项逐条带理由。
struct CHeaderTranslationTests {

    private func writeFixture(_ source: String, name: String = "probe.h") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pini-bind-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let header = directory.appendingPathComponent(name)
        try source.write(to: header, atomically: true, encoding: .utf8)
        return header
    }

    private func removeDirectory(of header: URL) {
        try? FileManager.default.removeItem(at: header.deletingLastPathComponent())
    }

    /// 从首个块头开始到文件尾，逐字节对照块体；头注释含 clang 版本，不纳入 golden。
    private func bodyText(of text: String) -> String {
        guard let range = text.range(of: "\n[") else { return "" }
        return String(text[text.index(after: range.lowerBound)...])
    }

    @Test("枚举翻译逐字节 golden：具名、typedef 匿名、负值续号与 Bool 底层都成常量枚举")
    func translatesEnumsBeforeForeignBlock() throws {
        let header = try writeFixture(
            """
            enum shade { SHADE_DARK, SHADE_LIGHT = 4, SHADE_MID };
            typedef enum { MODE_OFF, MODE_ON = 9 } bind_mode;
            enum neg { NEG_LO = -4, NEG_STEP };
            enum flag_bits : _Bool { FLAG_OFF = 0, FLAG_ON = 1 };
            typedef enum shade shade_alias;
            int shade_apply(enum shade s, bind_mode m);
            """)
        defer { removeDirectory(of: header) }
        let result = try CHeaderTranslator.translate(.init(header: header.path))
        let expected = """
            [shade]
            SHADE_DARK: I32 = 0
            SHADE_LIGHT: I32 = 4
            SHADE_MID: I32 = 5

            [[shade::impl Raw]]

            [bind_mode]
            MODE_OFF: I32 = 0
            MODE_ON: I32 = 9

            [[bind_mode::impl Raw]]

            [neg]
            NEG_LO: I32 = -4
            NEG_STEP: I32 = -3

            [[neg::impl Raw]]

            [flag_bits]
            FLAG_OFF: Bool = false
            FLAG_ON: Bool = true

            [[flag_bits::impl Raw]]

            [probe::foreign]
            shade_apply: (shade, bind_mode,) -> (I32,)
            """ + "\n"
        #expect(bodyText(of: result.text) == expected, "实际：\n\(result.text)")
        #expect(result.skipped.isEmpty, "可翻枚举与枚举 typedef 都不进跳过：\(result.skipped)")
    }

    @Test("不可翻枚举逐条带理由跳过：宽底层、IR 无宽度与匿名无 typedef 名")
    func reportsUntranslatableEnumsWithReasons() throws {
        let header = try writeFixture(
            """
            enum wide_under : __int128 { WIDE_A = 1 };
            enum unsigned_under : unsigned int { U_A = 1 };
            enum { ANON_ONLY = 1 };
            enum ok_one { OK_A, OK_B };
            int take_ok(enum ok_one value);
            """)
        defer { removeDirectory(of: header) }
        let result = try CHeaderTranslator.translate(.init(header: header.path))
        let byName = Dictionary(uniqueKeysWithValues: result.skipped.map { ($0.name, DiagnosticResources.shared.render($0.reason, language: .zh)) })
        #expect(byName["wide_under"] == "枚举不生成：底层宽度不在 IR（`__int128`）", "实际：\(result.skipped)")
        #expect(
            byName["unsigned_under"] == "枚举不生成：底层宽度不在 IR（`unsigned int`）",
            "实际：\(result.skipped)")
        #expect(byName["ANON_ONLY"] == "枚举不生成：匿名且无 typedef 名", "实际：\(result.skipped)")
        #expect(result.text.contains("take_ok: (ok_one,) -> (I32,)"), "已翻枚举签名应映射：\(result.text)")
        #expect(result.text.contains("OK_B: I32 = 1"), "已翻枚举仍应在跳过项之外生成")
    }

    @Test("普通头文件生成物逐字节不变：标量、指针、变参、数值宏与跳过理由")
    func keepsOrdinaryHeaderOutputStable() throws {
        let header = try writeFixture(
            """
            #define LIMIT 512
            #define RATIO 0.5
            #define ADD(a, b) ((a) + (b))

            int exit_code(const char *name);
            unsigned long long length_of(const char *text);
            void reset_state(void);
            int log_line(const char *format, ...);

            extern int error_count;
            extern const int max_depth;

            struct context { int slot; };
            typedef unsigned long long word_t;
            """)
        defer { removeDirectory(of: header) }
        let result = try CHeaderTranslator.translate(.init(header: header.path))
        let expected = """
            [probe::foreign]
            exit_code: (String,) -> (I32,)
            length_of: (String,) -> (U64,)
            reset_state: () -> ()
            log_line::varargs: (String,) -> (I32,)
            error_count: I32
            max_depth::readonly: I32
            LIMIT::macro: I32
            RATIO::macro: F64
            """ + "\n"
        #expect(bodyText(of: result.text) == expected, "实际：\n\(result.text)")
        let skipped = Dictionary(uniqueKeysWithValues: result.skipped.map { ($0.name, DiagnosticResources.shared.render($0.reason, language: .zh)) })
        #expect(skipped["context"] == "按值结构体不生成：Pini 的 ABI 面接不住")
        #expect(skipped["word_t"] == "typedef 不生成：它是 C 侧的名字，不是符号")
        #expect(skipped["ADD"] != nil)
    }
}
