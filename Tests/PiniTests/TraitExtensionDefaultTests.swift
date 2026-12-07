import Testing
import PiniHost
import PiniSyntax

/// 特征扩展块的默认实现面：`<<T>>` 与通用形 `[[T]]` 写的带体成员要和 `<T>` 体内那一份同等可用。
/// 判据落在调用点——实现方自己没覆盖时，默认实现按接收者的名义类型降载并代入 `self`。
struct TraitExtensionDefaultTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/trait-ext.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test("特征扩展写的默认实现可被实现方调用，自身方法优先")
    func traitExtensionDefaultIsReachable() throws {
        let source = """
            <可描述>
            描述|self() -> (String,)

            <<可描述>>
            简介|self() -> (String,):
                return "默认简介"

            (点)
            名字: String = "原点"
            实现: 可描述

            [[点]]
            描述|self() -> (String,):
                return self.名字

            main|func() -> ():
                let p = 点()
                print(p.描述())
                print(p.简介())
                return
            """
        #expect(try 跑(source) == ["原点", "默认简介"])
    }

    @Test("通用扩展写的默认实现对对象实现方同样可用")
    func universalExtensionDefaultReachesObject() throws {
        let source = """
            <可描述>
            描述|self() -> (String,)

            [[可描述]]
            简介|self() -> (String,):
                return "默认简介"

            {计}
            数: I32 = 0
            实现: 可描述

            [[计]]
            描述|self() -> (String,):
                return "计数"

            main|func() -> ():
                let c = 计()
                print(c.描述())
                print(c.简介())
                return
            """
        #expect(try 跑(source) == ["计数", "默认简介"])
    }

    @Test("默认实现体内调用自身的抽象方法：self 按接收者代入")
    func defaultBodyDispatchesOnReceiver() throws {
        let source = """
            <可读>
            读数|self() -> (I32,)

            [[可读]]
            加倍|self() -> (I32,):
                return self.读数() + self.读数()

            (甲)
            值: I32 = 7
            实现: 可读

            [[甲]]
            读数|self() -> (I32,):
                return self.值

            main|func() -> ():
                let a = 甲()
                print(a.读数())
                print(a.加倍())
                return
            """
        #expect(try 跑(source) == ["7", "14"])
    }

    @Test("扩展块写在特征声明之前也生效")
    func extensionBeforeTraitDeclarationStillWorks() throws {
        let source = """
            [[可比较]]
            等于|self(x: I32) -> (Bool,):
                return false

            <可比较>
            比|self(x: I32) -> (Bool,)

            (甲)
            值: I32 = 1
            实现: 可比较

            [[甲]]
            比|self(x: I32) -> (Bool,):
                return true

            main|func() -> ():
                let a = 甲()
                print(a.等于(x = 2))
                print(a.比(x = 2))
                return
            """
        #expect(try 跑(source) == ["false", "true"])
    }
}
