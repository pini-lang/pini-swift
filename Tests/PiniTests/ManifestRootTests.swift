import Foundation
import PiniHost
import PiniSemantics
import Testing

/// 清单边界：工作区清单不作模块根，清单错误自带可读文案而非解析模板。
struct ManifestRootTests {

    private func 写(_ 路径: URL, _ 正文: String) throws {
        try FileManager.default.createDirectory(
            at: 路径.deletingLastPathComponent(), withIntermediateDirectories: true)
        try 正文.write(to: 路径, atomically: true, encoding: .utf8)
    }

    @Test("工作区清单边界不作模块根")
    func 工作区清单不作模块根() throws {
        let 根 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "manifest-root")
        defer { try? FileManager.default.removeItem(at: 根) }
        try 写(根.appendingPathComponent("pini.toml"), "[workspace]\nmembers = [\"pkg\"]\n")
        try 写(根.appendingPathComponent("pkg/pini.toml"), "[package]\nname = \"pkg\"\n")
        let 散件 = 根.appendingPathComponent("tests/loose.pini")
        try 写(散件, "main::func() -> ():\n    return\n")
        let 包内 = 根.appendingPathComponent("pkg/src/api.pini")
        try 写(包内, "库::func() -> ():\n    return\n")

        #expect(try FileLoader.locateModuleRoot(for: 散件.path) == nil)
        let 命中 = try FileLoader.locateModuleRoot(for: 包内.path)
        #expect(命中?.hasSuffix("/pkg") == true, "包内文件应定位到包根，实得：\(命中 ?? "nil")")
    }

    @Test("清单错误渲染可读文案")
    func 清单错误渲染可读文案() {
        let 错误 = LoaderError.invalidManifest(path: "/tmp/demo/pini.toml")
        let 渲染 = ErrorFormatter.formatDiagnostic(错误, source: "", language: .zh)
        #expect(渲染.contains("清单错误"))
        #expect(渲染.contains("非法的 pini.toml：/tmp/demo/pini.toml"))
        #expect(!渲染.contains("{expected}"))
        #expect(!渲染.contains(" at :1:1"))
    }

    @Test("工作区根下脚本可走 LLVM 通道")
    func 工作区根下脚本可走LLVM通道() throws {
        let cli = try #require(PiniTestEnvironment.cliPath(), "缺 pini 产物")
        let 根 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "workspace-llvm")
        defer { try? FileManager.default.removeItem(at: 根) }
        try 写(根.appendingPathComponent("pini.toml"), "[workspace]\nmembers = [\"pkg\"]\n")
        try 写(根.appendingPathComponent("pkg/pini.toml"), "[package]\nname = \"pkg\"\n")
        let 脚本 = 根.appendingPathComponent("tests/hello.pini")
        try 写(脚本, "main::func() -> ():\n    print(\"workspace-llvm-ok\")\n    return\n")
        let 结果 = try PiniTestEnvironment.runCLI(
            cli, arguments: ["run-llvm", 脚本.path], cwd: 根)
        #expect(结果.status == 0, "\(结果.stderr.prefix(300))")
        #expect(结果.stdout.contains("workspace-llvm-ok"))
    }
}
