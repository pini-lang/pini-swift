import Foundation
import Testing

/// 限定引用的判据：显式别名不注入裸名，`别名.符号` 覆盖调用、用例构造与类型注解三条通道；
/// 注入别名仍可裸名构造用例；与别名同名的局部量按变量解释。
struct QualifiedReferenceTests: Sendable {

    /// 一对包：`dep` 导出枚举、结构体与两个构造函数，`use` 按给定源码引用它。
    /// 源码走 `../../../dep`，故两包必须是同级目录。
    private func 建包(引用源码: String) throws -> URL {
        let 根 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "qualified")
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

            造载荷::func() -> (载荷,):
                return 载荷()

            ; 与数组成员同名：同包别名若顶掉局部量，`dep.append(…)` 会落到这条上。
            append::func(_n: I32,) -> (I32,):
                return _n + 100

            """)
        try 写(
            根.appendingPathComponent("use/pini.toml"),
            """
            [package]
            name = "use"

            [require]
            dep = "*"

            [main]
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

    /// 跑 `pini run use`：判据看退出码，读数看两路输出合并。
    private func 运行(_ 根: URL) throws -> (status: Int32, 输出: String) {
        let 产物 = try #require(
            PiniTestEnvironment.cliPath(), "缺 pini 产物；设 PINI_CLI_BIN 或先构建")
        let 结果 = try PiniTestEnvironment.runCLI(
            产物, arguments: ["run", "use"], cwd: 根)
        return (结果.status, 结果.stdout + 结果.stderr)
    }

    /// 跑 `pini check use` 取诊断两路合并。
    private func 检查(_ 根: URL) throws -> String {
        let 产物 = try #require(
            PiniTestEnvironment.cliPath(), "缺 pini 产物；设 PINI_CLI_BIN 或先构建")
        let 结果 = try PiniTestEnvironment.runCLI(
            产物, arguments: ["check", "use"], cwd: 根)
        return 结果.stdout + 结果.stderr
    }

    @Test func 注入别名可裸名构造用例() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            _dep = "../../../dep"

            main::func() -> (I32,):
                let s = 圆(1.0)
                match s:
                    case .圆(r,):
                        print("造好", r)
                        return 1
                    case .方(r,):
                        return 0

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        let 结果 = try 运行(根)
        #expect(结果.status == 0, "\(结果.输出)")
        #expect(结果.输出.contains("造好"))
    }

    @Test func 限定别名可构造用例与结构体() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            dep = "../../../dep"

            main::func() -> (I32,):
                let s = dep.圆(1.0)
                var p = dep.载荷()
                p.n = 3
                match s:
                    case .圆(r,):
                        print("载荷", p.n)
                        return p.n
                    case .方(r,):
                        return 0

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        let 结果 = try 运行(根)
        #expect(结果.status == 0, "\(结果.输出)")
        #expect(结果.输出.contains("3"))
    }

    @Test func 限定类型注解与调用() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            dep = "../../../dep"

            main::func() -> (I32,):
                let k: dep.形状 = dep.造圆()
                match k:
                    case .圆(r,):
                        return 1
                    case .方(r,):
                        return 0

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(try 运行(根).status == 0)
    }

    @Test func 显式别名不注入裸名() throws {
        let 根 = try 建包(引用源码: """
            [use::import]
            dep = "../../../dep"

            main::func() -> (形状,):
                return 圆(1.0)

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        #expect(try 检查(根).contains("E3-002"))
    }

    /// 别名表按合并后的包建：同包另一文件导入的别名会出现在本文件的表里，
    /// 本文件的同名局部量必须仍然按变量解释，否则 `dep.append(…)` 会被当成自由函数调用。
    @Test func 同包别名不顶掉同名局部量() throws {
        let 根 = try 建包(引用源码: """
            main::func() -> (I32,):
                var dep: Array<I32> = []
                dep = dep.append(1)
                print(len(dep))
                return len(dep)

            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        try 写(
            根.appendingPathComponent("use/src/api/helper.pini"),
            """
            [helper::import]
            dep = "../../../dep"

            造::func() -> (dep.形状,):
                return dep.造圆()

            """)
        let 结果 = try 运行(根)
        #expect(结果.status == 0, "\(结果.输出)")
        #expect(结果.输出.contains("1"))
    }

    /// 传递并入：mid 经别名引用 dep 的常量枚举用例，top 只 import mid；
    /// 合并降载时 mid 的函数体也要能解析 dep.红，不能依赖 top 直接登记 dep 的枚举表。
    @Test func 传递并入包按别名引用常量枚举用例() throws {
        let 根 = try PiniTestEnvironment.makeTemporaryDirectory(tag: "qualified-transitive")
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
            [色调]
            红: I32 = 1
            绿: I32 = 2

            [[色调::impl Raw]]
            """)
        try 写(
            根.appendingPathComponent("mid/pini.toml"),
            """
            [package]
            name = "mid"

            [require]
            dep = "*"

            [lib]
            name = "mid"
            entry = "src/api/mid.pini"
            """)
        try 写(
            根.appendingPathComponent("mid/src/api/mid.pini"),
            """
            [mid::import]
            dep = "../../../dep"

            取数::func() -> (I32,):
                return dep.红 as I32
            """)
        try 写(
            根.appendingPathComponent("top/pini.toml"),
            """
            [package]
            name = "top"

            [require]
            mid = "*"

            [main]
            entry = "src/api/top.pini"
            """)
        try 写(
            根.appendingPathComponent("top/src/api/top.pini"),
            """
            [top::import]
            mid = "../../../mid"

            main::func() -> ():
                print(mid.取数())
                return
            """)
        defer { try? FileManager.default.removeItem(at: 根) }
        let 产物 = try #require(
            PiniTestEnvironment.cliPath(), "缺 pini 产物；设 PINI_CLI_BIN 或先构建")
        let 结果 = try PiniTestEnvironment.runCLI(
            产物, arguments: ["run", "top"], cwd: 根)
        #expect(结果.status == 0, "\(结果.stdout)\(结果.stderr)")
        #expect(结果.stdout.contains("1"))
    }
}
