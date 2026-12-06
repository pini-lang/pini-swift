import Testing
import PiniHost
import PiniSyntax

/// 聚合面的端到端：数组字面量、下标读写、写时分裂、长度、遍历与元组。
/// 断言全部落在输出上；份额与队列的直测在 `ValueTablesTests`。
struct AggregateRuntimeTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/agg.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test func 数组字面量下标与长度() throws {
        let source = """
            main|func() -> ():
                let a = [10, 20, 30]
                print(a[1])
                print(len(a))
                return
            """
        #expect(try 跑(source) == ["20", "3"])
    }

    @Test func 下标写对别名分裂() throws {
        let source = """
            main|func() -> ():
                var a = [1, 2, 3]
                var b = a
                b[0] = 99
                print(a)
                print(b)
                return
            """
        #expect(try 跑(source) == ["[1, 2, 3]", "[99, 2, 3]"])
    }

    @Test func 遍历绑定步进与跳出() throws {
        let source = """
            main|func() -> ():
                var sum = 0
                for (v,) in [1, 2, 3, 4]:
                    if v == 3:
                        break
                    sum = sum + v
                print(sum)
                var t = 0
                for (v,) in [1, 2, 3]:
                    t = t + 1
                step:
                    t = t + v
                print(t)
                return
            """
        #expect(try 跑(source) == ["3", "9"])
    }

    @Test func 元组构造与打印() throws {
        let source = """
            除余|func(a: I32, b: I32,) -> ((I32, I32,),):
                return (a / b, a % b,)

            main|func() -> ():
                let r = 除余(a = 17, b = 5)
                print(r)
                print(r.1)
                return
            """
        #expect(try 跑(source) == ["[3, 2]", "2"])
    }

    @Test func 字典下标与长度() throws {
        let source = """
            main|func() -> ():
                var ages = {"Alice" = 30, "Bob" = 25}
                print(ages["Bob"])
                print(len(ages))
                ages["Bob"] = 26
                print(ages["Bob"])
                ages["Cara"] = 41
                print(len(ages))
                return
            """
        #expect(try 跑(source) == ["25", "2", "26", "3"])
    }

    @Test func 集合保序去重() throws {
        let source = """
            main|func() -> ():
                let primes = {2, 3, 3, 5, 7, 7, 11}
                print(primes)
                print(len(primes))
                return
            """
        #expect(try 跑(source) == ["{2, 3, 5, 7, 11}", "5"])
    }

    @Test func 遍历字典与集合() throws {
        let source = """
            main|func() -> ():
                let ages = {"Alice" = 30, "Bob" = 25}
                var total = 0
                for (k, v,) in ages:
                    total = total + v
                print(total)
                var count = 0
                for (v,) in {2, 3, 5}:
                    count = count + v
                print(count)
                return
            """
        #expect(try 跑(source) == ["55", "10"])
    }

    @Test func 字符串下标按字素与长度() throws {
        let source = """
            main|func() -> ():
                let s = "héllo"
                print(s[1])
                print(len(s))
                return
            """
        #expect(try 跑(source) == ["é", "5"])
    }
}
