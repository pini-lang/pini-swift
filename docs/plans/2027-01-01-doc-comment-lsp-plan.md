# 文档注释 LSP 最小闭环计划（2027-01-01）

判据一句话：`#` 文档注释的判定、归属与正文抽取在规范与实现各钉一处，悬停、补全、签名帮助与语义记号按同一口径展示，用协议测试钉住。

本件是本计划的唯一载体，只写现况与未来。状态：已完成。改动落 `pini-swift`（规范 §2.4、打印器导入块锚点）与 `pini-bootstrap`（`lsp/` 包、协议测试、README 与宿主种子）。

## 一、现况基线

| 面 | 现况 |
|---|---|
| 规范 | §2.4 只写 `;` 与 `#` 两种注释形态及「词法层跳过」，没有归属规则、正文提取规则，也未声明正文按 Markdown 解释 |
| 判定与抽取 | `lsp/src/_internal/features/semantic_support.pini` 的 `semDocComment` 是唯一实现：向上扫连续 `#` 行、去 `#` 与一个可选空格、按原序换行拼接；注释行尾空白原样保留；调用点只有悬停一处与补全三处 |
| 悬停与补全 | 符号悬停带文档；顶层与成员补全带文档；`completionItem/resolve` 只按顶层符号回查 |
| 签名帮助 | `signatureHelpResponse` 只回签名标签、形参与活动实参，不带文档 |
| 语义记号 | `collectCommentRows` 把 `;` 与 `#` 一律记 `comment` 类型、修饰位 0；图例已有 `documentation` 修饰位（第 5 位，值 32）未用 |
| 语料 | 全工作区仅 7 个 `.pini` 文件写有行首 `#` 文档注释，全是 LSP、编辑器夹具与示例；标准库与编译器源码未使用 |

## 二、已定口径（约束锚）

| 项 | 取值 |
|---|---|
| 落点 | 规范改 `docs/spec/pini-reference.md` §2.4；语言服务实现与测试改 `pini-bootstrap`；宿主打印器导入块锚点修正在 `pini-swift` 的 `Printer`，改后同轮升宿主种子；不开新服务器，不改语义检查与后端 |
| 文档注释判定 | 行首（允许前导缩进空白）独占一行、以 `#` 开头的行；实现取旁路注释 `ownLine` 且首字节为 `#` |
| 归属 | 声明（含导入块条目）紧邻上方连续的文档注释行归属该声明；空行、`;` 行注释或其他内容行断开；不紧邻任何声明的文档注释不归属任何声明 |
| 正文 | 去行首空白、`#` 与一个可选空格，行尾空白不计，多行按原序以换行拼接；正文按 Markdown 解释，渲染形式由工具决定 |
| 单一入口 | 判定与抽取收在 `lsp/src/_internal/features/doc_comments.pini`；悬停、补全、签名帮助与语义记号共用 |
| 语义记号 | 文档注释记 `comment` 类型加 `documentation` 修饰位（32）；图例与能力声明不变 |
| 签名帮助 | 签名对象带 `documentation`（Markdown），文档为空则省略；内建签名无源码注释，不带 |
| 展示范围 | 顶层、字段、方法、类型与导入别名的悬停带文档；顶层、字段、方法、类型的补全带文档；局部、内建不带 |

## 三、行为示例

1. 语义记号：`# 横坐标：只属应用侧点。` 一行由 `(comment, 0)` 变 `(comment, 32)`；同文件 `;` 行注释仍为 0。
2. 签名帮助：调用 `辅助.距离(` 的签名对象在 `label` 与 `parameters` 之外增 `"documentation":{"kind":"markdown","value":"距离：库侧函数，供跨包引用与跳转。"}`。
3. 悬停：字段 `点值.x` 处返回代码块后接 `横坐标：只属应用侧点。`；方法、类型同理。
4. 悬停（导入别名）：`辅助.距离(` 的 `辅助` 处返回代码块 `辅助 = "../../../lib"`，后接 `辅助：跨包距离函数所在模块。`。

## 四、修改预案

- `docs/spec/pini-reference.md` §2.4：补「文档注释归属」与「文档注释正文」两段及示例；只写语言面规则，不写实现状态。
- `pini-bootstrap/lsp/src/_internal/features/doc_comments.pini`（新增）：`docIsDocComment` 判文档注释行，`docCommentText` 抽声明文档正文并修剪行尾空白；接替原 `semDocComment`。
- `semantic_support.pini`：删 `semDocComment`，`semSymbolHover` 改调 `docCommentText`。
- `completion.pini`：三处补全调用改 `docCommentText`；`CallSig` 增 `doc` 字段，`sigForSymbol` 填 `docCommentText`，`signatureHelpResponse` 在非空时输出 `documentation`。
- `semantic_tokens.pini`：`collectCommentRows` 对 `docIsDocComment` 命中的注释置 `mods = 32`。
- `lsp/tests/protocol_test.pini`：新增辅助 `pTestSemanticData` 与 `pTestHasSemanticMods`，新增「文档注释矩阵」用例：字段、方法、类型悬停带文档，签名帮助带文档，语义记号区分文档注释与行注释的修饰位。
- `pini-bootstrap` 的 lsp 包 README：能力表三行更新，新增「文档注释」一节写入口径与展示面。
- `pini-bootstrap/tools/lsp-nvim-smoke.lua`：签名帮助后加 `signature-doc` 断言（签名对象带 `documentation` 与库侧文档正文），加 `semantic-doc-modifier` 断言（文档注释记号修饰位 32、行注释 0），把文档注释闭环纳入 Neovim 真实客户端冒烟。
- `docs/spec/pini-reference.md` §2.4：归属规则补明导入块条目也是声明。
- `pini-swift` 打印器：`Module` 增导入块块头位置 `importBlockLocation`，解析器记录 `parseImportBlock` 已收到的块头位置并经各 `Module` 装配点透传，`Printer.write(imports:)` 块头锚点改用该位置、缺位置退回首条目；`FormatterLayoutTests` 加导入块注释用例。
- `pini-bootstrap/lsp/src/_internal/features/navigation.pini`：悬停导入别名分支取导入条目上方文档正文，非空时以空行接在代码块后。
- 夹具 `fixtures/lsp/workspaces/semantic/app/src/api/main.pini`：`辅助 = "../../../lib"` 上方加一行 `#` 文档注释。
- `lsp/tests/protocol_test.pini`：文档注释矩阵补导入别名悬停带文档断言；`pini-bootstrap` 的 lsp 包 README 文档注释节与 `tools/lsp-nvim-smoke.lua` 的 `alias-doc` 断言同步。
- 换宿主种子：`pini-swift` main 合并推送后，`pini-bootstrap` 同笔升 `seed/pin.toml` 的 rev 与 `seed/bin.toml` 的产物登记，单独一笔 `chore(seed): pin the host at …`。
- 各端生效：`bash tools/install.sh --prefix "$HOME/.local"` 刷新 PATH 上的 `pini-lsp` 与运行时、标准库；工作区本地 Neovim 配置（`.nvim.lua`，非仓库件）给 `pini_lsp` 开 `autoIndex`，悬停与签名帮助免手工 `:PiniRebuildIndex`；Zed 走 PATH 上的 `pini-lsp`，重装后重启语言服务；语义记号文档修饰位需在客户端开语义高亮（Zed 的 `languages.Pini.semantic_tokens`、Neovim 的 `:PiniSemanticTokens on`）才显示。

## 五、批次与状态

| 批次 | 内容 | 状态 |
|---|---|---|
| 规范定稿 | §2.4 补归属与正文规则及示例 | 已完成 |
| 抽取收口 | 新增 `doc_comments.pini` 单一入口，移除 `semDocComment`，行尾空白修剪 | 已完成 |
| 展示补齐 | 签名帮助带文档，调用点全部改走单一入口 | 已完成 |
| 记号区分 | 语义记号文档注释修饰位 | 已完成 |
| 用例与收口 | 文档注释矩阵用例、README、门禁读数 | 已完成 |
| 各端生效 | 刷新安装前缀，Neovim 冒烟加文档注释断言，工作区 Neovim 开 `autoIndex`，Zed 重启语言服务并核对 PATH 产物 | 已完成 |
| 别名带文档 | 宿主打印器导入块锚点对齐、导入别名悬停带文档、夹具与冒烟断言、升宿主种子 | 已完成 |

## 六、验证与门禁

- `bash tools/test.sh . --target lsp`：lsp 分片全部用例通过，含「文档注释矩阵」。
- `bash tools/lsp-nvim-smoke.sh`：构建树产物与 `~/.local/bin/pini-lsp` 各跑一遍，含 `signature-doc` 与 `semantic-doc-modifier` 判据。
- `autoIndex` 为真时：Neovim 打开夹具不做手工索引，悬停即返回文档注释。
- `PINI_BIN="$PINI_HOST_BIN" python3 tools/fmt-gate.py`：`.pini` 全为规范形。
- `bash hooks/comment-lint.sh`、`python3 tools/diagnostics-cjk-scan.py`：通过。
- 合并前补跑 `bash tools/build.sh` 与 `bash tools/lsp-smoke.sh`。
- `swift test`：含打印器用例「导入块注释不被提到块头之前」。
- 换宿主种子后：`python3 tools/seed-bin-check.py`、`bash tools/selfhost.sh`、`python3 tools/conformance.py` 通过。

## 七、不做项

| 项 | 裁定 | 理由 |
|---|---|---|
| 悬空文档注释诊断 | 不进本计划 | 诊断归编译器消息表与错误码登记，LSP 私有诊断会与 CLI 判据分叉 |
| 文档注释续行 | 不进本计划 | LSP 没有回车插入能力，`onTypeFormatting` 只做格式化；属编辑器行为 |
| 局部、内建悬停带文档 | 不做 | 没有源码 `#` 注释可挂 |
| 逐参数文档、文档引用跳转、弃用标记、文档内代码块着色、生成占位 | 待后续计划 | 依赖未定的语法约定或自定义图例修饰位，后加不返工 |
