# IR 级异步状态机改造读数（2026-12-25）

对应计划：`docs/plans/archive/2026-12-25-ir-async-state-machine-plan.md`（原 `docs/plans/` 下同名件，收口后归档）。本件记录六批（形态契约、运行时承载、宿主通道、自举通道、取消离场、门禁收口）落地后的门禁读数、表变化与遗留。

## 一、提交落点

- pini-swift `main`：形态契约 `4cea9090`、运行时承载 `36abf066`、宿主通道 `2ad600f3`（成形道次 `de7d3040` 在前）；运行时错误载荷留份修正 `54adb2bb`；收尾清理（旧三槽任务符号与旧发射期帧合成删除、四通道门禁、规范订正、读数）按收口批合入。
- pini-bootstrap `dev-agent-pini-ir-async-state-machine`：形态契约 `94cf142`、运行时承载 `1b0ace5`、自举成形道次与 eval 通道 `ae602e4`、自举 LLVM 成形发射 `3bc9ef7`、种子钉宿主 `b895b18`；收尾清理与 `tools/async-gate.py` 按收口批合入。

## 二、宿主门禁读数

- `swift test`：281 个测试 / 44 个套件通过。
- `tools/examples-gate.py`：81 个文件 + 7 个包；check 通过 88，run 通过 80 + 已知失败 1（`ffi-varargs-handle.pini`），run-llvm 通过 81，golden 通过 79 + 豁免 2、差异 0。
- `tools/ir-contract-check.py`：88 个节点（表达式 65 + 语句 23），三条锚点覆盖 88/88。
- `tools/runtime-abi-check.py`：30 族 177 个符号（旧三槽任务族 7 个符号删除后 184→177），契约、导出与计数一致。
- `tools/builtin-inventory-check.py`：130 条接线 / 24 族，零调用点登记 47 条。
- `tools/check-doc-links.sh`：73 个引用通过；`tools/check-comment-lint.py`：365 个文件通过；`tools/host-profile-check.py`：通过。

## 三、自举门禁读数

- `bash tools/build.sh`：首代产物 4424328 字节，源码摘要 `fe17d9047f2f5c5e`。
- `bash tools/test.sh .`：19 个测试包 / 1246 个测试通过。
- `python3 tools/conformance.py`：86 例全部通过，基线 0 条（原 `diag-await-position` 非法用例改判为合法用例）。
- `python3 tools/parity.py --check --full`：通过。`tests/parity/channels.tsv` 中自举接通节点数 controlFlow 16→19、concurrency 1→4（块标号 / 跳转 / 条件跳转 / 挂起 / 续跑取回 / 取消查询接通）；`tests/parity/diagnostics.tsv` 131 码（`E6-010` 行消失）；`tests/parity/programs.tsv` 89 行（增 `concurrency-await-nested`）。
- `python3 tools/run-parity.py --check`：89 行与处置表一致（`runtime.tsv` 增 `concurrency-await-nested` 通过行，`runtime-disposition.tsv` 同增）。
- `tools/gen-diagnostics-table.py --check`（131 码）、`tools/gen-ir-contract-table.py --check`（88 条）、`tools/capability-reach.py --check`、`tools/fmt-gate.py`（518 个规范形 + 21 豁免）、`tools/check-comment-lint.py`（924 个文件）、`tools/host-profile-check.py`：均通过。
- 种子：`seed/pin.toml` 钉宿主收口合并提交；`seed/bin.toml` 按 `tools/seed-bin-check.py` 重登首代产物。

## 四、跨四通道异步门禁读数

`tools/async-gate.py`：16 例通过（宿主 examples 中含 `=>` 的并发示例 14 例，`fixtures/async-gate` 夹具 2 例）。

- 示例三腿（宿主 `run`、宿主 `run-llvm`、自举 `run-llvm`）标准输出与退出码逐字节一致；多任务并发打印的 `concurrency.pini` 按行集比较。
- 夹具四腿（另含自举 eval，经临时包测试入口执行）：`nested-await` 标准输出 `clean / 31`、让出计数四腿同为 3；`joinall-await` 标准输出 `[2, 4] / 6`、让出计数四腿同为 1。
- 自举 eval 的让出计数在 `evalDoSuspend` 未决分支累加，与运行时 `bodies-suspended` 同口径；无挂起的通道不打印报告行，按 0 次计。

## 五、遗留与说明

- `await joinAll([...])`：`joinAll` 按规范返回 `Result<[T],>` 而非 `Future`；宿主成形道次把该操作数按 Future 提升，`run-llvm` 触发 `E6-011`（`__h` 槽类型不符），宿主解释器对未经 `wait` 的 `joinAll` 结果直接 `match` 报「标签读：值不是带标签值」。常规写法（同步体 `wait joinAll` 后使用结果、异步体 `await` 单个 Future）四通道一致；`await` 对非 Future 操作数的语义留待语言面单独立项裁定。
- `tests/parity/programs.tsv` 的 `raw-constraint` 行在现种子下 check 腿判 fail（归因「待核 / 无结构化诊断」），与本次改动无关，由种子参考点变化暴露。
- 后端发射期帧合成与旧三槽任务族已删：宿主 `IREmitter` 删 `resumable` 帧模式、`pini_task_slot` / 旧 `await` 让出点 / 旧任务体 wrapper 与单字载荷判定；自举 `backend-llvm` 删 `pinBodySlots` / `pinAwaitChunks` / 旧体包装与旧符号声明；运行时删 7 个旧任务导出符号与槽重放游标，被闭包捕获槽改由自举成形体入口序言首次进入时建堆格，随帧块归还。
- 成形体内无挂起的 `defer` 原样保留时，由后端既有延迟体机制执行；自举 LLVM 的 `emitReturn` 改为保留登记（`runDefersKeeping`），同一函数多个返回出口各自执行延迟体。
