# 指针实例创建与 object 禁令计划读数

## 终态

- `*T` 实例只在 unsafe 上下文创建，语言面入口是 `&` 取址；操作数只收变量 / 形参标识符或外部数据符号，目标限 §3.2 允许集。
- `object` 与含 `object` 的复合类型（结构字段、数组 / 集合 / 字典、元组、可选、结果、泛型实参）在声明标注与创建点一律按 ARC 隔离拒绝；宿主与自举同判。
- 自举 `objectInPoolType` 补齐泛型实例实参下钻：`格子<盒>` 由「不在白名单」改为「含 object `盒`，受 ARC 隔离」，与宿主同理由。
- 自举 `&` 门禁诊断按宿主同款「期望 {0}，实得 {1}」成句：unsafe 外取址、非标识符操作数、宏常量取址、目标不合四类各用宿主同片段，模板经 `tools/data/diagnostics-messages.tsv` 生成。
- `docs/spec/pini-glossary.toml` 无需新增词条：指针相关概念未入术语表，本次未引入新术语。

## 读数

- 宿主 `swift test -c release -q --disable-sandbox`：3 条 XCTest + 320 条 Swift Testing（49 suites）全部通过；`PointerInstanceTests` 含创建点放行 / 拒绝矩阵与新增的可选、结果、泛型实参用例。
- 宿主静态门禁：`diagnostics-parity-check.py` 857 节差异 0；`diagnostics-cjk-scan.py` 0 处残留、白名单 89 条；`fmt-gate.py` 102 个 `.pini` 规范形、豁免 1；`hooks/comment-lint.sh` 372 个文件通过；`tools/check-doc-links.sh` 通过；`tools/examples-gate.py` 81 个文件 + 7 个包，check 88 通过、run 80 通过 + 已知失败 1、run-llvm 81 通过、golden 79 通过 + 豁免 2、差异 0。
- 双仓同源矩阵（放行 6 组）：标量、常量枚举、嵌套指针、`::unsafe` 体内、`unsafe` 消耗点与形参五组在宿主与自举 check 均通过，宿主 `run` / `run-llvm` 与自举 `compile` / `run-llvm` 输出一致（7 / 红 / 3 / 3 / 5）；外部数据符号取址一组 check 通过。
- 双仓同源矩阵（拒绝 15 组）：直接 object、含 object 的 struct / 数组 / 元组 / Optional / Result / 泛型实参、`String`、Raw 纯值 struct 未落地、非标识符、unsafe 外取址、宏常量、函数 / 方法 / 闭包体内局部 `*盒` 标注，宿主与自举均退出码非零并报 E4-001，理由句同源（渲染外壳与 Optional / Result 糖形拼写、英文 String 与 Raw 既有文案差异不在本次改动面）。
- 自举 `bash tools/build.sh`：2m18s 通过，产物 `.build/release/bin/pini` 4955736 字节、`pini-lsp` 3475944 字节；`seed/bin.toml` 两个三元组行已重登 `sources` / `sha256` / `size`，`tools/seed-bin-check.py` 核对一致，`rev` 未动。
- 自举门禁：`bash tools/test.sh .` 19 个 target、1273 条通过；`tools/conformance.py` 87 例通过；`tools/test-gate.sh` 通过；`tools/gen-diagnostics-messages.py --check` 1182 条一致；`tools/gen-diagnostics-table.py --check` 146 码一致；`tools/parity.py --check` 与 `tools/run-parity.py --check` 通过；`tools/fmt-gate.py` 529 个规范形、豁免 21；`tools/diagnostics-cjk-scan.py` 通过。
