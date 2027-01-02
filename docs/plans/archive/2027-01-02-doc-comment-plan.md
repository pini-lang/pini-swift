# 文档注释迁移计划（2027-01-02）

判据一句话：自举源码与测试源码中，紧邻声明上方的独占 `;` 注释块原样转为 `#` 文档注释（只换首字符，
不重写正文），代码内部注释保持 `;`；验收 = 逐行差异仅首字符、非注释行改动为 0、行数不变，且注释门禁、
格式门禁与用例全绿。本轮不新增门禁。

本件是本计划的唯一载体，只写现况与未来；过程读数记入
`docs/plans/readings/2027-01-02-doc-comment-readings.md`。实现落在 `pini-bootstrap` 仓，本仓只载计划与读数。
状态：九批全部完成，本件归档。

## 一、现况基线

开工前一次扫描，扫描根为 `pini-bootstrap` 的 `packages`、`stdlib`、`lsp`、`tests/collection-trait`。

| 面 | 基线读数 | 说明 |
|---|---|---|
| 转换对象 | 7,140 块、8,361 行 | 含各包 `tests` 与 `tests/collection-trait`；声明行全顶格，无缩进声明前注释 |
| 现状文档注释 | 自举源码与测试源码 0 块 `#` | 唯一含 `#` 的是未转换的生成物表 |
| 注释形态 | 函数与方法约 4,350 块，类型块（结构、对象、枚举、外部、给定）约 710 块，字段 200 余块，导入块头 130 余处，实现块头 3 处，枚举变体成员十余块 | 函数体内缩进注释约 430 块，保持 `;` |
| 语言与工具支持 | 语言参考 §2.4 已定义 `#` 文档注释与归属；种子词法器认行首 `#`；打印器按原文锚回注释；LSP 悬停、补全、签名帮助、语义记号、折叠已消费并有测试 | 归属覆盖顶层、字段、方法、类型与导入别名 |

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| 转换对象 | 独占一行的 `;` 注释块，紧邻（无空行）其下声明；整块逐行首字符 `;` 换 `#` |
| 声明形态 | 顶格声明行：类型块 `(名)`/`{名}`/`[名]`/`<名>` 与通用块形 `[名::struct\|object\|enum\|trait\|given\|foreign]`；实现块头 `((名))`/`{{名}}`/`<<名>>`/`[[名]]`；块形 `[名::import\|export]`；函数与方法 `名::func`/`名::self`/`名::static` 等；字段与枚举成员 `名: 类型 = …`；枚举块裸标识符成员与带参变体 |
| 无条件口径 | 不分有无文档消费方，凡声明上方的注释块一并转；导入块头与实现块头上方同样转 |
| 不转 | 块下一行为空行或缩进内容（函数体内部）、行尾 `;` 注释、被空行或内容行隔开的注释；不移动位置、不补空行 |
| 只换标记 | 正文、缩进、行数、换行、块长一律不动；不重写文字、不补参数行、不做 Markdown 改写 |
| 转换范围 | `packages`（各包 `src` 与 `tests`）、`stdlib/src`、`lsp`（`src` 与 `tests`）、`tests/collection-trait` |
| 不转目录 | `tests/conformance`、`fixtures/`、`tools/bench/`；生成物 `messages.pini`、`confusable_tables.pini` |
| 门禁 | 本轮不新增判据、不改 `tools/check-comment-lint.py`；只做兼容 `#` 的既有适配：诊断文案扫描把 `#` 视为注释，模块扫描的导入块跳过 `#` 文档注释行；生成器模板（诊断码表、IR 契约表）输出 `#` 并对齐生成物，unicode 生成物重签摘要 |
| 提交纪律 | 每批一笔提交；改完自举源码后按 `GIT_WORKFLOW.md` 重登 `seed/bin.toml`（单独一笔 `chore(seed)`）；合并走 `--no-ff`，合并后切回工作分支 |

## 三、批次与状态

每批出口：逐行差异仅 `;`→`#` 首字符、非注释行改动为 0、行数不变；注释门禁、`tools/fmt-gate.py`、
涉及包用例全绿；提交一笔。

### 1. 金丝雀

- 只对 `packages/support` 落盘（83 块、89 行）并核对四项：逐行差异只差首字符、注释门禁、格式门禁不改写 `#` 块、该包用例通过。
- 状态：已完成。

### 2. 基础层

- `support`、`unicode`、`testkit`、`hostproc`、`runtime-api`（270 块、301 行），含各包 `tests`；`support`、`unicode`、`testkit`、`hostproc` 用例通过，`runtime-api` 无测试目标。
- 状态：已完成。

### 3. 语法层

- `syntax`（573 块、636 行，含 tests），148 个用例通过。诊断文案扫描把 `#` 视为注释（`tools/diagnostics-cjk-scan.py`），单列一笔 `fix(tools)`。
- 状态：已完成。

### 4. 语义层

- `ir`、`semantics`、`diagnostics`（3,041 块、3,458 行，各含 tests），67 + 523 + 30 个用例通过。
- 状态：已完成。

### 5. 后端层

- `backend-c`、`backend-dump`、`backend-eval`、`backend-eval-probe`、`backend-json`、`backend-kit`、
  `backend-llvm`、`package`、`module-loader`（1,757 块、2,226 行，各含 tests）。
- 模块扫描的导入抽取把 `#` 文档注释行当作块内注释（新增 `isScanCommentLine`，导入抽取测试样例补 `#` 行），单列一笔 `fix(module-loader)`；重建后 `module_loader` 42 个用例通过。
- 状态：已完成。

### 6. 驱动层

- `driver`、`stdlib`（752 块、930 行），66 个用例通过。
- 状态：已完成。

### 7. LSP 层

- `lsp/src`、`lsp/tests`（746 块、808 行），61 个用例通过。
- 状态：已完成。

### 8. 测试层

- `tests/collection-trait`（1 块、2 行），1 个用例通过。
- 状态：已完成。

### 9. 收尾

- 全量验证：注释门禁与格式门禁通过；`bash tools/test.sh .` 1,282 通过 0 失败；
  `python3 tools/conformance.py` 100/100；LSP 冒烟通过；`capability-reach` 自检、`host-profile-check`、
  `llvm-version-check` 通过。
- 生成器：诊断码表与 IR 契约表的生成模板改为输出 `#` 文档注释并对齐生成物，unicode 三份生成物重签摘要；
  三项 `--check` 通过，消息表生成器 `--check` 通过。单列一笔 `fix(tools)`。
- 源码摘要变化：`tools/build.sh` 重建首代，重登 `seed/bin.toml` 的 `sources`、`sha256` 与字节数
  （单独一笔 `chore(seed)`），`tools/seed-bin-check.py` 一致。
- 状态：已完成，待合并与容器门禁。

## 四、不做项

- 不重写注释正文、不补参数说明行、不做 Markdown 结构改写。
- 不动函数体内注释与行尾注释。
- 不新增门禁判据、仓内脚本或豁免表。
- 不动 `tests/conformance`、`fixtures/`、`tools/bench/` 与生成物 `messages.pini`、`confusable_tables.pini`。
- 不动 `pini-swift` 种子源码与其 `.pini` 资源；不新增文档生成工具。

## 五、验证

- 逐批：`git diff` 逐行仅首字符差异、非注释行改动为 0、行数不变；`tools/check-comment-lint.py`；
  `tools/fmt-gate.py`；`bash tools/test.sh . --target <改动包>`。
- 收尾：`python3 tools/conformance.py`、`bash tools/test.sh .`、`bash tools/lsp-smoke.sh`、
  `tools/build.sh` 后重登并 `tools/seed-bin-check.py`、三项生成器 `--check`。
- 已知适配点：`capability-reach.py`、`parity.py`、`cli-parity.py` 过滤注释只认 `;`；本轮读数无漂移，未改。
