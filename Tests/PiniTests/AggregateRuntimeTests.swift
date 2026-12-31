import Testing
import PiniHost
import PiniSyntax

/// 聚合面的端到端：数组、字典、集合与元组；下标读写与写时分裂；切片与负下标；
/// 容器成员（末元素、去末、追加、拼接）；字符串族与插值；嵌套下标写。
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
            main::func() -> ():
                let a = [10, 20, 30]
                print(a[1])
                print(len(a))
                return
            """
        #expect(try 跑(source) == ["20", "3"])
    }

    @Test func 下标写对别名分裂() throws {
        let source = """
            main::func() -> ():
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
            main::func() -> ():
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
            除余::func(a: I32, b: I32,) -> ((I32, I32,),):
                return (a / b, a % b,)

            main::func() -> ():
                let r = 除余(a = 17, b = 5)
                print(r)
                print(r.1)
                return
            """
        #expect(try 跑(source) == ["[3, 2]", "2"])
    }

    @Test func 元组成员的容器句柄不随读释放() throws {
        let source = """
            main::func() -> ():
                var w = [1, 2, 3]
                var t = w.pop()
                print(t.0)
                print(t.1)
                return
            """
        #expect(try 跑(source) == ["[1, 2]", "3"])
    }

    @Test func 元组结构体成员按值拷贝() throws {
        let source = """
            (盒)
            数: I32 = 1

            main::func() -> ():
                var 甲: 盒 = 盒()
                甲.数 = 5
                let 票 = (甲, 1,)
                var 乙: 盒 = 票.0
                乙.数 = 9
                print(票.0.数)
                print(乙.数)
                return
            """
        #expect(try 跑(source) == ["5", "9"])
    }

    @Test func 元组成员读出逃逸不提前析构() throws {
        let source = """
            {资源}
            名: String = ""

            {{资源}}
            deinit::self() -> ():
                print("~" + self.名)
                return

            给::func() -> (资源,):
                let 甲: 资源 = 资源()
                甲.名 = "甲"
                let 票 = (甲, 1,)
                return 票.0

            main::func() -> ():
                let 取: 资源 = 给()
                print("回到")
                print(取.名)
                return
            """
        #expect(try 跑(source) == ["回到", "甲", "~甲"])
    }

    @Test func 字典下标与长度() throws {
        let source = """
            main::func() -> ():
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
            main::func() -> ():
                let primes = {2, 3, 3, 5, 7, 7, 11}
                print(primes)
                print(len(primes))
                return
            """
        #expect(try 跑(source) == ["{2, 3, 5, 7, 11}", "5"])
    }

    @Test func 遍历字典与集合() throws {
        let source = """
            main::func() -> ():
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

    @Test func 切片负界与越界夹紧() throws {
        let source = """
            main::func() -> ():
                var a = [10, 20, 30, 40, 50]
                print(a.slice(1, 3))
                print(a.slice(-2, Optional.none))
                print(a.slice(Optional.none, -1))
                print(a.slice(1, 100))
                print(a.slice(100, Optional.none))
                print("hello".slice(1, 4))
                return
            """
        #expect(
            try 跑(source) == [
                "[20, 30]", "[40, 50]", "[10, 20, 30, 40]", "[20, 30, 40, 50]", "[]", "ell",
            ])
    }

    @Test func 负下标读从尾部数() throws {
        let source = """
            main::func() -> ():
                var a = [10, 20, 30]
                print(a[-1])
                print("hello"[-2])
                return
            """
        #expect(try 跑(source) == ["30", "l"])
    }

    @Test func 末元素去末与追加不出副作用() throws {
        let source = """
            main::func() -> ():
                var w = [1, 2, 3]
                print(w.last())
                var t = w.pop()
                print(t.0)
                print(t.1)
                print(w)
                print(w.append(4))
                print(w)
                return
            """
        #expect(try 跑(source) == ["3", "[1, 2]", "3", "[1, 2, 3]", "[1, 2, 3, 4]", "[1, 2, 3]"])
    }

    @Test func 字符串族与插值() throws {
        let source = """
            main::func() -> ():
                print("banana".contains("nan"))
                print("banana".indexOf("na"))
                print("a,b,,c".split(","))
                print("Hello".upper())
                print("  x  ".trimLeft() + "|")
                print("  x  ".trimRight() + "|")
                print(["a", "b"].join("-"))
                print("abcdef".substring(1, 3))
                print("n=${2 + 3}")
                return
            """
        #expect(
            try 跑(source) == [
                "true", "2", "[a, b, c]", "HELLO", "x  |", "  x|", "a-b", "bcd", "n=5",
            ])
    }

    @Test func 嵌套下标写只管目标内层() throws {
        let source = """
            main::func() -> ():
                var g = [[1, 2], [3, 4]]
                var h = g
                g[0][1] = 9
                print(g)
                print(h)
                var d = {"a" = [1, 2]}
                d["a"][0] = 7
                print(d)
                return
            """
        #expect(try 跑(source) == ["[[1, 9], [3, 4]]", "[[1, 2], [3, 4]]", "{a: [7, 2]}"])
    }

    @Test func 容器持有元素份额故别名互不影响() throws {
        let source = """
            main::func() -> ():
                var inner = [1, 2]
                var outer = [inner]
                inner[0] = 42
                print(inner)
                print(outer)
                return
            """
        #expect(try 跑(source) == ["[42, 2]", "[[1, 2]]"])
    }

    @Test func 字符串下标按字素与长度() throws {
        let source = """
            main::func() -> ():
                let s = "héllo"
                print(s[1])
                print(len(s))
                return
            """
        #expect(try 跑(source) == ["é", "5"])
    }
}
