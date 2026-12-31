import Foundation
import PiniSyntax

/// 文件 / 目录加载器：把磁盘上的源文件（后缀见 `LangConfig.sourceSuffix`）解析为 `Package`。
/// 只负责读取、词法/语法解析与聚合——跨文件符号解析、可见性 enforce、清单语义化由
/// `SemanticAnalyzer` / `TypeChecker` 消费 `Package` 时落地。
public struct FileLoader {

    /// 解析单个源文件为 `Package`（单文件模式，向后兼容）。
    /// - 模块名：目录名兜底（后续阶段优先取 `pini.toml` 的 `name`）。
    public static func loadFile(path: String) throws -> Package {
        let source = try String(contentsOfFile: path, encoding: .utf8)
        let unit = try parseUnit(fileName: path, source: source)
        let dirName = (path as NSString).deletingLastPathComponent
        let name = dirName.components(separatedBy: "/").last ?? "main"
        return Package(name: name, fileUnits: [unit])
    }

    /// 解析目录外的单个源文件为 `FileUnit`：生成模块落在构建目录里，扫描器按点前缀跳过它们，
    /// 只能由计划显式登记后逐个读入。后缀不参与判定——路径由计划给出，不靠猜。
    public static func loadUnit(path: String) throws -> FileUnit {
        let source = try String(contentsOfFile: path, encoding: .utf8)
        return try parseUnit(fileName: path, source: source)
    }

    /// 解析目录为 `Package`：递归扫描 `LangConfig.sourceSuffix` 源文件。模块名优先取目录内 `pini.toml`
    /// 的 `[package] name`，无清单时取目录名。无清单的目录在 CLI 层被视为一组独立程序，
    /// 此处仅负责物理聚合。
    public static func loadDirectory(
        path: String, manifest: ModuleManifest? = nil, withStdlib: Bool = true
    ) throws -> Package {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: path) else {
            throw LoaderError.cannotReadDirectory(path: path)
        }
        // `[build] exclude` 显式排除：被排除路径（目录前缀或全路径）从模块包加载中剔除，
        // run / check / build / test 全目标统一生效。
        let excludeEntries = (manifest?.buildExclude ?? []).map { (entry: String) -> String in
            let trimmed = entry.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.isEmpty ? entry : trimmed
        }
        var units: [FileUnit] = []
        for case let rel as String in enumerator {
            guard rel.hasSuffix(LangConfig.sourceSuffix), !rel.contains("__MACOSX"),
                !FileLoader.isInsideDotPath(rel)
            else { continue }  // R5 点前缀不扫描
            if excludeEntries.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) { continue }
            // 嵌套清单词法包含——相对路径上任一祖先目录含 `pini.toml` 即属嵌套模块，
            // 其源码不进父包。父扫描侧与 import 加载侧必须同判据，否则两个 deps 模块的
            // 同名顶级符号会在父包相撞。
            var nested = false
            var dirParts = (rel as NSString).deletingLastPathComponent
            var checked = Set<String>()
            while dirParts != "." && dirParts != "/" && !dirParts.isEmpty {
                if checked.contains(dirParts) { break }
                checked.insert(dirParts)
                if fm.fileExists(atPath: (path as NSString).appendingPathComponent(dirParts + "/" + manifestFileName)) {
                    nested = true
                    break
                }
                dirParts = (dirParts as NSString).deletingLastPathComponent
            }
            if nested { continue }
            let full = (path as NSString).appendingPathComponent(rel)
            let source = try String(contentsOfFile: full, encoding: .utf8)
            units.append(try parseUnit(fileName: full, source: source))
        }
        // 显式排序，使跨文件注册 / 检查顺序确定（避免 enumerator 顺序不确定导致的偶发行为）。
        units.sort { $0.fileName < $1.fileName }
        let name = manifest?.name ?? (path as NSString).lastPathComponent
        let package = Package(name: name, fileUnits: units, rootPath: path)
        return withStdlib ? package.assemblingStdlib() : package
    }

    /// 模块清单文件名。模块边界以「目录内是否存在此文件」作哨兵判定，故文件名必须语言级特异：
    /// 通名（如 `module.toml`）会被外来工程携带的同名文件误判。
    public static let manifestFileName = "pini.toml"
    /// 清单文件的备用名 `module.toml`。命中一律**报错**而非静默忽略——若被当作「无清单」，
    /// 该目录会从「模块边界」退化为「普通文件」，其下源码被父模块扫入且**全程不报错**，
    /// 症状（"这目录的文件怎么被扫进去了"）离原因很远。
    public static let legacyManifestFileName = "module.toml"

    /// 点前缀路径组件不参与源码扫描：任一组件以 `.` 开头即整棵子树跳过，只取 `.` 不取 `_`
    /// （`_` 在 Pini 是 package 级可见性语义）。`subpathsOfDirectory` 的相对路径分不出末段是文件
    /// 还是目录，故以点开头的文件也跳过——这是「目录不扫描」的超集，且避免把 `.pini/` 当源文件读。
    public static func isInsideDotPath(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// 在目录中寻找并解析 `pini.toml`；不存在则返回 `nil`（隐式根模块兜底）。
    /// 它是 CLI 与加载器识别「这是一个显式多文件模块」的唯一信号。
    public static func loadManifest(directory: String) throws -> ModuleManifest? {
        let tomlPath = (directory as NSString).appendingPathComponent(manifestFileName)
        let legacyPath = (directory as NSString).appendingPathComponent(legacyManifestFileName)
        if !FileManager.default.fileExists(atPath: tomlPath) {
            if FileManager.default.fileExists(atPath: legacyPath) {
                throw LoaderError.legacyManifestName(path: legacyPath)
            }
            return nil
        }
        let text = try String(contentsOfFile: tomlPath, encoding: .utf8)
        let manifest = try parseManifest(text, path: tomlPath)
        // 把 `[ffi].search_paths` 的非绝对项规一为「相对本模块目录」的绝对路径，
        // 使 FFI 搜索与调用 cwd 解耦（示例可在任意检出位置独立运行）。
        // 绝对路径（如系统库 /usr/lib）原样保留；无 `[ffi]` 表时此步为空操作。
        guard let ffi = manifest.ffi, !ffi.searchPaths.isEmpty else { return manifest }
        let resolved = ffi.searchPaths.map { (sp: String) -> String in
            (sp as NSString).isAbsolutePath
                ? sp
                : (directory as NSString).appendingPathComponent(sp)
        }
        let normalized = FFIConfig(abi: ffi.abi, searchPaths: resolved, libs: ffi.libs)
        return ModuleManifest(
            name: manifest.name, version: manifest.version,
            taps: manifest.taps,
            require: manifest.require, requireTaps: manifest.requireTaps,
            resources: manifest.resources, resourcesTaps: manifest.resourcesTaps,
            replaces: manifest.replaces,
            ffi: normalized, buildExclude: manifest.buildExclude,
            entryPoints: manifest.entryPoints, targets: manifest.targets)
    }

    /// 自 `path`（文件或目录）向上定位所属模块根：逐级找含合法 `pini.toml` 的目录，抵达文件系统根
    /// 仍未见则返回 `nil`（独立文件 / 目录语义）。清单非法向上抛出——坏清单不当「无模块」。
    /// 工作区清单是边界而非包根，文件落在其下时返回 `nil`。
    public static func locateModuleRoot(for path: String) throws -> String? {
        var isDir: ObjCBool = false
        let start =
            (FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue)
            ? path
            : (path as NSString).deletingLastPathComponent
        var dir = URL(fileURLWithPath: start).standardized.path
        while true {
            if try WorkspaceManifest.load(directory: dir) != nil { return nil }
            if try loadManifest(directory: dir) != nil { return dir }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { return nil }
            dir = parent
        }
    }

    // MARK: - 内部

    /// 解析单个源文件为 `FileUnit`。
    /// 非 private：`ModuleDependencyLoader` 复用它，使两条加载路径共享**一份**解析实现
    /// （两处各写一遍词法/语法解析，行为会随调用点漂移）。
    static func parseUnit(fileName: String, source: String) throws -> FileUnit {
        let scan = FrontEnd.scan(source: source, fileName: fileName)
        switch scan.outcome {
        case .parsed(let module):
            return FileUnit(
                fileName: fileName, module: module, warnings: scan.warnings,
                parserWarnings: scan.parserWarnings)
        case .lexFailed(let error):
            throw error
        case .parseFailed(_, let errors):
            // 聚合该文件的所有解析错误一次性抛出（而非只抛首个），避免错误被吞。
            if errors.count == 1 {
                throw errors[0]
            }
            throw LoaderError.parseErrors(file: fileName, errors: errors)
        case .expandFailed(let errors):
            // 展开错误同样是整批：一条 unroll 里可能同时有表与体的两处问题。
            throw UnrollExpander.Failure(errors: errors)
        }
    }
}

/// FFI 模块配置（`pini.toml` 的 `[ffi]` 表，解释器 dlsym 加载用）。`abi` 全局唯一、默认 `"C"`、
/// 子模块不可覆盖；`searchPaths` 分层追加（子模块追加在父模块之后）；`libs` 全局统一链接。
/// `headers` 与 `includePaths` 只服务宏常量求值：`#include` 的实参与 `-I` 路径，空即本模块不声明宏。
public struct FFIConfig: Equatable, Sendable {
    public let abi: String
    public let searchPaths: [String]
    public let libs: [String]
    public let headers: [String]
    public let includePaths: [String]
    /// 预处理宏定义，形如 `NAME` 或 `NAME=VALUE`。头文件集合与宏定义必须成对：
    /// 只看头文件不看定义，同一份头文件在不同配置下会算出不同的宏值。
    public let defines: [String]

    public init(
        abi: String = "C", searchPaths: [String] = [], libs: [String] = [],
        headers: [String] = [], includePaths: [String] = [], defines: [String] = []
    ) {
        self.abi = abi
        self.searchPaths = searchPaths
        self.libs = libs
        self.headers = headers
        self.includePaths = includePaths
        self.defines = defines
    }

    /// 系统默认搜索路径（libc 等系统库无需显式 `[ffi].search_paths`）。
    public static let `default` = FFIConfig(
        abi: "C",
        searchPaths: ["/usr/lib", "/usr/local/lib", "/opt/homebrew/lib"],
        libs: []
    )

    /// 子模块 `[ffi]` 追加到父模块之后（分层追加语义）；`abi` 以父（根）为准、不可覆盖。
    public func merging(submodule other: FFIConfig) -> FFIConfig {
        FFIConfig(
            abi: self.abi, searchPaths: self.searchPaths + other.searchPaths,
            libs: self.libs + other.libs, headers: self.headers + other.headers,
            includePaths: self.includePaths + other.includePaths,
            defines: self.defines + other.defines)
    }
}

/// 模块清单（`pini.toml`）：`[package]`（`name` 必需且覆盖目录名）、`[ffi]`、`[build] exclude`，
/// 以及 `[tap]`（从哪来）、`[require]`/`[require.<tap>]`（可 import、激活 MVS）、
/// `[resources]`/`[resources.<tap>]`（不可 import、不参与 MVS）、`[replace]`；`[dependencies]` 命中即报错。
public struct ModuleManifest: Equatable {
    public let name: String
    public let version: String?
    /// `[tap]` 源声明（名 → `github:org` / `git:url` / `file:path`）。
    public let taps: [String: String]
    /// `[require]` 模块依赖（名 → 版本约束，未知写 `*` 由 refresh 回填）。
    public let require: [String: String]
    /// `[require.<tap>]` 指定 tap 的依赖。
    public let requireTaps: [String: [String: String]]
    /// `[resources]` 资源（不可 import、不参与 MVS）。
    public let resources: [String: String]
    /// `[resources.<tap>]` 指定 tap 的资源。
    public let resourcesTaps: [String: [String: String]]
    /// `[replace]` 强制版本 / 本地 / 换 fork（仅主模块生效）。
    public let replaces: [String: String]
    /// `[ffi]` FFI 配置；无 `[ffi]` 表时为 `nil`（解释器回退 `FFIConfig.default`）。
    public let ffi: FFIConfig?
    /// `[build] exclude`：模块包加载排除路径（相对模块根，目录前缀匹配，`loadDirectory` 统一生效；
    /// `pini test` 显式路径可加回）。
    public let buildExclude: [String]
    /// 入口文件的兼容视图，完整 target 身份保存在 `targets`。
    public let entryPoints: [String]
    /// `[lib]`、`[[bin]]` 与 `[[test]]` 声明的构建目标。
    public let targets: [ModuleTarget]

    public init(
        name: String, version: String? = nil,
        taps: [String: String] = [:],
        require: [String: String] = [:], requireTaps: [String: [String: String]] = [:],
        resources: [String: String] = [:], resourcesTaps: [String: [String: String]] = [:],
        replaces: [String: String] = [:],
        ffi: FFIConfig? = nil, buildExclude: [String] = [], entryPoints: [String] = [],
        targets: [ModuleTarget] = []
    ) {
        self.name = name
        self.version = version
        self.taps = taps
        self.require = require
        self.requireTaps = requireTaps
        self.resources = resources
        self.resourcesTaps = resourcesTaps
        self.replaces = replaces
        self.ffi = ffi
        self.buildExclude = buildExclude
        self.entryPoints = entryPoints
        self.targets = targets
    }
}

/// 加载器错误。
public enum LoaderError: Error, Equatable {
    case cannotReadDirectory(path: String)
    case invalidManifest(path: String)
    /// 清单文件名是 `module.toml`。必须报错而非静默当作「无清单」——
    /// 否则该目录会从模块边界退化为普通文件，源码被父模块扫入。
    case legacyManifestName(path: String)
    /// 清单里出现 `[dependencies]` 节即报错；该节不参与解析，静默忽略会吞掉依赖声明。
    case unsupportedDependenciesSection(path: String)
    /// 单文件解析产生的多个错误（聚合一次性抛出，避免只报首个而吞没其余）。
    case parseErrors(file: String, errors: [ParserError])
    /// 工作区根清单存在，但成员或共享配置形状非法。
    case invalidWorkspace(path: String, reason: DiagnosticText)
}

extension LoaderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cannotReadDirectory(let path):
            return DiagnosticResources.shared.message(
                code: "E0-001", args: ["path": path], fallback: "cannot read directory: \(path)")
        case .invalidManifest(let path):
            return DiagnosticResources.shared.message(
                code: "E0-002", args: ["path": path], fallback: "invalid pini.toml: \(path)")
        case .legacyManifestName(let path):
            return DiagnosticResources.shared.message(code: "E0-003", args: ["path": path], fallback: path)
        case .unsupportedDependenciesSection(let path):
            return DiagnosticResources.shared.message(code: "E0-004", args: ["path": path], fallback: path)
        case .parseErrors(let file, let errors):
            let details = errors.map { " - \(String(describing: $0))" }.joined(separator: "\n")
            return "解析错误（\(file)）：\n\(details)"
        case .invalidWorkspace(let path, let reason):
            return DiagnosticResources.shared.message(
                code: "E0-005", args: ["path": path, "reason": DiagnosticResources.shared.render(reason, language: .zh)],
                fallback: path)
        }
    }
}

// 清单解析：通用两级收集委托给 `MiniTOML`，此处只做清单形状的归类：
// `[package]`（name 必需）、`[ffi]`、`[build]`、`[tap]`/`[require]`/`[resources]`/`[replace]`
// 及其点分子表；**`[dependencies]` 命中即报错**；未知表容错忽略。
private func parseManifest(_ text: String, path: String) throws -> ModuleManifest {
    let doc = MiniTOML.parse(text)

    // [dependencies] 的拒绝须在容错判断之前，否则会被当作未知表忽略。
    if doc.tables.keys.contains("dependencies") {
        throw LoaderError.unsupportedDependenciesSection(path: path)
    }
    guard let n = doc.plain("package")["name"], !n.isEmpty else {
        throw LoaderError.invalidManifest(path: path)
    }
    let pkg = doc.plain("package")
    let ffiRaw = doc.plain("ffi")
    let ffi: FFIConfig? =
        (ffiRaw["abi"] != nil || !(ffiRaw["search_paths"] ?? "").isEmpty || !(ffiRaw["libs"] ?? "").isEmpty
            || !(ffiRaw["headers"] ?? "").isEmpty || !(ffiRaw["include_paths"] ?? "").isEmpty
            || !(ffiRaw["defines"] ?? "").isEmpty)
        ? FFIConfig(
            abi: ffiRaw["abi"] ?? "C",
            searchPaths: MiniTOML.parseArray(ffiRaw["search_paths"] ?? "[]"),
            libs: MiniTOML.parseArray(ffiRaw["libs"] ?? "[]"),
            headers: MiniTOML.parseArray(ffiRaw["headers"] ?? "[]"),
            includePaths: MiniTOML.parseArray(ffiRaw["include_paths"] ?? "[]"),
            defines: MiniTOML.parseArray(ffiRaw["defines"] ?? "[]"))
        : nil
    // [tap.X] 子表：取其（单一）值的键值并入 taps（X → spec）；[tap] 平表条目同名优先。
    var taps = doc.plain("tap")
    for (tapName, kv) in doc.subTables("tap") where taps[tapName] == nil {
        taps[tapName] = kv.values.first
    }
    let buildExclude = MiniTOML.parseArray(doc.plain("build")["exclude"] ?? "[]")

    // 每个 target 保留名字、类别和入口；入口仍同步进旧视图，避免旧调用方被迫同批迁移。
    var targets: [ModuleTarget] = []
    for table in doc.arrayTables["bin"] ?? [] {
        guard let entry = table["entry"], !entry.isEmpty else { throw LoaderError.invalidManifest(path: path) }
        targets.append(ModuleTarget(name: table["name"] ?? n, kind: .executable, entry: entry))
    }
    let library = doc.plain("lib")
    if !library.isEmpty {
        guard let entry = library["entry"], !entry.isEmpty else { throw LoaderError.invalidManifest(path: path) }
        targets.append(ModuleTarget(name: library["name"] ?? n, kind: .library, entry: entry))
    }
    for table in doc.arrayTables["test"] ?? [] {
        guard let entry = table["entry"], !entry.isEmpty else { throw LoaderError.invalidManifest(path: path) }
        targets.append(ModuleTarget(name: table["name"] ?? "\(n)-tests", kind: .test, entry: entry))
    }
    let entryPoints = targets.map(\.entry)

    return ModuleManifest(
        name: n, version: pkg["version"],
        taps: taps,
        require: doc.plain("require"), requireTaps: doc.subTables("require"),
        resources: doc.plain("resources"), resourcesTaps: doc.subTables("resources"),
        replaces: doc.plain("replace"),
        ffi: ffi, buildExclude: buildExclude, entryPoints: entryPoints, targets: targets)
}

/// 解析 TOML 内联数组字面量 `["a", "b"]` / `[ "a" ]` → 字符串数组；非数组原样返回单元素。
private func parseTOMLArray(_ value: String) -> [String] {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return [trimmed.stripQuotes()] }
    let inner = trimmed.dropFirst().dropLast()
    return
        inner
        .split(separator: ",", omittingEmptySubsequences: true)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).stripQuotes() }
        .filter { !$0.isEmpty }
}

extension String {
    /// 去除字符串首尾的双引号（用于解析 `key = "value"` 形式的 TOML 值）。
    func stripQuotes() -> String {
        var s = self
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        return s
    }
}
