import Foundation
import Testing
import PiniHost

/// `renameFile` 的判据：同盘替换语义、源缺失陷阱、两通道一致。每条用例自建临时沙盒，不往仓库里建文件。
struct RenameFileTests: Sendable {

    private func makeSandbox() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("pini-rename-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func cliPath() -> String? {
        let cli = PiniTestEnvironment.cliPath()
        guard PiniTestEnvironment.requireToolchain(available: cli != nil, missing: "PINI_CLI_BIN")
        else { return nil }
        return cli
    }

    private func launch(
        _ binary: String, _ arguments: [String], workingDirectory: URL
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readAllData()
        let errData = err.fileHandleForReading.readAllData()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    @Test("改名替换已存在目标：临时文件消失、目标换为新内容，两通道一致")
    func renameReplacesExistingTarget() throws {
        guard let cli = cliPath() else { return }
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let scripts = sandbox.appendingPathComponent("scripts")
        let cwd = sandbox.appendingPathComponent("cwd")
        for dir in [scripts, cwd] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let source = """
            main::func() -> ():
                writeFile("target.txt", "old")
                writeFile("tmp.txt", "new")
                renameFile("tmp.txt", "target.txt")
                print(readFile("target.txt"))
                return
            """
        let script = scripts.appendingPathComponent("prog.pini")
        try source.write(to: script, atomically: true, encoding: .utf8)
        let target = scripts.appendingPathComponent("target.txt")
        let temp = scripts.appendingPathComponent("tmp.txt")

        for (label, channel) in [("解释器", "run"), ("LLVM", "run-llvm")] {
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.removeItem(at: temp)
            let r = try launch(cli, [channel, script.path], workingDirectory: cwd)
            #expect(r.status == 0, "\(label)通道退出码 \(r.status) / stderr \(r.stderr.prefix(300))")
            #expect(
                (try? String(contentsOf: target, encoding: .utf8)) == "new",
                "\(label)通道：目标未被替换为新内容")
            #expect(!FileManager.default.fileExists(atPath: temp.path), "\(label)通道：临时文件应已消失")
            #expect(r.stdout.contains("new"), "\(label)通道读回内容不符：\(r.stdout)")
        }
    }

    @Test("源不存在时陷阱：两通道退出码均为 1")
    func renameMissingSourceTraps() throws {
        guard let cli = cliPath() else { return }
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let scripts = sandbox.appendingPathComponent("scripts")
        let cwd = sandbox.appendingPathComponent("cwd")
        for dir in [scripts, cwd] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let source = """
            main::func() -> ():
                renameFile("missing.txt", "target.txt")
                return
            """
        let script = scripts.appendingPathComponent("prog.pini")
        try source.write(to: script, atomically: true, encoding: .utf8)

        for (label, channel) in [("解释器", "run"), ("LLVM", "run-llvm")] {
            let r = try launch(cli, [channel, script.path], workingDirectory: cwd)
            #expect(r.status == 1, "\(label)通道退出码应为 1，实得 \(r.status)")
            #expect(!r.stderr.isEmpty, "\(label)通道应写 stderr 诊断")
        }
    }
}
