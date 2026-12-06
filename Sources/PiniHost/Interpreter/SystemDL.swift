import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// 跨平台动态链接薄封装（Darwin `.dylib` / Linux `.so`），只提供 `dlopen`/`dlsym`/`dlclose`。
/// 只回裸地址（`UnsafeMutableRawPointer`）；按精确 C 签名转函数指针由调用侧做，本层不涉 ABI 语义。
enum SystemDL {
    /// 打开动态库：`path` 为库文件路径；失败答 `nil`，错误经 `error()` 取。
    static func open(_ path: String) -> UnsafeMutableRawPointer? {
        return path.withCString { dlopen($0, RTLD_NOW) }
    }

    /// 打开默认句柄：覆盖主可执行体与已加载依赖（含 libc）的搜索域。
    /// `libc` 这类保留库名不经路径搜索，直接在这个域里查符号。
    static func openDefault() -> UnsafeMutableRawPointer? {
        return dlopen(nil, RTLD_NOW)
    }

    /// 在句柄里查符号，答裸地址；查不到答 `nil`。
    static func symbol(_ handle: UnsafeMutableRawPointer?, _ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = handle else { return nil }
        return name.withCString { dlsym(handle, $0) }
    }

    static func close(_ handle: UnsafeMutableRawPointer?) {
        if let handle = handle { dlclose(handle) }
    }

    /// 最近一次 dl 错误（线程局部）；无错误答 `nil`。
    static func error() -> String? {
        let err = dlerror()
        if let err = err { return String(cString: err) }
        return nil
    }
}
