import Foundation
import Testing

/// 字面量 match 的分派：String 与整数模式在解释与 LLVM 两通道同答。
struct MatchLiteralArmTests: Sendable {

    @Test("字符串字面量 match 两通道输出一致")
    func 字符串字面量match两通道一致() throws {
        let cli = PiniTestEnvironment.cliPath()
        guard PiniTestEnvironment.requireToolchain(available: cli != nil, missing: "PINI_CLI_BIN") else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "match-literal")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("literal.pini")
        try """
        main::func() -> ():
            let tag: String = "s"
            match tag:
                case "u":
                    print("u")
                case "s":
                    print("s")
                case _:
                    print("?")
            let word: String = "two"
            match word:
                case "one":
                    print(1)
                case "two":
                    print(2)
                case _:
                    print(0)
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 解释 = try PiniTestEnvironment.runCLI(cli, arguments: ["run", 脚本.path], cwd: 目录)
        let 发射 = try PiniTestEnvironment.runCLI(cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
        #expect(解释.status == 0, "解释通道失败：\(解释.stderr.prefix(200))")
        #expect(发射.status == 0, "LLVM 通道失败：\(发射.stderr.prefix(200))")
        #expect(解释.stdout == 发射.stdout)
        #expect(发射.stdout == "s\n2\n")
    }

    @Test("Char 字面量 match 两通道输出一致")
    func Char字面量match两通道一致() throws {
        let cli = PiniTestEnvironment.cliPath()
        guard PiniTestEnvironment.requireToolchain(available: cli != nil, missing: "PINI_CLI_BIN") else { return }
        guard let cli else { return }
        let 目录 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "match-char-literal")
        defer { try? FileManager.default.removeItem(at: 目录) }
        let 脚本 = 目录.appendingPathComponent("char-literal.pini")
        try """
        main::func() -> ():
            let letters: Array<Char> = chars("b 4")
            match letters[0]:
                case "b":
                    print("b")
                case "d":
                    print("d")
                case _:
                    print("?")
            return
        """.write(to: 脚本, atomically: true, encoding: .utf8)
        let 解释 = try PiniTestEnvironment.runCLI(cli, arguments: ["run", 脚本.path], cwd: 目录)
        let 发射 = try PiniTestEnvironment.runCLI(cli, arguments: ["run-llvm", 脚本.path], cwd: 目录)
        #expect(解释.status == 0, "解释通道失败：\(解释.stderr.prefix(200))")
        #expect(发射.status == 0, "LLVM 通道失败：\(发射.stderr.prefix(200))")
        #expect(解释.stdout == 发射.stdout)
        #expect(发射.stdout == "b\n")
    }
}
