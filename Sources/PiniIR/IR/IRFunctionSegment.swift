import Foundation

/// 函数段：一个自含的函数切片。含函数头、函数体、体内闭包（宿主侧嵌在函数体树里）与类型引用。
/// 段与段之间不共享下标，跨段引用只按符号名与类型键；段次序即函数表次序。
public struct IRFunctionSegment: Equatable {
    public let name: String
    public let function: IRFunction

    public init(function: IRFunction) {
        self.name = function.name
        self.function = function
    }
}

/// 声明面：模块里不归任何函数段的部分——类型与枚举、外部块、C 导出面与布局。
public struct IRModuleSurface: Equatable {
    public let types: [IRTypeDecl]
    public let enums: [IREnumDecl]
    public let foreigns: [IRForeignBlock]
    public let export: IRExportBlock?
    public let layout: IRLayout

    public init(
        types: [IRTypeDecl] = [], enums: [IREnumDecl] = [], foreigns: [IRForeignBlock] = [],
        export: IRExportBlock? = nil, layout: IRLayout = .standard
    ) {
        self.types = types
        self.enums = enums
        self.foreigns = foreigns
        self.export = export
        self.layout = layout
    }
}

extension IRModule {
    /// 按段装配：声明面加段集合拼出模块；引用表由调用方按各自的判据算好传入。
    public static func assemble(
        surface: IRModuleSurface,
        segments: [IRFunctionSegment],
        givenReferences: [String: [String]] = [:],
        callReferences: [String: [String]] = [:]
    ) -> IRModule {
        IRModule(
            functions: segments.map { $0.function }, types: surface.types, enums: surface.enums,
            foreigns: surface.foreigns, export: surface.export, layout: surface.layout,
            givenReferences: givenReferences, callReferences: callReferences)
    }

    /// 取声明面：与段集合相对的非函数部分。
    public var surface: IRModuleSurface {
        IRModuleSurface(
            types: types, enums: enums, foreigns: foreigns, export: export, layout: layout)
    }

    /// 取段集合：按函数表次序每函数一段。
    public var segments: [IRFunctionSegment] {
        functions.map { IRFunctionSegment(function: $0) }
    }
}
