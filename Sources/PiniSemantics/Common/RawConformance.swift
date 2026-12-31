import PiniSyntax

/// `Raw` 的结构判据（对齐 Rust `Copy`）：`[[类型::impl Raw]]` 只是遵循入口，
/// 编译器按已解析的类型结构逐字段 / 成员校验，不全 Raw 报错。
public struct RawConformance {
    /// 首个不满足的字段 / 成员；`path` 为空表示类型自身就不是 Raw。
    public struct Failure: Equatable, Sendable {
        public let path: DiagnosticText
        public let typeName: DiagnosticText

        public init(path: DiagnosticText, typeName: DiagnosticText) {
            self.path = path
            self.typeName = typeName
        }
    }

    public struct Context {
        public let isReferenceType: (String) -> Bool
        public let namedFields: (String) -> [(name: String, type: TypeAnnotation)]?
        public let isEnum: (String) -> Bool
        /// 常量枚举名 → 底层标量名；普通枚举与非常量枚举名返回 nil。
        public let constantEnumUnderlying: (String) -> String?
        public let conformsTo: (String, String) -> Bool
        public let pointerTargetAllowed: (TypeAnnotation) -> Bool

        public init(
            isReferenceType: @escaping (String) -> Bool,
            namedFields: @escaping (String) -> [(name: String, type: TypeAnnotation)]?,
            isEnum: @escaping (String) -> Bool,
            constantEnumUnderlying: @escaping (String) -> String? = { _ in nil },
            conformsTo: @escaping (String, String) -> Bool,
            pointerTargetAllowed: @escaping (TypeAnnotation) -> Bool
        ) {
            self.isReferenceType = isReferenceType
            self.namedFields = namedFields
            self.isEnum = isEnum
            self.constantEnumUnderlying = constantEnumUnderlying
            self.conformsTo = conformsTo
            self.pointerTargetAllowed = pointerTargetAllowed
        }
    }

    public static let traitName = "Raw"
    public let context: Context

    public init(context: Context) {
        self.context = context
    }

    public func failure(for type: TypeAnnotation) -> Failure? {
        var visiting = Set<String>()
        return failure(for: type.unqualified, path: .raw(""), visiting: &visiting)
    }

    private func failure(
        for type: TypeAnnotation, path: DiagnosticText, visiting: inout Set<String>
    ) -> Failure? {
        switch type {
        case .simple(let name, _):
            return failure(forSimple: name, path: path, visiting: &visiting)
        case .qualified:
            return failure(for: type.unqualified, path: path, visiting: &visiting)
        case .pointer(let element, _):
            guard context.pointerTargetAllowed(element.unqualified) else {
                return Failure(path: path, typeName: DiagnosticText("E4-055_t01", ["a0": String(describing: element.describe())]))
            }
            if case .pointer = element.unqualified {
                return failure(for: element.unqualified, path: joined(path, DiagnosticText.key("E4-055_t02")), visiting: &visiting)
            }
            return nil
        case .tuple(_, let elements, _):
            for (index, element) in elements.enumerated() {
                if let failed = failure(
                    for: element.unqualified, path: joined(path, DiagnosticText("E4-055_t03", ["a0": String(describing: index + 1)])),
                    visiting: &visiting)
                {
                    return failed
                }
            }
            return nil
        case .generic(let name, let params, _):
            if name == "Optional" || name == "Result" {
                for (index, param) in params.enumerated() {
                    if let failed = failure(
                        for: param.unqualified, path: joined(path, DiagnosticText("E4-055_t04", ["a0": String(describing: name), "a1": String(describing: index + 1)])),
                        visiting: &visiting)
                    {
                        return failed
                    }
                }
                return nil
            }
            return Failure(path: path, typeName: .raw(type.describe()))
        case .function:
            return Failure(path: path, typeName: .raw(type.describe()))
        }
    }

    private func failure(
        forSimple name: String, path: DiagnosticText, visiting: inout Set<String>
    ) -> Failure? {
        if CPointerTarget.scalarNames.contains(name) { return nil }
        if context.isReferenceType(name) {
            return Failure(path: path, typeName: DiagnosticText("E4-055_t05", ["a0": String(describing: name)]))
        }
        if let underlying = context.constantEnumUnderlying(name) {
            if !CPointerTarget.scalarNames.contains(underlying) {
                return Failure(path: path, typeName: DiagnosticText("E4-055_t06", ["a0": String(describing: name)]))
            }
            guard context.conformsTo(name, Self.traitName) else {
                return Failure(path: path, typeName: DiagnosticText("E4-055_t07", ["a0": String(describing: name)]))
            }
            return nil
        }
        if context.isEnum(name) {
            return Failure(path: path, typeName: DiagnosticText("E4-055_t06", ["a0": String(describing: name)]))
        }
        guard let fields = context.namedFields(name) else {
            return Failure(path: path, typeName: .raw(name))
        }
        guard context.conformsTo(name, Self.traitName) else {
            return Failure(path: path, typeName: DiagnosticText("E4-055_t07", ["a0": String(describing: name)]))
        }
        // 经指针形成的递归回到自身时按成立处理，避免结构判定无限下钻。
        if visiting.contains(name) { return nil }
        visiting.insert(name)
        defer { visiting.remove(name) }
        for field in fields {
            if let failed = failure(
                for: field.type.unqualified, path: joined(path, .raw(field.name)), visiting: &visiting)
            {
                return failed
            }
        }
        return nil
    }

    private func joined(_ prefix: DiagnosticText, _ suffix: DiagnosticText) -> DiagnosticText {
        if prefix.literal == "" { return suffix }
        return DiagnosticText("E4-055_t99", nested: ["a0": prefix, "a1": suffix])
    }
}
