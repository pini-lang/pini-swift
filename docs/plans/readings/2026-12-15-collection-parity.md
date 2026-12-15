# Collection 对等读数

本件是交付证据，不是筹划载体：记录切片视图相对逐元素复制的成本差，以及默认算法在五类内置集合上的调用覆盖与读数。

注意 读数易腐。它们绑定当次机器、构建与语料；实现一变即失去可比性，只可作「当时差多少」的依据。

## 环境

| 项 | 值 |
|---|---|
| 机器 | macOS 27（Darwin 25.x），arm64 |
| 编译器 | 自举编译器由种子 `5b24a35a` 构建的 release 二进制 |
| 运行时库 | 种子缓存内 `libPiniRuntime.dylib` |
| 切片基准 | `pini-bootstrap/tools/bench/slice-view.pini` 与 `slice-copy.pini` |
| 语料与示例 | `pini-bootstrap/tests/conformance/cases/collection-parity`、`pini-swift/examples/collection-parity.pini` |

## 口径

切片两项都由自举编译器 `pini emit <文件> --backend llvm -o <产物>` 出 LLVM，再由 clang 链接种子运行时段，直接跑原生二进制，取 5 次墙钟中位数；编译不计入。

数组长度 1000，切取 `[100, 600)` 共 500 个元素，循环 50000 次；两条程序都输出长度累加和 `25000000` 以确认结果一致。`slice-view` 只建视图盒共享底层存储，`slice-copy` 每轮再走 `toArray()` 逐个复制 500 个元素。

## 读数一：切片视图 O(1) 与复制 O(k)

| 实现 | 5 次墙钟中位数 | 单次成本 | 50000 次总复制元素 |
|---|---|---|---|
| 共享视图 `slice(100, 600)` | 0.0157s | 0.314 µs | 0 |
| 复制实现 `slice(100, 600).toArray()` | 2.3719s | 47.44 µs | 25,000,000 |

**视图路径与长度无关，复制路径按 k 线性增长。** 在 k = 500 的这一点上，复制实现比共享视图慢约 151 倍；
差额主要来自每轮新建独立存储并逐元素搬运 500 份 `I32`，而视图只加一份存储引用并记偏移与长度。

## 读数二：默认算法在五类内置集合上的调用

语料 `tests/conformance/cases/collection-parity` 的 `parity_test.pini` 在五类内置集合上逐一调用
19 个默认成员，另在遵循 `Collection` 的名义类型 `袋` 上同样覆盖 19 个；调用点按接收者逐个核对。

| 集合 | 元素类型 | 覆盖成员 | 该块成员调用次数 | 断言条数 |
|---|---|---|---|---|
| `Array<I32>` | `I32` | 19 / 19 | 25 | 20 |
| `Slice<I32>` | `I32` | 19 / 19 | 22 | 21 |
| `String` | `Char` | 19 / 19 | 22 | 18 |
| `Dictionary<String, I32>` | `(String, I32)` | 19 / 19 | 25 | 19 |
| `Set<I32>` | `I32` | 19 / 19 | 26 | 18 |
| 名义类型 `袋` | `I32` | 19 / 19 | 20 | 17 |

五类内置集合合计 95 个方法覆盖点、120 次成员调用；连同名义类型共 114 个覆盖点、140 次成员调用。
`parity_test.pini` 共 9 个测试函数、139 条断言（上表六块 113 条，其余为约束泛型 12 条、
切片视图与生命周期 13 条、实现块规则 1 条）。

通道读数：

| 通道 | 语料/示例 | 结果 |
|---|---|---|
| 宿主解释通道 | `pini test` 跑 `collection-parity` 语料 | 9 个测试全过，0 失败 |
| 宿主 LLVM 通道 | `pini run-llvm examples/collection-parity.pini` | 与 `run` 输出逐字节相同（10 行标记 + 析构打印） |
| 自举 LLVM 通道 | `tools/test.sh` 跑 `collection-parity` 语料 | 9 个测试全过，0 失败 |
| 自举 eval 通道 | `pini test collection-parity --backend eval` | 9 个测试全过，0 失败 |
| 宿主/自举语料对照 | `tools/conformance.py` 70 例 | 70 通过，0 失败 |

注意 `Dictionary` 的默认算法依赖元组元素的 `==` 与 `<`：`sorted` / `minElement` / `maxElement` / `unique` /
`containsElement` / `indexOfElement` 在 `(K, V)` 上逐分量比较，标签不参与，大小按字典序。
