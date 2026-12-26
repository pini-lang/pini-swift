# 诊断语言切口批读数（2026-12-26）

- `swift test -c release -q --disable-sandbox`：XCTest 3 条 + Swift Testing 301 条（含新增 `DiagnosticsLanguageTests` 7 条）全部通过。
- `tools/diagnostics-parity-check.py --self-test`：PASS；zh / en 各 147 节（146 码 + labels），差异 0；源码发码 139 个（除 6 个休眠 `PiniError` 包装码）全部登记。
- `hooks/comment-lint.sh`：368 个文件通过。
- `tools/check-doc-links.sh`：94 个引用通过。
- `tools/host-profile-check.py`：通过。
- `tools/fmt-gate.py`：102 个 `.pini` 已是规范形，豁免 1。
- 载荷键化首批（提交 `9e4e7a0e`）：`swift build -c release` 通过；`swift test -c release -q` 301 条通过；`diagnostics-parity-check.py` 226 节差异 0；已键化解析器 65 条、语义 / 展开 / 清单 / 接口漂移 15 条。
- 载荷键化完成（提交 `8cb2da00` 起至本批）：`swift build -c release` 通过；`swift test -c release --disable-sandbox` 301 条通过；`diagnostics-parity-check.py` 853 节差异 0；已迁类型 / FFI / 语义 / 常量枚举 / 错误码 / IR 校验与降载 / 运行时 / 字节码缺口 / 宏求值 / 跳过理由；`DiagnosticsLanguageTests` 8 条通过。
- 新门禁 `tools/diagnostics-cjk-scan.py --self-test` PASS；诊断链路残留 0，白名单 89 条（均为非诊断中文）；已接 `hooks/pre-commit` 与 `ci/entrypoint.sh` 静态门禁。
- 修复 `DiagnosticText` 字面量构造歧义：无参键句一律用 `DiagnosticText.key(...)`，门禁专门检查裸 `DiagnosticText("键")` 回归。
