import Foundation
import PiniSyntax

/// 语义警告（非致命诊断，`severity: .warning`，不阻断 run/check，exit 0）。
/// 未使用变量只检测 `emitUnusedWarnings` 里函数/块作用域的局部 `var`/`let`：参数、顶层声明、字段、
/// 枚举关联值、for 模式绑定与 `_`/`_xxx` 前缀都不检测。物化环由 `IRModule.givenReferences` 检出。
public enum SemanticWarning: Error, Equatable {
    case unusedVariable(name: String, location: SourceLocation)
    /// 隐式别名与目标模块名不一致（弱警告——检查不强制，由用户裁决取舍）。
    case implicitAliasNameMismatch(alias: String, targetName: String, location: SourceLocation)
    /// 给定块物化环：路径首尾同名（`甲块 → 乙块 → 甲块`）。环在物化时必然无限递归，警告只负责指出来。
    case givenCycle(path: [String], location: SourceLocation)
    /// 非 enum 错误类型没有写 `码()`：编译器兜底分配了一个码。该码不承诺跨版本稳定，
    /// 警告写明档位与固定办法——不静默是这条规则的全部意义。
    case automaticErrorCode(typeName: String, code: Int32, location: SourceLocation)
    /// 两个错误的码撞在一起：C 侧拿到这个值分不清是谁。手写码可能是有意合并成一个状态，故只提醒。
    case duplicateErrorCode(code: Int32, first: String, others: String, location: SourceLocation)
    /// 声明了 C 变参条目：变参调用只在 LLVM 通道成立，另一个通道会在调用点拒绝。
    /// 警告放在声明处——作者写声明时就知道这条边界，别等跑起来才发现。
    case variadicForeignSymbol(name: String, location: SourceLocation)
    /// 声明里用了字符串句柄：句柄由运行时段持有，`pini` 进程里没有这些符号。
    /// 与变参同一条理由 —— 通道缺口写在声明处，不留给调用点去发现。
    case stringHandleForeignSymbol(name: String, location: SourceLocation)
    /// 同作用域内两个名字的形近骨架（UTS 39）相同而 NFC 不同：看着一样，其实是两个符号。
    /// 只警告不改写——两者可能都是有意写的，安全提示到此为止。
    case confusableIdentifier(name: String, existing: String, location: SourceLocation)
    /// 注入别名在本文件一个符号都没被引用：整行 import 可删。三条通道任一用过即不清——
    /// 裸名、裸 `.用例`、`_别名.符号` 限定访问，缺一条就会把仍在用的行判成死行。
    case unusedInjectedAlias(alias: String, targetName: String, location: SourceLocation)
    /// `using` 形参写给定默认实例：实例跨调用点共享，多处写入存在数据竞争风险。
    case usingParameterWrite(parameterName: String, location: SourceLocation)
    /// `as` 两侧类型相同：转换不改变值，提示作者去掉无作用的写法。
    case sameTypeCast(typeName: String, location: SourceLocation)
}

extension SemanticWarning {
    /// 环路径的展示形。三处拼装文案共用这一份：箭头变了不会只改到其中一处。
    public var cyclePathText: String? {
        guard case .givenCycle(let path, _) = self else { return nil }
        return path.joined(separator: " → ")
    }
}

extension SemanticWarning: DiagnosticProviding {
    public var diagnosticCode: String {
        switch self {
        case .unusedVariable: return "\(DiagnosticDomain.warning.rawValue)-001"
        case .implicitAliasNameMismatch: return "\(DiagnosticDomain.warning.rawValue)-002"
        case .givenCycle: return "\(DiagnosticDomain.warning.rawValue)-003"
        case .automaticErrorCode: return "\(DiagnosticDomain.warning.rawValue)-004"
        case .duplicateErrorCode: return "\(DiagnosticDomain.warning.rawValue)-005"
        case .variadicForeignSymbol: return "\(DiagnosticDomain.warning.rawValue)-006"
        case .stringHandleForeignSymbol: return "\(DiagnosticDomain.warning.rawValue)-007"
        case .confusableIdentifier: return "\(DiagnosticDomain.warning.rawValue)-008"
        case .unusedInjectedAlias: return "\(DiagnosticDomain.warning.rawValue)-010"
        case .usingParameterWrite: return "\(DiagnosticDomain.warning.rawValue)-011"
        case .sameTypeCast: return "\(DiagnosticDomain.warning.rawValue)-012"
        }
    }
    public var diagnosticSeverity: DiagnosticSeverity { .warning }
    public var suggestion: String? {
        switch self {
        case .confusableIdentifier:
            return "两个名字看起来一样；若是有意为之可忽略，否则改名以示区别"
        case .unusedInjectedAlias(let alias, _, _):
            return "删掉 `\(alias) = ...` 这行：它把目标包的公开名灌进本文件裸名空间，本文件一处未引用"
        case .sameTypeCast(let typeName, _):
            return "去掉 `as \(typeName)`：操作数已是该类型，转换没有作用"
        default:
            return nil
        }
    }
    public var diagnosticLocation: SourceLocation {
        switch self {
        case .unusedVariable(_, let loc): return loc
        case .implicitAliasNameMismatch(_, _, let loc): return loc
        case .givenCycle(_, let loc): return loc
        case .automaticErrorCode(_, _, let loc): return loc
        case .duplicateErrorCode(_, _, _, let loc): return loc
        case .variadicForeignSymbol(_, let loc): return loc
        case .stringHandleForeignSymbol(_, let loc): return loc
        case .confusableIdentifier(_, _, let loc): return loc
        case .unusedInjectedAlias(_, _, let loc): return loc
        case .usingParameterWrite(_, let loc): return loc
        case .sameTypeCast(_, let loc): return loc
        }
    }
}
