# 诊断语言本地化计划（2026-12-26）

判据一句话：编译器诊断按所选语言整句给出，默认英语；所选语言缺条目不得借用另一语言文案，内层载荷由键化文案承载，宿主与自举同判。

本件是本计划的唯一载体，只写现况与未来；读数与过程记入提交记录与 `docs/plans/readings/`。改动落 `pini-swift`（规范、宿主诊断）与 `pini-bootstrap`（自举诊断）；范围限编译器诊断（错误、警告、建议、运行时诊断、LSP 诊断），不含 CLI 普通输出、补全提示与驱动层文案。

## 一、目标口径

- 默认英语：CLI 无 `--lang` 即 en；LSP 未给 `locale` 即 en；自举同规。
- 选择入口：CLI `--lang en|zh`；LSP `initialize.locale` 的 `zh` 前缀走中文，其余英文。
- 不跨语言回退：所选语言缺条目时退回诊断码，不用另一语言补位；两表同码、同字段、同占位符由门禁守。
- 单源：错误码文案、建议与类型标签只登记在 TOML；代码内不写第二份文案。载荷键化后，`reason` / `detail` 一类内嵌句也进 TOML 按码分组。
- 范围边界：错误值正文（`e.message()`）与断言 / panic 的用户消息属程序值，不随诊断语言切换。

## 二、批次与状态

| 主题词 | 状态 | 判据 |
|---|---|---|
| 切口 | 已收口（宿主） | 默认英语；缺码补齐；建议接表；三处绕行入口并回统一渲染；规范 §11.4 与注释同改口径；码面覆盖门禁上线；宿主 7 条诊断语言测试通过 |
| 载荷键化 | 已收口（宿主） | `DiagnosticText`（键 + 参数 + 嵌套内嵌句 + 原样文本）与 `DiagnosticResources.render` 覆盖全部宿主诊断载荷：解析、语义与外部接口、类型与 FFI、常量枚举与错误码、IR 校验与降载、运行时与字节码缺口、警告；跳过理由经计划可逆存储随语言解析；`expected` / `got` 同类自由文本位已并入 |
| 自举对齐 | 进行中（全量同判） | 已收口：通路、文案模型、消息目录、语法包、LSP 语言接线、清单与装载诊断（消息模板表 955 条；解析器、展开、清单、装载、词法与警告诊断按语言渲染）；语义包全部诊断面已键化：`detail` / `reason` / `expected` / `got` 字段与类别名接入目录，含导出面、常量枚举、符号、类型、外部判型、表达式、边界、生命周期、给定块、形近名、匹配、遵循、指针目标、错误码、接口漂移、跨包与外部解析（含中英断言样例）；`ir` 包全部诊断面已键化：`LowerError.detailText` 加 `owner` 归属函数名（空体对照与缺口汇总按它判，不解析文本），`LowerExpr` / `LowerStmt` / `IrOrder` 的细节改 `Text`，表达式与语句降载未支持项、实参归位、类型映射与结构校验规则改 `textOf` 模板，缺口汇总按所选语言渲染；驱动面已键化：E4-046 跳过理由由宿主计划 `reason_key` 的 `dt1:` 载荷解码为键控文本（`planTextDecode` 还原 base64/JSON 并映射 E4-046 理由码，旧计划裸理由按原样文本收），E3-011 清单错误走 `manifestErrorRichText`，严格缺口读数按语言渲染，`bind` 跳过理由与工具失败细节改 `Text`；其余驱动普通输出与断言消息按口径不入范围。自举全量 1258 测试通过。余下 `backend-*` 等包、`support` / `testkit` / `unicode`、`diagnostics` 模型不变量与门禁收口，见第四节 |
| 门禁收口 | 部分 | `tools/diagnostics-parity-check.py` 守两表一致与码面覆盖；`tools/diagnostics-cjk-scan.py` 守诊断链路无未登记中文文案、键句不被字面量截断、键面已登记；已接预提交与 CI，白名单只收非诊断中文；两仓对照口径与中英断言样例待补 |

## 三、切口批改动面

| 面 | 内容 |
|---|---|
| 资源表 | `Diagnostics.{en,zh}.toml` 增补 E0-001..005（清单 / 加载）、E1-001..003、E2-002、E3-008 / 009、E5-014 / 015 / 018 / 021；修 zh 表 E3-013 建议与 en 表反引号 |
| 资源查找 | `DiagnosticResources` 只查所选语言，删去向 zh 表回退；缺条目返回调用方兜底 |
| 渲染 | `ErrorFormatter` 建议统一从 TOML 取（含拼写纠错占位 `{closest}`）；词法无标签关联值显式映射占位符；删硬编码兜底表；`LoaderError` 走 E0 模板、多解析错误聚合取首条 |
| 绕行入口 | CLI 语义警告改走 `formatDiagnostic`；测试失败正文改走 `message(of:)`；三处硬编码建议（词法错误、语义警告、接口漂移）清空 |
| 门禁 | `tools/diagnostics-parity-check.py` 新增码面覆盖校验：源码发出的码（除休眠的 `PiniError` 包装码）必须同时登记两表 |
| 规范 | §11.4 默认语言改英语，登记规则加「缺条目不得回退另一语言」 |

## 四、待办细节

- 自举对齐（全量同判，按包键化）：
  - 消息目录：`tools/gen-diagnostics-messages.py` 由 `tools/data/diagnostics-messages.tsv`（现 955 条）生成 `packages/diagnostics/src/_internal/messages.pini`，键取中文源模板、`{0}`..`{9}` 为参数位；`catalogTemplate` 先查界面词句再查消息目录；`--check` 已接 CI「诊断消息目录门禁」。
  - 已收口面：语法（解析器 `report` / `reportAt`、展开 `UnrollFault`）；LSP（推送、拉取、工作区与缓存按 `_server.locale` 取语言）；清单与装载（`ManifestError.detailText` 与 `makeManifestErrorText`，构建脚本 / 接口记录 / 产物记录 / 清单 / 计划的混拼细节改模板；驱动 `makeCheckDiagnosticText` / `makeCheckWarningText` 接清单、装载、词法问题与词法警告）；`ir`（`LowerError` 的 `owner` 与 `detailText`、`lowerErrorText` 整句渲染，`gaps` 汇总按语言渲染，`dump` 错误表按默认语言渲染；表达式、语句、类型映射与校验模板全量登记；驱动 `printGapSummary` / `printTypeErrors` / `requireNoLowerGaps` 等补 `language` 参数）；驱动面（`package` 增 `plan_text` 解码宿主 `dt1:` 跳过理由并与 `PlanSkip.reasonText` 接线，`BindSkip.reasonText` / `BindEntry.reasonText` / `BindEnumResult.reasonText` 与 `BindResult.detailText` 等改键控，`check` 的 E4-046 与严格缺口读数、`interfaces` 的 E3-011 改键控；`catalog.pini` 增 `format.lines` 通用换行拼接模板）。
  - 待办：`backend-llvm` / `backend-eval` / `backend-c` / `backend-dump` / `backend-json` 与 `backend-kit` 的发射缺口与失败细节（约 280 条）；`support` / `testkit` / `unicode`（约 60 条）；`diagnostics` 模型不变量文案（约 44）；LSP 剩余非诊断文案（补全提示、性能阶段名）；各包按语言重取测试与对照夹具，并清掉过渡字段。
- 门禁收口：接入新校验后的两仓对照读数；按语言固定对照口径。
