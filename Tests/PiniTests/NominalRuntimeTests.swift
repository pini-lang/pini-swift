import Testing
import PiniHost
import PiniSyntax

/// 名义面：可选的构造与宽容读、`match` 的标签分派与载荷绑定、枚举与名义构造、
/// 字段默认值、析构排空、闭包与惰性引用、无主引用透传。
struct NominalRuntimeTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/nom.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test func 宽容读命中越界与负下标() throws {
        let source = """
            main::func() -> ():
                var w = [1, 2, 3]
                match w.get(1):
                    case .some(v,):
                        print(v)
                    case .none:
                        print(0)
                match w.get(5):
                    case .some(v,):
                        print(v)
                    case .none:
                        print(-1)
                match w.get(-1):
                    case .some(v,):
                        print(v)
                    case .none:
                        print(-2)
                return
            """
        #expect(try 跑(source) == ["2", "-1", "3"])
    }

    @Test func 字符串宽容读按字素() throws {
        let source = """
            main::func() -> ():
                let s = "hello"
                match s.get(1):
                    case .some(c,):
                        print(c)
                    case .none:
                        print("none")
                match s.get(9):
                    case .some(c,):
                        print(c)
                    case .none:
                        print("none")
                return
            """
        #expect(try 跑(source) == ["e", "none"])
    }

    @Test func 枚举构造匹配与打印() throws {
        let source = """
            [形状]
            圆(F64,)
            方(F64,)

            main::func() -> ():
                let a: 形状 = .圆(2.0)
                print(a)
                match a:
                    case .圆(r,):
                        print(r)
                    case _:
                        print(0.0)
                return
            """
        #expect(try 跑(source) == ["圆(2.0)", "2.0"])
    }

    @Test func 可选值打印带用例名() throws {
        let source = """
            main::func() -> ():
                let x: Optional<I32> = .some(7)
                print(x)
                let y: Optional<I32> = .none
                print(y)
                return
            """
        #expect(try 跑(source) == ["some(7)", "none"])
    }

    @Test func 结构体构造与字段读写() throws {
        let source = """
            {点}
            x: I32 = 0
            y: I32 = 0

            main::func() -> ():
                var p = 点()
                p.x = 3
                p.y = p.x + 4
                print(p.x)
                print(p.y)
                print(p)
                return
            """
        #expect(try 跑(source) == ["3", "7", "点{x: 3, y: 7}"])
    }

    @Test func 对象按声明序打印() throws {
        let source = """
            (计数)
            名: String = ""
            数: I32 = 0

            main::func() -> ():
                var c = 计数()
                c.名 = "甲"
                c.数 = 2
                print(c)
                return
            """
        #expect(try 跑(source) == ["计数{名: 甲, 数: 2}"])
    }

    @Test func 析构体在语句边界排空() throws {
        let source = """
            {资源}
            名: String = ""

            {{资源}}
            deinit::self() -> ():
                print("析构")
                return

            main::func() -> ():
                var a = 资源()
                a.名 = "甲"
                a = 资源()
                print("体")
                return
            """
        #expect(try 跑(source) == ["析构", "体", "析构"])
    }

    @Test func 字段默认值在构造时求值() throws {
        let source = """
            (狗)
            名字: String = "旺财"

            main::func() -> ():
                var d = 狗()
                print(d.名字)
                print(d)
                return
            """
        #expect(try 跑(source) == ["旺财", "狗{名字: 旺财}"])
    }

    @Test func 闭包的引用捕获看见外层改写() throws {
        let source = """
            main::func() -> ():
                var base = 10
                var add = func (n: I32,) -> (I32,):
                    capture base
                    return n + base
                print(add(5))
                base = 100
                print(add(5))
                return
            """
        #expect(try 跑(source) == ["15", "105"])
    }

    @Test func 具名函数作实参传入高阶函数() throws {
        let source = """
            应用::func(f: (I32,) -> (I32,), x: I32,) -> (I32,):
                return f(x)

            加倍::func(n: I32,) -> (I32,):
                return n * 2

            main::func() -> ():
                print(应用(f = 加倍, x = 21))
                print(应用(f = func (n,) -> (I32,): return n + 100, x = 3))
                return
            """
        #expect(try 跑(source) == ["42", "103"])
    }

    @Test func 局部状态捕获双向可见() throws {
        let source = """
            算::func(基: I32,) -> (I32,):
                var 本 = 基
                var 取 = func () -> (I32,):
                    capture 本
                    return 本
                本 = 本 + 10
                print(取())
                return 本

            改::func(计数: I32,) -> (I32,):
                var 累 = 计数
                var 加 = func () -> (I32,):
                    capture 累
                    累 = 累 + 1
                    return 累
                print(加())
                print(加())
                return 累

            main::func() -> ():
                print(算(基 = 5))
                print(改(计数 = 0))
                return
            """
        #expect(try 跑(source) == ["15", "15", "1", "2", "2"])
    }

    @Test func 逃逸闭包改写局部状态跨调用保持() throws {
        let source = """
            造::func(起: I32,) -> ((I32,) -> (I32,),):
                var 状态 = 起
                return func (n: I32,) -> (I32,):
                    capture 状态
                    状态 = 状态 + n
                    return 状态

            main::func() -> ():
                var f = 造(起 = 100)
                print(f(1))
                print(f(2))
                return
            """
        #expect(try 跑(source) == ["101", "103"])
    }

    @Test func 形参装盒不改变析构次数() throws {
        let source = """
            {盒}
            值: I32 = 7

            {{盒}}
            deinit::self() -> ():
                print("析构")
                return

            取::func(b: 盒,) -> (I32,):
                var f = func () -> (I32,):
                    capture b
                    return b.值
                return f()

            main::func() -> ():
                var b = 盒()
                print(取(b = b))
                print("体")
                return
            """
        #expect(try 跑(source) == ["7", "体", "析构"])
    }

    @Test func 逃逸闭包在创建帧返回后仍可读() throws {
        let source = """
            造::func(base: I32,) -> ((I32,) -> (I32,),):
                var 偏 = base
                return func (n: I32,) -> (I32,):
                    capture 偏
                    return n + 偏

            main::func() -> ():
                var f = 造(base = 7)
                print(f(3))
                return
            """
        #expect(try 跑(source) == ["10"])
    }

    @Test func 惰性引用只初始化一次且复制共享缓存() throws {
        let source = """
            main::func() -> ():
                var r = LazyRef<I32>(func () -> (I32,):
                    print("init")
                    return 42
                )
                print(r.value)
                var s = r
                print(s.value)
                return
            """
        #expect(try 跑(source) == ["init", "42", "42"])
    }

    @Test func 无主引用透传对象且不计份额() throws {
        let source = """
            {盒}
            值: I32 = 7

            {{盒}}

            main::func() -> ():
                var b = 盒()
                let u: UnownedRef<盒> = unsafe UnownedRef(b)
                print(unsafe u.值)
                return
            """
        #expect(try 跑(source) == ["7"])
    }

    @Test func try语句位与表达式位两条路径() throws {
        let source = """
            取::func() -> (Result<I32>,):
                return ok(7)

            坏::func() -> (Result<I32>,):
                return err(MessageError("坏了"))

            main::func() -> ():
                let v: I32 = try 取() else e:
                    return
                print(v)
                try 坏() else 错误:
                    print("处理")
                    pass
                let w: I32 = try 坏() else e:
                    print("解包失败")
                    return
                print(w)
                return
            """
        #expect(try 跑(source) == ["7", "处理", "解包失败"])
    }

    @Test func 丢弃的聚合在语句边界析构() throws {
        let source = """
            {资源}
            名: String = "x"

            {{资源}}
            deinit::self() -> ():
                print("析构")
                return

            main::func() -> ():
                print("前")
                print(资源())
                print("后")
                return
            """
        #expect(try 跑(source) == ["前", "资源{名: x}", "析构", "后"])
    }

    @Test func 裸值匹配按字面量与通配() throws {
        let source = """
            main::func() -> ():
                match 2:
                    case 1:
                        print("one")
                    case 2:
                        print("two")
                    case _:
                        print("other")
                match "b":
                    case "a":
                        print("A")
                    case _:
                        print("?")
                return
            """
        #expect(try 跑(source) == ["two", "?"])
    }
}
