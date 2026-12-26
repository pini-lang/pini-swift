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
| 自举对齐 | 进行中（全量同判） | 通路已通：宿主 `main` 推到远端，自举种子钉到 `f55a1c0a`（码表 146 码、对照依据与处置补 15 行、对照夹具宿主期望按英语重取；容器 full 档 478s 全绿、自洽 7m21s 通过）。待办见第四节 |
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

- 自举对齐（全量同判，按「通路 → 文案模型与语言开关 → 按包键化」推进）：
  - 文案模型：自举诊断文案现为各包发码处内联中文整句（非测试中文串 2275 条，semantics 760、driver 388、ir 291、diagnostics 225、syntax 182、backend-eval 144、backend-llvm 125、package 53、module-loader 29、testkit 29、support 24、backend-c 12、unicode 10、backend-dump 2、backend-json 1）。需在 `diagnostics` 包引入键 + 参数的文本类型与双语目录（默认英语、缺条目退回键、不跨语言回退），渲染函数按语言取词。
  - 语言开关：自举 CLI 增 `--lang en|zh`（默认 en），LSP 诊断语言跟随 `_server.locale`（`zh` 前缀走中文）。
  - 按包键化：先 `diagnostics` 渲染词与码表双语生成（生成器改读宿主两表），再 syntax、semantics、ir、driver 发码点；测试与 `fixtures/cli-parity/golden/self`、`tests/parity/cli.tsv` 按语言重取。
- 门禁收口：接入新校验后的两仓对照读数；按语言固定对照口径。
