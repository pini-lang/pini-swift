# Pini Raw 标记与常量枚举计划（2026-12-23）

判据一句话：让内置特征 `Raw` 成为 C 兼容类型的唯一结构判据并接到泛型约束与 C 边界，让不带载荷的枚举用例可带 Raw 标量常量、以常量值本身表示，使 C 枚举可由 `pini bind` 生成并经 foreign 声明与 `|c` 导出直接跨界；`常量枚举` 落地后把自举源码里只当常量集用的给定块迁成常量枚举。

本件是本次改造的唯一计划载体，只写现况与未来；读数、过程与教训记入提交记录与 `readings/`，本件不预填。

## 一、现况基线

| 面 | 现况 |
|---|---|
| Raw 规范与判定 | `docs/spec/pini-reference.md` §3.13 已写 `<Raw>` 与结构判据；`Raw` 已登记为内置特征，`RawConformance` / `raw_type.pini` 按结构逐字段 / 成员判定，`[[类型|impl Raw]]` 校验与 `<T: Raw>` 约束已落地（E4-055）；C 边界三处白名单尚未改读该判定 |
| 标量判据分布 | `*T` 目标、C 导入面、C 导出面各用一份白名单：`CPointerTarget.scalarWidths` / `scalarNames`、`FFIType.scalar(named:)`、`TypeChecker.cExportRejection` 与回调判据、自举 `foreign_type.pini`；运行时解码与编码宽度另在 `RuntimeOps`，`tools/scalar-set-check.py` 只对其中几处对账 |
| 泛型约束 | `<T: Raw>` 已按结构判定求解；`Collection` 特判与其余特征遵循查询原样 |
| 枚举语法 | 枚举用例只有 `名` 与 `名(类型,)` 两形（`EnumCase` 无值字段；自举 `declVariant` 节点同形），没有用例常量，也没有模块级常量声明可承载 C 的枚举常量 |
| 枚举表示 | 普通枚举（含有载荷与无载荷）都是带四槽箱头的标签聚合：标签 Slot 为 i32、载荷槽按最宽用例占位；宿主 `IREnumDecl` / `IREnumCase` 与 `Value.enumValue`、自举 `IrDecl` 与 `backend-eval` 的 `tagged` 同形；份额类 `.retained(.enumeration)` |
| C 边界 | `FFIType` 闭合集只收标量、指针、`String` 形参、`StringHandle`、回调；导出面 `cExportRejection` 对任何简单名枚举一律答「不是 C 兼容标量」，头文件 `CHeaderBackend` 也认不出枚举；`|c` 条目引用枚举签名即拒 |
| 头文件生成 | 宿主 `CHeaderTranslator` 与自举 `driver/src/api/bind.pini` 都把 `EnumDecl` 记跳过（理由「枚举不生成：常量不是宏，`cc -E` 展不开」），函数签名里出现枚举类型的条目也会因类型映射失败而跳过；`MacroScanner` 同口径 |
| 规范与互操作文档 | `docs/spec/c-interop-design.md` 把「枚举常量」列在生成面「接不住」，尚未定节写明要先有模块级常量；`docs/spec/pini-reference.md` §9.4、§9.7 的类型表都不含枚举 |

注意 `pini-swift` 改动 `Sources/` 后须合回其 `main` 再在 `pini-bootstrap` 升种子；未升种子前两仓的读法不可比。规范判据先定，实现同轮追平；两侧语法、语义、IR 与四条执行通道（宿主解释器、宿主 LLVM、自举 eval、自举 LLVM）同批落地。

## 二、目标架构与约定

### 1. Raw 判定

`Raw` 是编译器内置的标记特征（无成员，行为对齐 Rust `Copy`）。遵循只经通用实现块声明：`[[类型|impl Raw]]`（空实现块）。声明是入口不是通行证：编译器按已解析的类型结构逐字段 / 成员校验，不全 Raw 报错。内建类型（标量、指针、元组、`Optional`、`Result`）由编译器内建遵循，不写实现块；用户名义类型（struct、常量枚举）不写 `[[类型|impl Raw]]` 就不算 Raw。宿主与自举各一份判定实现（宿主 `RawConformance`，自举 `raw_type.pini`），供泛型约束、C 边界与指针目标三处共用。

结构判据：该类型的每个字段 / 成员都是 Raw 类型（struct 看存储字段，枚举看底层标量与各用例载荷，元组看元素，泛型类型看实参）；字段 / 成员里出现 `String`、`Char`、集合、函数值、句柄、`object` 引用、弱 / 懒 / 无主引用即否。判据读检查时刻的类型结构，编译期展开生成的字段 / 成员在展开后的形态上重过同一判定；本计划不实现展开，判据落点不写死类型名单、不缓存结果，留出这条缝。

| 类型 | 判定 | 说明 |
|---|---|---|
| 标量 `I8` `U8` `I32` `I64` `U64` `F64` `Bool` | 是（内建遵循） | 与 `CPointerTarget.scalarWidths` 同集，是唯一标量权威 |
| `*T` | `T` Raw 且可作指针目标时是（内建遵循） | 目标仍为标量、常量枚举或另一层指针 |
| 纯值 struct（非 object、非含 object 字段、全部字段 Raw） | 写了 `[[类型|impl Raw]]` 且字段全 Raw 时是 | 不写实现块不算；仅类型面成立，作 `*T` 目标仍受聚合值指针未落地限制 |
| 元组（全部元素 Raw） | 是（内建遵循，空元组视为是） | 仅类型面成立 |
| `Optional<T>` 与 `Result<T, E>` | 实参均为 Raw 时是（内建遵循） | 仅类型面成立，C 边界按表示闸门另判 |
| 常量枚举（底层标量为 Raw 标量） | 写了 `[[类型|impl Raw]]` 且底层标量为 Raw 标量时是 | 见「常量枚举」 |
| 普通枚举（用例枚举 / 联合枚举体，标签箱） | 否 | 成员非 Raw，声明校验不过；C 面亦拒 |
| `String`、`Char`、集合、函数值、`StringHandle`、`Mutex` / `Atomic*` / `Chan` / `Future` / `Condvar` 句柄、`object`、含 object 字段的 struct、`WeakRef`、`LazyRef`、`UnownedRef` | 否 | `I16` / `U16` / `U32` / `F32` 无 IR 宽度、`CChar` 无独立表示，同样为否 |

- **约束求解**：泛型形参 `<T: Raw>` 的实参按整条类型注解解析类型类别：内建形状（标量 / 指针 / 元组 / `Optional` / `Result`）递归判定，名义类型查其 `[[类型|impl Raw]]` 声明且须已过结构校验。宿主的 `checkGenericFunctionConstraints` 与自举的 `checkGenericConstraints` / `checkGenericConstraintsInterface` 增 `Raw` 分支；不满足按类型不匹配报错。纯值 struct、元组、`Optional`、`Result` 可满足约束并进入单态化；若实例化后的函数体出现 `*聚合` 目标，仍按聚合值指针的现状拒绝，不因 `Raw` 放行。
- **与表示闸门分开**：Raw 回答「是不是 C 兼容类型」，C 边界另问「IR 有没有可表示的形状」；纯值 struct、元组、`Optional`、`Result` 为 Raw 但当前 C 面仍拒（聚合值指针未落地）。两问各出一个理由，禁止用 Raw 单判把不可表示的形状放进来。
- **声明入口 + 结构校验**：`[[类型|impl Raw]]` 只是遵循声明，不替代结构校验；字段 / 成员不全 Raw 报错并指出首个不满足项。判定每次读结构、不缓存结论，编译期展开后按展开形态复验。
- **标量单源**：`CPointerTarget` 的标量宽度表保留为宽度权威；`FFIType`、导出面、自举 `foreign_type.pini` 的「C 兼容标量」判定改为调用本判定，不再各写一张名单；`tools/scalar-set-check.py` 的检查面随单源收口调整。

### 2. 常量枚举

**形态定位**：枚举在 Pini 有三种形态，同一个 `enum` 声明按用例形状区分——无载荷的用例枚举、带载荷的联合枚举体、带 Raw 值的常量枚举。本小节只写第三种，前两种表示与语义一律不变。

**语法**：不做枚举头的底层类型糖形；用例在无载荷形态写 `用例: 类型 = 常量表达式`，类型逐个标在用例上：

```
[颜色]
红: U8 = 1
绿: U8 = 2
蓝: U8 = 4

[[颜色|impl Raw]]
```

（`[[颜色|impl Raw]]` 是空实现的通用实现块，标记特征无方法可写。）`enum-case` 增一支 `name ':' type '=' expression`，与载荷括号互斥（同一用例不能既带载荷又写常量）；枚举头不加东西；常量枚举名可作显式构造 `颜色(整数)`（不校验，见语义）。语法层只收形，常量性、类型与取值由语义层判。

**语义规则**：

- 一个枚举若有任一用例写常量，则**全部**用例都要写常量且都带类型标注（缺一报错）；带载荷的用例与常量不得同枚举；泛型枚举不得写常量。
- 每个用例标注的类型须通过 `Raw 判定` 且为**标量**（即上表七个 Raw 标量之一）；同一枚举内全部用例的标注类型必须相同，该类型即枚举的**底层类型**（也是值类型与表示类型）。常量表达式按标注类型求值：字面量按该类型解释并要求可表示（越界报错），运算结果也须落在该类型；不通过 `as` 指定类型（`as` 只在表达式内做标量间转换，结果仍归到标注类型）。
- 常量须是编译期可求值的标量常量表达式：标量字面量、括号、标量一元 / 二元运算、常量间 `as`；不含变量、调用、其他枚举值或跨枚举用例引用。常量表达式先经 `ConstantFolder` 折叠后求值。
- 常量只写显式值，暂不做隐式递增（C 的隐式续号由 `pini bind` 展开成显式常量）；同一枚举内按值判重，重复报错。
- 枚举仍是名义类型：`颜色.红`、`.红` 与期望类型位置的裸名给出该枚举值。与整数之间不做隐式转换；显式转换按 Rust newtype 实践给两个方向——枚举经 `as 底层类型` 取整数，整数经显式构造 `颜色(整数)` 得枚举值（不校验，任意底层整数值都合法，对齐 Rust `repr(transparent)` newtype 的显式构造）。`match` 臂仍只能用用例名，字面量臂对枚举照旧拒收。
- 模块级可见面：常量枚举的用例名按 §4.10 可见性规则进入模块级表面——名字不以 `_` 开头且所在文件 / 目录不以 `_` 开头时，模块内可直接用该常量名（值为该枚举值），跨模块按 public 门槛；`_` 前缀用例不进模块级表面（只在类型内私有，经 `颜色._红` 引用）。用例名撞既有模块级名或注入名沿用既有重名 / 歧义诊断；不新增独立的模块级常量声明语法。

**表示与执行**：

- 常量枚举的值就是它的常量值，按底层标量表示（等价 Rust `#[repr(transparent)]` newtype）：不再分配箱头、无标签槽、无载荷槽，份额类为 `inert`。既有普通枚举（含有载荷与不写常量的无载荷形态）表示与语义一律不变。
- 判等 `==` / `!=` 比较常量值（值不重复，与按用例比较等价）。`match` 按常量值逐用例比较分派，**按声明用例集强制穷尽**：缺用例报错，不要求写 `case _`；`case _:` 可写，仅作未知值兜底，不参与穷尽性计算。`enumTagGet` / `enumPayloadGet` 这类读标签、读载荷的操作对常量枚举在验证期拒收，不静默给 0。
- 打印按值反查用例名，输出用例名（与既有无载荷枚举同形）。四条执行通道同输出。
- 常量枚举的底层类型全域都是合法值（Rust newtype 语义）：外部经 FFI 传入或经 `颜色(整数)` 构造的任意整数照单接收、边界不校验；进入比较、`match` 或打印时按既有「未知枚举值」兜底路径处理。未知值不改变声明用例集的穷尽性。

**IR 与契约**：

- `IRType` 增常量枚举形态（携带枚举名与底层标量），`IRShare` 归 `inert`；枚举登记表带底层标量与每个用例的常量值。构造降为带类型的常量值，不再走标签箱构造；`match` 降为常量比较链；判等、打印、元素宽度、类型拼写按底层标量走。
- `docs/spec/ir-contract.md` 的类型表、节点计数与生成表同批更新；`tools/ir-contract-check.py`、`tools/capability-census.py` 与其余后端（JSON、embedded、dump 等）按族逐项表态，不得靠兜底静默接受。

### 3. C 面映射

- 常量枚举在 foreign 声明（形参 / 返回 / 数据符号）、`|c` 导出（函数形参 / 返回、给定块字段）、回调签名与 `*T` 目标中按**底层 Raw 标量**跨界：C 面看到的就是该标量（如 `int32_t` / `int32_t*`），不生成 C `enum` 定义，也不改 C 的 `enum` 拼写约定；位置规则沿用标量（回调仍拒底层 `Bool`，`|macro` 仍只收标量名不收枚举）。
- 类型归一须能解析枚举名：宿主 `FFIType.resolve` 增枚举解析入参（枚举名 → 底层标量 `FFIType`），自举 `foreign_type.pini` 读语义类型表；解析不到或不是常量枚举仍按原错误类拒收。IR 侧 foreign 签名只存底层标量 `FFIType`，降载与发射在常量枚举值与底层标量之间显式转换（宿主 LLVM 拼写同形可直接过，解释器与自举 eval 须解包/包装并保持 `Value` 形态正确）。
- `*T` 目标按「Raw 且当前有表示」收：七个标量、常量枚举（底层标量宽度）与嵌套指针；指针的解码/编码宽度、`RawPointerValue.stride` 与自举对应实现都按底层标量取宽度，补各条通道步长用例。纯值 struct、元组、`Optional`、`Result` 仍不作指针目标。
- 导出头文件与 `_Static_assert`：常量枚举字段按底层标量的 C 类型与大小对齐写出（`CHeaderBackend.cType` / `cSizeAndAlign` 查枚举表），布局与 Pini 标量表示一致。

### 4. 生成翻译

- 宿主 `CHeaderTranslator` 与自举 `bind.pini` / `bind_clang.pini` 读取 clang AST 里的具名枚举（含 typedef 命名的匿名枚举）、各常量值与底层类型（C 隐式 int 也由 clang 给出；以本机 clang 输出为准）。
- 只翻满足条件的枚举：拥有名字、底层类型映射到 IR 七个标量之一、每个常量值都能用该类型表示。不区分显式 / 内定底层类型：普通 `enum E { A, B }`（C 隐式 int）同样翻成常量枚举，底层类型取 clang 给出的内定整型；C 的隐式续号展开为显式值。生成 `[名称]` 常量枚举与空实现块 `[[名称|impl Raw]]`（用例写 `常量名: 底层类型 = 显式值`），写在原有 foreign 块之前；用例名按可见面进模块级表面，C 常量名可直接引用（`X.常量` 也可用）；签名类型映射表增「枚举拼写 → 生成的常量枚举名」（`enum X`、typedef 的 `X` 都认）。不满足条件的枚举与受牵连符号进跳过报告并写理由（如「底层宽度不在 IR」「匿名且无 typedef 名」）。
- 跳过报告与文档里「枚举常量一律跳过」的说法随之改：只有不可翻项逐条出报告；`docs/spec/pini-reference.md` §9.4 生成来源表与 `docs/spec/c-interop-design.md` 导入面「接得住 / 接不住」表同步。

### 5. 分层落位与改动面

| 层 | 宿主 | 自举 |
|---|---|---|
| 语法 | `PiniSyntax` 的 `AST/Declarations/EnumDecl.swift`、`Parser/Parser.swift`、`Printer.swift`、`Desugar.swift`、`AST/ConstantFolder.swift` | `packages/syntax/src/api/{parser,ast,printer,unit_cache}.pini` |
| 语义 | `PiniSemantics` 的 `Semantic/SemanticAnalyzer.swift`、`Type/{TypeChecker,TypeInference,TypeEnvironment}.swift`、`Common/{BuiltinRegistry,CPointerTarget,FFIType}.swift`，新建 `Common/RawConformance.swift` | `packages/semantics/src/api/{register,resolve,annotation,member,pattern,body,expr_check,expr_infer,type,builtins,traits,conformance,foreign_type}.pini`，新建 `raw_type.pini` |
| IR | `PiniIR/IR/{IRNode,IRModule,IRLowerer,IRValidator,IRShare,IRLayout,IRPrinter}.swift` | `packages/ir/src/api/{node,type_map,decl,expr,stmt,lower,validate,share,snapshot,cface}.pini` |
| 执行与发射 | `PiniHost/Interpreter/{Value,ValueTables,Code,Dispatch,IRExecutor}.swift`、`PiniHost/Runtime/RuntimeOps.swift`、`PiniBackendLLVM/CodeGen/IREmitter.swift`；`PiniBackends/{CHeaderBackend,JSONBackend}.swift`、`PiniBackendEmbedded/EmbeddedMinBackend.swift` | `packages/backend-eval/src/_internal/{value,dispatch,code,builtin,tables}.pini`、`packages/backend-llvm/src/_internal/{types,bodies,glue,decls,externs,cface,builtins}.pini` 及其余后端 |
| 生成 | `PiniHost/FFI/CHeaderTranslator.swift` | `packages/driver/src/api/{bind,bind_clang}.pini` |
| 诊断 | `Resources/Diagnostics.{zh,en}.toml` | `packages/diagnostics` 与发码表、`tests/parity/diagnostics.tsv` |
| 规范 | `docs/spec/pini-reference.md`（§1.3、§3.2、§3.5、§3.13、§4.5、§9.3、§9.4、§9.7、§13.2）、`docs/spec/c-interop-design.md`、`docs/spec/ir-contract.md`、`docs/spec/pini-glossary.toml` | 一致性语料与 `tests/parity/` 表 |

## 三、批次与改动面

### 1. 常量枚举

把带常量值的无载荷枚举从语法做到四条执行通道，连同普通枚举的既有行为保持不变。

- 规范：§3.5 补常量枚举的值语义、表示与判等 / 匹配 / 打印口径（含强制穷尽与未知值兜底）；§4.5 补声明规则（用例逐个标类型与常量）；§13.2 的 `enum-case` 增 `name ':' type '=' expression` 支、枚举头不变；§1.3 术语表补「常量枚举」。
- 语法两侧：`EnumCase` 增标注类型与常量表达式字段（`EnumDecl` 不增底层类型字段）；用例解析 `名: 类型 = 表达式`；打印保真、`Desugar` / `UnrollExpander`、自举 `astshape` 与快照同步。
- 语义两侧：校验全部规则（用例标注类型须为七个 Raw 标量且全枚举一致、常量全写、禁载荷、禁泛型、常量表达式按标注类型求值且不越界、不做逐常量 `as` 定类型、值唯一）；用例名按 §4.10 可见面进模块级表面（`_` 前缀不进）并经既有解析 / 重名诊断处理；构造与匹配沿用枚举名解析，字面量臂照旧拒；`match` 按声明用例集强制穷尽，`case _` 仅作未知值兜底；诊断按所属段取空位（语法归 E2、语义与类型归 E4），两侧同批。
- IR 两侧：新增常量枚举类型形态与枚举用例常量表；降载构造、判等、`match`、打印、元素宽度；`IRShare` 归 `inert`；`IRValidator` 拒收常量枚举上的标签/载荷操作；`docs/spec/ir-contract.md` 与生成表同批更新，其余后端逐项表态。
- 执行两侧：宿主解释器值面增常量枚举形态（用例名 + 标量值）并覆盖判等、匹配、打印与释放分派；宿主 LLVM 覆盖类型体、构造、判等、`match`、打印与装箱宽度；自举 eval 与自举 LLVM 同形。
- 测试与示例：`ConstantEnumTests.swift`、自举 semantics / eval / LLVM 测试与一致性语料；`examples/enum-constants.pini`（构造、`as` 取值、`颜色(整数)` 显式构造与未知值兜底、判等、`match` 含穷尽与兜底、打印，输出确定）登记 `examples/README.md` 并配 golden；负例覆盖重复值、缺用例、越界常量、底层类型非 Raw 标量、未写底层类型却写常量、混合写法（载荷与常量同用例、半写）、泛型枚举写底层类型或常量、`match` 漏用例、枚举隐式互转。

完成判据：常量枚举示例在宿主 `run`、`run-llvm` 与自举 eval、LLVM 输出逐字节一致；非法写法在两编译器同码拒收；普通枚举的示例与 golden 逐字节不变；IR 契约表、能力普查与全量测试通过。

### 2. 边界归一

让 C 面三处白名单读同一份 `Raw 判定`，并把常量枚举接到 foreign 声明、`|c` 导出与 `*T` 目标。

- 规范：§3.2 / §9.3 指针目标改为「Raw 且当前有表示」，补常量枚举目标与聚合值指针未落地的边界；§9.4 外部声明类型面；§9.7 可导出类型表补常量枚举；`docs/spec/c-interop-design.md` 的导入类型表、导出类型映射与风险表同步，说明 Raw 成立但表示未落地的形状仍拒。
- 宿主：`CPointerTarget`、`FFIType.resolve`（增枚举解析入参）、`TypeChecker` 的 `cExportRejection` / 回调判据 / 声明级指针校验 / foreign 签名检查改读 `RawConformance`；`CHeaderBackend` 的 `cType` / `cSizeAndAlign` 与 `IRLayout` 认常量枚举；`IRLowerer` 与 `IREmitter` 在 foreign 调用、回调、`|c` 转发与给定块字段处做枚举值与底层标量转换；解释器 thunk 与 `RuntimeOps` 指针解码/写入宽度按底层标量。
- 自举：`foreign_type.pini`、`annotation.pini` 的指针/标注校验、`cface.pini` 与 `backend-llvm` 的 `cface` / `externs` 改读 `raw_type.pini`；`backend-eval` 的 foreign 调用与指针操作同形。
- 测试：C 夹具覆盖常量枚举作外来函数形参、返回与导出原型/给定块字段（C 调用方读写一致）；`*常量枚举` 的 `unsafe load` / `store` 与指针步长各条通道对照；负例覆盖普通枚举、带载荷枚举、纯值 struct、元组、`Optional`、`Result` 在 C 面仍拒，且给「Raw 成立但表示未落地」的明确理由；回调正负例（底层 Bool 仍拒）。
- 诊断：边界拒绝复用既有外部类型错误码，新增仅限确实无码可归的情形；两侧同批。

完成判据：常量枚举在两条宿主通道与自举两条通道可作 foreign 声明形参/返回与 `|c` 导出形参/返回/给定块字段，值往返一致、头文件写出的 C 类型为其底层标量；`*常量枚举` 步长与读写正确；`*纯值struct` 等仍拒；三处白名单不再各写标量名；`tools/scalar-set-check.py`、`tools/builtin-inventory-check.py`、`tools/ir-contract-check.py` 通过。

### 3. 生成翻译

- 生成器两侧：宿主 `CHeaderTranslator` 与自举 `bind.pini` / `bind_clang.pini` 读出枚举声明、常量值、底层类型；可翻的生成 `[名称]` 常量枚举与空实现块 `[[名称|impl Raw]]`（用例逐个标底层类型与显式值，隐式续号展开）并映射签名类型；不可翻项与受牵连符号进跳过报告并写理由。
- 规范与文档：§9.4 生成来源表与跳过清单去掉「枚举常量一律跳过」；`docs/spec/c-interop-design.md` 的导入面与分片表加「常量枚举」行并写清生成物形态（枚举声明在 foreign 块之前、用例名进模块级表面、`X.常量` 与裸常量名均可用）。
- 测试：宿主 `CHeaderTranslationTests` 增指向枚举头文件的逐字节 golden；夹具覆盖具名枚举、typedef 匿名枚举、无显式底层类型的普通枚举（同样翻常量枚举，底层取内定整型）、负值常量、隐式续号、被跳过的宽底层枚举与匿名无 typedef 名的枚举；`pini bind` 产物可被 `check` 收下且与 C 夹具端到端往返（C 常量名在 Pini 侧直接可用）；自举 bind 测试与一致性语料同形。

完成判据：带枚举的头文件经 `pini bind` 生成的 Pini 文件通过 `check`，函数签名里的枚举类型映射正确，常量值往返与 C 取值一致，C 常量名在 Pini 侧可直接引用；不可翻项逐条进跳过报告并有理由；普通头文件生成物逐字节不变。

### 4. 门禁收口

- 示例与文档：`examples/raw-constraint.pini`（标量与纯值 struct / 元组 / `Optional` 满足 `<T: Raw>`）、`examples/enum-constants.pini` 与 C 互操作示例登记 `examples/README.md` 并配 golden；`docs/spec/pini-reference.md`、`docs/spec/c-interop-design.md`、`docs/spec/ir-contract.md`、`docs/spec/runtime-abi.md`（按实现核对，无新增符号则明示不改台账）、`docs/spec/pini-glossary.toml` 与实现对齐。
- 两仓顺序：`常量枚举`、`边界归一`、`生成翻译` 先在 `pini-swift` 按主题合入 `main`，每批改 `Sources/` 后升 `pini-bootstrap` 种子再跑自举对应测试；`给定迁出` 在 `常量枚举` 合入并升种子后在自举仓单独提交；每批两仓各一笔主题互指对方仓名与主题。
- 门禁：先跑廉价前提（`seed-bin-check`、清夹具 `.build` 与锁目录、产物不旧于源码）；再跑 `swift test`、`tools/examples-gate.py`、`tools/scalar-set-check.py`、`tools/runtime-abi-check.py`、`tools/builtin-inventory-check.py`、`tools/ir-contract-check.py`、`tools/diagnostics-parity-check.py`、`tools/check-doc-links.sh`、`tools/check-comment-lint.py`；自举侧 `bash tools/build.sh`、`bash tools/test.sh .`、`python3 tools/conformance.py`、`bash tools/selfhost.sh`、`python3 tools/parity.py --check --full` 及生成器与种子清单核对。读数与新表差异记入 `readings/`。

### 5. 给定迁出

依赖 `常量枚举` 批落地并升种子：把自举仓源码里只当常量集用的 `|given` 块迁成常量枚举，`given` 特性本身保留给状态、大表与字符串。自举源码 18 块里 13 块是纯标量常量（201 用例；`backend-eval` 7 块、`semantics` 3 块、`backend-kit` 1 块、`driver` 1 块、`backend-llvm` 1 块），占 297 个 `using` 形参中的 283 个；`EvalSharedHolder`、`KeyCache`、`UnicodeTables`、`ReportFormats`、`EmitLiterals` 不迁。宿主仓 `examples/` 的 4 块均非常量集，不动。

- 形态：块内字段搬成 `[名称]` 的常量用例（`字段: 类型 = 值`，值全是字面量，直接搬）；只在要过 C 边界或作 `<T: Raw>` 实参时补空实现块 `[[名称|impl Raw]]`。
- 少写 `as`：热点流上的变量与形参（如反汇编的 `op`、索引类 `code` / `kind`）优先改常量枚举类型，比较与函数签名随之改枚举，直接比枚举值；仅在跨标量边界处写 `枚举.用例 as 底层标量`。按块选定「改流型」还是「就地 `as`」，不统一铺 `as`。
- `EvalCodes` 拆两型：`fieldMask`、`opMask` 两个 I64 掩码另立 `[EvalMasks]`（2 用例，I64）；其余 69 个 I32 常量留在 `[EvalCodes]`。
- `ShapeCodes` 是按值传 `ShapeCodes()`（2 处构造、2 个形参），迁移为删形参并改读 `ShapeCodes.用例`。
- 用例名可见面：优先收进包内——只本包用的块把声明放 `_internal` 或 `_` 前缀文件（包可见），跨包块（`BackendCodes`、`LayoutSlots`）保持公开；公开面先改，遇到重名按诊断改名。仅本包用的 `TypeIds`、`ErrorCodeBounds`、`DebugCommands` 随迁入包内，不把泛名（`list`、`clear`、`unknown` 等）留在公开模块表面。
- 读点：先改声明并删 `using` 形参，再改字段读取（`变量.字段` 改 `枚举.用例` 或枚举值，需标量处加 `as`）；测试里 35 处 `类型().用例` 改 `类型.用例`（按流型决定是否 `as`）。
- 分块顺序（按包小批，每批自举构建、测试与宿主种子对照绿）：`BackendCodes`（跨 6 包，试点验证公开面）→ `semantics` 的 `TypeIds` / `ErrorCodeBounds` / `LayoutSlots` → `backend-eval` 七块（含 `EvalCodes` 拆 `EvalMasks`）→ `driver` 的 `DebugCommands` 与 `backend-llvm` 的 `ShapeCodes`。

完成判据：自举源码 `|given` 块 18→5、`using` 形参 297→14（只剩 `UnicodeTables` 9、`EmitLiterals` 2、`ReportFormats` 1、`EvalSharedHolder` 1、`KeyCache` 1）；两仓构建与测试通过、示例与 golden 逐字节不变、无新增重名诊断；`backend-kit` 公开枚举用例与跨包引用可用。

## 四、验收判据

- `<T: Raw>` 接受七个 IR 标量、指针、元组、`Optional`、`Result` 内建，以及写了 `[[类型|impl Raw]]` 且字段 / 成员全 Raw 的纯值 struct 与常量枚举；拒绝 `String`、`Char`、集合、函数值、句柄族、object、含 object 字段的 struct、弱/懒/无主引用与普通枚举。没写 `[[类型|impl Raw]]` 的用户名义类型不算 Raw（两侧同结论）；写了但成员不全 Raw 的报错并指首个不满足项（两侧同码）；`Raw` 不绕过表示闸门。
- 纯值 struct / 元组 / `Optional` / `Result` 满足 `<T: Raw>` 后，涉及 `*聚合` 的实例化仍按聚合值指针现状拒；C 边界仍拒这些形状并以「Raw 成立、表示未落地」给理由。
- 常量枚举：每个用例标类型与显式常量（`名: 类型 = 表达式`）、类型为七个 Raw 标量之一且全枚举一致、按标注类型求值不越界、不做逐常量 `as`、值唯一、枚举带 `[[名称|impl Raw]]`；`= 常量` 仅限无载荷用例、泛型枚举不写；`match` 按声明用例集强制穷尽、`case _` 可作未知值兜底；非法写法两侧同码拒收。
- 常量枚举与整数：无隐式转换；`颜色.红 as U8` 取值成立、`颜色(整数)` 显式构造成立（不校验）；构造出的未知值经判等、`match`、打印走未知值兜底，且不改变穷尽性。
- 常量枚举示例在宿主 `run` / `run-llvm` 与自举 eval / LLVM 上构造、判等、`match`（含漏用例负例与兜底）、打印输出逐字节一致；普通枚举的示例与 golden 逐字节不变。
- 常量枚举可作 foreign 声明的形参 / 返回 / 数据符号、`|c` 导出形参 / 返回 / 给定块字段与回调签名；头文件写底层 C 标量；C 调用方往返一致；`*常量枚举` 的步长与 `unsafe load` / `store` 正确。
- `pini bind` 把枚举头文件翻成可 `check` 的 Pini 文件（`[名称]` 常量枚举与空实现块 `[[名称|impl Raw]]`，用例逐个标注底层类型与显式值），常量值、类型名、函数签名与模块级常量名（C 常量名直接可用）均正确；不可翻项进跳过报告且逐条有理由；普通头文件产物逐字节不变。
- 全部示例与 golden 在四条通道一致；`docs/spec` 与实现一致；上述门禁全绿；不涉及本特性的程序 IR 与发射不变。
- 给定迁出后：自举源码 `|given` 块 18→5、`using` 形参 297→14；示例与既有测试输出不变；公开包只保留跨包所需的枚举用例名，包内块不进公开模块表面。

## 五、风险与非目标

| 风险 | 处置 |
|---|---|
| 常量枚举换了表示，四条执行通道与 IR 契约任何一处漏改即出现箱头/标量混读 | 新增 IR 类型形态并让「共享/布局/校验/发射/解释」每处逐 case 表态；`capability-census` 与 `ir-contract-check` 兜底；四通道 golden 对照 |
| Raw 与「表示闸门」被写成一条判据，导致 struct / 元组 / Optional / Result 被放进 C 面 | 两条判据各自落点并写进规范与诊断文案；负例逐形状各一条 |
| `[[类型|impl Raw]]` 声明通过但成员不全 Raw，或凭空声明绕过结构校验 | 声明只触发 `RawConformance` 结构校验；两侧同判据同码；正负例（全 Raw struct 通过、含 String 字段 struct 报错并指首个字段、不写实现块不算）进一致性语料 |
| 编译期展开后字段 / 成员变化，早判或缓存的 Raw 结论失准 | 判据在检查时刻读结构、不缓存结果；规范写「展开后按展开形态复验」；本计划不实现展开，只在落点留缝 |
| C 枚举的底层类型依实现而定，按错误宽度跨边界会静默截断 | `bind` 读本机 clang 的底层类型，不在 IR 七个标量内即跳过；导出头文件按底层标量写 `_Static_assert`；换平台重跑 C 夹具 |
| `FFIType.resolve` 原是无上下文闭表，改带枚举解析后漏掉某个调用点就出现「声明通过、降载不认」 | 解析入参一处构造、三处（声明校验、降载、解释器）同源读取；两侧同批补「枚举在外部符号各位置」的负例与一致性语料 |
| 泛型约束的结构判定在宿主与自举各写一份，递归规则漂移 | 判定表写成两侧同形测试矩阵；一致性语料放同一组正负例 |
| 常量表达式按底层类型求值的边界值（越界、负数、溢出）两侧结果不一 | 表达式限定在字面量与可折叠标量运算；两侧同一组边界值用例，越界一律编译期报错 |
| 外部传入的非法常量枚举值没有对应项 | 边界不校验的约定写进规范；比较、`match`、打印按既有未知枚举值兜底路径统一处理并四通道对照 |
| `bind` 生成的名字撞关键字或与既有声明重名 | 生成名按关键字规则加反引号；与现有符号冲突由 `check` 的既有重名判据拒收，生成报告注明 |
| 两仓与种子顺序颠倒导致自举读不到新契约 | 每批先合宿主 `main` 并升种子，再在自举同主题提交里跑全量 |

非目标：聚合值指针（纯值 struct / 元组 / `Optional` / `Result` 作 `*T` 目标与指针算术）仍不做，相关 TODO 保留；不新增独立的模块级常量声明语法（模块级常量名只来自常量枚举用例的可见面）；不翻译 C 函数式宏、按值结构体与联合、位域；不给带载荷枚举或普通无载荷枚举加 C 互操作；不提供枚举与整数之间的隐式转换；不做隐式递增常量。

## 六、决策

已确认：

- 「常量枚举」形态：不带载荷的用例带常量值，类型逐个标在用例上（`红: U8 = 1`），不做枚举头底层类型糖形；用例标注类型为七个 Raw 标量之一且全枚举一致；常量按标注类型求值、不逐个 `as`；只写显式常量，暂不做隐式递增；名义类型、`match` 按声明用例集强制穷尽。
- 「Raw 判定」：按 Rust `Copy` 的实践——普通标记特征，遵循只写通用实现块 `[[类型|impl Raw]]`（空实现块），编译器按结构逐字段 / 成员校验，不全 Raw 报错；内建类型（标量、指针、元组、`Optional`、`Result`）内建遵循，用户名义类型不写不算；普通枚举判否；判据读检查时刻结构、不写死名单不缓存，为编译期展开留复验余量。
- 「Raw 范围」：语言面（登记、结构判定、泛型约束）加 C 边界归一，含 `foreign` 声明、`|c` 导出与 `*T` 目标白名单改读 `Raw`；不碰聚合值指针。
- 「生成翻译」：保留 `pini bind` 这一批；`pini bind` 把可翻的 C 枚举（含 typedef 命名的匿名枚举与不带显式底层类型的普通 C 枚举，底层类型取 clang 给出的值）一律翻成 Pini 常量枚举：生成物含 `[名称]`、`[[名称|impl Raw]]` 空实现块、用例逐个标底层类型与显式值（隐式续号展开），用例名按可见面进模块级表面，C 常量名可直接引用；不可翻项进跳过报告写理由。
- 「常量表示」：按 Rust newtype 实践，常量枚举以底层标量值表示（等价 `#[repr(transparent)]` newtype），不保留标签箱；`*T` 步长与给定块字段按底层标量。
- 「未知值与转换」：底层类型全域都是合法值，未知常量值不校验、按既有未知枚举值兜底，不参与穷尽性；不做隐式转换，显式转换双向可用——枚举 `as 底层类型` 取整数、`颜色(整数)` 构造（不校验）。
- 「给定迁出」：在 `常量枚举` 落地后作为最后一批执行；自举源码纯标量常量块迁成常量枚举（`EvalCodes` 的两个 I64 掩码拆为 `EvalMasks`），非常量 5 块留给定。迁移尽量少写 `as`：热点流上的变量与形参改枚举类型，只在标量边界写 `as`。用例名优先收进包内（`_internal` / `_` 前缀文件），跨包块保持公开；公开面先改，遇重名按诊断改名。
- 计划落点：本件为唯一计划载体，写 `pini-swift/docs/plans/`。
