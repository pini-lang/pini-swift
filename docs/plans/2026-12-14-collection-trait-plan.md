# Collection 特征与内置集合实施计划

判据一句话：`Collection<T>` 是 Pini 内置集合的唯一约束与公共操作面，`Array<T>`、`Slice<T>`、`String`、`Dictionary<K, V>`、`Set<T>` 以真实特征遵循接入；`Slice<T>` 是数组连续存储上共享底层、写时分离的零拷贝切片视图；标准库容器算法以 `Collection<T>` 成员默认方法供给，调用形如 `xs.map(f)`。

本件约束两仓：语言契约、宿主实现与计划归 `pini-swift`，自举前端、语义、降载、发射、求值与标准库归 `pini-bootstrap`。

## 现况

| 面 | 当前位置 | 现状 |
|---|---|---|
| 内建特征 | `PiniSemantics` 的 `TypeChecker` 与 `BuiltinRegistry` | 小写 `collection` 特征占位只有声明壳：六个方法（`len`/`contains`/`append`/`pop`/`slice`/`join`）参数与返回全用通配 `_`，只给 `String` 与 `Array` 打遵循标记；`conformsTo` 无调用点，`inTrait` 无读取方。宿主 `parseTraitDecl` 固定产出空 `genericParams`，解析不出 `<Collection<T>>`；`Printer.genericParams` 把约束印成 `名\|约束`，解析器只认 `名: 约束` |
| 特征语法与规范 | `docs/spec/pini-reference.md` §3.12、§4.6、§4.7，两仓解析器 | 两仓解析器都只认单尖括号 `<名>` 作特征声明、双尖括号 `<<名>>` 作特征默认方法块（现规范称特征扩展块）（宿主测试与 `examples/trait.pini`、自举解析测试同此形）；规范正文两处都把特征声明也写成 `<<名>>`，与解析器冲突；四形双括号块在规范里统称「扩展块（extension）」，`((值))`、`{{引用}}`、`[[类型]]` 头部还留 `: type-annotation` 槽（宿主解析器只存不用），现存 `examples/trait.pini` 把特征遵循方法写在 `((狗))` 里 |
| 特征默认方法 | `PiniSemantics` 的 `TypeChecker`/`PiniIR`，自举 `packages/semantics`/`packages/ir` | 宿主 `TypeChecker` 跳过特征声明体的检查；默认体只在 `PiniIR` 调用点展开，`lowerTraitDefaultCall` 只收 nominal 接收者，内置集合没有默认回退；`TraitRegistry.typeTraits` 只收 struct/object 的 `实现:` 行，漏 enum 与给定块。自举侧只做到特征解析与符号登记，没有默认体的检查与降载 |
| 内建集合类型 | `TypeChecker`、`BuiltinRegistry`、`PiniIR`、`PiniRuntime`、`PiniBackendLLVM`、`PiniHost/Interpreter`、自举 `semantics`/`ir` | `Array<T>`、`Dictionary<K, V>`、`Set<T>` 是 `typeClassCollection` 三类，`String` 走标量类型加专用分支；`len` 是自由内建（宿主登记 `Any` 形参且降载还把 `len(tuple)` 折叠成常量，自举 `isSizedType` 已收紧到数组/字典/集合/字符串，两侧不对称）；`for-in` 只支持数组、集合、字典（宿主 `IRForIterableKind` 三值、自举语句降载与求值指令同三档），字符串不可遍历、字典只认两字段模式；成员方法按「类型名 + 方法名」查表，容器类型参数占位只登记了 `Array` 与 `Dictionary`；`String.contains(String)` 已是子串成员 |
| 切片现状 | `docs/spec/pini-reference.md` §5.6、`PiniRuntime`、两套发射器、解释器与求值后端 | 切片语法在宿主解析期脱糖为 `base.slice(start, end)`（开放边界传 `Optional.none`），在自举语法树记为 `exprSlice`；自举 `checkSlice` 返回接收者类型（仅数组与字符串），`isSliceableType` 只认数组与字符串，`lowerExpr` 没有 `isSliceExpr` 分支，切片语法只到检查，成员调用 `.slice` 才降成 `sliceCall`；数组切片在两套 LLVM 发射器、宿主解释器与自举求值后端里都逐元素复制进新数组，O(k)，没有独立切片类型与共享视图 |
| 自举特征面 | `packages/semantics`、`packages/ir` | 特征声明与 `实现:` 两检只服务 `Error` 与 `稳定码`；`实现:` 行只取裸名，`declaredTypeName` 不认带实参的类型写法；泛型形参约束能解析进类型节点，但函数头带约束被解析器直接拒绝（`E2-001`「类型形参约束尚未支持」，有语法测试），未见约束求解与遵循检查；`typeErrorConstraint`（泛型约束不满足）类别存在但无生成点；`collection` 特征在自举侧不存在 |
| 自举切片缺口 | `packages/semantics`、`packages/ir`、`packages/backend-llvm`、`packages/backend-eval` | `checkSlice` 只接受数组与字符串并返回原类型；`ir` 类型池无 `Slice`，`mapCollection` 只认 `Array`/`Set`/`Dictionary`；`lowerEmptyContainer` 只认三种空容器构造；`backend-llvm` 的 `emitArraySlice` 建新数组逐元素搬运；`backend-eval` 的 `irSliceCall` 统一走文本操作码（运行期按值分支，数组分支复制条目并重新计 `counted`，整表扫描） |
| 标准库 | `stdlib/src/api/core.pini`、`algorithms.pini`、`error.pini`，宿主 `Sources/PiniSyntax/Resources/stdlib.pini` | 26 个容器算法都是泛型自由函数、首参容器，调用点必须写全显式类型实参（`map<I32>(...)`、`reduce<I32, I32>(...)`）；读型与产出型算法体直接下标访问 `arr[i]`；多处以 `arr.slice(0, 0)` 造空数组；`take`/`drop`/`takeLast`/`dropLast` 委托 `arr.slice` 返回 `Array<T>`；`String.isEmpty` 写在标准库实现块里；两仓示例、宿主测试与自举一致性语料约 60+ 处显式类型实参调用点；宿主 `Resources/stdlib.pini` 是三件按序手工拼接、两处接缝各补一个空行（共 550 行，逐字节直接拼接为 548 行） |
| 空数组构造与泛型体 | `PiniIR/IR/IRLowerer`、`packages/ir` | 宿主 `Array<T>()`/`Set<T>()`/`Dictionary<K,V>()` 零参构造只在非泛型函数可用：`registerFuncSpecialization` 只替换签名参数与返回，函数体原样复制，泛型体内的 `Array<T>()` 目前降不出来；自举侧有 `lowerEmptyContainer`，实例体走绑定环境，两侧缺同组用例。标准库注释已写明「空 `Array<U>` 在当前语言里构造不出」 |
| 运行时段与门禁 | `PiniRuntime`、`docs/spec/runtime-abi.md`、两仓 `tools/` | 运行时段导出 151 符号，数组族 8 个；`_PiniArrayBox` 只有 `storage` 与 `count`，没有偏移；`_PiniArrayStorage` 带 `refs` 引用计数与元素聚合钩子，`releaseAllElements` 按整个容量归还；`pini_chars` 已存在但写元素标签 0，与发射层 `Char` 数组元素标签 7 不一致；宿主无 `tools/conformance.py`，其门禁是 `swift test`、`tools/ir-contract-check.py`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/examples-gate.py`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`、`tools/check-doc-links.sh`；自举门禁是 `tools/conformance.py`、`tools/test-gate.sh`、`tools/selfhost.sh`、`tools/gen-ir-contract-table.py --check`、`tools/fmt-gate.py`、`tools/check-comment-lint.py` |

注意 现档的 `collection` 只是声明壳：换成 `Collection` 不是改名，而是要把遵循、约束求解、默认方法（含标准库算法成员）与内建派发四件事接成一条真路径。

注意 两仓现状都没有「把带体默认方法按具体接收者检查并降载」的完整链路：宿主只有名义接收者的降载、不检查特征体；自举侧完全空白。本计划的标准库算法成员依赖这条链路，先在特征底座里把它做成最小可用面，再由标准库迁移承载全部算法默认体。

## 目标与边界

目标：

- `Collection<T>` 为内置通用特征，`T` 是元素类型；内置集合的遵循关系在两侧编译器只有一张表：`Array<T>: Collection<T>`、`Slice<T>: Collection<T>`、`String: Collection<Char>`、`Dictionary<K, V>: Collection<(K, V)>`、`Set<T>: Collection<T>`。
- 特征契约真实可查：泛型形参可写 `C: Collection<T>`，调用点按实际实参检查遵循并统一元素类型；不满足或元素类型对不上在类型检查期报错；泛型函数与特征默认方法按具体类型单态化，不做动态派发，不把特征当类型。
- `Collection` 的公共操作在所有内置集合上统一：`len`（自由内建，经特征约束）、`isEmpty`（默认实现）、`toArray`（物化为 `Array<T>`），以及 `for-in` 遍历能力；类型特有操作留在各自成员面或标准库实现块，不强行塞进特征要求。
- 标准库容器算法以 `Collection<T>` 成员默认方法供给，在标准库的 `<<Collection<T>>>` 特征实现块里用 Pini 源码写成，调用形如 `xs.map(f)`，调用点不写类型实参；受语言能力所限保留自由函数形态的算法逐条列名（见「标准库迁移」）。
- `Slice<T>` 成为独立内置通用类型并遵循 `Collection<T>`；数组切片共享底层存储、O(1) 创建、写时分离、切片存活期间保留底层缓冲；`Slice<T>` 与原数组之间无隐式转换，物化走 `toArray()`。
- 两仓类型系统、IR、两后端、解释器、求值后端与标准库遵循同一份契约；标准库算法经成员默认方法对五类集合一视同仁，消费数组切片的入口全部可用。

边界：

- 保留 Pini 现有切片下标口径：切片内从 0 下标、负界尾部计数、两端夹紧；不照搬 Swift 的基准保留下标与越界陷阱。
- 保留 Pini 现有字符串行为：`String.slice` 与 `substring` 继续返回 `String`；`String` 作为 `Collection<Char>` 的元素是字素簇；字素视图类型（若将来需要）另立 `StringSlice`，本计划不把它塞进 `Slice<T>`。`String.contains(String)` 的子串语义保留，集合元素查找的成员默认方法命名 `containsElement`，不叫 `contains`（语言不支持按名重载，否则会被 `String` 自身成员遮蔽且破坏 `Collection<Char>` 的一致性）。
- `Slice<T>` 是数组连续存储上的视图；`Dictionary` 与 `Set` 的遍历元素与下标语义不同，不要求它们可切成 `Slice<T>`。
- 不引入动态特征对象、存在类型、运行期类型擦除或特征值。
- 不引入方法级泛型参数与泛型调用类型实参推断/省略：调用自由泛型函数仍须写全类型实参；因此 `reduce`（需要初值类型 `R`）留自由函数，`map` 维持元素类型不变的 `T -> T` 形态。
- 泛型用户类型（如 `Box<I32>`）的特征遵循不在本期范围（`实现:` 只取裸名，`own` 替换按裸类型名进行会丢实参）；`实现: Collection` 的用户类型指非泛型名义类型。
- 不改变 `Dictionary` / `Set` 的散列与键值语义；只把它们的集合共性接到 `Collection`，键相关成员留在类型自身。
- 语言内标准库成员形态与函数形态不提供同名入口：迁移为成员的 19 个算法删除旧自由函数，例外保留的自由函数没有同名成员。

## Collection 特征契约

### 声明与元素映射

`Collection<T>` 是编译器内置的通用特征骨架（泛型形参 `T`、必选 `len`/`toArray` 与五类内置遵循表），不在标准库里重复声明；声明形与默认体形如下（注意特征声明用单尖括号 `<名>`，默认方法体放特征实现块 `<<名>>`，两仓解析器以这个写法为准）。编译器只登记骨架，`isEmpty` 与算法默认体都由标准库写在 `<<Collection<T>>>` 特征实现块里，装配期合并进特征表：

```
<Collection<T>>
len|self() -> (I32,)
toArray|self() -> (Array<T>,)

<<Collection<T>>>
isEmpty|self() -> (Bool,):
    return len(self) == 0
```

实现块（impl）命名与遵循落点：原「扩展块（extension）」概念与用词统一改为「实现块（impl）」；双括号块只有 `[[类型]]` 通用（结构 / 对象 / 枚举 / 给定 / 内建 / 特征六类目标都收），类型遵循特征时的 `实现: 特征` 声明行仍在类型体内，特征要求的方法写在该类型的 `[[类型]]` 通用实现块里；`((值))`、`{{引用}}` 只写本类型自身成员，不再承载特征遵循语法；`<<特征>>` 写特征默认方法，不承载类型遵循。

- `len`：自由内建 `len(x)` 的拼写不变，不作成员拼写新增；特征里的 `len|self` 是约束契约与用户类型的实现方法名；类型检查把 `len` 的实参收束到 `Collection` 约束，内置四类集合与 `Slice` 分派到各自内建，用户遵循类型分派到其 `len|self` 方法；非集合实参（含元组；宿主现有的 `len(tuple)` 折叠随收束一并移除）两侧一致报类型错误。元素计数口径：`String` 按字素簇，`Dictionary` 按条目对，`Set` 按去重后元素，`Array` 与 `Slice` 按元素。
- `isEmpty`：特征默认实现，全部遵循者共享；`String` 现有标准库实现块里的 `isEmpty` 删除，不再单独保留一份；内置集合的默认展开与 `len(self) == 0` 同值，不新增运行时段入口。
- `toArray`：按遍历序物化为 `Array<T>`。`Array` 返回同值的数组副本（按值语义共享存储，句柄留一份）；`Slice` 复制区间到独立数组，O(k)；`String` 产出字素字符数组；`Dictionary` 产出 `(K, V)` 元组数组；`Set` 产出元素数组。
- `for-in` 是编译器按 `Collection` 遵循识别的遍历能力，不另造方法签名：`Array`/`Slice` 逐个元素；`String` 逐字素（两仓新增遍历能力，不是现有行为）；`Set` 逐个元素；`Dictionary` 两种模式并存——直接写的两字段模式 `for (k, v,) in d` 保持现有绑定，单字段模式 `for (e,) in d` 绑定 `(K, V)` 元组，与 `toArray()` 的产出序列一致，也是受 `C: Collection<T>` 约束的泛型体里的遍历形态。遍历的运行时形态仍由具体类型决定，特征只规定资格与元素类型。

注意 `containsElement`、`slice`、`append`、`pop`、`join`、`get` 不进 `Collection` 的必选方法集：`String.contains` 是子串查找，`slice` 在 `Array`/`Slice` 与 `String` 返回不同类型，`append`/`pop` 不适用于字典集合，`get` 的键类型各不相同。算法默认方法由标准库以 `<<Collection<T>>>` 特征实现块追加，见「标准库迁移」。

### 遵循表与约束求解

| 类型 | 元素 `T` | 遵循 | 说明 |
|---|---|---|---|
| `Array<T>` | `T` | `Collection<T>` | 现有数组整体接入，成员方法保留在自身成员面 |
| `Slice<T>` | `T` | `Collection<T>` | 数组连续存储的共享视图，下标与遍历按自身区间 |
| `String` | `Char` | `Collection<Char>` | 字素簇为元素；`contains`/`slice`/`substring` 等仍为自身成员 |
| `Dictionary<K, V>` | `(K, V)` | `Collection<(K, V)>` | 按条目遍历；键值读取仍走 `get` 与下标 |
| `Set<T>` | `T` | `Collection<T>` | 去重元素，遍历产出 `T` |

约束写法与求解：

- 泛型参数约束沿用 `名: 约束` 写法（分隔符是 `:`）：类型检查器把 `C: Collection<T>` 登记为约束；宿主解析器已认这个分隔符但把约束从泛型函数模板里丢了，自举函数头目前直接拒绝带约束的类型形参，两侧都要补存与补解；宿主打印器把约束分隔符改回 `:`，让格式门禁的打印往返成立；宿主解析器要补解析特征声明头的泛型形参（自举已解析）。
- 调用点以实际类型实参统一元素类型：`Array<I32>` 绑定 `T = I32`，`String` 绑定 `T = Char`，`Dictionary<String, I32>` 绑定 `T = (String, I32)`，`Slice<T>` 与 `Set<T>` 绑定其元素；非集合类型、未绑定元素类型的裸 `Collection`、元素类型不匹配均产生现有诊断族的类型错误，并给出实际类型与期望遵循/元素说明；错误不得退化为降载缺口。
- 约束只影响检查与单态化：泛型函数体里的 `len`、`isEmpty`、`toArray`、`for-in`、特征默认算法成员在具体实例上解析到实际遵循者内建或默认体，不生成跨类型的分派表。
- 默认方法单态化：默认方法体不做模板期检查，按具体接收者与元素绑定展开一份后检查并降载，行为与直接调用内建一致；宿主复用泛型特化与 `TraitDefaultCollector` 的收集面，自举复用 `GenericInstance` 实例机制并补上「默认体实例」入口；内置五类与用户名义类型走同一条路，首次调用时展开并进入模块函数表。
- 用户类型声明 `实现: Collection`：`实现:` 行写裸特征名（两仓解析器只取裸名，不带泛型实参），特征要求的方法写在该类型的 `[[类型]]` 通用实现块里（`((类型))`/`{{类型}}` 里的同名成员不算遵循）；`T` 由该类型声明的 `toArray` 返回类型 `Array<E>` 绑定为 `E`，再核对 `len|self` 返回 `I32`、`toArray|self` 返回 `Array<E>`；缺任一方法或签名不符给既有特征诊断；写全后可直接使用默认 `isEmpty` 与默认算法成员。
- 内置遵循表是单一来源：宿主 `BuiltinRegistry` / `TypeEnvironment` 与自举 `semantics` 各自读本仓同一张表；`PiniIR` 降载不重新判遵循，只把同一张表并进 `TraitRegistry`（补齐 enum 与给定块，供默认方法查遵循者）。标准库的 `<<Collection<T>>>` 特征实现块在内置特征登记之后装配并合并进特征签名表，成员签名按接收者实参代入 `T`（`Array<I32>` 得 `I32`、`String` 得 `Char`、`Dictionary<String, I32>` 得 `(String, I32)`）。

## 内置集合类型接线

| 类型 | 公共面（Collection） | 保留的自身面 | 两边改动要点 |
|---|---|---|---|
| `Array<T>` | `len`、默认 `isEmpty`、`toArray`、遍历、默认算法成员 | `append`、`pop`、`slice -> Slice<T>`、`join`、`last`、`get`、`getUnchecked`、下标语法 | 成员表补 `isEmpty`/`toArray`，类型专有方法与公共面分开登记，去掉 `Any`/`_` 通配签名；`Array.toArray` 只留一份句柄共享存储；下标与追加仍走数组快路径 |
| `String` | `len`、默认 `isEmpty`、`toArray -> Array<Char>`、遍历（新增）、默认算法成员（`T = Char`） | `contains(String)`、`slice -> String`、`substring`、`split`、`indexOf`、`upper`/`lower`、`trimLeft`/`trimRight`、`get`、`getUnchecked`、标准库文本实现块成员 | 删掉标准库里重复的 `isEmpty`；`String` 的类型注解与内建成员不改，只登记 `Collection<Char>` 遵循；`toArray` 复用现有 `chars` 字符数组通道并核对元素标签；新增字素遍历；默认成员避开 `contains` 名 |
| `Dictionary<K, V>` | `len`、默认 `isEmpty`、`toArray -> Array<(K, V)>`、遍历（两字段保留 + 单字段元组新增）、默认算法成员（`T = (K, V)`） | `get`、`getUnchecked`、下标语法、字面量与构造 | 没有通用实现块通道这一事实不变，但内置成员表要补 `toArray`/`isEmpty` 与单字段遍历；`toArray` 的元组元素是聚合元素，自举 LLVM 要补元组元素装箱与聚合钩子（宿主 `arrayElementABI` 已支持聚合元素与成员钩子） |
| `Set<T>` | `len`、默认 `isEmpty`、`toArray -> Array<T>`、遍历、默认算法成员 | `Set<T>()`、集合字面量、运行时段入口 | 内置成员表补 `toArray`/`isEmpty`，类型参数占位补登记 `Set` 的 `T` |
| `Slice<T>` | `len`、默认 `isEmpty`、`toArray -> Array<T>`、遍历、默认算法成员 | 下标读写、`get`、`getUnchecked`、`slice -> Slice<T>`、`join`、`last`、`append`、`pop`、`Slice<T>()` | 见「Slice 设计」一节；类型系统、IR、运行时段、两后端与解释器全套新增，遵循行由切片落地接入 |

`len` 仍以自由内建 `len(x)` 为语言拼写，但类型检查把它收束到 `Collection` 约束：非集合实参报类型错误；集合类型上按元素计量规则分派到各自内建。`isEmpty` 与 `toArray` 同时可作为成员调用，所有五类内置集合都从内置成员表登记；`isEmpty` 由 `len == 0` 展开，`toArray` 的降载落点按接收者分：`Array` 留一份同句柄，`Slice` 走 `pini_slice_to_array`，`String` 走 `chars` 字符数组通路，`Dictionary`/`Set` 由 LLVM 发射层按现有条目访问器（`pini_dict_len`/`key_at`/`val_at`、`pini_set_len`/`at`）循环装填数组并登记聚合钩子，解释器与求值后端直接遍历条目，不为 `toArray` 另增运行时段符号。`String` 等标准库实现块若写入同名方法按既有实现块覆盖规则处理，但标准库先删重复项，避免两套实现并存。

## Slice 设计

### 类型与构造

- `Slice<T>` 是独立内置通用类型，有自己的类型下标、IR 类型与句柄类别；`Slice<T>` 与 `Array<T>` 不互相隐式赋值，也不能把 `Slice<T>` 传给 `Array<T>` 形参。物化统一用 `Collection.toArray()`，返回独立的 `Array<T>`。
- 数组切片入口：`arr.slice(start, end)` 返回 `Slice<T>`；切片语法 `arr[i:j]`、`arr[i:]`、`arr[:j]`、`arr[:]` 脱糖为同一成员调用，开放边界传 `nil`，负界尾部计数、两端夹紧、`hi <= lo` 得空切片。
- 切片再切：`slice.slice(i, j)` 与 `slice[i:j]` 返回 `Slice<T>`，仍共享同一底层存储，区间相对当前切片计算。
- `String.slice` 与 `String.substring` 仍返回 `String`；`Slice<T>` 只承载数组连续存储上的连续区间，不承载字素簇边界逻辑。
- 空切片：`hi <= lo` 返回独立空切片句柄，不引用源存储；O(1)，不拖住源数组缓冲。标准库不再用 `arr.slice(0, 0)` 造空数组，空数组构造统一改走 `Array<T>()`；产出 `Slice<T>` 的空结果可用 `arr.slice(0, 0)` 或 `Slice<T>()`。
- 构造入口只有数组切片（含切片再切）与默认空构造 `Slice<T>()`（返回独立空切片）；不提供从数组字面量隐式构造切片的路径。`Slice<T>()` 的降载等价于空数组取空段，不新增构造符号。
- 打印与字符串化：`Slice<T>` 按活跃区间渲染成与 `Array<T>` 同形的 `[a, b]`，宿主解释器、宿主 LLVM 发射、自举求值与自举 LLVM 同口径（示例里 `take`/`drop` 的打印读数依赖这一点）。

### 表示与写时分离

`Slice<T>` 句柄由共享存储、区间偏移与长度组成：底层复用 `_PiniArrayStorage`（元素箱表、标签/宽度表、聚合成员钩子与存储引用计数），`_PiniArrayBox` 增加偏移字段并承载切片视图（盒子同族、元素箱与聚合钩子复用）；创建切片只新建一个视图盒，递增存储引用计数，`offset = lo`、`count = hi - lo`，不移动、不复制、不 retain 元素箱。

不变量：

- 切片合法下标 `i` 映射到存储槽 `offset + i`；`len(slice)` 读 `count`。
- 视图不可原地写：`offset != 0` 或共享存储（多个持有者）时必须先分离；只有 `offset == 0` 且存储独占时保留原地修改快路径；变量槽别名仍先走句柄独占化。
- 写路径：下标写 `slice[i] = v`、嵌套数组写 `slice[i][j] = v`、以及 `slice = slice.append(v)` 都先按 `[offset, offset + count)` 分离出独立连续存储，再改目标槽；分离复制 `count` 个元素并为计数元素与聚合元素成对 retain，原数组与兄弟视图不变。
- 读路径：`len`、下标读、`get`、`getUnchecked`、`last`、`slice`、`join`、遍历、打印按偏移映射；负下标按切片自身 `count` 折尾；越界仍走断言陷阱。
- 长度变更：`append`/`pop` 允许在 `Slice<T>` 上做，分离后得到独立存储，类型仍是 `Slice<T>`；连续追加在分离后按倍增摊还 O(1)。
- 生命周期：切片持有底层存储的一份引用；只留切片、释放原数组时，区间外元素也不析构，直到最后一个数组或切片视图释放才一起归还；空切片独立，不延长源数组寿命。
- `toArray()`：`Slice<T>` 复制区间到新数组，从 0 起下标；O(k)。

### 运行时段、IR 与后端

- 运行时段：数组盒增加偏移字段并承载切片视图（盒子同族、元素箱与聚合钩子复用）；新增 C ABI 符号 `pini_array_slice(handle, hasStart, start, hasEnd, end) -> handle` 返回共享视图，另加 `pini_slice_to_array(handle) -> handle` 复制区间归零；数组族现有 `get`/`set`/`len`/`append`/`destroy` 与嵌套写独占化按偏移感知工作（`append` 与写路径先分离区间）。新增符号同批登记 `docs/spec/runtime-abi.md` 与自举 `runtime-api`：计数从 151 改 153，§0.3 口径、§2 标题与合计、数组族计数（8→10）同改，§4 互补关系为已接线 102→104、零调用点仍 49；`BuiltinInventory.swift` 补两条目并把降载点指到 `sliceCall`/`toArray` 的降载位置。
- 宿主 IR：`IRType` 增加 `.slice(element:)`（类型层 29→30），打印、校验、包装与清理胶水按新类型分支；`shareClass` 走计数族并让任务隔离的持有容器判定覆盖切片；`sliceCall` 语义改为按容器类型出结果——数组与切片得 `Slice<T>`、字符串仍得 `String`；`lowerExpr` 里 `slice` 成员对数组/切片接收者出 `.slice(element)`，`Slice<T>()` 走空容器构造，`toArray`/`isEmpty` 走成员命名内建（与 `Array.append`/`last`/`pop` 同规，不新增 IRExpr 节点），`len` 接受切片并移除元组折叠；`for-in` 增加切片、字符串与字典单字段元组形态。核查全部穷尽分派面：`IRNode` 类型辅助、`IRShare`、`IRValidator`、`IRPrinter`、`JSONBackend` 节点清单、`EmbeddedMinBackend` 的拒绝族、`PiniHost/Interpreter/Code.swift` 与 `Dispatch.swift`。
- 发射与求值：宿主 `PiniBackendLLVM` 数组切片改单条 `pini_array_slice` 调用，删除逐元素复制循环与 `emitArraySliceBody`；切片元素按数组句柄 ABI 落槽（`%pini_array*`、句柄标签 4）；`toArray` 按上节接收者分派发射，`Dictionary`/`Set` 的循环装填需登记元组聚合元素钩子；切片打印按活跃区间；`for-in` 字符串按字素、切片按区间。宿主解释器 `ValueTables` 把容器盒拆成共享条目表与盒条目（种类、存储下标、偏移、长度与份额），`sliceValue` 返回视图、写入或 `append` 先按区间分离、`items(of:)` 不再用于取长（读长走盒长度）、打印与遍历读活跃区间。自举 `backend-eval` 的 `EvalBox` 增加共享条目表、偏移与长度（与宿主解释器同一思路），切片造盒走继承 `counted` 的视图构造路径，避免 `evalCollection` 的整表扫描；写入先分离；`len` 读 `pairs`/长度字段对视图返回 `count`。
- 自举前端与 IR：`ir` 的类型池在 `IrTypeClass` 追加 `irTypeSlice`（码 30，追加在末尾不复用旧码），`irTypeTag`/`irTypeClassOf`/类型名辅助同步；`semantics` 把 `Slice<T>` 记作集合类的 `Slice` 条目（`kids = [T]`），补 `annotation` 解析、`containerNameOf`/`elementTypeOf`/`isSizedType`/`isSliceableType`/`checkSlice`（数组与切片接收者得 `Slice<T>`、字符串得 `String`）、`member`/`builtins` 成员表（`Array.slice` 返回 `Slice<T>`、`Slice.*`、`isEmpty`/`toArray`、`Set`/`Slice` 占位）、`control` 遍历判定；`type_map.mapCollection` 增加 `Slice -> irTypeSlice`；`lowerExpr` 补 `isSliceExpr` 分支（缺界造 `Optional.none` 等价节点并落 `sliceCall`），`lowerArrayMember` 的 `slice` 节点结果类型改切片，`lowerEmptyContainer` 接 `Slice<T>()`，成员命名内建补 `toArray`/`isEmpty`；`stmt` 遍历支持切片、字符串与字典单字段元组；`backend-llvm` 的 `emitSliceCall` 数组路径改单条 `pini_array_slice`、删除 `emitArraySlice` 复制循环，类型映射与元素 ABI 增加切片与元组聚合元素（`elementWidth`/`elementTag`/`arrayElementTag`/`aggElement`/聚合钩子、打印），`runtime-api` 增加两条符号；`backend-json`/`backend-dump`/`backend-c`/`backend-kit` 的族表与拒绝面同批过编译；`contract_table.pini` 经生成器核对。
- 元素生命周期：array 与 slice 销毁、分离、`ensure_unique_at`、聚合元素钩子每一处都按 `offset + i` 取槽；释放存储时按整个容量归还全部元素箱，避免区间外泄漏或双重归还；分离只复制 `[offset, offset + count)`，不能按存储容量或整表复制。
- `String.toArray()` 与 `String` 遍历的字素取值复用两仓现有字素入口（运行时段 `pini_string_char_at`/`pini_chars` 与自举同名外部符号）；`pini_chars` 产出的数组当前按元素标签 0 落槽，与发射层 `Char` 数组元素标签 7 不一致，复用前先把标签与计数口径对齐或在同一处修正并登记 ABI。字符串遍历不要在循环里逐次按字素下标取（会退化成 O(n²)），先取字素序列再遍历的两通道同口径写法。

### 标准库迁移

标准库算法按 `Collection<T>` 成员形态重组，写在 `algorithms.pini` 的 `<<Collection<T>>>` 特征实现块里（`core.pini` 已有同一特征的 `isEmpty` 实现块，装配期按跨块合并规则并入同一特征表），方法体只经 `for-in`、`len`、`toArray`、`Array<T>()` 与 `append` 等 Collection 面与局部数组操作，不再直接下标接收者：

- 迁为成员默认方法的 19 个：`map`（维持 `T -> T`）、`filter`、`forEach`、`reverse`、`repeatElements`、`rotate`、`insertAt`、`removeAt`、`any`、`all`、`countWhere`、`findIndex`、`containsElement`（原自由函数 `contains` 改名，避开 `String.contains`）、`indexOfElement`、`minElement`、`maxElement`、`unique`、`sorted`、`isSorted`。调用形如 `[1, 2, 3].map(翻倍)`、`xs.countWhere(pred = 为偶)`，不写类型实参。
- 保留自由函数的 7 个，各有语言能力卡点：`reduce` 需要多一个初值类型形参 `R`，方法级泛型未支持；`concat` 与 `equalArrays` 需要双容器形态，`own` 形参在泛型内置接收者上不替换实参；`take`、`drop`、`takeLast`、`dropLast` 需要数组存储切片能力，`Collection` 方法集不含 `slice`，签名改为 `<T>(arr: Array<T>, n) -> Slice<T>`（形参个数与类型实参个数不变，调用点只变结果类型与消费方式，复杂度改记 O(1) 视图并注明共享底层缓冲）。
- 产出型算法体里的空结果改用 `Array<T>()`，不再用 `arr.slice(0, 0)` 造空数组；泛型体内的零参容器构造在特征底座落地，标准库迁移直接依赖它，不再写条件句。
- `String.isEmpty` 从 `core.pini` 删除，由 `Collection` 默认实现供给；核对 `String` 既有文本实现块成员名与新默认算法成员不冲突（`contains` 子串成员保留，`indexOf` 与默认 `indexOfElement` 并存，`repeat` 与 `repeatElements`、`reversed` 与 `reverse` 不同名）。
- 调用点迁移覆盖两仓：宿主示例（`examples/stdlib-container*.pini`、`stdlib-equality.pini` 等）与 `Tests`，自举 `tests/conformance/cases/stdlib-algorithms`、`stdlib-claims-workspace` 与 `fixtures`，以及标准库自身注释与示例；旧自由函数名在语料与源码里清零（例外 7 名保留），`contains` 改 `containsElement`；带标签实参的调用改写为成员带标签或位置实参；复杂度注释按成员接收者（`n = len(self)`）与 Slice 视图重写。
- 标准库改动同步宿主 `Sources/PiniSyntax/Resources/stdlib.pini` 副本：按 `core.pini`、`algorithms.pini`、`error.pini` 顺序拼接并在两处接缝各补一个空行（保持既有 550 行形态），重跑两仓注释与格式门禁。

## 落地批次

主题名是本件的唯一称呼；每批按主题词交接，不按序号回指。

| 主题 | 仓与落点 | 内容与验收 |
|---|---|---|
| 契约定稿 | `pini-swift` | 规范三件同批定稿：`docs/spec/pini-reference.md` 订正特征声明写法（`<名>` 声明、`<<名>>` 特征实现块（默认方法体））；把「扩展块（extension）」概念与用词统一改为「实现块（impl）」（§4.7 标题与正文、§2.9 行首消歧表、§4.1 顶级声明表、术语与文法：`extension-decl` 改 `impl-decl`，四形更名结构/对象/通用/特征实现块），写明双括号块只有 `[[类型]]` 通用、特征遵循方法只写在 `[[类型]]` 通用实现块里（`实现: 特征` 行仍在类型体），`((值))`、`{{引用}}` 只写自身成员、不承载特征遵循语法并删去两形头部 `: 类型注解` 的槽位；补 `Collection<T>` 契约（必选 `len`/`toArray`、默认 `isEmpty`、遵循表、元素映射、`len` 约束、`for-in` 规则含字典单字段元组与字符串遍历）、`Slice<T>` 语义（视图、写时分离、空切片独立、打印口径）、标准库算法成员形态与例外名单；`docs/spec/ir-contract.md` 类型层补 `slice(element:)`（29→30）、更新 `sliceCall` 结果规则与 `forInStmt` 种类；`docs/spec/runtime-abi.md` 补 §3.12 切片语义段（运行时符号登记与计数随切片落地批，不为未落源码的符号留行）。`tools/check-doc-links.sh` 通过；规范与实现同轮提交，语言参考只写语言面语义，表名与降载路径留在本计划与宿主级契约 |
| 特征底座 | 两仓 | 实现块（impl）规则落地：规范、诊断文案与两仓解析器、AST、语义、IR 的 extension/扩展块命名改称 impl/实现块（宿主 `ExtensionDecl` 及其 `Kind`、`extensionForm*`，自举 `declExtension`/`declTraitExtension`/`extensionForm*` 与解析器块形命名同批更名）；宿主解析器删除 `((值))`、`{{引用}}` 头部 `: 类型注解` 槽（与自举一致报语法错，`[[类型]]` 保留），特征遵循校验只认 `[[类型]]` 通用实现块里的成员，`((值))`/`{{引用}}` 里的同名成员不算遵循，现存把遵循方法写在 `((...))`/`{{...}}` 的样例与测试（`examples/trait.pini`、宿主 `TraitExtensionDefaultTests`、自举语法/语义测试同形用例）迁到 `[[...]]`；宿主去掉占位，落地内置 `Collection<T>` 骨架（`parseTraitDecl` 解析泛型形参、内置特征表登记）、现有四类集合遵循表与元素映射（`Slice` 行由切片落地接入）、成员表补 `isEmpty`/`toArray` 与 `Set` 占位、`len` 约束化并删元组折叠、`C: Collection<T>` 约束存储与调用点求解、打印器约束分隔符订正、非泛型用户类型 `实现: Collection`（裸名，`T` 由 `toArray` 返回绑定，遵循方法写 `[[类型]]` 通用实现块）；特征默认方法的单态化检查与降载链路（宿主扩 `TraitRegistry` 并补齐 enum/给定块与内置遵循、按名义与内置接收者展开默认体；自举复用 `GenericInstance` 机制补默认体实例的检查与降载，内置特征骨架先于标准库装配登记；标准库 `core.pini` 删除 `String.isEmpty` 并写 `<<Collection<T>>>` 特征实现块的 `isEmpty` 默认体，装配期合并入特征表）；`toArray`/`isEmpty` 降载（`Array` 共享句柄、`String` 复用 `chars` 通道并核对元素标签、`Dictionary`/`Set` 发射层循环物化并补自举 LLVM 元组元素装箱与聚合钩子）；`String` 字素遍历与字典单字段元组遍历；泛型体内 `Array<T>()` 零参构造（宿主特化替换函数体类型，自举实例体核对）；自举解析器放行函数类型形参约束并用 `typeErrorConstraint`、模板体按约束检查成员；两仓以同一批单测钉住实现块命名与遵循落点（`[[类型]]` 遵循可用、`((值))`/`{{引用}}` 遵循不成立且头注解被拒）、四类集合与用户类型遵循、约束成功/失败/元素不匹配、默认 `isEmpty` 与一个默认算法成员样例的双通道同结果、`len(tuple)` 拒绝 |
| 切片落地 | 两仓 | 宿主 `PiniRuntime` 偏移/视图与两个新符号及 ABI 计数、`PiniIR`（`.slice` 类型与全消费面）、`PiniBackendLLVM`（单条切片调用、删复制循环、打印与 `for-in`）、`PiniHost/Interpreter`（共享存储与视图、写入分离、打印区间）、`BuiltinInventory` 与门禁脚本；自举 `semantics` 的 `Slice` 类型条目（集合类 `Slice` 名）与 `checkSlice`/`isSliceableType`/`isSizedType`/`builtins`/`member`/`control`/`annotation`、`ir` 追加 `irTypeSlice`（码 30）与 `type_map`/`lowerExpr` `isSliceExpr`/成员表/`Slice<T>()` 空构造与 `Slice` 占位、`backend-llvm` 去循环接两符号并补元组与切片元素 ABI、`backend-eval` 视图盒与活跃区间、`runtime-api` 两符号；`docs/spec/runtime-abi.md` 同批登记两符号并改计数 151→153（§0.3、§2 标题与合计、数组族 8→10、§4 互补 102/49→104/49）；`Slice<T>` 接入 `Collection` 遵循与默认算法成员；`runtime-abi-check.py`、`builtin-inventory-check.py`、`ir-contract-check.py`、`gen-ir-contract-table.py --check` 与发射/求值用例通过；宿主先合入推远端并升种子，自举之后接线运行时段符号 |
| 标准库迁移 | `pini-bootstrap` 与 `pini-swift` | `algorithms.pini` 改写为 `<<Collection<T>>>` 特征实现块的 19 个成员默认方法（体走 `for-in` 与 `Array<T>()`，无接收者直接下标），保留 7 个例外自由函数（`take`/`drop`/`takeLast`/`dropLast` 返回 `Slice<T>`），删旧同名自由函数、`contains` 改 `containsElement`、删 `String.isEmpty`；迁移两仓约 60+ 处调用点为成员调用并改写带标签实参写法；复杂度注释按成员接收者与 Slice 视图重写；宿主 `Resources/stdlib.pini` 按原拼接形态同步；两仓格式、注释与语料门禁通过 |
| 双端照对 | 两仓 | 新增 Collection/默认算法成员/Slice 语料覆盖两仓两通道：五类内置集合逐一调用全部 19 个默认算法成员、切片视图与写时分离与析构生命周期、字典单/双字段遍历、字符串字素遍历与 `toArray`、空切片不拖住源数组、`Slice<T>()` 与非泛型用户类型 `[[类型]]` 通用实现块遵循 `Collection`（`实现: Collection` 写在类型体）；实现块规则覆盖 `[[类型]]` 遵循通过、`((值))`/`{{引用}}` 遵循不成立、两形头部 `: 类型注解` 语法被拒、`<<特征>>` 特征实现块默认方法可用，文档与诊断无遗留「扩展块」称呼；宿主 `swift test`、`tools/ir-contract-check.py`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/examples-gate.py`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`、`tools/check-doc-links.sh` 通过；自举 `tools/conformance.py`、`tools/test-gate.sh`、`tools/selfhost.sh`、`tools/gen-ir-contract-table.py --check`、`tools/fmt-gate.py`、`tools/check-comment-lint.py` 通过；`docs/plans/readings/` 记录切片 O(1) 与复制实现的对比读数及默认算法在五类集合上的调用读数 |

## 判据

Collection 面：

- 五类内置集合均能作为 `C: Collection<T>` 实参通过检查，元素类型按遵循表正确统一；`I32`、对象、元组等非集合实参报类型错误；`Array<String>` 传给要求 `Collection<I32>` 的形参报元素不匹配；裸 `Collection` 未绑定元素报类型错误；`len(tuple)` 在两仓都报类型错误。
- 受约束函数内 `len`、`isEmpty`、`toArray`、`for-in` 与默认算法成员（如 `c.map(f)` 在 `C: Collection<T>` 上）在两个通道都按实际类型运行；`String.isEmpty` 只保留一份；非泛型用户类型在类型体写 `实现: Collection` 且把特征要求的方法写进 `[[类型]]` 通用实现块时可用，缺失方法或签名不符给既有特征诊断，把方法写在 `((类型))`/`{{类型}}` 不满足遵循并报同一诊断；写全后可用默认 `isEmpty` 与默认算法成员。
- 实现块规则：规范、文档、诊断与两仓代码用「实现块（impl）」称四形双括号块，不再称「扩展块（extension）」；`[[类型]]` 是唯一通用实现块，承载特征遵循；`((值))`、`{{引用}}` 只写自身成员，头部 `: 类型注解` 语法被拒；`<<特征>>` 特征实现块写特征默认方法。
- 遍历语义：`Dictionary<K, V>` 的 `toArray()`、单字段 `for (e,) in d` 与双字段 `for (k, v,) in d` 产出一致的 `(K, V)` 序列；`String` 的 `toArray()` 与 `for` 按字素簇；`Set<T>` 去重后元素一致；`Array`/`Slice` 顺序一致。
- 标准库面：19 个算法成员在五类内置集合上无需类型实参即可调用且双通道结果一致；旧自由函数名在语料与源码里清零（例外 7 名保留）；`String.contains(String)` 子串语义不变、`containsElement(Char)` 可用；两仓示例与一致性语料在迁移后读数不变（含 `take`/`drop` 系列打印与断言）。

Slice 面：

- 类型：`arr.slice(i, j)` 与 `arr[i:j]` 的静态类型是 `Slice<T>`，传给 `Array<T>` 形参编译期报错；`slice.toArray()` 返回 `Array<T>` 且下标从 0 起；`String.slice` 仍返回 `String`；`Slice<T>()` 得独立空切片。
- 视图与写时分离：切片创建 O(1)，LLVM 输出为单条 `pini_array_slice` 调用且无逐元素复制循环；写切片不改原数组，写原数组不改切片，切片 `append`/`pop`/嵌套写下标写只改自身；切片再切共享同一底层缓冲；空切片不拖住源数组；切片打印与同内容数组同形。
- 边界与生命周期：负界、夹紧、空区间、越界断言、切片自身下标与 `len`、`for-in`、`join` 在两通道一致；含析构对象的数组只留切片时区间外对象不析构，最后一个视图释放后全部析构且只析构一次。
- 标准库切片结果：`take`/`drop`/`takeLast`/`dropLast` 返回 `Slice<T>` 并共享底层缓冲，消费方通过下标/`len`/`toArray()` 使用；示例读数与迁移前一致。
- 验收命令：`pini-swift` 的 `swift test`、`tools/ir-contract-check.py`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/examples-gate.py`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`、`tools/check-doc-links.sh`；`pini-bootstrap` 的 `tools/conformance.py`、`tools/test-gate.sh`、`tools/selfhost.sh`、`tools/gen-ir-contract-table.py --check`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`；语料覆盖 Collection 约束、默认算法成员与 Slice 双通道。

## 风险与事实

**特征默认方法是本计划最大新面**：两仓都没有把带体默认方法按具体接收者检查并降载的完整链路（宿主 `TypeChecker` 跳过特征体、`lowerTraitDefaultCall` 只收名义接收者、`TraitRegistry` 漏 enum/给定块；自举默认体零实现）。先以 `isEmpty` 与一个样例成员打通「内置五类 + 用户名义类型」的同一条单态化路径，再让标准库迁移挂 19 个算法默认体；跳过最小闭环直接写算法，缺口会表现为成员未定义或只在单通道可用。

**标准库改成员形态的迁移面与例外**：19 个算法从自由函数迁成成员并删旧名，两仓约 60+ 处调用点要同步改写成 `xs.map(f)` 形态；旧名残留会报调用未知函数或解析错。例外 7 名各有卡点（`reduce` 缺方法级泛型、`concat`/`equalArrays` 的双容器形参、`take`/`drop` 系列依赖 Slice 存储），不得顺手把它们塞进特征方法集；`contains` 与 `String.contains(String)` 冲突，成员名固定为 `containsElement`；`map` 保持 `T -> T`。

**泛型体内零参构造是真缺口，不是条件风险**：宿主 `registerFuncSpecialization` 只替换签名参数与返回、不替换函数体，泛型体内的 `Array<T>()` 目前无法降载；自举需用同组用例核对实例体。标准库算法默认体与旧算法改 `Array<T>()` 都依赖它，必须作为特征底座的前置项落地并双侧用测试钉住。

**约束求解两仓各自实现**：宿主 `TypeChecker` 与自举 `semantics` 对泛型实例化、默认方法与类型错误的实现结构不同，两侧必须用同一组判据用例对齐：遵循成功、缺失遵循、元素类型不匹配、裸 `Collection` 未绑定、默认方法调用（内置与用户类型）、单态化后 `len`/遍历/`toArray`/算法成员选择。自举函数头约束现被语法面拒绝，先放行再谈求解；`typeErrorConstraint` 要有真实生成点。

**`Slice<T>` 是独立类型，迁移面比内部视图大**：所有把 `Array.slice` 结果当 `Array<T>` 消费的代码都要改，先收敛 `arr.slice(0, 0)` 空数组惯用法与 `take`/`drop` 返回类型，再接运行时段与两后端；漏一处会表现成类型错误或降载缺口，不应把它当切片实现 bug 掩盖。

**偏移不变量必须集中维护**：`pini_array_get`/`set`/`len`/`append`、`pini_array_ensure_unique_at`、`cowCopy`、释放与聚合钩子、解释器 `ValueTables` 与自举求值盒每一处都要把 `Slice` 的 `offset` 算进去；分离只复制 `[offset, offset + count)`，不能按存储容量或整表复制。先让运行时段单测覆盖视图与分离，再接发射与解释。

**求值后端有隐藏整表扫描**：`backend-eval` 的 `evalCollection` 会遍历条目计算 `counted`，切片若复用它仍 O(k)；宿主解释器 `ValueTables.items(of:)` 返回整表且各处按表长取长度；两边都要有继承源信息的视图构造与活跃区间读写，否则一侧是 O(1)、另一侧仍是 O(k)。

**元素生命周期与空切片**：共享视图会延长区间外元素的生命周期，这是共享存储的直接结果；含对象析构的旧用例若按原数组释放即析构来断言，须按新语义改写。空切片若共享源存储，`toArray()` 或标准库空结果会拖住大数组；空区间独立空句柄要在规范与实现注记写明。

**元组元素与字符 ABI 的两处既有缺口**：`Dictionary.toArray()` 产出 `Array<(K, V)>`，宿主 LLVM 的 `arrayElementABI` 已支持元组聚合与成员钩子，自举 LLVM 的 `elementWidth`/`arrayElementTag`/`aggElement` 只认名义与枚举聚合，元组元素装箱与聚合钩子要同批补上；`String.toArray()` 复用 `pini_chars` 前须对齐元素标签（该入口写标签 0，发射层 `Char` 元素 ABI 用 7）与计数口径。

**新 ABI 符号与种子顺序**：`pini_array_slice`、`pini_slice_to_array` 落地即改符号清单与族计数，`runtime-abi-check.py`、`builtin-inventory-check.py` 的等式必须同批绿；自举发射器使用新符号前宿主运行时段须先合入推远端并升种子，否则旧种子运行时段缺符号，自举侧只能本地以 `PINI_SEED_ROOT` 指宿主检出联调。

**标准库副本无同步门禁**：宿主 `Resources/stdlib.pini` 是三份标准库的手工拼接（两处接缝补空行），标准库迁移后必须按 `core.pini`、`algorithms.pini`、`error.pini` 顺序重拼并核行数与内容；漏同步会让宿主与自举的集合成员与复杂度注释分叉。

## 遗留缺口（双端照对批次记录，未修）

五批落地后照对中记录在案、尚未处理的缺口；均非本计划验收阻塞项（对应通道与用例已按实际能力标记或规避）。

- 自举 `stdlib-probe`：`[[Array]]` 通用实现块里 `second` 方法体把 `self[1]` 推断为模板元素 `T` 返回 `I32` 报 E4-001；干净 `main` 同样复现，属基线遗留。宿主解释通道放行；`tests/parity/runtime-disposition.tsv` 记为 `补齐`。
- 自举 `--backend=eval` 不支持 `weak` 引用：含 `weak` 的表达式报「表达式类型未定」，`collection-parity` 语料仅经自举 LLVM 通道通过。
- 自举不支持自定义 `<特征>`+`<<特征>>` 默认方法的降载：降载报缺「成员被调 默认值 尚未降载」；内置 `<<Collection<T>>>` 默认成员路径可用，语料已移除该用例。
- 自举 `check` 对部分非法比较（如 `1 == "x"`、`(1, 2) == (1, "x")`）不报类型错误；属既有上界，本批仅接入实现块遵循诊断（E4-007/E4-008）。
- 宿主 `checkBinaryOperandTypes` 对 `1 == "x"` 一类简单字面量因 `typeName(from:)` 返回空串存在误报。
