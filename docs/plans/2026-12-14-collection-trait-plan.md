# Collection 特征实现 Pini 内置集合类型实施计划

判据一句话：`Collection<T>` 成为 Pini 内置集合类型的唯一约束与公共操作面，`Array<T>`、`Slice<T>`、`String`、`Dictionary<K, V>`、`Set<T>` 全部以真实的特征遵循接入；`Slice<T>` 是其中一等公民，为共享底层存储、写时分离的零拷贝切片视图。

本件约束两仓：语言契约、宿主实现与计划归 `pini-swift`，自举前端、语义、降载、发射、求值与标准库归 `pini-bootstrap`。

## 现况

Pini 已有数组、字典、集合、字符串四类内建集合，但集合能力分散在内建类型表、专用语法与逐个类型的分支里，没有一个真实的 `Collection` 特征。

| 面 | 当前位置 | 现状 |
|---|---|---|
| 内建特征 | `PiniSemantics` 的 `TypeChecker` 与 `BuiltinRegistry` | 有一个小写 `collection` 特征占位：六个方法签名参数与返回全用通配 `_`，只给 `String` 与 `Array` 打了遵循标记；`conformsTo` 无调用点，方法表 `inTrait` 只作注释标记，不参与校验或派发 |
| 内建集合类型 | `TypeChecker`、`BuiltinRegistry`、`PiniIR`、`PiniRuntime`、`PiniBackendLLVM`、`PiniHost/Interpreter` | `Array<T>`、`Dictionary<K, V>`、`Set<T>` 是 `typeClassCollection` 三类；`String` 走标量类型加专用分支；`len` 是自由内建，`for-in` 按 `IRType` 种类硬编码；成员方法按类型名与名字查表 |
| 切片现状 | `docs/spec/pini-reference.md` §5.6、`PiniRuntime`、两套发射器与解释器 | 切片语法 `a[i:j]` 脱糖为 `a.slice(i, j)`，返回同类型 `Array<T>` 或 `String`；数组切片逐元素复制进新数组，O(k)，没有独立切片类型，没有共享视图 |
| 自举特征面 | `packages/semantics`、`packages/ir` | 特征声明、`实现:` 行与方法集两检只服务 `Error` 与 `稳定码`；泛型参数约束只到解析与打印，未做约束求解与遵循检查；`collection` 特征在自举侧不存在 |
| 自举切片缺口 | `packages/ir/src/api/expr.pini` | 解析器产出 `exprSlice`，检查面 `checkSlice` 已接受数组与字符串；`lowerExpr` 没有 `isSliceExpr` 分支，切片语法只到检查，成员调用 `.slice` 才降成 `sliceCall` |
| 标准库 | `stdlib/src/api/core.pini`、`algorithms.pini`、`error.pini` | `String` 成员扩展与数组泛型函数分开；`String.isEmpty` 写在标准库扩展里；算法用 `arr.slice(0, 0)` 造空数组；数组切片返回 `Array<T>` 才能被后续追加与返回类型消费 |

注意 现档的 `collection` 只是声明壳：换成 `Collection` 不是改名，而是要把遵循、约束、默认方法、内建派发四件事接成一条真路径。

## 目标与边界

目标：

- `Collection<T>` 为内置通用特征，`T` 是元素类型；内置集合的遵循关系在两侧编译器只有一张表：`Array<T>: Collection<T>`、`Slice<T>: Collection<T>`、`String: Collection<Char>`、`Dictionary<K, V>: Collection<(K, V)>`、`Set<T>: Collection<T>`。
- 特征契约真实可查：泛型形参可写 `C: Collection<T>`，调用点按实际实参检查遵循并统一元素类型；不满足或元素类型对不上在类型检查期报错；泛型函数按具体类型单态化，不做动态派发，不把特征当类型。
- `Collection` 的公共操作在所有内置集合上统一：`len`（自由内建，经特征约束）、`isEmpty`（默认实现）、`toArray`（物化为 `Array<T>`），以及 `for-in` 遍历能力。类型特有操作留在各自成员面或标准库扩展，不强行塞进特征要求。
- `Slice<T>` 成为独立内置通用类型并遵循 `Collection<T>`；数组切片共享底层存储、O(1) 创建、写时分离、切片存活期间保留底层缓冲；`Slice<T>` 与原数组之间无隐式转换，物化走 `toArray()`。
- 两仓类型系统、IR、两后端、解释器、求值后端与标准库遵循同一份契约；标准库算法从只吃 `Array<T>` 推进到受 `Collection<T>` 约束，至少全部消费数组切片的入口完成迁移。

边界：

- 保留 Pini 现有切片下标口径：切片内从 0 下标、负界尾部计数、两端夹紧；不照搬 Swift 的基准保留下标与越界陷阱。
- 保留 Pini 现有字符串行为：`String.slice` 与 `substring` 继续返回 `String`。`String` 作为 `Collection<Char>` 的元素是字素簇；字素视图类型（若将来需要）另立 `StringSlice`，本计划不把它塞进 `Slice<T>`。
- `Slice<T>` 是数组连续存储上的视图；`Dictionary` 与 `Set` 的遍历元素与下标语义不同，不要求它们可切成 `Slice<T>`。
- 不引入动态特征对象、存在类型、运行期类型擦除或特征值。
- 不改变 `Dictionary` / `Set` 的散列与键值语义；只把它们的集合共性接到 `Collection`，键相关成员留在类型自身。

## Collection 特征契约

### 特征与元素映射

`Collection<T>` 是内置通用特征，声明可写等价形式：

```
<<Collection<T>>>
len|self() -> (I32,)
toArray|self() -> (Array<T>,)

<<Collection<T>>>
isEmpty|self() -> (Bool,):
    return self.len() == 0
```

- `len`：元素个数。`String` 按字素簇计；`Dictionary` 按条目对计；`Set` 按去重后元素计；`Array` 与 `Slice` 按元素计。
- `isEmpty`：特征默认实现，全部遵循者共享；`String` 现有标准库扩展 `isEmpty` 让位给默认实现，不再单独保留一份。
- `toArray`：按遍历序物化为 `Array<T>`。`Array` 返回同值的数组副本（按值语义可共享存储）；`Slice` 复制区间到独立数组，O(k)；`String` 产出字素字符数组；`Dictionary` 产出 `(K, V)` 元组数组；`Set` 产出元素数组。
- `for-in` 是编译器按 `Collection` 遵循识别的遍历能力，不另造方法签名：`Array`/`Slice` 逐个元素；`String` 逐字素；`Dictionary` 按现有双绑定形态产出 `(K, V)`；`Set` 逐个元素。遍历的运行时形态仍由具体类型决定，特征只规定资格与元素类型。

注意 `contains`、`slice`、`append`、`pop`、`join`、`get` 不进 `Collection` 的必选方法集：`String.contains` 查子串而数组类查元素，`slice` 在 `Array`/`Slice` 与 `String` 返回不同类型，`append`/`pop` 不适用于字典集合，`get` 的键类型各不相同。它们留在具体类型成员面或由标准库泛型函数按约束提供，强塞进一个签名只会逼出通配类型与逐类型分支。

### 遵循表与约束求解

| 类型 | 元素 `T` | 遵循 | 说明 |
|---|---|---|---|
| `Array<T>` | `T` | `Collection<T>` | 现有数组整体接入，成员方法保留在自身扩展面 |
| `Slice<T>` | `T` | `Collection<T>` | 数组连续存储的共享视图，下标与遍历按自身区间 |
| `String` | `Char` | `Collection<Char>` | 字素簇为元素；`contains`/`slice`/`substring` 等仍为自身成员 |
| `Dictionary<K, V>` | `(K, V)` | `Collection<(K, V)>` | 按条目遍历；键值读取仍走 `get` 与下标 |
| `Set<T>` | `T` | `Collection<T>` | 去重元素，遍历产出 `T` |

约束写法与求解：

- 泛型参数约束沿用现有语法形态，类型检查器把 `C: Collection<T>` 登记为约束；调用点以实际类型实参统一元素类型：`Array<I32>` 绑定 `T = I32`，`String` 绑定 `T = Char`，`Dictionary<String, I32>` 绑定 `T = (String, I32)`。
- 非集合类型、未绑定元素类型的裸 `Collection`、元素类型不匹配均产生现有诊断族的类型错误，并给出实际类型与期望遵循/元素说明；错误不得退化为降载缺口。
- 约束只影响检查与单态化：泛型函数体里的 `len`、`for-in`、`isEmpty`、`toArray` 在具体实例上解析到实际遵循者内建或默认体，不生成跨类型的分派表。
- 默认方法在两侧都按具体类型展开一份，行为与直接调用内建一致；普通用户类型若声明 `实现: Collection`，也可复用同一默认实现与检查路径。
- 内置遵循表是单一来源：宿主 `BuiltinRegistry` / `TypeEnvironment` 与自举 `semantics` 各自读本仓同一张表；`PiniIR` 降载不重新判遵循，只把同一张表并进 `TraitRegistry`，供默认方法与泛型实例展开时查遵循者。

## 内置集合类型接线

| 类型 | 公共面（Collection） | 保留的自身面 | 两边改动要点 |
|---|---|---|---|
| `Array<T>` | `len`、默认 `isEmpty`、`toArray`、遍历 | `append`、`pop`、`slice -> Slice<T>`、`join`、`last`、`get`、`getUnchecked`、下标语法 | 内建表把公共方法与类型专有方法分开登记，去掉 `Any`/`_` 通配签名；下标与追加仍走数组快路径 |
| `String` | `len`、默认 `isEmpty`、`toArray -> Array<Char>`、遍历 | `contains(String)`、`slice -> String`、`substring`、`split`、`indexOf`、`upper`/`lower`、`trimLeft`/`trimRight`、`get`、`getUnchecked`、标准库扩展成员 | 去掉标准库里重复的 `isEmpty`；`String` 的类型注解与内建成员不改，只登记 `Collection<Char>` 遵循 |
| `Dictionary<K, V>` | `len`、默认 `isEmpty`、`toArray -> Array<(K, V)>`、遍历 | `get`、`getUnchecked`、下标语法、字面量与构造 | 遍历仍按键值双绑定；遵循登记的 `T` 是元组，不是键或值单一类型 |
| `Set<T>` | `len`、默认 `isEmpty`、`toArray -> Array<T>`、遍历 | `Set<T>()`、集合字面量、运行时段入口 | 现有成员面不动，只补遵循与通用约束可达性 |
| `Slice<T>` | `len`、默认 `isEmpty`、`toArray -> Array<T>`、遍历 | 下标读写、`get`、`getUnchecked`、`slice -> Slice<T>`、`join`、`last`、`append`、`pop` | 见「Slice 设计」一节；类型系统、IR、运行时段、两后端与解释器全套新增 |

`len` 仍以自由内建 `len(x)` 为语言拼写，但类型检查把它收束到 `Collection` 约束：非集合实参报类型错误；集合类型上按元素计量规则分派到各自内建。`isEmpty` 与 `toArray` 同时可作为成员调用；`String` 等标准库扩展若写入同名方法按既有扩展覆盖规则处理，但标准库先删重复项，避免两套实现并存。

## Slice 设计

### 类型与构造

- `Slice<T>` 是独立内置通用类型，有自己的类型下标、IR 类型与句柄类别；`Slice<T>` 与 `Array<T>` 不互相隐式赋值，也不能把 `Slice<T>` 传给 `Array<T>` 形参。物化统一用 `Collection.toArray()`，返回独立的 `Array<T>`。
- 数组切片入口：`arr.slice(start, end)` 返回 `Slice<T>`；切片语法 `arr[i:j]`、`arr[i:]`、`arr[:j]`、`arr[:]` 脱糖为同一成员调用，开放边界传 `nil`，负界尾部计数、两端夹紧、`hi <= lo` 得空切片。
- 切片再切：`slice.slice(i, j)` 与 `slice[i:j]` 返回 `Slice<T>`，仍共享同一底层存储，区间相对当前切片计算。
- `String.slice` 与 `String.substring` 仍返回 `String`；`Slice<T>` 只承载数组连续存储上的连续区间，不承载字素簇边界逻辑。
- 空切片：`hi <= lo` 返回独立空切片句柄，不引用源存储；O(1)，不拖住源数组缓冲。标准库不再用 `arr.slice(0, 0)` 造空数组，空数组构造统一改走 `Array<T>()`。
- 构造入口只有数组切片（含切片再切）与默认空构造 `Slice<T>()`（返回独立空切片）；不提供从数组字面量隐式构造切片的路径。

### 表示与写时分离

`Slice<T>` 句柄由共享存储、区间偏移与长度组成：底层复用数组槽表与元素箱；创建切片只新建一个视图盒，递增存储引用计数，`offset = lo`、`count = hi - lo`，不移动、不复制、不 retain 元素箱。

不变量：

- 切片合法下标 `i` 映射到存储槽 `offset + i`；`len(slice)` 读 `count`。
- 视图不可原地写：`offset != 0` 或共享存储（多个持有者）时必须先分离；只有 `offset == 0` 且存储独占时保留原地修改快路径。
- 写路径：下标写 `slice[i] = v`、嵌套数组写 `slice[i][j] = v`、以及 `slice = slice.append(v)` 都先按 `[offset, offset + count)` 分离出独立连续存储，再改目标槽；分离复制 `count` 个元素并为计数元素与聚合元素成对 retain，原数组与兄弟视图不变。
- 读路径：`len`、下标读、`get`、`getUnchecked`、`last`、`slice`、`join`、遍历按偏移映射；负下标按切片自身 `count` 折尾；越界仍走断言陷阱。
- 长度变更：`append`/`pop` 允许在 `Slice<T>` 上做，分离后得到独立存储，类型仍是 `Slice<T>`；连续追加在分离后按倍增摊还 O(1)。
- 生命周期：切片持有底层存储的一份引用；只留切片、释放原数组时，区间外元素也不析构，直到最后一个数组或切片视图释放才一起归还；空切片独立，不延长源数组寿命。
- `toArray()`：`Slice<T>` 复制区间到新数组，从 0 起下标；O(k)。

### 运行时段、IR 与后端

- 运行时段：数组盒增加偏移字段并承载切片视图（盒子同族、元素箱与聚合钩子复用）；新增 C ABI 符号 `pini_array_slice(handle, hasStart, start, hasEnd, end) -> handle` 返回共享视图，另加 `pini_slice_to_array(handle) -> handle` 复制区间归零；数组族现有 `get`/`set`/`len`/`append`/`destroy` 与嵌套写独占化按偏移感知工作。新增符号同批登记 `docs/spec/runtime-abi.md` 与自举 `runtime-api`。
- 宿主 IR：`IRType` 增加 `.slice(element:)`，打印、校验、包装与清理胶水按新类型分支；`sliceCall` 数组结果类型从 `Array<T>` 改为 `Slice<T>`；发射器数组切片改单条 `pini_array_slice` 调用，删除逐元素复制循环；`toArray` 发射 `pini_slice_to_array`（数组接收者直接共享/拷贝句柄）。
- 自举 IR 与前端：`ir` 的类型池与类型映射增加 `Slice<T>`；`lowerExpr` 补 `isSliceExpr` 分支，缺失边界造 `Optional.none` 等价节点并落 `sliceCall`；内建成员表 `Array.slice`/`Slice.*` 签名与返回类型更新；`contract_table.pini` 经生成器核对。
- 发射与求值：宿主 `PiniBackendLLVM`、自举 `backend-llvm` 共用 `pini_array_slice`/`pini_slice_to_array` 契约；宿主解释器 `ValueTables` 容器条目带共享条目表与活跃区间，`sliceValue` 返回视图、写入先按区间分离；自举 `backend-eval` 的 `EvalBox` 支持活跃区间或复用运行时数组视图，切片造盒走继承 `counted` 的视图构造路径，避免 `evalCollection` 的整表扫描。
- 元素生命周期：array 与 slice 销毁、分离、`ensure_unique_at`、聚合元素钩子每一处都按 `offset + i` 取槽；释放存储时按整个容量归还全部元素箱，避免区间外泄漏或双重归还。

### 标准库迁移

- 所有以 `arr.slice(0, 0)` 造空数组的算法先改为 `Array<T>()`（若泛型函数体内构造空数组有缺口，同批补齐）；`map`、`filter`、`reverse`、`concat`、`rotate`、`insertAt`、`removeAt`、`repeatElements`、`unique`、`sorted` 的结果类型明确为 `Array<T>`。
- `take`、`drop`、`takeLast`、`dropLast` 改为返回 `Slice<T>`，O(1) 视图；需要独立数组的调用方显式 `toArray()`；复杂度注释同步更新，注明结果共享底层缓冲。
- 读型算法（`reduce`、`forEach`、`any`、`all`、`countWhere`、`findIndex`、`contains`、`indexOfElement`、`minElement`、`maxElement`、`isSorted`、`equalArrays`）改为受 `C: Collection<T>` 约束，接受数组、切片与其它集合；`map`/`filter` 等产出型算法至少接受 `Collection<T>` 输入并用 `Array<U>` 构造结果，若跨元素类型空数组构造暂不可表达，先在计划内补构造入口再放开。
- `String.isEmpty` 从标准库删除，由 `Collection` 默认实现供给；`Collection.toArray` 与 `isEmpty` 的成员名不得与既有标准库成员冲突，冲突点先收敛。
- 标准库改动同步宿主 `Sources/PiniSyntax/Resources/stdlib.pini` 副本（`core.pini`、`algorithms.pini`、`error.pini` 三件按序拼接）并重跑两仓注释与格式门禁。

## 落地批次

主题名是本件的唯一称呼；每批按主题词交接，不按序号回指。

| 主题 | 仓与落点 | 内容与验收 |
|---|---|---|
| 契约定稿 | `pini-swift` | `docs/spec/pini-reference.md` 补 `Collection` 特征、遵循表、元素映射、默认方法与 `Slice<T>` 语义；`docs/spec/ir-contract.md` 补 `Slice` 类型与切片节点；`docs/spec/runtime-abi.md` 登记新符号；规范与实现同轮提交，`tools/check-doc-links.sh` 通过 |
| 特征底座 | 两仓 | 宿主去掉占位 `collection`，在 `PiniSemantics` 的 `TypeEnvironment`、`BuiltinRegistry`、`TypeChecker` 落地 `Collection<T>` 遵循表、元素统一与约束检查，`PiniIR` 的 `TraitRegistry` 并进内建遵循；自举 `semantics` 的 `type`/`annotation`/`builtin` 表与 `ir` 泛型实例化同步落地约束求解与错误码；两仓以同一批单测钉住五类遵循、约束成功/失败、默认方法展开 |
| 切片落地 | 两仓 | 宿主 `PiniRuntime`、`PiniIR`、`PiniBackendLLVM`、`PiniHost/Interpreter` 新增 `Slice<T>` 与视图符号；自举 `ir`、`backend-llvm`、`backend-eval` 补 `exprSlice` 降载、`Slice` 类型与视图求值；`runtime-abi-check.py`、`builtin-inventory-check.py`、`gen-ir-contract-table.py --check` 与发射/求值用例通过；宿主先合入推远端，自举升种子后接线运行时段符号 |
| 标准库迁移 | `pini-bootstrap` 与 `pini-swift` | 标准库迁 `toArray`/`Slice` 返回类型/`Collection` 约束方法，删 `String.isEmpty` 与空数组旧构造惯用法，更新复杂度注释；同步宿主标准库副本；两仓格式、注释与语料门禁通过 |
| 双端照对 | 两仓 | 新增 Collection 与 Slice 语料覆盖两仓两通道；`swift test`、`tools/conformance.py`、`tools/test-gate.sh`、`tools/selfhost.sh` 通过；`docs/plans/readings/` 记录切片 O(1) 与复制实现的对比读数 |

## 判据

Collection 面：

- 五类内置集合均能作为 `C: Collection<T>` 实参通过检查，元素类型按遵循表正确统一；`I32`、对象、元组等非集合实参报类型错误；`Array<String>` 传给要求 `Collection<I32>` 的形参报元素不匹配。
- 受约束函数内 `len`、`isEmpty`、`toArray`、`for-in` 在两个通道都按实际类型运行；`String.isEmpty` 只保留一份；用户类型写 `实现: Collection` 时缺失方法给出既有特征诊断，写全后可用默认 `isEmpty`。
- 遍历语义：`Dictionary<K, V>` 的 `toArray()` 与 `for (k, v)` 产出一致的 `(K, V)` 序列；`String` 的 `toArray()` 与 `for` 按字素簇；`Set<T>` 去重后元素一致；`Array`/`Slice` 顺序一致。

Slice 面：

- 类型：`arr.slice(i, j)` 与 `arr[i:j]` 的静态类型是 `Slice<T>`，传给 `Array<T>` 形参编译期报错；`slice.toArray()` 返回 `Array<T>` 且下标从 0 起；`String.slice` 仍返回 `String`。
- 视图与写时分离：切片创建 O(1)，LLVM 输出为单条 `pini_array_slice` 调用且无逐元素复制循环；写切片不改原数组，写原数组不改切片，切片 `append`/`pop`/嵌套写下标写只改自身；切片再切共享同一底层缓冲；空切片不拖住源数组。
- 边界与生命周期：负界、夹紧、空区间、越界断言、切片自身下标与 `len`、`for-in`、`join` 在两通道一致；含析构对象的数组只留切片时区间外对象不析构，最后一个视图释放后全部析构且只析构一次。
- 验收命令：`pini-swift` 的 `swift test`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/conformance.py`；`pini-bootstrap` 的 `tools/test-gate.sh`、`tools/conformance.py`、`tools/selfhost.sh`、`tools/gen-ir-contract-table.py --check`；语料覆盖 Collection 约束与 Slice 双通道。

## 风险与事实

**特征底座不能只换名**：现档占位 `collection` 的签名用通配 `_` 绕开检查，`conformsTo` 与 `inTrait` 没有消费者；直接把名字改成 `Collection` 只会得到一个仍不参与约束的名字。先让类型检查器与降载器各自消费同一张遵循表，再逐个类型接线，否则泛型约束是假绿。

**约束求解两仓各自实现**：宿主 `TypeChecker` 与自举 `semantics` 对泛型实例化、默认方法与类型错误的实现结构不同，两侧必须用同一组判据用例对齐：遵循成功、缺失遵循、元素类型不匹配、默认方法调用、单态化后 `len`/遍历选择。只在一侧实现会在语料对拍暴露为缺口或两通道不同结论。

**`Slice<T>` 是独立类型，迁移面比内部视图大**：所有把 `Array.slice` 结果当 `Array<T>` 消费的代码都要改，先收敛 `arr.slice(0, 0)` 空数组惯用法与 `take`/`drop` 返回类型，再接运行时段与两后端；漏一处会表现成类型错误或降载缺口，不应把它当切片实现 bug 掩盖。

**偏移不变量必须集中维护**：`pini_array_get`/`set`/`len`/`append`、`pini_array_ensure_unique_at`、`cowCopy`、释放与聚合钩子每一处都要把 `Slice` 的 `offset` 算进去；分离只复制 `[offset, offset + count)`，不能按存储容量或整表复制。先让运行时段单测覆盖视图与分离，再接发射与解释。

**求值后端有隐藏整表扫描**：`backend-eval` 的 `evalCollection` 会遍历条目计算 `counted`，切片若复用它仍 O(k)；宿主解释器 `ValueTables.items(of:)` 返回整表且各处按表长取长度；两边都要有继承源信息的视图构造与活跃区间读写，否则一侧是 O(1)、另一侧仍是 O(k)。

**元素生命周期与空切片**：共享视图会延长区间外元素的生命周期，这是共享存储的直接结果；含对象析构的旧用例若按原数组释放即析构来断言，须按新语义改写。空切片若共享源存储，`toArray()` 或标准库空结果会拖住大数组；空区间独立空句柄要在规范与实现注记写明。

**新 ABI 符号与种子顺序**：`pini_array_slice`、`pini_slice_to_array` 落地即改符号清单与族计数，`runtime-abi-check.py` 的等式必须同批绿；自举发射器使用新符号前宿主运行时段须先合入推远端并升种子，否则旧种子运行时段缺符号，自举侧只能本地以 `PINI_SEED_ROOT` 指宿主检出联调。

**标准库副本无同步门禁**：宿主 `Resources/stdlib.pini` 是自举三份标准库的手工拼接，标准库迁移后必须按 `core.pini`、`algorithms.pini`、`error.pini` 顺序重拼并核字节一致；漏同步会让宿主与自举的集合成员和复杂度注释分叉。
