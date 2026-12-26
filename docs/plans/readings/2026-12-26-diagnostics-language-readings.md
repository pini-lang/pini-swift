# 诊断语言切口批读数（2026-12-26）

- `swift test -c release -q --disable-sandbox`：XCTest 3 条 + Swift Testing 301 条（含新增 `DiagnosticsLanguageTests` 7 条）全部通过。
- `tools/diagnostics-parity-check.py --self-test`：PASS；zh / en 各 147 节（146 码 + labels），差异 0；源码发码 139 个（除 6 个休眠 `PiniError` 包装码）全部登记。
- `hooks/comment-lint.sh`：368 个文件通过。
- `tools/check-doc-links.sh`：94 个引用通过。
- `tools/host-profile-check.py`：通过。
- `tools/fmt-gate.py`：102 个 `.pini` 已是规范形，豁免 1。
- 载荷键化首批（提交 `9e4e7a0e`）：`swift build -c release` 通过；`swift test -c release -q` 301 条通过；`diagnostics-parity-check.py` 226 节差异 0；已键化解析器 65 条、语义 / 展开 / 清单 / 接口漂移 15 条。
