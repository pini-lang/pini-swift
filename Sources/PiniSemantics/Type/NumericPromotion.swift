import Foundation

/// 数值同族加宽：整数族按位宽取较宽者，浮点族同理；跨族（整型与浮点、有符号与无符号之间不算跨族）
/// 返回 nil，调用方据此报「同族数值」。二元运算的结果类型与两侧一致性的判据都取自这里。
enum NumericPromotion {
    /// 整数位宽：I8 / U8 为 8，其余按名字里的位数；非整数族答 nil。
    static func integerWidth(_ name: String) -> Int? {
        switch name {
        case "I8", "U8": return 8
        case "I16", "U16": return 16
        case "I32", "U32": return 32
        case "I64", "U64": return 64
        default: return nil
        }
    }

    /// 浮点位宽：只有 F32 / F64 两个登记名。
    static func floatWidth(_ name: String) -> Int? {
        switch name {
        case "F32": return 32
        case "F64": return 64
        default: return nil
        }
    }

    /// 较宽的同族名：两个整数取位宽大的，两个浮点取位宽大的；跨族或未知名答 nil。
    /// 位宽相同时取左侧，保留源码里的书写的那个类型名。
    static func widerName(_ left: String, _ right: String) -> String? {
        if let lw = integerWidth(left), let rw = integerWidth(right) {
            return lw >= rw ? left : right
        }
        if let lw = floatWidth(left), let rw = floatWidth(right) {
            return lw >= rw ? left : right
        }
        return nil
    }
}
