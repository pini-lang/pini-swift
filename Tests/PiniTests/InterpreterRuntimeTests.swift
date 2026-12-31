import Testing
import PiniHost
import PiniSyntax

/// 执行器端到端：延迟体的出口展开、失败行位置、运行期错误码与位置。
/// 语料用源码字符串就地装配，断言落在可观察的输出与位置上，不依赖命令行产物。
struct InterpreterRuntimeTests: Sendable {

    private func 跑(_ source: String) throws -> [String] {
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/prog.pini")
        let runner = ProgramRunner()
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        return lines
    }

    @Test func 延迟体在继续与跳出前展开() throws {
        let source = """
            main::func() -> ():
                var log = 0
                var i = 0
                while i < 2:
                    defer log = log * 10 + 1
                    i = i + 1
                    continue
                print(log)
                var j = 0
                while j < 2:
                    defer log = log * 10 + 2
                    j = j + 1
                    break
                print(log)
                return
            """
        #expect(try 跑(source) == ["11", "112"])
    }

    @Test func 延迟体在返回前展开且含局部声明() throws {
        let source = """
            helper::func() -> (I32,):
                defer:
                    print("d")
                return 5

            main::func() -> ():
                print(helper())
                var log = 0
                var i = 0
                while i < 2:
                    defer:
                        var t = 7
                        log = log * 10 + t
                    i = i + 1
                print(log)
                return
            """
        #expect(try 跑(source) == ["d", "5", "77"])
    }

    @Test func 延迟体内的返回先跑完同层剩余() throws {
        let source = """
            main::func() -> ():
                defer print("outer")
                defer:
                    print("inner")
                    return
                print("body")
                return
            """
        #expect(try 跑(source) == ["body", "inner", "outer"])
    }

    @Test func 断言失败带语句位置() throws {
        let source = """
            测试::test() -> ():
                let a: I32 = 1
                assert(a == 2, "boom")
                return
            """
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/t.pini")
        let runner = ProgramRunner()
        let results = try runner.runTests(module: module)
        #expect(results.count == 1)
        #expect(results.first?.passed == false)
        #expect(results.first?.location?.line == 3)
        #expect(results.first?.location?.column == 5)
    }

    @Test func 运行期错误带码与位置() throws {
        let source = """
            main::func() -> ():
                let a: I32 = 1
                let b: I32 = 0
                print(a / b)
                return
            """
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/e.pini")
        let runner = ProgramRunner()
        do {
            try runner.run(module: module)
            Issue.record("除以零没有报错")
        } catch let error as RuntimeError {
            #expect(error.diagnosticCode == "E5-004")
            #expect(error.location.line == 4)
        }
    }

    @Test func 外来函数按签名返回标量() throws {
        let source = """
            [libc::foreign]
            labs: (I64,) -> (I64,)

            main::func() -> ():
                print(unsafe labs(-7))
                return
            """
        #expect(try 跑(source) == ["7"])
    }

    @Test func 外来字符串形参按C字符串借出() throws {
        let source = """
            [libc::foreign]
            atoi: (String,) -> (I32,)

            main::func() -> ():
                print(unsafe atoi("42"))
                return
            """
        #expect(try 跑(source) == ["42"])
    }

    @Test func 外来分配的内存可经指针读写() throws {
        let source = """
            [libc::foreign]
            malloc: (U64,) -> (*U8,)
            free: (*U8,) -> ()

            main::func() -> ():
                let p = unsafe malloc(8)
                let v: U8 = 42
                unsafe store(p, v)
                print(unsafe load(p))
                unsafe free(p)
                return
            """
        #expect(try 跑(source) == ["42"])
    }

    @Test func 取址之后写入经指针读得到() throws {
        let source = """
            main::func() -> ():
                var x: I64 = 7
                var p = unsafe (&x)
                x = 9
                print(unsafe load(p))
                return
            """
        #expect(try 跑(source) == ["9"])
    }

    @Test func 顶层函数可作C回调() throws {
        let source = """
            [libc::foreign]
            toCString: (String,) -> (*U8,)
            free: (*U8,) -> ()
            qsort: (*U8, U64, U64, (*U8, *U8,) -> (I32,),) -> ()

            比较字节::func(左: *U8, 右: *U8,) -> (I32,):
                if unsafe load(左) < unsafe load(右):
                    return -1
                if unsafe load(左) > unsafe load(右):
                    return 1
                return 0

            main::func() -> ():
                var p = unsafe toCString("ba")
                unsafe qsort(p, 2, 1, 比较字节)
                print(fromCString(p))
                unsafe free(p)
                return
            """
        #expect(try 跑(source) == ["ab"])
    }

    @Test func 混合签名按寄存器类别分置() throws {
        let source = """
            [libc::foreign]
            ldexp: (F64, I32,) -> (F64,)

            main::func() -> ():
                print(unsafe ldexp(3.0, 2))
                return
            """
        #expect(try 跑(source) == ["12.0"])
    }

    @Test func 同一函数取两次地址复用一份桩() throws {
        let source = """
            [libc::foreign]
            toCString: (String,) -> (*U8,)
            free: (*U8,) -> ()
            qsort: (*U8, U64, U64, (*U8, *U8,) -> (I32,),) -> ()

            比较字节::func(左: *U8, 右: *U8,) -> (I32,):
                if unsafe load(左) < unsafe load(右):
                    return -1
                if unsafe load(左) > unsafe load(右):
                    return 1
                return 0

            main::func() -> ():
                var a = unsafe toCString("ba")
                unsafe qsort(a, 2, 1, 比较字节)
                print(fromCString(a))
                var b = unsafe toCString("dc")
                unsafe qsort(b, 2, 1, 比较字节)
                print(fromCString(b))
                unsafe free(a)
                unsafe free(b)
                return
            """
        #expect(try 跑(source) == ["ab", "cd"])
    }

    @Test func 异步调用急切派发并可等待() throws {
        let source = """
            慢::func(_n: I32,) => (I32,):
                sleep(5)
                return ok(_n)

            main::func() -> ():
                var a = 慢(1)
                var b = 慢(2)
                match wait a:
                    case .ok(va,):
                        print(va)
                    case .err(e,):
                        print(e)
                match wait b:
                    case .ok(vb,):
                        print(vb)
                    case .err(e,):
                        print(e)
                return
            """
        #expect(try 跑(source) == ["1", "2"])
    }

    @Test func 限时等待超时归约为取消() throws {
        let source = """
            慢::func() => (I32,):
                sleep(400)
                return ok(1)

            main::func() -> ():
                var t = 慢()
                var r = joinWithin(t, 20)
                match r:
                    case .ok(v,):
                        print(v)
                    case .err(e,):
                        if isCancel(e):
                            print("超时")
                return
            """
        #expect(try 跑(source) == ["超时"])
    }

    @Test func 聚合等待收集各成员结果() throws {
        let source = """
            双倍::func(_n: I32,) => (I32,):
                return ok(_n * 2)

            main::func() -> ():
                var xs = [双倍(1), 双倍(2),]
                var r = joinAll(xs)
                match r:
                    case .ok(vs,):
                        for (v,) in vs:
                            print(v)
                    case .err(e,):
                        print(e)
                return
            """
        #expect(try 跑(source) == ["2", "4"])
    }

    /// 无主引用在运行期就是目标记录：字段写要落到目标上，句柄相等按目标身份比。
    @Test func 无主引用字段写与句柄相等() throws {
        let source = """
            {节点}
            值: I32 = 7

            {{节点}}
            加::self(_量: I32,) -> (I32,):
                return self.值 + _量

            写::unsafe(_目标: UnownedRef<节点>, _新值: I32,) -> ():
                _目标.值 = _新值
                return

            main::func() -> ():
                var 强 = 节点()
                let 无主 = unsafe UnownedRef(强)
                写(无主, 9)
                print(unsafe 无主.值)
                let 甲 = 无主
                let 乙 = unsafe UnownedRef(强)
                let 丙 = unsafe UnownedRef(节点())
                print(甲 == 乙)
                print(甲 == 丙)
                return
            """
        #expect(try 跑(source) == ["9", "true", "false"])
    }

    /// 模块根答注入的程序基准，不按进程目录猜。
    @Test func 模块根取注入的程序基准() throws {
        let source = """
            main::func() -> ():
                print(moduleRoot())
                return
            """
        let module = try FrontEnd.parse(source: source, fileName: "/tmp/prog.pini")
        let runner = ProgramRunner(programBase: "/tmp/某个包")
        var lines: [String] = []
        runner.outputSink = { lines.append($0) }
        try runner.run(module: module)
        #expect(lines == ["/tmp/某个包"])
    }
}
