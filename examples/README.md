# Pini 示例总目录

> 本目录是「示例即文档」的落地处：每个 `.pini` 文件演示一个（或一组紧密相关的）语言构造，
> 且**必须真实可运行、真实触发它所声明的特性**（不得只 `print("X 运行成功")`）。
>
> 自动化护栏（`tools/examples-gate.py`，CI 与本地同一条命令）：
> - **合规门**：全部示例零错误通过 `check`（解析+语义+类型）；带 `pini.toml` 的包与工作区目录按目录 `check`，带 `build.pini` 的先跑 `build`。
> - **运行门**：全部顶层示例经 `run` 与 `run-llvm` 跑通，退出码为 0、不超时。
> - **黄金输出门**：`run` 的 stdout 与 `examples/golden/<示例>.out` 逐字节相同；
>   无法逐字节比对的示例登记在 `examples/golden/EXEMPT.tsv`，其余示例缺期望文件即红。
> - 已知失败登记在 `examples/gate-baseline.tsv`，只许缩小：某行变绿时门禁会红，提示删掉它。

## 命名约定

### 文件名（kebab-case，按特性族归组）

- **一律小写 kebab-case**（`concurrency-cancel.pini`），**禁用下划线**。
- **按特性族加前缀**：同一语言特性的多个示例共享前缀，使目录按族成组——
  `concurrency.pini` / `concurrency-cancel.pini` / `concurrency-joinall.pini` / `concurrency-await.pini`。
- **禁止表意模糊的横切前缀**（如 `syntax-` / `misc-` / `demo-`）：它们按「抽象层级」而非
  「演示对象」归类，会与按特性族分的命名平行共存，制造伪分类。演示并发语义的文件就是
  `concurrency-*`，不是 `syntax-*`。
- 新增 / 改名示例**必须同步登记到下方映射表**。映射表手工维护，
  `ExamplesConformanceTests` 只校验示例能跑通，**不校验文档覆盖度**。

### 文件内

- **类型 / 构造用中文**（契合语言定位）：`(点)` / `[形状]` / `{计数对象}` / `(盒<T>)`。
- **函数 / 变量**可用中文或英文，但**同一文件内保持一致**。
- 入口统一为 `main|func() -> ()`；顶级内容顶格，仅控制流子块才缩进。
- 每个示例头部含三要素：**① 演示什么 ② 运行命令 ③ 预期输出**（见各文件头部注释）。

## 示例映射表

| 文件 | 演示构造 | 预期输出（节选） | 稳定性 |
|------|----------|------------------|--------|
| `hello.pini` | 入门 Hello World | `Hello, World!` / `欢迎使用Pini语言` | Stable |
| `comments.pini` | `;` 行注释 | `Pini` | Stable |
| `lexical.pini` | 词法补全（数值进制 / 科学计数 / 字符串转义 / 插值 `${...}`） | `255 / 10 / 15 / 1500` / 转义 / 插值 | Provisional |
| `control-if.pini` | `if` / `elif` / `else` | `大于5` | Stable |
| `control-while.pini` | `while` + `break`/`continue`/`标签\|while` 定向跳出 | `0 1 2` / `1 3 5` / `0 1` | Stable |
| `step.pini` | `while step` 步进块（每轮后执行 / `break` 跳过 / `continue` 仍触发） | `0 step 1 step 2 step` / `0 步进块 1 步进块 2` | Provisional |
| `for.pini` | `for-in` 迭代（数组/字典/集合 + `_` 占位 + `step:` + `标签\|for` 定向跳出 + 嵌套集合，G36） | `6 / 55 / 10 / 3 / 9 / 3 / 10` | Provisional |
| `compound-assign.pini` | 复合赋值 `+= -= *= /= %=` | `15 / 12 / 24 / 6 / 2 / 8 / 9 / 10 / 40 / 20` | Stable |
| `operators.pini` | 算术 / 比较运算符 | `30 / 10 / 200 / 2` | Stable |
| `defer.pini` | `defer` 延迟执行（LIFO） | `bodyfirstmiddlelast` / `blockinnerouter` | Stable |
| `lambda.pini` | 匿名函数 `func (x,) -> (I32,): return …` 绑定与调用 | `42` | Stable |
| `lambda-typed.pini` | 匿名函数双向类型推断（变量绑定自底向上 + 内联实参自顶向下） | `6 / 5 / 10` | Stable |
| `higher-order.pini` | 高阶函数（函数作实参 + 调用函数类型参数 + 匿名函数调用） | `10 / 21 / 36` | Provisional |
| `closures.pini` | 闭包（捕获 / 高阶 / 具名函数作值，双后端对齐） | `36 / 15 / 105 / 42 / 49 / 103` | Provisional |
| `match.pini` | 模式匹配 `match`/`case`（标量·字面量·通配） | `78.53975 / 12.0 / 6.0` | Stable |
| `composition.pini` | 内嵌组合 / 默认实现复用 | `2 / 1 / 默认` | Stable |
| `object.pini` | 引用类型 `object`（ARC） | `3` | Stable |
| `lazyref.pini` | `LazyRef` 懒加载引用（首访初始化一次 / 复制共享缓存 / `.value` 双后端一致，G40） | `init / 42 / 42 / 42` | Provisional |
| `struct.pini` | 结构块值类型（字段+方法） | `3.0 / 4.0 / 5.0` | Stable |
| `enum.pini` | 枚举 enum（关联值 + `match`） | `12.56636 / 12.0` | Stable |
| `enum-named.pini` | 枚举载荷只写类型（调用点标签实参与 `match` 具名绑定按位置对位：位置 · 标签 · `_` 占位） | `x / y / 3 / plus` | Stable |
| `enum-constants.pini` | 常量枚举（Raw 标量常量 / 显式构造 / `as` 取值 / `match` 强制穷尽 / 打印与未知值兜底） | `绿 / 2 / 1 / true / <unknown> / blue / green` | Experimental |
| `raw-constraint.pini` | Raw 约束：标量、纯值 struct、元组与 Optional 满足 `<T: Raw>` | `7 / 5 / 3 / some(9)` | Experimental |
| `generic.pini` | 泛型类型 `盒<T>` | `7 / 泛型值` | Stable |
| `generic-func.pini` | 泛型函数 | `100 / 泛型函数` | Stable |
| `trait.pini` | 特征 `trait`（默认实现） | `旺财` | Stable |
| `collections.pini` | 数组 / 字典 / 集合、下标、`len` | `[1, 2, 3, 4, 5]` / `{Alice: 30, ...}` | Stable |
| `array-basic.pini` | 数组基础（构造 / 下标读 / 下标写 / 复合写 `a[i]+=k`） | `20 3 world 3 true 3 b 10 7` | Stable |
| `slice.pini` | 切片 `a[i:j]` / `a[i:]` / `a[:j]` / `a[:]`（半开区间 / 开放边界 / 负索引 / 越界夹紧，G48） | `[20, 30]` … `none` | Provisional |
| `multidim.pini` | 多维数组（`.get` 取 `Optional` + `match` 解构、嵌套下标读写、`unsafe` 消耗点） | 见文件 | Provisional |
| `cow.pini` | 集合 COW 写时复制值语义（数组 / 字典 / 集合 / 嵌套写） | `[1, 2, 3] [99, 2, 3] {a: 1} {a: 9}` | Provisional |
| `dict-set.pini` | 字典 / 集合（构造 / 键读 / 键写 / `len`） | `25 3 26 99 5 3` | Provisional |
| `stdlib.pini` | 标准库字符串成员（语言内 trim / startsWith / endsWith / replace / repeat / pad 一族 / lastIndexOf + 原生 upper / split 等）+ 数学函数 | `HELLO, WORLD` / `pad\|` / `a+b+c` / `007` / `8` / `42 / 3 / 9 / 5.0` | Stable |
| `stdlib-strings.pini` | 标准库字符串成员（isEmpty / count / stripPrefix / stripSuffix / ensurePrefix / ensureSuffix / reversed / capitalized / center / truncate） | `true` / `false` / `2` / `文中` / `--7---` / `axab` | Provisional |
| `stdlib-container.pini` | 标准库容器算法（成员形态之外的自由函数 map / filter / reduce / forEach / reverse / concat / take / drop，须写显式类型实参） | `[2, 4, 6]` / `10` / `[3, 2, 1]` / `[3]` | Provisional |
| `stdlib-container-ops.pini` | 标准库容器操作（谓词 any / all / countWhere / findIndex，末段 takeLast / dropLast，repeatElements / rotate / insertAt / removeAt，须写显式类型实参） | `true` / `2` / `[2, 3]` / `[2, 3, 1]` / `[1, 9, 2, 3]` | Provisional |
| `stdlib-equality.pini` | 标准库比较算法（contains / indexOfElement / unique / minElement / maxElement / sorted / isSorted / equalArrays，须写显式类型实参） | `true` / `1` / `[3, 1, 2]` / `[1, 1, 2, 3]` | Provisional |
| `stdlib-probe.pini` | 用户扩展块压过标准库与原生（同签名的 replace / startsWith / contains + 新增 Array 成员 second） | `a+b+c` / `true` / `true` / `20` | Experimental |
| `access.pini` | 字段访问 vs 方法访问 | `秒表 / 60 / 60` | Stable |
| `try.pini` | 错误处理 `try`-`else`（`Result` 显式传播） | `读取失败` | Stable |
| `tuple.pini` | 元组 多返回值分组与整体传参 | `[3, 2]` | Provisional |
| `recursion.pini` | 递归（阶乘 / 斐波那契） | `120 / 55` | Stable |
| `optional.pini` | `Optional.some`/`none`（裸 `none` 字面量）+ `match` 解构 | `42 / none` | Experimental |
| `optional-sugar.pini` | `nil` 关键字（= `Optional.none` 等效常量）、`?T` 可选类型糖（= `Optional<T>`）与 `Optional` 双向互通 + `match case nil:` | `none / none / matched-nil / none / q-none / q-assign` | Provisional |
| `io.pini` | 文件 IO `writeFile`/`readFile` | `name: ...` / `hello from pini` | Provisional |
| `concurrency.pini` | 真并发 `=>` / `wait`（同步阻塞等待 / 错误传播） | A/B 交错，`done` | Provisional |
| `concurrency-cancel.pini` | `cancel` / `joinWithin` / `isCancel` | `已超时取消 / 已手动取消` | Provisional |
| `concurrency-joinall.pini` | `joinAll` 聚合多 Future | `[2, 4]` | Provisional |
| `concurrency-async-decl.pini` | 语法点：`=>` 声明处标记异步、体内同步写法、`ok`/`err` 承载 | `42` | Provisional |
| `concurrency-await.pini` | 语法点：`wait` 值级等待（前缀） | `1 / 2` | Provisional |
| `concurrency-arrow-dual.pini` | 语法点：`=>`（异步声明）、`wait`（等待）与 `<=`（纯比较） | `true / 7` | Provisional |
| `concurrency-future-handle.pini` | 语法点：Future 句柄即普通值（cancel / joinWithin / detach / isCancel） | `已被取消 / 已超时` | Provisional |
| `concurrency-async-contagion-end.pini` | 语法点：异步传染性终点（同步函数也可 `wait` 落地） | `10` | Provisional |
| `concurrency-await-nested.pini` | 嵌套与实参位置的 `await`：循环体、条件分支内等待与物化清理 | `done / 8` | Provisional |
| `concurrency-channel.pini` | 通道收发：有界 `Chan<I32>(capacity = 2)` 的生产者—消费者 | `0 / 1 / 2 / 收到关闭` | Experimental |
| `concurrency-channel-close.pini` | 通道关闭与排空（`close` 幂等、残留先取完、发送被拒） | `false / 1 / 2 / 已关闭 / true / 0` | Experimental |
| `concurrency-channel-element.pini` | 通道元素：`String` 与含计数成员的结构体跨任务传递 | `问候 / 7 / 名: 阿平` | Experimental |
| `concurrency-waitgroup.pini` | 同步构件 `WaitGroup`（`add` / `done` / `wait`） | `3 / 全部完成` | Experimental |
| `concurrency-semaphore.pini` | 同步构件 `Semaphore`（`acquire` / `release` / `tryAcquire`） | `true / true / false / true / true / true` | Experimental |
| `concurrency-once.pini` | 同步构件 `Once`（闭包只执行一次） | `1` | Experimental |
| `concurrency-barrier.pini` | 同步构件 `Barrier`（全员到达后放行） | `2` | Experimental |
| `concurrency-select.pini` | 多路等待 `select`（就绪下标优先、关闭排空答 `nil`、超时） | `0 / 来自甲 / 0 / none / true / 1` | Experimental |
| `enum-namespacing.pini` | 跨枚举同名 case（命名空间化） | 见文件 | Stable |
| `validated-match.pini` | match 穷尽性（D3①：case 缩进子块、`case _:` 通配兜底） | 见文件 | Stable |
| `test.pini` | `|test` 测试块 + `assert` 内建（G41） | `全部测试通过` | Stable |
| `ffi.pini` | FFI 与 unsafe（`[libc|foreign]` 块 / `unsafe` 消耗点 / `&x` 取地址 / `load`·`store`·`addressof`） | 见文件 | Provisional |
| `ffi-string-callback.pini` | FFI 边界（一）：`String` 形参借出成 `const char*`、内建 `fromCString` 取回、Pini 顶层函数当 C 回调；两条通道都成立 | `6 / ba / ab` | Provisional |
| `ffi-varargs-handle.pini` | FFI 边界（二）：C 变参调用与字符串句柄；只在 LLVM 通道与 `build --shared` 上成立，`run` 腿按 E5-019 / E5-020 登记为已知失败 | `句柄 的字节数 = 6` | Provisional |
| `ffi-handwritten.pini` | FFI 边界（三）：手写块承接生成面接不住的声明（`unsigned int` 在 IR 无宽度；按值结构体两处都接不住） | `取消闹钟后剩余 = 0` / `微睡零微秒返回 = 0` | Provisional |
| `ffi-handle.pini` | FFI 边界（四）：给定块包不透明句柄（`FILE*` 存 `*U8` 字段，方法读写关闭，默认实例是打开的空流） | `默认实例读到 = 0` / `换成零流读到 = 8` | Provisional |
| `ffi_generated/`（目录） | 构建期翻译：`build.pini` 把 C 头文件翻成 `[cstr|foreign]` 块，生成物只落 `.build`，源码树不出现声明 | 先 `pini build`，再 `run`：`长度 = 9` / `数值 = 2048` / `宏值 = 3` | Provisional |
| `multifile/`（目录） | 多文件模块（跨文件共享命名空间） | `5 / 25 / 0` | Provisional |
| `package-demo/`（目录） | 可见性 / 模块化（4 级约定制） | 见目录 | Provisional |
| `workspace-single/`（目录） | 工作区：成员全为单文件包（各包一个 `src` 源文件 + 显式 target，依赖链 core → text → app） | `pini check`；`pini run examples/workspace-single/app`：`40` | Provisional |
| `workspace-mixed/`（目录） | 工作区：单文件包与多文件包混合（`text` 的 `src/` 下两个文件共享命名空间） | `pini check`；`pini run examples/workspace-mixed/app`：`120` | Provisional |
| `own-method.pini` | `|own` 本型方法：类型名作接收者，覆盖结构体 / 对象体 / 给定体 / 枚举体 | `7 / 2 / 9 / 3` | Provisional |

## 进阶语法参考（非独立示例文件）

以下构造已实现或设计中，但**不适合作为「可独立 run 的小示例」**展示，故以语法参考形式记录：

### 跨模块 `import` / `export`
- 同模块（含 `pini.toml` 的目录）内符号按「文件 / 目录 `_` 前缀」4 级可见性共享，**无需 import**（见 `package-demo/`）。
- 跨模块边界语法（见 spec）：
  - `[名称|import]` —— 文件级导入块，块头名 = 当前文件名；`_别名 = "包路径"` 注入导入，`别名 = "包路径"` 限定访问。
  - `[类型名称|export]` —— 显式覆盖默认导出：`_StructB = StructB` 提升私有为公开，`_C = StructC` 降为不导出。
- **状态**：工作区内成员包的 `[require]` + `[名称|import]` 已可用，见 `workspace-single/`（全单文件包）与 `workspace-mixed/`（单文件包与多文件包混合）；外部依赖的版本求解（MVS / `deps/`）仍未落地。

### FFI 声明的三个来源

外部符号按来源分三处写，三者同名即冲突（同名同型合并、异型在声明处报 E3-019）：

| 来源 | 写在哪 | 接得住什么 | 示例 |
|---|---|---|---|
| 生成物 | `build.pini` 的 `[名称\|given]` 翻译步，`pini build` 翻成 `[名称\|foreign]` | 标量、指针、`const char*` 形参、变参、回调形参、可翻的 C 枚举（生成常量枚举）、数值宏 | `ffi_generated/` |
| 手写块 | 源码里的 `[名称\|foreign]`，块名只是标签 | 生成面跳过但签名装得下的：`unsigned int` 按 I32、生成器认不出的 typedef | `ffi-handwritten.pini` |
| 给定块 | `[名称\|given]` 收字段，`[[名称]]` 挂方法 | 不透明句柄与默认实例：`FILE*` 存 `*U8`，方法包 C 调用 | `ffi-handle.pini` |

- 生成面接不住的不可翻枚举（匿名无 typedef 名、底层宽度不在 IR、常量值越界）、按值结构体、函数指针返回、位域、函数式宏一律跳过并进报告；可翻的 C 枚举生成 `[名称]` 常量枚举与 `[[名称|impl Raw]]`，排在 `[块|foreign]` 之前，用例逐个标底层标量与显式值（C 隐式续号展开），C 常量名可直接引用。生成物只在 `.build/<profile>/packages/<包>/generated/` 里，源码树看不到，评审看的是翻译步声明。
- 库由 `[ffi].libs` 决定（解释器预加载，LLVM 通道拼 `-l`）；块名不参与库解析。
- 生成模块要先 `pini build` 才可见：`check` / `run` 遇缺计划、脚本改过、产物缺失都报「先跑 `pini build`」。

### LLVM 后端用法
解释器之外，提供 LLVM IR 后端（需本机 `clang`/`lli` 在 PATH，或设置 `PINI_LLVM_BIN`）：
- `pini emit examples/hello.pini` —— 输出 LLVM IR（`.ll`）到 stdout 或 `-o` 文件。
- `pini compile examples/hello.pini` —— 经 clang 编译并运行。
- `pini run-llvm examples/hello.pini` —— 经 LLVM JIT（`lli`）运行。
- 仅解释器执行可用 `pini run`；LLVM 后端需工具链，未纳入示例运行测试门。

## 已知静态限制（暂未提供示例）

以下特性**解释器已支持、可实际运行**，但当前静态类型/语义管线尚不能校验，
故无法作为「必须通过 `check`」的 `examples/` 示例存在（会破坏示例一致性测试门）。
列为已知缺口，待语言静态层补齐后可补示例：

- **内联匿名函数作实参**：`应用(func (n,) -> (I32,): return n * 2, 5)` 单行体形式可用；`=>` 箭头专用于并发任务，
  匿名函数统一为 `func` + 块体（含 async `=>`），内联实参用单行体 `func (n,) -> (T,): return 表达式`
  （见 `lambda-typed.pini`）。
- **匿名函数类型推断**：匿名函数绑定变量传强类型函数参数，`TypeInference.inferFuncLiteral`
  做双向推断：参数优先读标注 `p.typeAnnotation`、否则体运算符自底向上、再否则调用点期望自顶向下；
  返回优先读 `decl.returnTypes`（见 `lambda-typed.pini` / `FuncLiteralTests`）。
- **匿名函数形态**：匿名函数用 `func` 关键字 + 块体，与具名函数一致，含 async（`=>`/`wait`/`await`）
  与参数标注（`(n: I32,)`，`inferFuncLiteral` 消费标注、调用点校验实参）。
- **match 子块结构**：`case` 缩进进 `match` 子块，通配兜底为 `case _:`；穷尽性检查内建（R1）：
  枚举 match 缺变体且无 `case _:` → `nonExhaustiveMatch`。

## 稳定性分级说明
- **Stable**：语法与语义已钉定，示例长期有效。
- **Provisional**：语法已定但细节（如元组元素访问、高阶函数类型推导）可能随 RFC/ADR 调整。
- **Experimental**：解释器已实现但 spec 未完全定义，语义后续可能变动（如 `Optional`）。
