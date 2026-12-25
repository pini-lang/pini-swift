# Raw 与常量枚举计划实施读数（2026-12-25）

对应计划：docs/plans/2026-12-23-raw-constant-enum-plan.md。本件记录五批（常量枚举、边界归一、生成翻译、门禁收口、给定迁出）与跨包修复落地后的门禁读数、表变化与遗留。

## 一、提交落点

- pini-swift `main`：`964e1181`（生成翻译合入；含常量枚举、边界归一实现与 `CHeaderTranslationTests` 三条、枚举生成翻译）；`d10a641`（修复传递并入包的别名常量枚举用例解析，`QualifiedReferenceTests` 增三包传递并入用例，容器 full 档 329s 全绿）。
- pini-bootstrap `main`：`2788f07`（生成翻译合入；seed 钉 `964e1181`，重登首代产物，`tests/parity/programs.tsv` 随门禁收口补 `raw-constraint` 行）；`cc13c28`（给定迁出合入；seed 钉 `d10a641`，重登首代产物）。

## 二、宿主门禁读数

- `swift test`：258 个测试 / 40 个套件通过（容器 full 档通过）。
- `tools/examples-gate.py`：80 个顶层示例 + 7 个包；check 87 通过，run 79 通过 + 1 已知失败，run-llvm 80 通过，golden 78 通过 + 2 豁免、差异 0。
- `tools/scalar-set-check.py`：7 个标量、导入面 / 运行时解码 / 编码三面对齐。
- `tools/runtime-abi-check.py`：29 族 178 个符号，契约、导出、计数一致（常量枚举与 Raw 未新增符号）。
- `tools/builtin-inventory-check.py`：130 条接线，零调用点登记 48 条。
- `tools/ir-contract-check.py`：82 个节点，三条锚点覆盖 82/82。
- `tools/diagnostics-parity-check.py`：zh / en 各 132 节，差异 0。
- `tools/check-doc-links.sh`：64 个引用通过；`tools/check-comment-lint.py`：359 个文件通过；`tools/fmt-gate.py`：101 个规范形 + 1 个豁免。

## 三、自举门禁读数

- `bash tools/build.sh`（种子 `964e1181`）：首次代产物 4368824 字节，源码摘要 `4f81def1eb704793`；给定迁出后（种子 `d10a641`）首代产物 4317992 字节，源码摘要 `3cd859b5f52f4e8c`。
- `bash tools/test.sh .`：19 个测试包 / 1242 个测试通过。
- `给定迁出`：自举源码 `|given` 块 18→5，`using` 形参 297→14（余 `UnicodeTables` 9、`EmitLiterals` 2、`ReportFormats` 1、`EvalSharedHolder` 1、`KeyCache` 1）；13 个纯标量块迁成常量枚举，`EvalCodes` 拆 `EvalMasks` 与 `TextSubCodes`，`StopCodes` 拆 `StepCodes`，`DispatchCodes` 拆 `RecordKinds` / `LockGroups` / `ResultTags` / `OptionalTags`，`BuiltinCodes` / `ForeignCodes` 删分界别名并改首用例；与内建或既有声明重名的用例改名（`BuiltinCodes` 12 个、`ForeignCodes` 的 `strlen`/`atoi`/`labs`、`ShapeCodes` 的 `joinAll`/`joinWithin`、`DebugCommands` 的 `unknown`）。
- `python3 tools/conformance.py`：85 例全部通过，基线 0 条。
- `bash tools/selfhost.sh`：两代门禁与语料报告相同、计划文本相同、驱动与语言服务发射文本相同（31955152 / 21193837 字节）。
- `bash tools/test-gate.sh`：全绿（含头翻译逐字节对照、枚举头映射与跳过理由、枚举绑定 C 端到端往返）。
- `python3 tools/parity.py --check --full`：静态表与盘上一致；`tests/parity/programs.tsv` 增 `raw-constraint` 一行（check / lower / emit 均 ok，归因通过），行数 88。
- `python3 tools/seed-bin-check.py`：种子清单与首代产物一致（arm64-apple-macosx）；`tools/gen-diagnostics-table.py --check`（131 码）、`tools/gen-ir-contract-table.py --check`（82 条）、`tools/capability-reach.py --check`、`tools/test-shard-check.py`、`tools/host-profile-check.py` 均通过；`tools/fmt-gate.py` 513 个规范形 + 21 豁免；`tools/check-comment-lint.py` 915 个文件通过。

## 四、遗留与说明

- 生成翻译对不可翻 C 枚举的跳过理由：匿名无 typedef 名、底层宽度不在 IR、常量值超出底层标量可表示范围；常量值超出 Pini 整数常量可写范围的 U64 枚举同样跳过。
- 聚合值指针保持计划内 TODO：纯值 struct、元组、`Optional`、`Result` 满足 `<T: Raw>` 但不作 `*T` 目标与 C 面类型；`examples/raw-constraint.pini` 只演示约束满足。
- `给定迁出` 已落地；常量枚举按值唯一拆分重叠子命名空间与删分界别名，跨包 `别名.用例` 在宿主与自举两编译器均按目标包枚举解析（含传递并入的合并降载），包内枚举用例仍不进公开模块表面。
