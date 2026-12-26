import Foundation
import PiniIR
import PiniSemantics
import PiniSyntax

/// 外来面运行时：库句柄、符号表、thunk 缓存与数据符号地址都归它一处。
/// 解析在装配期一次做完，调用点只查表 —— 同一名字只生成一份 thunk，错误也更早浮出。
final class ForeignRuntime {
    private let loader = FFILoader()
    private var functions: [String: IRForeignFunction] = [:]
    private var thunks: [String: ([Value]) throws -> Value] = [:]
    private var dataValues: [String: RawPointerValue] = [:]
    private var config: FFIConfig = .default

    /// 装配：记下声明面、加载 `[ffi].libs`、把每个符号解析一遍。
    /// 句柄与符号都缓存，之后的调用点不再走动态链接器。
    func prepare(module: IRModule, config: FFIConfig, location: SourceLocation) throws {
        self.config = config
        functions = [:]
        thunks = [:]
        dataValues = [:]
        for block in module.foreigns {
            for function in block.funcs { functions[function.name] = function }
        }
        try loader.preload(libraries: config.libs, searchPaths: config.searchPaths, location: location)
        for name in functions.keys.sorted() {
            guard let function = functions[name] else { continue }
            // 变参与句柄在调用点就报明确错误，不必先解析符号。
            if function.isVariadic { continue }
            if function.params.contains(.stringHandle) || function.returnType == .stringHandle { continue }
            if RuntimeOps.libcShim(named: name, params: function.params) != nil { continue }
            _ = try loader.resolve(symbol: name, location: location)
        }
        for block in module.foreigns {
            for entry in block.data {
                let address = try loader.resolve(symbol: entry.name, location: location)
                dataValues[entry.name] = RawPointerValue(
                    pointer: address,
                    elemType: ForeignThunk.annotation(for: entry.type),
                    freesMemory: false)
            }
        }
    }

    /// 名字是否在外来声明面里：翻译期据此决定发外来调用而不是报缺口。
    func declares(_ name: String) -> Bool { functions[name] != nil }

    /// 调用一个外来函数：先 libc 垫片，再按签名生成的 thunk。
    /// 变参与句柄都在求值之后、真正调用之前拒绝，消息与两条通道的判据同源。
    /// 带回调的签名不缓存：桩要绑到本次执行机上，换一个执行机就绑错了。
    func call(
        name: String, arguments: [Value], location: SourceLocation,
        invokeCallback: @escaping (Int, [Value]) throws -> Value
    ) throws -> Value {
        guard let function = functions[name] else {
            throw RuntimeError.invalidOperation(reason: DiagnosticText("E5-006_r01", ["a0": String(describing: name)]), location: location)
        }
        if function.isVariadic {
            throw RuntimeError.variadicCallUnsupported(name: name, location: location)
        }
        // 句柄的符号只活在运行时段里，`pini` 进程装载不到它：要么换通道，要么把句柄留在 C 侧。
        if function.params.contains(.stringHandle) || function.returnType == .stringHandle {
            throw RuntimeError.stringHandleCallUnsupported(name: name, location: location)
        }
        if let shim = RuntimeOps.libcShim(named: name, params: function.params) {
            return try shim(arguments)
        }
        if hasCallback(function) {
            let thunk = try makeThunk(
                name: name, function: function, location: location,
                invokeCallback: invokeCallback)
            return try thunk(arguments)
        }
        let thunk = try cachedThunk(
            name: name, function: function, location: location, invokeCallback: invokeCallback)
        return try thunk(arguments)
    }

    /// 数据符号地址：地址由链接期决定，这里是解析结果，不是快照。
    func dataAddress(name: String, location: SourceLocation) throws -> RawPointerValue {
        guard let address = dataValues[name] else {
            throw RuntimeError.invalidOperation(
                reason: DiagnosticText("E5-006_r02", ["a0": String(describing: name)]), location: location)
        }
        return address
    }

    /// thunk 缓存：首次调用时按签名生成，之后同一份复用。
    private func cachedThunk(
        name: String, function: IRForeignFunction, location: SourceLocation,
        invokeCallback: @escaping (Int, [Value]) throws -> Value
    ) throws -> ([Value]) throws -> Value {
        if let cached = thunks[name] { return cached }
        let thunk = try makeThunk(
            name: name, function: function, location: location, invokeCallback: invokeCallback)
        thunks[name] = thunk
        return thunk
    }

    /// 按签名生成一份 thunk：解析符号、编组调用。
    private func makeThunk(
        name: String, function: IRForeignFunction, location: SourceLocation,
        invokeCallback: @escaping (Int, [Value]) throws -> Value
    ) throws -> ([Value]) throws -> Value {
        let symbol = try loader.resolve(symbol: name, location: location)
        return try ForeignThunk.make(
            symbol: symbol, name: name,
            params: function.params, returnType: function.returnType,
            location: location, invokeCallback: invokeCallback)
    }

    /// 签名里是否有回调形参：这类 thunk 与执行机绑定，不进缓存。
    private func hasCallback(_ function: IRForeignFunction) -> Bool {
        for param in function.params {
            if case .callback = param { return true }
        }
        return false
    }
}
