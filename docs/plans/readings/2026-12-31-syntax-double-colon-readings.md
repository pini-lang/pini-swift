# 2026-12-31 双冒号语法计划读数

## 终态

- 声明修饰、类型块/实现块头、导出目标、外部符号标志、枚举用例标记、控制流标签统一写 `::`；按位或 `|`、`|=`、`||` 保持原样。
- 行尾 `:` 规则（带体函数、闭包、控制流块）与括号糖形均未改。
- 清理期后旧 `|` 声明写法按普通解析错误被拒（宿主 `E2-005`，自举 `E2-005`）；临时过渡键、警告通道与迁移文案均已移除。

## 读数

- 宿主 `swift test`：320 tests / 49 suites 全部通过；`tools/fmt-gate.py` 102 个 `.pini` 规范；`diagnostics-cjk-scan.py` 0 残留。
- 自举 `tools/test.sh .`：19 个 target 全过（1271 通过）；`tools/conformance.py`：87 例全过；`tools/cli-parity.py`：38 条对照一致；`tools/run-parity.py --smoke`：10 条通过；`tools/test-gate.sh` 通过。
- 自举 `tools/selfhost.sh`：首代→次代→三代通过；两代门禁与语料报告一致，驱动 35116255 字节 / 语言服务 23524573 字节发射文本一致。
- 编辑器：`tree-sitter-pini` 13 条 corpus 用例通过、合法语料 491 个无 ERROR；`pini.nvim` smoke 与 491 文件语料冒烟通过；`zed-pini` grammar/query 检查通过、LSP 契约用新自举 `pini-lsp` 通过，内置 grammar 与 `pini.wasm` 已重生成。
