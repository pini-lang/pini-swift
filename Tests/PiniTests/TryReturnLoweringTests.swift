import Testing
@testable import PiniIR

/// 返回位的 try-else：ok 半落进合成槽，再由 return 读回。
/// 三条语句必须共用同一个名字 —— 少了声明就没有栈槽，少了读回就把旧值返回出去。
struct TryReturnLoweringTests: Sendable, PiniSourceLowering {

    private static let 返回值源码 = """
        取数::func(输入: Result<I32, ErrorValue>,) -> (I32,):
            return try 输入 else 错误:
                return 9

        main::func() -> ():
            return
        """

    @Test func 返回位降载成声明与处理与返回三条() throws {
        let module = try lowered(Self.返回值源码)
        var 命中 = 0
        for function in module.functions {
            for statement in function.body {
                guard case .tryStmt(_, _, _, let okTarget, _) = statement, let okTarget else { continue }
                命中 += 1
                let 声明 = function.body.compactMap { statement -> String? in
                    if case .allocVar(let name, _, _, _, _) = statement { return name }
                    return nil
                }
                #expect(声明.contains(okTarget))
                let 读回 = function.body.contains { statement in
                    guard case .returnStmt(let value?, _) = statement,
                        case .load(let name, _) = value
                    else { return false }
                    return name == okTarget
                }
                #expect(读回)
            }
        }
        #expect(命中 == 1)
    }

    @Test func 返回位拒无返回类型的函数() {
        #expect(throws: IRLowerer.IRLoweringError.self) {
            try lowered("""
                坏::func() -> ():
                    let 甲: Result<I32, ErrorValue> = ok(7)
                    return try 甲 else 错误:
                        return
                    return
                """)
        }
    }

    @Test func 返回位拒载荷与返回类型不符() {
        #expect(throws: IRLowerer.IRLoweringError.self) {
            try lowered("""
                窄::func() -> (I32,):
                    let 甲: Result<I64, ErrorValue> = ok(7)
                    return try 甲 else 错误:
                        return 9
                """)
        }
    }
}
