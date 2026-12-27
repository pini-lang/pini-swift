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
- 宿主合并：`dev-agent-pini-diagnostics-payload` 以 `--no-ff` 并入本地 `main`（合并提交 `0083c00b`），提交前门禁全量 CI 通过（full 档 392s，静态门禁 11 项、测试、差分探针、格式门禁均绿）。
- 自举试跑：以本地宿主分支为种子跑 `gen-diagnostics-table.py --check` 报码表与主机诊断表不一致（种子为旧提交 131 码，宿主现 146 码）；`parity.py --check` 报「诊断依据表缺行」（含载荷段 `_r/_d/_t/_s/_g`，脚本把 TOML 全部段当宿主码）。自举非测试中文串字面量 2377 条（semantics 760、driver 388、ir 291、diagnostics 225、syntax 182 等）。
- 自举通路（pini-bootstrap 合并提交 `4784765`）：宿主 `main` 推到 `origin`（`f55a1c0a`），自举种子钉到该提交；`gen-diagnostics-table.py` 与 `parity.py` 只把 `E{域}-{三位}` 段当码，载荷段不再进对照；码表 131→146 码（补 E0 域等 15 码）；`diagnostic-basis.tsv` / `diagnostic-disposition.tsv` 补 15 行；`seed/bin.toml` 重登首代产物；命令行对照夹具 4 份宿主期望按英语输出重取。读数：工作区 1250 条测试通过、语料 87 例通过、自洽 7m21s 通过、容器 full 档 478s 全绿。
- 自举文案模型与语言开关（pini-bootstrap 合并提交 `24a8b40`）：`diagnostics` 包新增 `Language` 与 `Text` 模型及双语目录（`api/text.pini`、`_internal/catalog.pini`），`severityName`、`categoryName`、`labelOf`、`renderDiagnostic`、`renderHeadless`、`renderAll` 按语言取词；码表生成器改读宿主 en / zh 两表输出双语码表（同码集同字段才出表）；CLI 增全局 `--lang en|zh`（亦收 `--lang=zh`，默认英语），check 报告缓存键含语言；自举对照夹具 6 份自举期望按英语词头重取。读数：工作区 1255 条测试通过（新增 5 条语言与文本测试），容器 full 档 6m37s 全绿；消息正文仍为中文，留待按包键化。
- 自举消息目录与语法包键化（pini-bootstrap 合并提交 `d93e573`）：新增 `tools/gen-diagnostics-messages.py` 与 `tools/data/diagnostics-messages.tsv`（108 条模板），生成 `packages/diagnostics/src/_internal/messages.pini`，消息键取中文源模板；`catalogTemplate` 先查界面词句再查消息目录；解析器消息与主标签、展开错误改文本载荷并按语言渲染；LSP 诊断推送 / 拉取 / 工作区 / 缓存统一按 `_server.locale` 取语言（`zh` 前缀中文，其余英文），诊断夹具期望改英语；CI 加分「诊断消息目录门禁」。读数：全量测试 1257 通过（语法 145、诊断 30、LSP 59），格式与注释门禁通过，容器 full 档合并门禁 8m07s 全绿。
- 自举清单与装载诊断键化（pini-bootstrap 合并提交 `6ddbf6e`）：消息表 108→175 条；`ManifestError` 增 `detailText: Text` 与 `makeManifestErrorText`（旧 `detail` 字段仍写中文供既有测试）；构建脚本、接口记录、产物记录、清单、计划的混拼细节改 `textOf` 模板；驱动新增 `makeCheckDiagnosticText` / `makeCheckWarningText`，清单、装载、词法问题与词法警告改键控消息；`package` 增 `diagnostics` 依赖；命令行对照夹具 `check-missing` 按英语重取；`tools/test-gate.sh` 定向诊断自检改认英语默认输出。读数：全量测试 1257 通过（清单 63、诊断 30、驱动 66、LSP 59），容器 full 档门禁 111s 全绿。

- 自举语义包首批键化（合并提交见本仓紧随的计划提交）：`semantics` 导出面（`ExportError`）与常量枚举（`ConstantEnumIssue` / `ConstantEval`）改 `detailText: Text` 载荷；原因函数 `callbackElementRejection` / `exportPointerTargetRejection` / `cExportRejection` 改返 `Text`；导出面与常量枚举诊断按语言渲染；消息表 175→297 条；`export_surface_test` / `constant_enum_test` 增中英双语断言样例。读数：`bash tools/build.sh` 1m42s 通过；`bash tools/test.sh .` 1257 条通过（semantics 505 / driver 66 / syntax 145 / lsp 59）；`tools/conformance.py` 87 例通过；`fmt-gate.py` 525 规范形、`comment-lint.sh` 935 文件通过；`seed/bin.toml` 已重登。

- 自举语义包第二批（驱动侧无载荷族）：边界（`boundaryDiagnostics`）、生命周期（`lifecycleDiagnostics`）、给定块（`givenDiagnostics` / `givenCycleDiagnostics`）与形近标识符（`confusableDiagnostics`）改键控渲染；消息表 297→316 条；`seed/bin.toml` 重登。读数：`bash tools/build.sh` 通过；`bash tools/test.sh .` 1257 条通过；`tools/conformance.py` 87 例通过。

- 自举语义包第三批（符号与类型错误）：`SymbolError` / `TypeError` 的 `detail` 改 `detailText: Text`，`makeForeignError`、`rejectImpl` 等构造点改 `Text` 模板；`segment_store` 缓存按 `replayTextEncode/Decode` 编解码、`shard` 字节估算按渲染后长度；驱动 `symbolDiagnostics` / `typeDiagnostics` 与 LSP `wsSymbolDiagnostics` / `wsTypeDiagnostics` 改 `makeDiagnosticText`；消息表 316→350 条。读数：`bash tools/build.sh` 通过；`bash tools/test.sh .` 1257 条通过；`tools/conformance.py` 87 例通过。

- 自举语义包第四批（外部判型与表达式检查）：`ForeignTypeError` / `ExprError` 改 `detailText: Text`，`foreignClassReason` 改返 `Text`，`makeForeignTypeError` / `appendForeignTypeError` / `makeExprError` / `appendExprError` 改收 `Text`；驱动 `foreignDiagnostics` / `exprDiagnostics` 与 LSP `wsExprDiagnostics` 改键控；消息表 350→437 条；`foreign_type_test` / `expr_check_test` 中英断言。读数：`bash tools/build.sh` 通过；`bash tools/test.sh .` 1257 条通过；`tools/conformance.py` 87 例通过（一次瞬时 86/87，复跑三次 87/87）。

- 自举语义包全量键化：`pattern`、`body`、`store`/`variable`、`operator`、`cast`、`literal`、`container`、`call`、`foreign_call`、`conformance`、`pointer_target`、`raw_type`、`error_codes`、`gap`、`interface`、`foreign_resolve`、`crossref` 的载荷改 `Text` 或 `expected`/`got: Text`，驱动 `bodyDiagnostics` / `storeDiagnostics` / `matchDiagnostics` / `traitConformanceDiagnostics` 与 LSP 同类诊断改键控渲染；语义包类别名全部登表；`macroReasonLine` 改返 `Text`；消息表 437→754 条。读数：`bash tools/build.sh` 通过；`bash tools/test.sh .` 1257 条全过（含修正后的中英断言）；`tools/conformance.py` 87 例通过；`fmt-gate.py` 525 规范形、`comment-lint.sh` 935 文件通过；`seed/bin.toml` 已重登。
