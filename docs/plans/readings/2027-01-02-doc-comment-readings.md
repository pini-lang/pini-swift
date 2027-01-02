# 文档注释迁移读数（2027-01-02）

配套计划：`docs/plans/archive/2027-01-02-doc-comment-plan.md`。本件只记每批的实测读数与一次性核对的结论；脚本为一次性，均置仓外、用完即删。

## 基线（开工前一次扫描）

扫描根：`pini-bootstrap` 的 `packages`（含各包 `tests`）、`stdlib/src`、`lsp`、`tests/collection-trait`；排除生成物 `messages.pini`、`confusable_tables.pini`。

| 面 | 读数 |
|---|---|
| 候选块 / 行 | 7,140 块 / 8,361 行 |
| 按层 | 基础层 270、语法层 573、语义层 3,041、后端层 1,757、驱动层 752、LSP 层 746、测试层 1 |
| 按声明形态 | 函数 `func` 4,300 余、方法 `self` 340、结构块 525、对象块 58、枚举块 88、外部块 37、给定块 3、字段 200 余、导入块头 131、实现块头 3、枚举变体成员十余 |
| 非候选占位注释 | 函数体内缩进注释约 430 块、行尾注释；导入块头上方与实现块头上方按口径一并转 |
| 现状 `#` 文档注释 | 源码与测试源码 0 块 |

## 金丝雀

- `packages/support`：83 块 / 89 行 / 12 个文件。逐行核对 0 违规；注释门禁、格式门禁通过；support 12 个用例通过。
- 结论：种子打印器不改写 `#` 块，格式门禁 566 个 `.pini` 全部规范形。

## 逐批读数

| 批 | 块 / 行 | 用例 | 提交 |
|---|---|---|---|
| 基础层 | 270 / 301 | support 12、unicode 42、testkit 9、hostproc 2；runtime-api 无测试目标 | `7064c7f` |
| 语法层 | 573 / 636 | syntax 148 | `661960e` |
| 语义层 | 3,041 / 3,458 | ir 67、semantics 523、diagnostics 30 | `3703fb4` |
| 后端层 | 1,757 / 2,226 | backend_c 6、backend_dump 5、backend_eval 153、backend_eval_probe 5、backend_json 3、backend_kit 4、backend_llvm 40、package 64、module_loader 42 | `77e25ea` |
| 驱动层 | 752 / 930 | driver 66 | `0e1d658` |
| LSP 层 | 746 / 808 | lsp 61 | `94214ae` |
| 测试层 | 1 / 2 | collection-trait 1 | `10e7f9d` |

每批逐行核对：差异仅 `;`→`#` 首字符、行数不变、非注释行改动 0；注释门禁、格式门禁全绿。

## 过程中发现与适配（各自单独一笔）

| 现象 | 处理 | 提交 |
|---|---|---|
| 语法层提交时诊断文案门禁报 `cjk-residue`：`#` 文档注释行内的字符串字面量被当成代码 | `tools/diagnostics-cjk-scan.py` 的注释剥离同时认 `;` 与 `#` | `ee7e3e6` |
| 后端层 `module_loader` 1 例失败：导入抽取把 `#` 文档注释行当作读不懂的行判不可扫 | `scan.pini` 新增 `isScanCommentLine`，导入块内跳过 `;` 与 `#` 注释行；导入抽取测试样例补 `#` 行 | `821794d` |
| 三项生成器 `--check` 报生成物与登记不符 | 诊断码表、IR 契约表模板改为输出 `#` 文档注释并重生成对齐；unicode 只 `--seal` 重签三份生成物摘要 | `2bc4641` |
| 源码摘要变化 | `tools/build.sh` 重建首代（pini 5,131,128 字节、pini-lsp 3,633,800 字节），重登 `seed/bin.toml` 的 `sources`、`sha256`、字节数 | `8390a3a` |

## 收尾读数

- 注释门禁通过（1,016 个文件）；格式门禁通过（566 个 `.pini` 规范形，豁免 21）。
- `bash tools/test.sh .`：1282 通过、0 失败。
- `python3 tools/conformance.py`：100/100 通过，基线 0 条命中。
- `bash tools/lsp-smoke.sh`：通过。
- `capability-reach.py --check` 自检通过；`host-profile-check.py`、`llvm-version-check.py` 通过。
- 生成器：诊断码表、IR 契约表、消息表、unicode 摘要四项核对均通过；`tools/seed-bin-check.py` 清单一致。
- 未改 `tools/check-comment-lint.py`、`parity.py`、`cli-parity.py`。
