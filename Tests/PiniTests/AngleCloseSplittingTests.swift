import Foundation
import PiniSyntax
import Testing

/// 右尖号闭合的拆分面：词法把并写 `>>` 压成一条右移记号，类型位与块头按两颗 `>` 供给。
/// 覆盖嵌套泛型的字段 / 形参 / 返回三个标注位、嵌套实参的构造调用、泛型特征扩展头与相邻扩展块，
/// 并钉住前瞻回退后移位记号仍在原位。
struct AngleCloseSplittingTests: Sendable {

    private func module(_ source: String) throws -> Module {
        let lexer = Lexer(source: source, fileName: "inline.pini")
        let result = Parser(tokens: try lexer.tokenize(), fileName: "inline.pini")
            .parseModuleCollectingErrors()
        guard result.errors.isEmpty else { throw result.errors[0] }
        return result.module
    }

    /// 取出 `Array<Array<T>>` 的最内层类型名；形状不符时 nil。
    private func innerElementName(_ annotation: TypeAnnotation?) -> String? {
        guard case .generic(let outer, let outerParams, _)? = annotation, outer == "Array",
            case .generic(let inner, let innerParams, _)? = outerParams.first, inner == "Array",
            case .simple(let name, _)? = innerParams.first
        else { return nil }
        return name
    }

    /// 取出 `Array<T>` 的元素类型名；形状不符时 nil。
    private func elementName(_ annotation: TypeAnnotation?) -> String? {
        guard case .generic(let outer, let params, _)? = annotation, outer == "Array",
            case .simple(let name, _)? = params.first
        else { return nil }
        return name
    }

    /// 剥掉调用包装，露出构造节点本身；不经调用包装时原样返回。
    /// 类型名写全限定形式：`Foundation` 也导出了一个同名泛型 `Expression`。
    private func constructCallee(_ expression: PiniSyntax.Expression) -> PiniSyntax.Expression {
        if case .call(let callee, _, _) = expression { return callee }
        return expression
    }

    @Test("字段位嵌套泛型按两颗 `>` 收尾")
    func fieldAnnotationSplitsMergedClose() throws {
        let 模块 = try module(
            """
            (外)
            内: Array<Array<I32>>

            main|func() -> ():
                return
            """)
        guard case .structDecl(let 结构)? = 模块.declarations.first else {
            Issue.record("首条声明应为结构块")
            return
        }
        #expect(innerElementName(结构.fields.first?.typeAnnotation) == "I32")
    }

    @Test("形参与返回位同样拆开并写的 `>>`")
    func parameterAndReturnSplitMergedClose() throws {
        let 模块 = try module(
            """
            取|func(参: Array<Array<I32>>) -> (Array<Array<I32>>,):
                return 参
            """)
        guard case .funcDecl(let 函数)? = 模块.declarations.first else {
            Issue.record("首条声明应为裸函数")
            return
        }
        #expect(innerElementName(函数.params.first?.typeAnnotation) == "I32")
        #expect(innerElementName(函数.returnTypes.first) == "I32")
    }

    @Test("嵌套实参的构造调用不被读成比较链")
    func nestedTypeArgumentStaysConstruct() throws {
        let 模块 = try module(
            """
            main|func() -> ():
                let 盒 = 容器<Array<I32>>()
                let 深 = 容器<Array<Array<I32>>>()
                return
            """)
        guard case .funcDecl(let 函数)? = 模块.declarations.first else {
            Issue.record("首条声明应为裸函数")
            return
        }
        let 语句 = 函数.body?.statements ?? []
        guard 语句.count >= 2, case .varDecl(_, _, let 单层?, _, _) = 语句[0],
            case .varDecl(_, _, let 双层?, _, _) = 语句[1]
        else {
            Issue.record("应有两条带初值的变量声明")
            return
        }
        guard case .genericConstruct(let 名, let 单层实参, _, _) = constructCallee(单层) else {
            Issue.record("构造调用应落在泛型构造节点上，实际 \(单层)")
            return
        }
        #expect(名 == "容器")
        #expect(elementName(单层实参.first) == "I32")

        guard case .genericConstruct(_, let 双层实参, _, _) = constructCallee(双层) else {
            Issue.record("三连尖号的构造调用应落在泛型构造节点上，实际 \(双层)")
            return
        }
        #expect(innerElementName(双层实参.first) == "I32")
    }

    @Test("泛型特征扩展头的三连尖号仍按两颗闭合")
    func genericTraitExtensionClosesWithTwoAngles() throws {
        let 模块 = try module(
            """
            <<容器<T>>>
            容量|self() -> (I32,):
                return 0
            """)
        guard case .extensionDecl(let 扩展)? = 模块.declarations.first else {
            Issue.record("首条声明应为特征扩展块")
            return
        }
        #expect(扩展.kind == .traitExt)
        #expect(扩展.targetType == "容器")
        #expect(扩展.genericParams.map(\.name) == ["T"])
        #expect(扩展.methods.count == 1)
    }

    @Test("相邻特征扩展块各自成块")
    func adjacentTraitExtensionsStaySeparate() throws {
        let 模块 = try module(
            """
            <<甲>>
            一|self() -> ():
                pass

            <<乙>>
            二|self() -> ():
                pass
            """)
        let 目标 = 模块.declarations.compactMap { decl -> String? in
            guard case .extensionDecl(let 扩展) = decl else { return nil }
            return 扩展.targetType
        }
        #expect(目标 == ["甲", "乙"])
    }

    @Test("括号内续行的 `<<` 仍是移位")
    func continuedLineShiftStaysShift() throws {
        let 模块 = try module(
            """
            main|func() -> ():
                let 甲 = 8
                let 乙 = (甲
                    << 2)
                return
            """)
        guard case .funcDecl(let 函数)? = 模块.declarations.first else {
            Issue.record("首条声明应为裸函数")
            return
        }
        let 语句 = 函数.body?.statements ?? []
        guard 语句.count >= 2, case .varDecl(_, _, let 初值?, _, _) = 语句[1],
            case .binary(_, let 运算, _, _) = 初值
        else {
            Issue.record("第二条语句应是以移位为初值的变量声明")
            return
        }
        #expect(运算 == .leftShift)
    }

    @Test("回退成比较运算时移位记号仍在原位")
    func lookaheadRollbackKeepsShift() throws {
        let 模块 = try module(
            """
            main|func() -> ():
                let 甲 = 8
                let 乙 = 4
                let 丙 = 甲 < 乙 >> 2
                return
            """)
        guard case .funcDecl(let 函数)? = 模块.declarations.first else {
            Issue.record("首条声明应为裸函数")
            return
        }
        let 语句 = 函数.body?.statements ?? []
        guard 语句.count >= 3, case .varDecl(_, _, let 初值?, _, _) = 语句[2],
            case .binary(_, let 运算, let 右侧, _) = 初值
        else {
            Issue.record("第三条语句应是以比较为初值的变量声明")
            return
        }
        #expect(运算 == .lessThan)
        guard case .binary(_, let 右侧运算, _, _) = 右侧 else {
            Issue.record("比较的右操作数应是移位")
            return
        }
        #expect(右侧运算 == .rightShift)
    }
}
