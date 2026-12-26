# await/wait 操作数严格化与 joinAll 归位计划（2026-12-26）

判据一句话：`await` / `wait` 只接受 `Future` 操作数；非 Future（含已结算 `Result`、标量、聚合与类型未定的操作数）在检查期硬拒并沿用 `E4-001`，上下文 `E6-009` 不变；`joinAll` 按规范返回 `Result<[T],>` 并被直接消费，不再作为 `wait` / `await` 的透传对象；四条执行通道与两套校验器同判。

本件是本计划的唯一载体，只写现况与未来；读数与过程记入提交记录与 `docs/plans/readings/`。改动落 `pini-swift`（规范、宿主、运行时）与 `pini-bootstrap`（自举编译器各包）两仓，按「规范先钉判据、实现同轮配对」推进。

## 一、现况基线

| 面 | 现况 |
|---|---|
| 规范 | §8.9 写「`wait` / `await` 不变：只接受 `Future`」；§8.2 `await` / `wait` 定义区只写「挂起等待子任务」「阻塞等待 `Future`」，未明写只收 `Future`；§8.2 `joinAll` 段写「在结果上写 `wait` 是空操作，原样透传」，与 §8.9 互相矛盾 |
| IR 契约 | `join` 节点条款已写「操作数是 `future` 句柄，站点是结算值，两者不可同形」；`joinAll` 条写实参是 `Future` 数组、结果类型为 `Result<[T]>`；§8.3 校验规则表无 `join-shape` 条目 |
| 自举前端 | `semantics/src/api/expr_check.pini` 的 `checkJoinNode`：操作数是 `Future` 放行；是 `Result` 放行（透传）；其余报 `E4-001`（「等待目标不是任务句柄」）；操作数类型未定（`operandType < 0`）跳过 |
| 自举降载 | `ir/src/api/expr.pini` 的 `lowerJoin`：操作数类型不是 `Future` 时不建 `join` 节点，直接把节点换回操作数；`semantics/src/api/expr_infer.pini` 的 `join` 推断对 `Result` 站点按操作数类型落表；`Result` / 标量 / 聚合全走同一条透传 |
| 自举校验 | `ir/src/api/validate.pini` 只查「成形后的可恢复体不得出现 `join`」，不查 `join` 站点的操作数与结果类型 |
| 宿主前端 | `TypeChecker.swift` 的 `.join` 判据只收 `Future`，但 `inference.infer` 为 nil 时跳过；内建 `joinAll` 签名写成 `Future<[T], Error>`（与规范、自举、宿主 LLVM 的 `Result` 形态不符）；`joinWithin` 已是 `Result` |
| 宿主解释器 | `Dispatch.swift` 的 `builtinJoinAll` 返回 `.future(aggregate)`，不是已结算 `Result`；`.join` 指令要求操作数是 `.future`，否则运行期报类型不符 |
| 宿主降载与成形 | `IRLowerer.swift` 的 `.join` 对非 Future 操作数仍建 `join` 节点（站点类型取操作数类型）；`AsyncStateMachine.swift` 的 `formAwait` 无条件按 `Future` 造 `__h` 并建挂起点，于是 `await` 非 Future 在宿主 LLVM 报 `E6-011`（`__h` 初值类型与槽类型不符） |
| 宿主校验 | `IRValidator.swift` 的 `join-shape` 规则：`await` + `Result` 报 `E6-011`；`wait` + `Result` 放行，要求站点 `Result` 与操作数一致，注释写明「发射层原样透传」 |
| 跨端实测 | `await joinAll([...])`：宿主 `run` 输出 `[2, 4]`、让出 1；宿主 `run-llvm` 报 `E6-011`、退出 1；自举 LLVM 输出 `[2, 4]`、让出 0；自举 eval 输出 `[2, 4]`、让出 0。`let r = joinAll([...])` 后直接 `match r`：宿主 `run` 报 `E5-006`（标签读），其余三端输出 `[2, 4]`。`wait` 一个已知 `Result`：宿主 `check` / `run` / `run-llvm` 报 `E4-001`，自举 `check` 通过 |
| 相关语料 | `examples/concurrency-joinall.pini`、`examples/concurrency-joinall-var.pini`、`fixtures/async-gate/joinall-await.pini` 写 `wait all`（`all` 来自 `joinAll`）；宿主 `SyncPrimitiveTests.swift`、`InterpreterRuntimeTests.swift` 写 `wait joinAll(...)` |

## 二、判据依据（Rust 对照）

- Rust 的 `await` 是后缀关键字表达式（`expr.await`），只允许出现在异步上下文（`async fn` / `async` 闭包 / `async` 块），越界由编译器报 `E0728`，是硬错误。
- 操作数必须实现 `std::future::IntoFuture`；标准库只给 `F: Future` 加 blanket impl，`Result` 没有实现，对 `Result` 写 `.await` 是编译错误 `E0277`（`is not a future`）；没有警告档、没有任意值的隐式「已就绪」包装、没有 `Result` 透传。要让已就绪值可等，必须显式写 `std::future::ready(x).await` 或 `async { x }.await`，入口仍是真正的 future。
- `IntoFuture` 是显式 trait：自定义 builder 类型可主动实现让它可被 `.await`，不是对任意值的默认放行。Rust 没有 `wait` 关键字，阻塞等待是库调用（如 `Condvar::wait`），不承担 Result 透传；错误转换由 `?` 另行负责。
- `await` 是 2018 版起的保留字，不能直接作标识符；`.await` 与字段、方法调用同级最高优先级，前缀式 `await x` 直接是语法错。位置、上下文、类型三道门都是硬错。
- 对 Pini 的映射：保留前缀 `await` / `wait` 语法与「`await` 可在异步体任意表达式位置」的现行放开，不引入 IntoFuture 式扩展 trait；把严格度落在三关：关键字形态（保留字、必须有操作数）、上下文（`E6-009`）、操作数类型（必须为顶层 `Future`，否则 `E4-001` 硬拒）。不设警告档，不写透传语义。

## 三、目标约定与不变量

- `await` 的操作数必须是 `Future<T, ErrorValue>`；求值结果仍是其结算的 `Result`；出现在同步体报 `E6-009`；可在异步体内任意表达式位置出现，求值序与既有语义不变。
- `wait` 的操作数必须是 `Future<T, ErrorValue>`；出现在异步体报 `E6-009`；求值结果为 `Result`，阻塞语义不变。
- 非 `Future` 操作数（`Result`、标量、聚合、类型未定或类型形参）在检查期统一报 `E4-001`；不挂起、不阻塞、不产生值变换的「透传」路径全部删除。
- `joinAll([Future<T>,])` 返回已结算 `Result<Array<T>, ErrorValue>`；直接 `match` / 取名 / 传递；对它写 `wait` 或 `await` 按非 Future 操作数报 `E4-001`。规范 §8.2 的「在结果上写 `wait` 是空操作」条款删除。
- IR 不变量：`join` 节点操作数类型必为 `Future`，站点类型必为与其 ok 载荷一致的 `Result`；成形后的异步体内不出现 `join`；`wait` 形态只在同步体；操作数类型不符由两套校验器以 `E6-011` 报出（宿主规则键 `join-shape`，自举同名规则键）。
- 降载与检查同判：两套编译器的检查期都报 `E4-001`；降载期再遇到非 Future 的 `await` / `wait` 也直接拒绝，不再构造 `join` 节点，不靠运行期兜底。

## 四、批次与改动面

### 1. 规范定判

- `docs/spec/pini-reference.md` §8.2：`await` / `wait` 定义区补齐明写「只接受 `Future`，非 `Future` 报 `E4-001`」；`joinAll` 段删掉「在结果上写 `wait` 是空操作，原样透传」，改写为「返回已结算 `Result<[T],>`，直接消费；写 `wait` / `await` 报 `E4-001`」；§8.9「只接受 `Future`」条款保留不动；位置条款保留「异步体任意表达式位置」，不恢复 `E6-010`。依据是 §8.9 与 `docs/spec/ir-contract.md` 的 `join` 节点条款已钉的「操作数是 `future` 句柄、站点是结算值、两者不可同形」，本次对齐 §8.2 定义区并删除相冲的透传句。
- `docs/spec/ir-contract.md`：`join` 节点条款已写操作数必为 `future` 句柄、站点为结算值且两者不可同形，核对后补「两形态同规、站点 `Result` 的 ok 载荷与句柄 ok 载荷一致」；§8.3 校验规则表补 `join-shape` 条目（操作数 `Future`、站点 `Result`、ok 载荷一致），与两套校验器规则键同名；`joinAll` 条不动。
- 全规范检索「结果上写 `wait`」「已结算值」「原样透传」等表述，统一清理；`docs/spec/pini-glossary.toml` 如有条目同批订正。
- 判据：`tools/check-doc-links.sh` 通过；规范中不再出现「Result 可透传给 wait/await」的条款；`tools/ir-contract-check.py` 节点计数不变（88）。

### 2. 前端严判

- 宿主 `TypeChecker.swift` 的 `.join`：操作数推断类型必须是带两个实参的 `Future`；为 `nil`、为 `Result` 或任何其它类型都报 `E4-001`（用现有 `TypeError.mismatch`，expected 写 `Future<T, Error>`），不再跳过。先补齐合法 `Future` 操作数的推断覆盖（调用返回 `Future`、标识符与成员取值、`if` / `match` 表达式、下标、闭包调用等），逐形态配正例，避免误拒合法程序。
- 宿主内建签名：`joinAll` 改为返回 `Result<Array<T>, ErrorValue>`；修正注释；`joinWithin`、`select` 不变。
- 自举 `semantics/src/api/expr_check.pini` 的 `checkJoinNode`：删除 `Result` 放行分支；`operandType < 0` 改为报 `E4-001`（与宿主同判）；文案统一为「等待目标不是 Future 任务句柄」。`semantics/src/api/expr_infer.pini` 的 `join` 推断删除 Result 站点分支，只由 `Future` 载荷落 `Result` 类型；`semantics/src/api/call.pini` 注释与判据对齐。
- 关键字形态：确认 `await` / `wait` 在词法层保持保留字（反引号转义作标识符的现行规则保留）；解析器对裸 `await` / `wait` 或缺少操作数的等待后缀报语法错，补阴性夹具。
- 夹具：阴性覆盖 `await` 作用于 `Result`（`joinAll` 结果与 `Result` 变量两形）、`wait` 作用于 `Result`、`await` / `wait` 作用于标量、聚合、类型未定的操作数或类型形参、`await` 在同步体与 `wait` 在异步体（仍 `E6-009`）；阳性覆盖 `await` 真 `Future` 在语句、初值、循环、`match`、`try`、实参与二元子表达式位置（`diag-await-position` 与 `nested-await` 保持合法）。

### 3. 降载校验

- 宿主 `IRLowerer.swift` 的 `.join`：操作数类型不是 `.future` 时直接 `throw rejected(...)`（带 `E4-001` 同码），删除「回退分支把非句柄操作数原样放过」的兜底与注释；`AsyncStateMachine.swift` 的 `formAwait` 可假定操作数为 `Future`，保留防御性断言，正常路径不改。
- 宿主 `IRValidator.swift` 的 `join-shape` 规则：两形态操作数都必须是 `Future`，站点类型必须是与其 ok 载荷一致的 `Result`；删除 `wait` + `Result` 的放行分支。在 `IRValidatorFormedTests` / 现校验测试里补阴性夹具（`await` + 非 Future、`wait` + 非 Future、载荷不符）。
- 自举 `packages/ir/src/api/expr.pini` 的 `lowerJoin`：非 `Future` 不再 `done.id = one.id` 透传，改为降载错误（`missType` / `missNeed`，码与检查面 `E4-001` 对齐）；`packages/ir/src/api/validate.pini` 新增 `join` 站点规则键（对齐宿主 `join-shape`：操作数 `Future`、站点 `Result`、ok 载荷匹配），补阴性夹具；「成形后的可恢复体不得出现 `join`」保留。
- `tools/gen-ir-contract-table.py --check`、`packages/ir` 相关测试通过；宿主与自举校验规则键、文案对齐。

### 4. 聚合归位

- 宿主 `TypeChecker.swift` 的 `joinAll` 签名改为 `Result`（与前端严判批同项）；`PiniHost/Interpreter/Dispatch.swift` 的 `builtinJoinAll` 改为返回已结算 `Result<Array<T>, ErrorValue>`（不再造 `Future`，不再挂调度器任务）：成员按实参次序收载荷，任一 `err` 立即返回该错误并取消其余未完成成员，空数组返回 `ok([])`，成员份额按既有结果值约定处理，不泄漏、不双释放。宿主 LLVM 的 typed `joinAll` 与自举两端已按 `Result` 输出，保持不变。
- 语料改写：`examples/concurrency-joinall.pini`、`examples/concurrency-joinall-var.pini` 把 `var r = wait all` 改为直接 `match all`（或绑定后匹配），同步示例注释与 `examples/README.md`；自举 `fixtures/async-gate/joinall-await.pini` 同步段改直接 `match all`，异步段保留 `await` 真 `Future` 的验证；宿主 `SyncPrimitiveTests.swift`、`InterpreterRuntimeTests.swift` 的 `wait joinAll` 改为直连并补直连断言；全仓搜索 `wait joinAll` 与 `wait all` 确认清零。这是破坏性语言变更：`wait joinAll` 与 `wait` 作用于 `Result` 的既有写法不再合法，示例注释与 `examples/README.md` 写明直接消费 `joinAll` 结果。
- 测试：宿主解释器与 LLVM、自举 LLVM 与 eval 对直接 `match joinAll` 的成功、失败取首个错误并取消余下、空数组、聚合载荷份额逐项一致。

### 5. 门禁收口

- 四通道异步门禁：更新夹具与预期（`joinall-await` 的口径改为直接消费 `joinAll`，异步段 `await` 真 `Future` 让出仍为 1）；新增负例检查：`await joinAll`、`wait joinAll` 在宿主 `check` / `run` / `run-llvm` 与自举 `check` / `run-llvm`、eval 均失败且首条码为 `E4-001`，退出码一致。
- 一致性语料：`tests/conformance/cases` 新增 `diag-await-result`（`await` 一个 `Result`，期望 `E4-001`）；核对其他既有等待用例仍合法；`tests/parity/{programs,runtime}.tsv` 重取并核对无新增失败行；`diagnostics.tsv` 码集合与总数不变（131，复用 `E4-001`，不新增码）；示例 golden 若标准输出未变只核对差异 0；`examples/README.md` 与示例行集一致。
- 门禁清单：宿主 `swift test`、`tools/examples-gate.py`、`tools/ir-contract-check.py`、`tools/runtime-abi-check.py`（177 不变）、`tools/builtin-inventory-check.py`（130+47 不变）、`tools/check-doc-links.sh`、`tools/check-comment-lint.py`、`tools/host-profile-check.py`；自举 `tools/build.sh`、`tools/test.sh .`、`tools/conformance.py`、`tools/parity.py --check --full`、`tools/run-parity.py --check`、`tools/gen-diagnostics-table.py --check`、`tools/gen-ir-contract-table.py --check`、`tools/fmt-gate.py`、`tools/check-comment-lint.py`、`tools/seed-bin-check.py`、`tools/async-gate.py`。
- 两仓顺序：宿主先合本地 `main` 并升种子（`seed/pin.toml`），自举再改并重登 `seed/bin.toml`；读数写入 `docs/plans/readings/2026-12-26-await-wait-strictness-readings.md`。

## 五、验收判据

- `await` / `wait` 作用于非 `Future`（`Result`、标量、聚合、未定类型、类型形参）在两仓检查期都报 `E4-001`，无警告路径；失败退出码与诊断首条码在四条执行通道一致。
- 上下文约束不变：`await` 在同步体、`wait` 在异步体报 `E6-009`；`await` 在异步体任意表达式位置的合法语料（`diag-await-position`、`concurrency-await-nested` 及新增位置正例）仍通过，`E6-010` 不回归。
- 真 `Future` 的 `await` 行为不变：四通道异步门禁 16 例输出、退出码、让出计数与基线一致（`nested-await` 为 3，`joinall-await` 为 1）。
- `joinAll` 直接消费在四条通道一致：成功得载荷数组、失败取首个错误并取消余下、空数组得 `ok([])`、份额无泄漏；`wait joinAll` 与 `await joinAll` 全通道报 `E4-001`。
- IR 与校验：两套校验器的 `join` 站点阴性夹具都触发 `E6-011`；降载面直接拒非 `Future` 等待；成形体无 `join` 规则保持；`IRValidator` 规则键与自举校验器同判。
- 全部门禁通过，诊断码 131 不变，两仓工作区干净，种子与首代产物清单同步。

## 六、风险与非目标

| 风险 | 处置 |
|---|---|
| 宿主或自举类型推断覆盖不足，合法 `Future` 操作数被误判为 `E4-001` | 前端严判批先补齐合法 `Future` 操作数推断并逐形态配正例，再跑全量示例/测试后收严未知类型；如出现推断缺口按缺陷修推断而非放宽判据 |
| 类型形参 / 泛型函数返回的 `Future` 被一刀切拒绝 | 明确按「静态可证为 `Future`」才放行；类型参数与未定类型按 `E4-001` 拒并给明确文案，单独列合法泛型正例（实参为 `Future` 的实例化调用）验证 |
| 旧语料大批 `wait joinAll` 改写遗漏或示例文档漂移 | 全仓搜索清零，示例与 README 同步；golden、`parity`、`async-gate` 重跑兜底 |
| `wait joinAll` 与 `wait` 作用于 `Result` 是已公开写法，收严即破坏 | 已确认按破坏性语言变更处理：不设兼容期、不设警告档；示例注释、`examples/README.md`、规范 §8.2 同批改写，全仓搜索清零 |
| 宿主解释器 `joinAll` 改同步聚合引入阻塞、取消或份额缺陷 | 对齐 typed `joinAll` 语义：成功按序收集、失败取首个错误并取消其余、空数组、含份额成员四条通道同测，零泄漏断言 |
| 两套校验器规则漂移或漏查 | 宿主 `join-shape` 与自举同名规则键用同一组阴性夹具与同一码 `E6-011` |
| 严格化顺手收紧位置，回到 `E6-010` 旧约束 | 保留 `diag-await-position` 与表达式位置正例，验收单列一条 |
| 关键字严格误伤反引号转义与中文词表 | 只对裸关键字形态报错，反引号转义与词表现行测试保留 |

非目标：不恢复 `E6-010` 的位置限制；不改 `await` / `wait` 的前缀语法为后缀，也不引入 `IntoFuture` 式扩展 trait；不新增警告码或警告档（不启用 E7 新码）；不把 `joinAll` 改成返回 `Future`；不改 `await` 让出、`wait` 阻塞、取消离场、结果份额与调度语义；不开启异步闭包、可让出通道等待等新能力。

## 七、已确认决策

- **操作数严格**：`await` / `wait` 只接受顶层 `Future`；`Result`、标量、聚合、类型未定与类型形参一律 `E4-001` 硬拒；不设警告、不做隐式透传、不引入可扩展可等待 trait。
- **上下文与位置**：`E6-009` 硬约束保留；`await` 在异步体任意表达式位置的放开保留，不恢复位置错误码。
- **关键字形态**：`await` / `wait` 保持保留字与前缀等待表达式；作裸标识符或缺少操作数按语法错拒；反引号转义作标识符的现行规则保留。
- **聚合归位**：`joinAll` 返回 `Result<[T],>` 并被直接消费；删除规范与实现中的 `wait` 对 `Result` 透传条款；宿主内建签名与解释器返回值对齐规范与其余三端。
- **判据依据与破坏性**：严格规则以 `docs/spec/ir-contract.md` 已钉的 `join` 节点条款（操作数是 `future` 句柄、站点是结算值、两者不可同形）与 §8.9「只接受 `Future`」为依据；本轮在 §8.2 定义区补齐明写并删除 `joinAll` 段透传句。`wait joinAll` 与 `wait` 作用于 `Result` 的既有写法按破坏性语言变更处理，不设兼容期、不设警告档。

本计划无待决项，可按批次开工。
