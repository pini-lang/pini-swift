# await/wait 操作数严格化与 joinAll 归位读数（2026-12-26）

对应计划：`docs/plans/archive/2026-12-26-await-wait-strictness-plan.md`（原 `docs/plans/` 下同名件，收口后归档）。本件记录五批（规范定判、前端严判、降载校验、聚合归位、门禁收口）落地后的门禁读数、表变化与遗留。

## 一、提交落点

- pini-swift `main`：规范定判 `1f1d0956`；宿主实现 `b10cdf6d`；失败聚合测试补充 `a4a1b4bd`；两次合并 `f54e5c44` 与 `99d5d6a4`。
- pini-bootstrap `main`：自举实现与测试 `21049d5`；种子钉宿主 `e6d0331`（`seed/pin.toml` 与 `seed/bin.toml` rev 同为 `99d5d6a4`）；首代产物重登 `f2a4dda`；合并 `dae8f5c`。
- 两仓工作分支均为 `dev-agent-pini-await-wait-strictness`，合并后本地分支内容已全在 `main`。

## 二、宿主门禁读数

- `swift test`：292 个测试 / 45 个套件全部通过。
- `tools/examples-gate.py`：81 个文件 + 7 个包；check 通过 88，run 通过 80 + 已知失败 1（`ffi-varargs-handle.pini`），run-llvm 通过 81，golden 通过 79 + 豁免 2、差异 0。
- `tools/ir-contract-check.py`：88 个节点、三条锚点覆盖 88/88；`tools/runtime-abi-check.py`：177 个导出符号；`tools/builtin-inventory-check.py`：130 条接线、零调用点 47 条。
- `tools/check-doc-links.sh`：87 个引用通过；`tools/check-comment-lint.py`：366 个文件通过；`tools/host-profile-check.py`：通过。
- 规范：`docs/spec/pini-reference.md` §8.2 补齐 `await`/`wait` 只收 `Future` 与 `E4-001`，删去 `joinAll` 段的透传句；`docs/spec/ir-contract.md` 补 `join-shape` 规则键与两形态同规条款；`docs/spec/pini-glossary.toml` 无相关条目。

## 三、自举门禁读数

- `bash tools/build.sh`：首代产物 4424376 字节，源码摘要 `198a7793`。
- `bash tools/test.sh .`：19 个测试包 / 1250 个测试通过（新增等待操作数严格、等待降载拒绝、等待站点三向违约、聚合空数组等用例）。
- `python3 tools/conformance.py`：87 例全部通过，基线 0 条；新增 `diag-await-result`（`await` 作用于 `joinAll` 结果，两仓均报 `E4-001` @ 7:14）。
- `python3 tools/parity.py --check --full`：4 张静态表与盘上一致，程序表与处置自洽；`python3 tools/run-parity.py --check`：89 行与处置表一致；`diagnostics.tsv` 131 码不变。
- `tools/gen-diagnostics-table.py --check`（131 码）、`tools/gen-ir-contract-table.py --check`（88 条）、`tools/fmt-gate.py`（521 个规范形 + 21 豁免）、`tools/check-comment-lint.py`（930 个文件）、`tools/seed-bin-check.py`（`arm64-apple-macosx` 一致）均通过。

## 四、跨四通道异步门禁读数

`tools/async-gate.py`：16 例正例通过；`nested-await` 四腿让出同为 3，`joinall-await` 同步段改为直接 `match joinAll` 后输出不变、四腿让出同为 1、退出码同为 0。

新增负例 2 例：`fixtures/async-gate-negative/await-joinall.pini` 与 `wait-joinall.pini` 在宿主 `check` / `run` / `run-llvm`、自举 `check` / `run-llvm` 与 eval 测试入口六腿均失败，退出码同为 1，首条诊断码同为 `E4-001`。

## 五、遗留与说明

- 空数组字面量此前无期望类型可推：宿主 `IRLowerer` 对 `joinAll([])` 按 I32 载荷 Future 元素造空数组节点，自举在 `inferCall` 为 `joinAll([])` 补推断；四条通道均得 `ok([])`。
- 既有写法 `wait joinAll(...)`、`wait`/`await` 作用于 `Result` 收严后非法；除示例、测试与夹具外，自举 `lsp/tests/segment_parallel_probe.pini` 三处 `wait joinAll` 已改为直接消费，全仓搜索仅负例夹具有意保留。
- 自举降载面对非 `Future` 等待直接拒绝（`missType` / `missNeed`），不再建 `join` 节点也不透传；用户可见通道均在检查期先报 `E4-001`。宿主 `IRLowerer` 以 `E4-001` 同码拒绝，`IRValidator` 的 `wait` + `Result` 放行分支删除。
