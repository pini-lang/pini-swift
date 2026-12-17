import Foundation
import PiniSemantics
import PiniSyntax

/// 宿主构建缓存条目：包名、源码摘要、依赖源码摘要、构建身份与产物接口摘要。
public struct WorkspaceBuildCacheEntry: Equatable, Sendable {
    public let name: String
    public let source: String
    public let deps: String
    public let identity: String
    public let interfaceHash: String

    public init(
        name: String, source: String, deps: String, identity: String, interfaceHash: String
    ) {
        self.name = name
        self.source = source
        self.deps = deps
        self.identity = identity
        self.interfaceHash = interfaceHash
    }
}

/// 宿主构建缓存：落 `<根>/.build/<profile>/build-state.toml`，只认内容摘要不看文件时间戳。
public struct WorkspaceBuildCache: Equatable, Sendable {
    public static let version = 2
    public let profile: String
    public let entries: [WorkspaceBuildCacheEntry]

    public init(profile: String, entries: [WorkspaceBuildCacheEntry]) {
        self.profile = profile
        self.entries = entries
    }

    public static func path(root: String, profile: String) -> String {
        "\(root)/.build/\(profile)/build-state.toml"
    }

    public func render() -> String {
        var text = "[build-state]\nversion = \(WorkspaceBuildCache.version)\nprofile = \"\(profile)\"\n"
        for entry in entries.sorted(by: { $0.name < $1.name }) {
            text += "\n[[package]]\n"
            text += "name = \"\(entry.name)\"\n"
            text += "source = \"\(entry.source)\"\n"
            text += "deps = \"\(entry.deps)\"\n"
            text += "identity = \"\(entry.identity)\"\n"
            text += "interface = \"\(entry.interfaceHash)\"\n"
        }
        return text
    }

    public static func read(at path: String) -> WorkspaceBuildCache? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var versionSeen: String?
        var profile: String?
        var entries: [WorkspaceBuildCacheEntry] = []
        var current: [String: String]?
        func flush() {
            guard let fields = current else { return }
            defer { current = nil }
            guard let name = fields["name"], !name.isEmpty else { return }
            entries.append(
                WorkspaceBuildCacheEntry(
                    name: name, source: fields["source"] ?? "", deps: fields["deps"] ?? "",
                    identity: fields["identity"] ?? "",
                    interfaceHash: fields["interface"] ?? ""))
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") || line.hasPrefix("#") { continue }
            if line == "[build-state]" { continue }
            if line == "[[package]]" { flush(); current = [:]; continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            if current != nil {
                current?[key] = value
            } else if key == "version" {
                versionSeen = value
            } else if key == "profile" {
                profile = value
            }
        }
        flush()
        guard versionSeen == "\(version)" else { return nil }
        return WorkspaceBuildCache(profile: profile ?? "debug", entries: entries)
    }
}

/// 包源码与生成物的内容摘要：按 src 下 `.pini` 文件与清单、生成目录逐项取摘要。
public enum WorkspaceBuildDigest {
    public static func dataDigest(_ data: Data) -> String {
        SHA256.hexDigest(data)
    }

    public static func packageSource(
        rootPath: String, profile: String, name: String, manifest: ModuleManifest
    ) -> String {
        let fm = FileManager.default
        let packageRoot = rootPath
        let excludes = manifest.buildExclude
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .filter { !$0.isEmpty }
        var parts: [String] = []
        let sourceRoot = packageRoot + "/src"
        if let enumerator = fm.enumerator(atPath: sourceRoot) {
            var files: [String] = []
            for case let rel as String in enumerator {
                guard rel.hasSuffix(LangConfig.sourceSuffix), !rel.contains("__MACOSX") else {
                    continue
                }
                let components = rel.split(separator: "/")
                if components.contains(where: { $0.hasPrefix(".") }) { continue }
                let packageRelative = "src/" + rel
                if excludes.contains(where: { packageRelative == $0 || packageRelative.hasPrefix($0 + "/") }) {
                    continue
                }
                files.append(rel)
            }
            files.sort()
            for rel in files {
                let full = sourceRoot + "/" + rel
                let data = (try? Data(contentsOf: URL(fileURLWithPath: full))) ?? Data()
                parts.append("src/\(rel)=\(SHA256.hexDigest(data))")
            }
        }
        let manifestPath = packageRoot + "/" + FileLoader.manifestFileName
        if let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)) {
            parts.append("pini.toml=\(SHA256.hexDigest(data))")
        }
        let generatedRoot = "\(rootPath)/.build/\(profile)/packages/\(name)/generated"
        if let enumerator = fm.enumerator(atPath: generatedRoot) {
            var files: [String] = []
            for case let rel as String in enumerator {
                if rel.hasSuffix(LangConfig.sourceSuffix) { files.append(rel) }
            }
            files.sort()
            for rel in files {
                let full = generatedRoot + "/" + rel
                let data = (try? Data(contentsOf: URL(fileURLWithPath: full))) ?? Data()
                parts.append("generated/\(rel)=\(SHA256.hexDigest(data))")
            }
        }
        return SHA256.hexDigest(Data(parts.joined(separator: "\n").utf8))
    }

    public static func hostIdentity() -> String {
        let executable = CommandLine.arguments.first ?? ""
        var parts: [String] = ["build-cache-1"]
        if let attributes = try? FileManager.default.attributesOfItem(atPath: executable) {
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            parts.append("host=\(size):\(Int64(mtime))")
        }
        return SHA256.hexDigest(Data(parts.joined(separator: "\n").utf8))
    }
}
