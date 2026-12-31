import Foundation
import Testing

/// E7-010 的判据：注入别名在本文件一个公开名都没被引用时才报。
/// 五条引用通道各有一条用例——裸名、模式位用例、值位用例、类型位、`_别名.符号` 限定访问；
/// 任一通道记漏，仍在用的行会被误报成可删，类型随即静默退化成 unknown。
struct UnusedInjectionTests: Sendable {

    /// 一对包：`dep` 导出枚举、结构体与函数，`use` 按给定源码引用它。
    /// 源码走 `../../../dep`，故两包必须是同级目录。
    private func 建包(引用源码: String) throws -> URL {
        let 根 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "inject")
        try 写(
            根.appendingPathComponent("dep/pini.toml"),
            """
            [package]
            name = "dep"

            [lib]
            name = "dep"
            entry = "src/api/dep.pini"
            """)
        try 写(
            根.appendingPathComponent("dep/src/api/dep.pini"),
            """
            [形状]
            圆(F64,)
            方(F64,)

            (载荷)
            n: I32 = 0

            造圆::func() -> (形状,):
                return .圆(1.0)

            """)
        try 写(
            根.appendingPathComponent("use/pini.toml"),
            """
            [package]
            name = "use"

            [require]
            dep = "*"

            [lib]
            name = "use"
            entry = "src/api/use.pini"
            """)
        try 写(根.appendingPathComponent("use/src/api/use.pini"), 引用源码)
        return 根
    }

    private func 写(_ 路径: URL, _ 正文: String) throws {
        try FileManager.default.createDirectory(
            at: 路径.deletingLastPathComponent(), withIntermediateDirectories: true)
        try 正文.write(to: 路径, atomically: true, encoding: .utf8)
    }

    /// 跑 `pini check use`，两路输出合并——警告走哪一路不属于本判据。
    private func 检查(_ 根: URL) throws -> String {
        let 产物 = try #require(
            PiniTestEnvironment.cliPath(), "缺 pini 产物；设 PINI_CLI_BIN 或先构建")
        let 结果 = try PiniTestEnvironment.runCLI(
            产物, arguments: ["check", "use"], cwd: 根)
        return 结果.stdout + 结果.stderr
    }

    @Test func 一处不用即报() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            _dep = "../../../dep"

            空::func() -> (I32,):
                return 0

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(try 检查(根).contains("E7-010"))
    }

    @Test func 模式位裸用例不算未使用() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            _dep = "../../../dep"

            读::func(s: 形状,) -> (I32,):
                match s:
                    case .圆(_):
                        return 1
                    case .方(_):
                        return 2

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(!(try 检查(根).contains("E7-010")))
    }

    @Test func 值位裸用例不算未使用() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            _dep = "../../../dep"

            造::func() -> (形状,):
                return .方(2.0)

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(!(try 检查(根).contains("E7-010")))
    }

    @Test func 类型位裸名不算未使用() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            _dep = "../../../dep"

            取::func(p: 载荷,) -> (I32,):
                return p.n

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(!(try 检查(根).contains("E7-010")))
    }

    @Test func 限定访问不算未使用() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            _dep = "../../../dep"

            造::func() -> (形状,):
                return _dep.造圆()

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(!(try 检查(根).contains("E7-010")))
    }
}
