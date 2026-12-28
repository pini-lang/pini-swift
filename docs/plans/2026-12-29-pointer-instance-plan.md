# 指针实例创建与 object 禁令计划（2026-12-29）

判据一句话：`*T` 指针实例只在 unsafe 上下文创建（语言面创建点是 `&` 取址，目标限 §3.2 的指针目标集），`object` 及含 `object` 的复合类型不得作为任何指针标注或创建点的目标；宿主与自举同一判据、同一诊断。

本件是本计划的唯一载体，只写现况与未来；读数与过程记入提交记录与 `docs/plans/readings/`。改动落 `pini-swift`（规范、宿主）与 `pini-bootstrap`（自举编译器语义包）两仓，按「规范先钉判据、实现同轮配对」推进。未钉的待定路线见第四节，裁定前不动规范与实现。

## 一、现况基线

| 面 | 现况 |
|---|---|
| 规范条文 | §3.2 规定 `*T` 的 `T` 须为 Raw 且当前有表示：标量、常量枚举、其他指针；禁止 `object` 或含 `object` 字段的复合类型；与 ARC 完全隔离。§9.3 给允许集与禁止表（`object`、含 `object` 字段的复合类型、`String`、`StringHandle`、`Optional<T>`、`Result<T>`、元组、函数类型）；§9.5 写「编译器确保 `*T` 不能指向 ARC 对象（类型约束）」「不允许将 ARC 对象转换为 `*T`（除非经标准库安全借用函数）」；§9.1 只列 `unsafe 表达式` 与 `unsafe &变量` 的取址示例，未写创建点判据；§3.14 写指针与整数只在 unsafe 上下文互转（两仓实现注释均明示本版未接入）。 |
| 宿主声明级标注 | `TypeChecker.validatePointerAnnotations` 遍历字段、形参、返回、给定字段、枚举载荷与局部变量标注；`pointerTargetFailure` 以白名单判定，直接 `object` 报 `E4-001_r05`，Raw 成立未落地报 `E4-001_r06`，其余按 `CPointerTarget` 拒绝。实测 `var p: *盒` 被拒。 |
| 宿主取址表达式 | `TypeChecker` 的 `.addressOf` 分支只判 unsafe 上下文（并检查外部宏名），不判操作数形态与目标；`TypeInference` 的 `.addressOf` 直接产 `*T`；`IRLowerer` 只接受标识符形式的局部变量或外部数据符号，其余在降载层报错。实测 `unsafe &object`、`unsafe &struct`、`unsafe &string` 通过 check、run 与 run-llvm，`unsafe load(p)` 读出对象（打印 `盒{值: 7}`）；`unsafe &(1 + 2)` 通过 check 后在降载报错；`&x` 不在 unsafe 下由宿主拒绝；`var p: *I32 = nil` 局部初值报 `Optional<Any>` 不匹配而字段默认 `*I32 = nil` 通过。 |
| 自举声明级标注 | `packages/semantics/src/api/pointer_target.pini` 的 `checkPointerTargets` 只遍历顶层声明（结构 / 对象 / 枚举 / 给定 / 特征 / 实现块的字段、形参、返回与枚举载荷），不进函数体。实测 `var p: *盒 = nil` 通过 `check`，`*盒` 作形参被拒；`tools/parity.py` 与断言同源。 |
| 自举取址表达式 | `expr_infer.pini` 的 `inferUnary` 对 `&` 无条件驻留 `*T`；`expr_check.pini` 的单元检查无一元分支，`&` 既无 unsafe 门禁也无目标判据。实测 `&x` 不在 unsafe 下通过 `check`（宿主同源被拒），`unsafe &盒` 同样通过；既有测试 `pointer_test.pini` 的「取址与读回」以无 unsafe 的 `&x` 断言零诊断，`operator_test.pini` 注「任意值取址得到同层指针」。 |
| 其他指针来源 | 外部调用返回 `*T`：宿主与自举都要求 unsafe 上下文，签名由 `FFIType` / `foreign_type.pini` 的 C 兼容白名单校验，对象进不去；`as` 指针转换两仓均未接通；`nil` 作指针初值的接纳口径两仓与宿主的位置不一致（见上一行实测），不进本计划。 |
| 既有语料与测试 | 宿主 `ConstantEnumTests` 覆盖声明级 `*点` 与常量枚举拒绝，`DiagnosticsLanguageTests` 校英文文案；自举 `pointer_target_test.pini` 覆盖九处声明位。两仓源码里 `&` 的用法只有标量与常量枚举：`examples/ffi.pini`、`examples/pointer-address.pini`、`fixtures/const-enum-c/pkg/tests/temp_test.pini`、`backend-eval/tests/eval_test.pini`；`backend-eval/src/_internal/builtin.pini` 的 `unsafe pini_chan_*(..., &token, ...)` 位于 unsafe 调用内。 |
| 诊断资源 | 宿主 `Diagnostics.{zh,en}.toml` 的 `E4-001` 片段组：`E4-001_t15` 期望目标、`E4-001_r05` object 隔离、`E4-001_r06` Raw 未落地、`E4-001_r07` 嵌套目标；自举模板在 `tools/data/diagnostics-messages.tsv`，`messages.pini` 由 `tools/gen-diagnostics-messages.py` 生成，码表由 `tools/gen-diagnostics-table.py` 从宿主资源生成；对照走 `tools/parity.py` 与 `tools/diagnostics-cjk-scan.py`。 |

## 二、已定约束（约束锚）

| 项 | 取值 |
|---|---|
| 方向 | 只收口指针实例的创建门禁与目标判据；不新增语法与关键字，不改 IR 节点与后端，不落聚合值指针的 TODO，不接 `as` 指针转换，不改 `nil` 语义。 |
| 创建点 | `&` 取址是语言面创建 `*T` 实例的入口，必须位于 unsafe 上下文（`\|unsafe` 函数体或 `unsafe` 消耗点，闭包不继承）；操作数只收变量 / 形参标识符或外部数据符号；外部调用返回的 `*T` 继续由既有 unsafe 门禁与 FFI 白名单管。 |
| 禁令 | `object` 与含 `object` 的复合类型（结构字段、数组 / 集合 / 字典、元组、可选、结果、泛型实参）在任何指针标注与创建点都拒，给 ARC 隔离理由；其余不合 §3.2 白名单的目标同样拒。 |
| 单一判据 | 两仓各只有一份指针目标判据，声明级与创建点共用；宿主以 `pointerTargetFailure` 为源，自举在 `pointer_target.pini` 扩池化判据并复用 `containsObjectType` 与 `rawPoolFailure` 的标量口径。 |
| 诊断口径 | 复用 `E4-001` 类型不匹配族；目标原因沿用现有片段，含 `object` 的复合类型补「含 object」理由；中英同码同占位符，自举模板经 tsv 生成，宿主资源与生成物同轮更新。 |
| 双仓同判 | 同一段源码在两编译器给同判（过 / 拒）与同一份诊断文本；规范先行，实现同轮配对；自举缺的 `&` unsafe 门禁与局部变量标注检查一并补齐。 |
| 验收底线 | 标量、合法常量枚举与嵌套指针的 `unsafe (&x)` 行为不变；既有示例与 fixture 语义不变；`&` 不在 unsafe 下、`unsafe &object`、含 `object` 复合取址、局部 `var p: *object` 在宿主与自举都拒；全量门禁与对照通过。 |

## 三、修改预案

本节按「白名单对齐」「同轮拉齐」「复用 E4-001」三个建议取值写详细动作；三者属第四节待定路线，若裁定走其它走向，按裁定替换对应段落。

### 1. 语言面与规范

- **§3.2 增「创建」段**：明确 `*T` 实例只在 unsafe 上下文创建，语言面入口是 `&`（操作数为变量或外部数据符号），目标须满足同节允许集；`object` 与含 `object` 的复合类型在标注与创建点一律拒，unsafe 不豁免禁令；外部调用返回的 `*T` 沿用既有 FFI 白名单与 unsafe 调用门禁。
- **§9.3 与 §9.5 联动**：§9.3 禁止表旁加一句「声明标注与创建点同判」；§9.5 规则首两条改为覆盖创建点的表述（把「编译器确保 `*T` 不能指向 ARC 对象（类型约束）」扩到 `&` 创建点，保留「不允许将 ARC 对象转换为 `*T`（除非经标准库安全借用函数）」）。
- **不动项**：§2.6 关键字表、§2.7 运算符表与 §13 文法不动（无新记号）；`TODO(聚合值指针)` 与指针算术 TODO 原样保留；不新增过渡标识。

### 2. 宿主实现（pini-swift）

| 面 | 改动 |
|---|---|
| 取址检查 | `TypeChecker` 的 `.addressOf` 分支在 unsafe 判定之后，按操作数推断类型调 `pointerTargetFailure`；失败按 `E4-001` 类型不匹配报，expected 取 `E4-001_t15`，got 取 `pointerTargetMessage` 的成句；外部数据符号取外部类型，局部变量 / 形参取类型环境推断结果。 |
| 目标判据扩展 | `pointerTargetFailure` 在 Raw 兜底之前先查 `escapingReferenceType`；命中即按 ARC 隔离拒，新增片段区分「直接 object」与「含 object 的复合类型」（前者沿用 `E4-001_r05`，后者用该组下一个空位键并由 `pointerTargetMessage` 选键）。同一判据同时管声明级，声明级含 object 复合类型的理由从「不在白名单」变为「含 object」，相关测试同步。 |
| 操作数形态 | `.addressOf` 操作数只接受标识符且绑定为变量 / 形参或外部数据符号；`&(1 + 2)` 这类非标识符在语义层拒，不再留到降载层才报错；`IRLowerer` 的现有守卫保留作不变量，不改降载形状。 |
| 推断与降载 | `TypeInference` 的 `.addressOf` 仍产 `*T`（推断只答「是什么」，拒由检查层答）；不改 IR、后端与运行时段。 |
| 诊断资源 | `Sources/PiniSemantics/Resources/Diagnostics.zh.toml` 与 `Sources/PiniSemantics/Resources/Diagnostics.en.toml` 在 `E4-001` 片段组追加「含 object 的复合类型」句（占位符带目标名与命中的 object 类型名）。 |
| 测试 | `Tests/PiniTests` 增创建点放行与拒绝矩阵：放行（标量、合法常量枚举、嵌套指针、`|unsafe` 体内、`unsafe` 消耗点）；拒绝（直接 object、含 object 的 struct / 数组 / 元组 / Optional / Result / 泛型实参、`String`、纯值 struct 未落地、非标识符、unsafe 外取址）。既有 `ConstantEnumTests` 与 `DiagnosticsLanguageTests` 按新理由与新增片段同步。 |

### 3. 自举实现（pini-bootstrap）

| 面 | 改动 |
|---|---|
| 表达式检查 | `expr_check.pini` 的 `checkUnitExprsGated` 增一元分支：`&` 先用 `unsafeRangesOf` / `inUnsafeRange` 判 unsafe 区间，缺上下文报 `E4-001` 且文案与宿主同；再判操作数形态与目标类型。操作数类型从已推断的表达式类型表取，目标判定走新池化入口。 |
| 目标判据 | `pointer_target.pini` 增池化入口（按包内命名习惯定名），允许集与声明级同源（七个 Raw 标量、声明 Raw 且底层标量的常量枚举、指针）；先查 `containsObjectType`，命中即按 ARC 拒（区分直接 object 与复合类型），再按 Raw 未落地、运行时表示、宽度、白名单给理由；`rawPoolFailure` 保持只管 Raw，不改语义。 |
| 声明级漏检 | `checkPointerTargets` 的遍历从顶层声明扩到函数体内的局部变量声明，复用包内既有语句 / 变量遍历工具；方法体与闭包体在同一遍覆盖，不漏嵌套作用域。 |
| 诊断模板 | `tools/data/diagnostics-messages.tsv` 补新句（与宿主 zh / en 对应），跑 `tools/gen-diagnostics-messages.py` 刷 `messages.pini`；宿主资源改码表相关内容时同轮跑 `tools/gen-diagnostics-table.py`；`tools/diagnostics-cjk-scan.py` 过扫。 |
| 测试 | 更新 `pointer_test.pini`「取址与读回」为 `unsafe (&x)`；补创建点放行 / 拒绝矩阵、局部 `var p: *object`、unsafe 外取址；`operator_test.pini` 的 `checkUnary` 仍不判 unsafe（门禁在表达式检查层），按需只改注释与既有断言。 |

### 4. 批次与状态

| 批次 | 内容 | 状态 |
|---|---|---|
| 规范定稿 | 钉三条待定路线；改 `docs/spec/pini-reference.md` §3.2 / §9.3 / §9.5；核对 `docs/spec/pini-glossary.toml` 是否需要新词条；写清创建点、目标集、unsafe 边界与复合类型口径 | 已完成 |
| 宿主补齐 | `.addressOf` 目标与操作数检查、`pointerTargetFailure` 扩含 object 复合类型、诊断资源中英新增句、矩阵测试与既有测试同步 | 已完成 |
| 自举对齐 | `expr_check` 一元分支与 unsafe 门禁、池化目标判据、局部变量标注遍历、模板表与生成物、矩阵测试与既有测试更新 | 已完成 |
| 收口验证 | 双仓同源矩阵（check 与运行路各一组，覆盖放行与五类拒绝）、示例门禁与 parity / conformance、诊断两语一致性与 CJK 扫描、格式保真与全量门禁 | 已完成 |

## 四、已裁路线

三条待定路线均按建议落定并随本批实现：目标判据取白名单对齐，自举拉齐取同轮拉齐，诊断口径取复用 E4-001。对应约束见第二节。
