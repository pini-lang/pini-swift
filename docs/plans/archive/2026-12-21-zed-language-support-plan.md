# Pini 的 Zed 编辑器支持调研与实施计划（2026-12-21）

判据一句话：让 `.pini` 工作区在 Zed 1.33.0 中具备语法高亮、括号匹配、大纲、缩进、折叠与 `pini-lsp` 语义能力，本地经 dev extension 验收通过并可供自装使用；向 Zed 官方扩展市场（`zed-industries/extensions`）上架在语言稳定前搁置。

本件为调研结论与实施计划。现况以本机 Zed 1.33.0、Zed 扩展 API 0.7.0、`tree-sitter-pini` 主干 `d1247986462d16bc98559a23abd308d3f9bc18a2` 与 `pini-lsp` 当前能力为准；实施读数随轮次记入 `readings/`，本件不预填。

## 一、现况基线

### 1. 本机与仓库资产

| 项 | 现状 |
| --- | --- |
| 编辑器 | Zed 1.33.0，应用位于 `/Volumes/ZWTPSSD/MacAPP/Zed.app`，CLI `/opt/homebrew/bin/zed`；本机已装 lua、html、toml、dockerfile、swift、emmet、scheme、git-firefly 等扩展，清单中 `lib.version` 多为 `0.7.0`（swift 为 `0.6.0`），与 crates.io 已发布最高版本 `zed_extension_api 0.7.0` 一致（0.8.0 尚未发布） |
| 扩展构建链 | Zed 用 rustup 安装的 Rust 与 `wasm32-wasip2` 目标编译扩展，语法编译需 wasi-sdk（Zed 自动下载，也可用 `WASI_SDK_PATH` 指定）；本机已装 rustup 1.29.4、`stable-aarch64-apple-darwin` 工具链（rustc/cargo 1.100.1）与 `wasm32-wasip2` 目标，`/usr/local/bin/{cargo,rustc,rustup,rustfmt}` 软链到 `~/.cargo/bin` 使 Zed 能查到；wasi-sdk 从 GitHub 下载不可达，改用 `brew` 的 lld 与 wasi-libc，在 Zed 预期目录 `extensions/build/wasi-sdk` 放本地 `bin/clang` 包装脚本（`VERSION=34.0`）编译语法 |
| 语法仓 | `tree-sitter-pini` 主干 `d1247986462d16bc98559a23abd308d3f9bc18a2`（合并提交：统一复合类型块头与实现块头为关键字修饰）；`grammar.js` 40 个英文关键字（含 `struct`、`trait`、`impl`），外部记号含 `_newline`/`_indent`/`_dedent`、注释与字符串分片（`comment`、`string_start`、`_string_content`、`interpolation_start`、`string_end`、`_interpolation_end`）；通用块头 `[名称<泛型>\|struct\|object\|enum\|trait\|given]` 与糖形 `(名称)`/`{名称}`/`[名称]`/`<名称>` 等价，实现块 `[[名称\|struct\|object\|trait\|impl 特征+特征, 约束]]` 与糖形 `((名称))`/`{{名称}}`/`[[名称]]`/`<<名称>>` 等价，另有反引号转义标识符、可选 `\|case`、空返回子句可省；生成物 `src/parser.c`（`LANGUAGE_VERSION 15`）与 `src/scanner.c` 入库；`tree-sitter` CLI 0.27.3；`queries/` 仅有 `highlights.scm` |
| 编辑器查询资产 | `pini.nvim/queries/pini/` 有 `highlights.scm`（与语法仓逐字一致）、`folds.scm`、`indents.scm`（Neovim `@indent.begin`/`@indent.end`/`@indent.dedent` 体系）与 `locals.scm`；Zed 不读取该目录，捕获名与文件集合需另适配 |
| 语言服务 | `pini-lsp` 0.56.0；缺省进 stdio 主循环，仅特判 `--version`/`-v`/`version`，无需 `--stdio` 参数；动态库为 `@rpath/libPiniRuntime.dylib`，经 `@loader_path/..` 与 `@loader_path/../lib` 相对 rpath 定位；前缀布局为 `<prefix>/bin/{pini,pini-lsp}`、`<prefix>/lib/libPiniRuntime.*`、`<prefix>/stdlib`；构建树 `.build/release/bin/pini-lsp` 可直接运行（`.build/release/libPiniRuntime.dylib` 是指向 `pini-swift` 产物的符号链接） |
| 发布包 | `tools/package-release.sh` 产出 `pini-<三元组>.tar.gz`（包内 `pini-<三元组>/bin/*`、`lib/libPiniRuntime.*`、`stdlib/`）；三元组由 `tools/seed-bin-check.py` 规则生成：macOS 为 `<arch>-apple-macosx`（本机 `arm64-apple-macosx`），Linux 为 `linux-<arch>` 且 x86_64 记作 `amd64`（即 `linux-amd64`），其余平台为 `<machine>-<system>`；`release.yml` 仅在 Ubuntu 容器构建，发布工作流只产出 `pini-linux-amd64.tar.gz`，macOS 与 Windows 暂无发布作业（本机 `dist/pini-arm64-apple-macosx.tar.gz` 为本地打包产物，不在发布流程内） |
| 验收语料 | 工作区内排除 `.build` 与 `.seed` 的 `.pini` 文件共 593 个（`pini-bootstrap` 507、`pini-swift` 85、`pini.nvim` 1），含 `pini-bootstrap/tests/conformance/cases/unified-block-syntax`（带 `pini.toml`，覆盖通用块形/糖形与 `[[名称\|impl 特征, T: 约束]]`）、`pini-swift/examples`（82 个 `.pini`，其中 5 个目录带 `pini.toml`；`given-default.pini`、`own-method.pini`、`enum-dot-case.pini`、`closures.pini` 等含新语法）、`pini-bootstrap/fixtures` 下 21 个含 `pini.toml` 的夹具工作区与 `pini-bootstrap` 自举工作区；已在 `zed-pini/tests/fixtures/demo-workspace` 建演示工作区（含 `pini.toml`），覆盖枚举省略 `\|case`、`given` 块、空返回省略、闭包、`panic` 出口、块头通用形与糖形、反引号转义、文档注释、插值、泛型参数与实现块头 |

### 2. `pini-lsp` 既有能力与配置协议

- 能力面已覆盖：增量文本同步与保存通知、推式诊断（打开/编辑/保存即推）与拉取诊断（`textDocument/diagnostic`、`workspace/diagnostic`）、`documentSymbol`、`foldingRange`、`selectionRange`、`documentLink`、语义记号（`full` 与 `range`，图例为 20 个标准类型与 7 个标准修饰）、`hover`、`definition`、`declaration`、`typeDefinition`、`implementation`、`references`、`rename`（含 prepare）、`workspaceSymbol`、`completion`（`.` 触发、可 resolve）、`signatureHelp`（`(` 与 `,` 触发）、`inlayHint`、`codeLens`（顶层函数与类型引用计数，命令 `pini.showReferences`）、`documentFormatting`、`documentRangeFormatting`、`onTypeFormatting`、`codeAction`（补全类型标注快速修复与重建索引源码动作）、`executeCommand`（`pini.rebuildIndex`、`pini.fillTypes`、`pini.runTest`），以及多根与文件操作能力。
- 工作区根从 `initialize` 的 `workspaceFolders`、`rootUri`、`rootPath` 依次提取；`initialize` 不读取 `initializationOptions`。
- 配置在 `initialized` 后按客户端能力发起 `workspace/configuration` 请求（`items[0].section = "pini"`）；客户端声明 `workspace.configuration` 时才会拉取。回执处理兼容直接对象与数组首元素，设置对象支持 `pini` 嵌套或直接平铺，键含 `autoIndex`（缺省 `false`）、`profile`（缺省 `true`）、`cache`（缺省 `true`）、`cacheDir`（缺省空，相对工作区根或绝对路径）、`cacheEnabled`、`inlayHints`/`inlineHints`、`snippetSupport`、`diagnosticMode`、`memoryBudgetMb`（`cacheEnabled`、`inlineHints`、`memoryBudgetMb` 由服务端配置解析接收，README 未列）；`workspace/didChangeConfiguration` 也按同一套键应用。
- 缺省 `autoIndex = false`：打开与编辑只标脏并推语法诊断，语义快照要经 `pini.rebuildIndex` 或显式开启自动索引才建立；后台索引走进程内任务与非阻塞主循环，配合磁盘缓存 `.build/lsp-cache/` 二次启动先服务已缓存包段。
- 语义记号图例全部是标准名，Zed 内置规则可直接消费，无需自定义 `semantic_token_rules.json` 才能成色。

### 3. Zed 扩展机制调研结论

- 扩展是含 `extension.toml` 的 Git 仓库；语言元数据与查询放 `languages/<语言>/`（`config.toml` 必填，查询按需），语法在 `extension.toml` 的 `[grammars.<名>]` 中按 `repository` 与不可变 `commit`（完整 commit SHA）引用，本地开发可用 `file://` 指向语法仓。
- 只提供语法高亮/查询的语言扩展不需要 Rust；提供语言服务器、调试器或上下文服务器时需 Rust 代码编译为 `wasm32-wasip2`，依赖 `zed_extension_api`，在 `Extension` trait 实现 `language_server_command`、`language_server_workspace_configuration` 等回调。WASM 沙箱不能直接继承宿主文件系统与进程环境，二进制需用 `worktree.which(...)` 在 PATH 查找或用发布下载 API 落到扩展工作目录；Zed 禁止扩展捆绑语言服务器。
- 本机扩展清单与官方文档吻合：1.33.0 使用 `0.7.0` API 的扩展已可正常安装；crates.io 已发布最高版本为 `zed_extension_api 0.7.0`。
- 本地开发与调试：命令面板执行 `zed: install dev extension` 选扩展目录即可加载，无需发布；同名发布版会被 dev extension 覆盖；日志看 `zed: open log`，语言服务日志看 `dev: open language server logs`，详细输出用 `zed --foreground` 起 Zed；CLI 支持 `--user-data-dir <目录>` 指定独立数据目录，可用于不污染日常配置的本地验收；项目级设置放工作区 `.zed/settings.json`。
- 语言配置项：`name`、`grammar`、`path_suffixes`、`line_comments`、`tab_size`、`hard_tabs`、`first_line_pattern`、`brackets`（含 `close`/`newline`/`not_in`）、`word_characters`、`increase_indent_pattern`、`decrease_indent_pattern`、`decrease_indent_patterns`（配 `@start.<名>` 命名捕获）、`[overrides.<scope>]` 等。
- Zed 查询文件与用途：`highlights.scm`（高亮）、`brackets.scm`（括号匹配与彩虹括号）、`outline.scm`（大纲）、`indents.scm`（自动缩进）、`injections.scm`、`overrides.scm`、`textobjects.scm`（Vim 模式文本对象）、`redactions.scm`、`runnables.scm`、`semantic_token_rules.json`（自定义语义记号样式）。**Zed 语言扩展文档没有 `folds.scm`**；折叠主线是 tree-sitter 与缩进兜底（`indents.scm` 配合行模式）以及 LSP `textDocument/foldingRange`，Zed 语言设置 `languages.<语言>.document_folding_ranges` 取 `"off"`（缺省，用 tree-sitter 与缩进折叠）或 `"on"`（优先 LSP 折叠，无结果时回退），顶层同名设置也存在。
- Zed 主题捕获是固定白名单：支持 `@keyword`、`@type`、`@function`、`@property`、`@variable`、`@variable.parameter`、`@variable.special`、`@constant`、`@constant.builtin`、`@number`、`@string`、`@string.escape`、`@string.special`、`@comment`、`@comment.doc`、`@embedded`、`@variant`、`@operator`、`@punctuation.bracket`、`@punctuation.delimiter` 等；**不支持** Neovim 形式的 `@comment.documentation`、`@variable.builtin`、`@string.interpolation`、`@number.float`、`@function.call`、`@function.method`。同一节点可写多个捕获作回退，Zed 从右向左取主题可用的第一个（如 `@type @variable` 先试 `@variable`，缺失再回退 `@type`）。
- 设置与二进制：用户设置位于 `lsp.<server-id>.settings`、`lsp.<server-id>.initialization_options`、`lsp.<server-id>.binary`（`path`、`arguments`、`env`，另有 `ignore_system_version`）；扩展用 `zed_extension_api::settings::LspSettings::for_worktree(id, worktree)` 读取。`language_server_workspace_configuration` 的返回值用于应答服务端 `workspace/configuration`；`language_server_initialization_options` 对应 `initialize` 的 `initializationOptions`。
- 格式化与语义记号设置取值：`format_on_save` 取 `"on"`（默认 `"off"`；另有 `"modifications"` 与 `"modifications_if_available"`），`formatter` 缺省 `"auto"`、可取 `"language_server"`；`semantic_tokens` 取 `"off"`（默认）、`"combined"`（tree-sitter 叠加 LSP）或 `"full"`（仅 LSP）；均可全局或按语言设置。
- 发布准入（`zed-industries/extensions`）：许可证须在白名单（MIT 可用）；仓库公开；用户面文本全英文；扩展 ID 唯一、kebab-case、不含 `zed` 或 `extension`；不得捆绑语言服务器；须在提交的 commit 上手动测试；PR 加子模块（HTTPS、commit 在分支上）并在顶层 `extensions.toml` 写入 `submodule` 与匹配的 `version`，运行 `pnpm sort-extensions`；每个 PR 只加/更一个扩展，最多 3 个 open，3 周内需回应维护者。

## 二、目标架构与落位

### 1. 组件划分

```text
Zed 1.33.0
├─ tree-sitter 展示层：tree-sitter-pini@<rev> + zed-pini/languages/pini/{config.toml, highlights, brackets, outline, indents}
├─ LSP 客户端 ── stdio ── pini-lsp（binary.path / PATH / 后续发布包下载）
│  ├─ 诊断：打开与编辑即推语法诊断；索引完成后语义诊断
│  ├─ 语义：hover/定义/引用/补全/签名/代码操作/重命名/工作区符号/格式化/内联提示/代码透镜
│  └─ 可选：语义记号（semantic_tokens = "combined"）、LSP 折叠范围（document_folding_ranges = "on"）
└─ zed-pini 扩展（WASM，zed_extension_api 0.7.0）
   ├─ 语言与语法声明：extension.toml pin 语法仓 rev；languages/pini 放 Zed 专属查询
   ├─ language_server_command：binary.path 覆盖 → PATH 查找 → 可操作错误提示
   └─ language_server_workspace_configuration：注入默认 autoIndex/profile/cache，合并用户 pini 设置
```

### 2. 独立扩展仓与清单

- 独立仓 `zed-pini`，与 `pini.nvim`、`tree-sitter-pini` 平级，不放进既有仓；扩展 ID 用 `pini`，显示名 `Pini`，许可证 MIT。本地位于 `/Volumes/ZWTPSSD/Projects/Pini语言/zed-pini`；远端 `https://github.com/pini-lang/zed-pini` 尚未创建，随官方上架搁置暂不建。
- 仓库结构：
  ```text
  zed-pini/
    extension.toml
    Cargo.toml
    rust-toolchain.toml       # stable 与 wasm32-wasip2 目标声明
    LICENSE
    README.md                 # 面向用户英文说明：安装、PATH/二进制覆盖、设置、开发与卸载
    src/lib.rs                # WASM 适配器：命令解析、配置归一化、二进制定位
    languages/pini/
      config.toml
      highlights.scm
      brackets.scm
      outline.scm
      indents.scm
    tests/
      fixtures/demo-workspace/  # 含 pini.toml 的演示工作区与展示层夹具
    scripts/                  # 捕获白名单与语法 rev 一致性检查
    .github/workflows/ci.yml
  ```
- `extension.toml` 关键内容：
  ```toml
  id = "pini"
  name = "Pini"
  version = "0.1.0"
  schema_version = 1
  description = "Pini language support."
  repository = "https://github.com/pini-lang/zed-pini"
  authors = ["The Pini Project Contributors"]

  [grammars.pini]
  repository = "https://github.com/pini-lang/tree-sitter-pini"
  commit = "d1247986462d16bc98559a23abd308d3f9bc18a2"

  [language_servers.pini-lsp]
  name = "Pini Language Server"
  languages = ["Pini"]

  [language_servers.pini-lsp.language_ids]
  Pini = "pini"
  ```
- 语法引用与维护：发布版与 dev extension 均 pin 到 `tree-sitter-pini` 的完整 commit SHA；本地改语法或查询时用 `file://` 或提交后更新 rev。任何改动语法节点或关键字表的轮次，同轮更新扩展 rev 与 `languages/pini/` 查询并跑查询门禁；Zed 专属查询归扩展仓维护，不与 Neovim 查询共用文件（捕获名体系不同），但用同一份合法语料做回归。

### 3. 查询层设计

**捕获映射**（从 `pini.nvim/queries/pini/highlights.scm` 改写到 Zed 白名单）：

| 语义 | Neovim 现捕获 | Zed 目标捕获 |
| --- | --- | --- |
| 关键字与运算符 | `@keyword` / `@operator` | 原样（关键字按 40 词表，含 `struct`/`trait`/`impl`；`pass_statement` 亦归 `@keyword`） |
| 布尔、`nil` | `@constant.builtin` | 原样 |
| `self` | `@variable.builtin` | `@variable.special` |
| 注释与文档注释 | `@comment` / `@comment.documentation`（`#` 行） | `@comment` / `@comment.doc`（保留 `#match?` 谓词） |
| 字符串与插值 | `@string` / `@string.interpolation` | `@string` / `@string.special`（观感不佳再试 `@embedded`） |
| 数字 | `@number` / `@number.float` | `@number` |
| 类型名与声明名 | `@type` | 原样（含 `block_name`、`impl_trait_list`、`impl_constraint` 的声明名） |
| 函数、方法与调用 | `@function` / `@function.method` / `@function.call` | `@function`（含 `generic_expression` 名） |
| 字段、成员、标签 | `@property` | 原样 |
| 参数、变量、捕获名 | `@variable.parameter` / `@variable` | 原样 |
| 反引号转义标识符 | 与普通标识符同捕获 | 原样（`identifier` 与 `escaped_identifier` 同捕获） |
| 枚举项与用例 | `@constant` | 多重捕获 `@constant @variant`（优先 `@variant`，缺题材回退 `@constant`） |
| 标点 | `@punctuation.bracket` / `@punctuation.delimiter` | 原样 |

**查询文件分工**：

| 文件 | 内容 | 要点 |
| --- | --- | --- |
| `config.toml` | 语言元数据与编辑器行为 | `name = "Pini"`、`grammar = "pini"`、`path_suffixes = ["pini"]`、`tab_size = 4`、`hard_tabs = false`（语言只允许空格缩进）、`line_comments = ["; ", "# "]`（`;` 行注释、`#` 文档注释；双前缀与已装 lua/swift 扩展先例一致，若双前缀使切换注释行为不符预期再收敛为 `["; "]`）、`brackets` 配 `()`/`[]`/`{}`（实现块糖形头与泛型尖括号不进自动闭合表，交 `brackets.scm` 匹配）；`increase_indent_pattern`/`decrease_indent_patterns` 作为缩进兜底（行尾 `:` 增缩、`elif`/`else`/`case` 对齐，按 1.33.0 实测调准） |
| `highlights.scm` | 语法高亮 | 按上表改写；关键字表对齐 40 词，`impl_trait_list`/`impl_constraint` 名字归 `@type`，反引号转义标识符同普通标识符捕获；保留文档注释谓词与变量/字段/参数区分；用 `dev: open highlights tree view` 核对代表性节点 |
| `brackets.scm` | 括号匹配与彩虹括号 | `("(" @open ")" @close)`、`[]`、`{}` 成对；`<`/`>` 只在 `generic_parameters`、`type_arguments` 与 trait 糖形 `<名称>`（`trait_declaration`）内捕获，不把比较运算符 `</>` 当括号；实现块糖形 `((名称))`/`{{名称}}`/`[[名称]]`/`<<名称>>` 与通用形 `[[名称\|…]]` 的定界符在 `impl_block` 节点内限定，不把位移运算符 `<<`/`>>` 与数组/集合字面量当括号 |
| `outline.scm` | 大纲条目 | `function_declaration`、`method_declaration`、`struct_declaration`、`object_declaration`、`enum_declaration`、`trait_declaration`、`impl_block`、`given_block` 的 `name` 配 `@name` 与整节点 `@item`；`impl_block` 的 `impl_header`（`\|impl` 特征列表与泛型约束）配 `@context`；`field_declaration`、`variant_declaration` 及 `import_block`/`export_block`/`foreign_block` 的 `block_name` 也入大纲；局部变量不入大纲；必要时用字面关键字 `@context` 补种类标签（如 `\|struct`/`\|impl`/`given`） |
| `indents.scm` | 自动缩进 | 把 Neovim 的 `@indent.begin`/`@indent.end`/`@indent.dedent` 改写为 Zed 的 `@indent`/`@start`/`@end`/`@outdent`；候选节点为 `block`、声明块（`struct_declaration`/`object_declaration`/`enum_declaration`/`trait_declaration`/`impl_block`/`given_block`）、`function_declaration`/`method_declaration`/`lambda_expression`、控制流块（`if_statement`/`while_statement`/`for_statement`/`match_statement`/`case_clause`/`unroll_statement`/`defer_statement`）；`case_clause` 用 `@start.case`、`if_statement` 用 `@start.if` 配 `decrease_indent_patterns` 做 `case`/`elif`/`else` 对齐；声明块体允许顶格写法（顶格块），是否纳入 `@indent` 以 1.33.0 实测表现定稿；验收覆盖回车续行、子句对齐与反缩进 |
| `folds.scm` | 不提供 | Zed 语言查询无此文件；折叠由 tree-sitter 与缩进兜底、以及 LSP `foldingRange` 提供；Zed 语言设置 `languages.Pini.document_folding_ranges` 取 `"off"`（缺省，tree-sitter 与缩进折叠）或 `"on"`（优先 LSP 折叠、无结果回退）；验收测两条路径 |
| 可选后续 | `textobjects.scm`（Vim 模式）、`overrides.scm`、`runnables.scm`、`redactions.scm` | 首版不做；`semantic_token_rules.json` 因图例全标准名也无需提供 |

查询草案须按当前语法主干重跑本机 `tree-sitter query`（0.27.3）试编译，夹具覆盖 40 关键字、块头通用形与糖形、反引号转义、`given`、`|case` 省略、文档注释、插值、枚举载荷与运算符；最终捕获与缩进表现以 Zed 1.33.0 实机验收为准。

### 4. 语言服务适配设计

- 二进制定位顺序：
  1. `LspSettings::for_worktree("pini-lsp", worktree)` 的 `binary.path` 非空时直接采用，并透传 `binary.arguments` 与 `binary.env`；本地开发把路径指向 `pini-bootstrap/.build/release/bin/pini-lsp` 或安装前缀的 `bin/pini-lsp`。
  2. 否则用 `worktree.which("pini-lsp")` 从 PATH 查找；经 `tools/install.sh` 安装并加入 PATH 的用户走这一路。
  3. 都没有时返回可操作错误，提示用 `tools/install.sh --prefix` 安装并把 `bin/` 加入 PATH，或在 `lsp.pini-lsp.binary.path` 指定路径（并说明需保留 `bin/`、`lib/`、`stdlib/` 同前缀布局）。
- 启动命令：`command` 取上述路径，`args` 透传用户参数或空数组（`pini-lsp` 缺省即 stdio，不依赖 `--stdio`），`env` 合并 `worktree.shell_env()` 与用户 `binary.env`。
- 工作区配置：实现 `language_server_workspace_configuration`，读取 `LspSettings.settings`；把用户对象归一化为规范形态 `{ "pini": { ... } }`（用户既可写 `settings.pini.*`，也可直接平铺在 `settings` 下），与扩展默认值深合并：默认 `autoIndex = true`、`profile = true`、`cache = true`、`cacheDir = ""`，其余键透传（用户显式值覆盖默认）。返回规范嵌套形态可同时适配 Zed 按 section 提取与直接传回整对象的两种应答处理。`language_server_initialization_options` 不承担配置职责（`pini-lsp` 的 `initialize` 不读该字段），仅按需透传用户值。
- 默认开启 `autoIndex` 的理由：Zed 没有通用面板执行自定义 `workspace/executeCommand`（`pini.rebuildIndex` 仅经代码操作「重建索引」触发，非常规入口），不开启时悬停/跳转/补全等语义能力只会长期降级；`pini-lsp` 的索引在后台非阻塞运行、有进度上报与磁盘缓存。README 需写明用户可设 `autoIndex = false` 关闭并说明重启语言服务后生效；配置修改是否即时生效以 1.33.0 实测为准（服务端另支持 `workspace/didChangeConfiguration`，扩展是否收到该通知需验证）。
- 设置示例（本地构建树路径与设置均以用户级 `~/.config/zed/settings.json` 或项目 `.zed/settings.json` 为准）：
  ```json
  {
    "lsp": {
      "pini-lsp": {
        "binary": {
          "path": "/Volumes/ZWTPSSD/Projects/Pini语言/pini-bootstrap/.build/release/bin/pini-lsp",
          "arguments": [],
          "env": {}
        },
        "settings": {
          "pini": {
            "autoIndex": true,
            "profile": true,
            "cache": true,
            "cacheDir": ""
          }
        }
      }
    },
    "languages": {
      "Pini": {
        "formatter": "language_server",
        "format_on_save": "on",
        "semantic_tokens": "combined",
        "document_folding_ranges": "on"
      }
    }
  }
  ```
- 分发策略：首版不实现 GitHub release 自动下载，扩展不捆绑任何二进制；待在 `pini-bootstrap` 发布矩阵补齐平台资产后再评估下载增强（当前发布工作流只有 Linux `linux-amd64` 包，三元组由 `seed-bin-check.py` 规则生成：macOS `<arch>-apple-macosx`、Linux `linux-amd64`，其余平台 `<machine>-<system>`）。下载增强启用时走 `latest_github_release` 取对应 `pini-<三元组>.tar.gz`，用 `download_file` 配 `DownloadedFileType::GzipTar` 解压，保留 `<目录>/bin/pini-lsp` 与 `lib/`、`stdlib/` 相对布局，并调 `make_file_executable`。

### 5. 服务能力与 Zed 对照

| 能力 | `pini-lsp` 现状 | Zed 侧对接与验收要点 |
| --- | --- | --- |
| 诊断 | 打开/编辑/保存推语法诊断；支持拉取诊断与工作区诊断 | 以推式诊断为主验收（打开即见语法诊断、编辑后刷新）；Zed 是否走拉取通道按实测记录，不依赖拉取才能用 |
| 导航与信息 | hover、definition、declaration、typeDefinition、implementation、references、documentSymbol、workspaceSymbol | 逐项在 Zed 1.33 实测命令；不可用的子项按 Zed 客户端能力留档，不改服务端语义 |
| 补全与签名 | completion（`.` 触发、可 resolve）、signatureHelp（`(`、`,` 触发） | 验收触发字符、补全文档与签名参数提示 |
| 编辑类 | rename（prepare）、codeAction（补全类型标注快速修复、重建索引源码动作）、formatting/rangeFormatting/onTypeFormatting | 验收 F2 重命名、代码操作、保存格式化与选区格式化；保存格式化走 `formatter = "language_server"` + `format_on_save = "on"` |
| 内联提示与代码透镜 | inlayHint；codeLens 回顶层函数与类型引用计数，命令 `pini.showReferences`；`executeCommand` 注册 `pini.rebuildIndex`/`pini.fillTypes`/`pini.runTest` | 验收内联提示与透镜是否显示、`pini.showReferences` 能否响应；`pini.rebuildIndex` 无通用命令面板入口，靠默认 `autoIndex` 或代码操作触发；`pini.fillTypes`/`pini.runTest` 注册但无 Zed 内建触发入口，记录实际可达性 |
| 语义记号 | 标准图例 `full` + `range`，不声明 delta，20 类型与 7 修饰全为标准名 | Zed 默认关闭；开启 `semantic_tokens = "combined"` 后验收标识符分类，与 tree-sitter 叠加无闪退 |
| 折叠 | `foldingRangeProvider`，按语法块返回范围 | `languages.Pini.document_folding_ranges` 设为 `"on"` 验证 LSP 折叠范围；缺省 `"off"` 时确认 tree-sitter 与缩进折叠可用 |
| 文件与工作区事件 | 工作区文件夹动态变更、文件操作事件、`workspace/didChangeWatchedFiles` 动态登记 | Zed 客户端声明与注册能力按实测；至少保证保存触发标脏与语义刷新，外部改文件后的刷新按实测记录 |

## 三、实施状态与后续批次

已收口主题：扩展骨架、查询层、服务适配、语义验收（自动检查与用户界面验收）、门禁建设。落地状态、门禁与性能读数见 `../readings/2026-12-21-zed-support-readings.md` 与 `zed-pini` 提交记录，本件不重复其验收判据。

| 主题 | 内容 | 验收 | 状态 |
| --- | --- | --- | --- |
| 上架发布 | 语言稳定后再评估向 `zed-industries/extensions` 提交；已备材料见读数件第五节（注册表无同名 `pini`，公开仓 `pini-lang/zed-pini` 未建） | 语言稳定且决定上架时，先创建公开仓并推送本地 `main`，再按准入要求提交子模块与 `extensions.toml` 条目 | 搁置（语言尚未稳定） |
| 分发增强 | 视需要扩展 `pini-bootstrap` 发布矩阵（macOS arm64/x86_64、Linux arm64、Windows 等）并实现 release 自动下载（`latest_github_release`、`download_file` 配 `GzipTar`、`make_file_executable`）、三元组映射（按 `seed-bin-check.py` 规则）、完整性校验与状态上报 | 有资产的平台可一键安装并由 Zed 自动管理版本；无资产平台给出与 PATH/二进制覆盖一致的清晰提示 | 未开始（按需） |
| 查询增强 | `textobjects.scm`（Vim 模式 text objects）、`overrides.scm`、`runnables.scm`（`main` 与 `\|test` 运行入口）、`redactions.scm`、`semantic_token_rules.json` | 按用户需求单独立项，分别验收 Vim 模式文本对象、注释/字符串作用域与运行按钮 | 未开始（按需） |

依赖顺序：分发增强与查询增强按需排在语义验收之后；上架发布待语言稳定后解冻，不阻塞本地自装使用。

## 四、本地使用与复验判据

本地使用：在 Zed 命令面板执行 `zed: install dev extension` 选择 `zed-pini` 目录（本机已安装：`extensions/installed/pini` 软链到扩展仓目录，改扩展或查询后在界面重装或重启 Zed）；语言服务经 `binary.path` 或 PATH 的 `~/.local/bin/pini-lsp` 启动；日志看 `zed: open log` 与 `dev: open language server logs`，详细输出用 `zed --foreground`；验收环境可用 `zed --user-data-dir` 隔离资料目录；卸载在扩展页移除 dev extension 并删除源码目录。

当前实现已通过用户界面验收与自动门禁；改动扩展、查询或升语法 rev 后按以下判据复验：

| 判据 | 目标与核对方式 |
| --- | --- |
| 文件类型与解析 | `.pini` 自动识别为 Pini；语法仓 pin 的 rev 在工作区语料（排除 `.build`/`.seed`，593 个 `.pini`；故意错误夹具按预期报错）的合法文件上无 ERROR；扩展侧查询无编译/运行时错误 |
| 展示层 | 关键词、类型、函数、字段、枚举用例、文档注释、插值、字面量与运算符着色符合映射；块头通用形/糖形与反引号转义着色正确；括号匹配含泛型尖括号、trait 糖形与实现块糖形头；大纲层级正确；回车缩进与子句对齐正常；切换注释可用 |
| 语言服务附着 | 通过 `binary.path` 指向构建树或安装前缀与 PATH 指向安装前缀两种路径均可附着；根目录正确识别 `pini.toml` 工作区；独立 `.pini` 文件走单文件通道不崩 |
| 配置 | 未写设置时默认 `autoIndex = true` 自动启动后台索引并在完成后可用语义能力；显式 `autoIndex = false` 后不自动索引；`cache`/`cacheDir`/`profile` 覆盖生效（以服务端行为或日志为证）；`semantic_tokens` 与 `document_folding_ranges` 的开关在按语言设置下生效；设置变更后的生效时机记录在验收读数 |
| 诊断 | 打开与编辑后语法诊断出现为目标 ≤1 s（演示工作区与自举工作区各测）；索引完成后语义诊断补出；错误示例与合法示例对照无漏报/误报新类别 |
| 语义能力 | 悬停、定义、引用、补全、签名帮助、重命名、代码操作、格式化、文档符号、工作区符号、内联提示、代码透镜（含 `pini.showReferences` 可达性）逐项核对并记录通过/受限；语义记号在 `combined` 下叠加正常；`document_folding_ranges = "on"` 时 LSP 折叠范围正确、`"off"` 时 tree-sitter 与缩进折叠可用 |
| 工作区形态 | 演示工作区、自举工作区、独立单文件与多根（可选）均能附着；外部改文件后经保存/重建刷新语义结果符合服务端既有行为 |
| 隔离与文档 | 复验可用独立 `--user-data-dir`；README 覆盖安装（PATH/二进制覆盖）、设置、语义记号与折叠开启、dev extension 安装与卸载、常见故障（找不到 `pini-lsp`、缺运行时库、parser 编译失败、日志位置） |

## 五、风险与待决项

| 风险 | 处置 |
| --- | --- |
| 语言尚未稳定，语法主干仍在演进（块头统一、关键字表扩充、反引号转义、可选 `\|case`、`given` 等），扩展 pin 的 rev 与查询易落后 | 上架搁置即出于此；每次 `tree-sitter-pini` 升 rev 同轮更新 `extension.toml` 的 `commit` 与 `languages/pini/` 查询并跑 `zed-pini/scripts/check.sh`；解冻上架前重跑全量回归 |
| Zed 对 `pini-lsp` 的部分能力可能不支持或展示受限（拉取诊断、折叠范围、语义记号、代码透镜、内联提示、文件监视动态登记等） | 推式诊断与跳转/补全等核心路径已验收；后续调整按 Zed 客户端能力留档，不为适配 Zed 改写服务端语义；评审以可用性与无不必要改服务端为准 |
| Zed 查询捕获名不在主题白名单或与 Neovim 漂移 | 捕获白名单写进门禁脚本（`scripts/check_captures.py`）；Zed 专属查询独立维护；代表性捕获夹具覆盖 40 关键字、块头通用形/糖形、反引号转义、`given`、`\|case` 省略、文档注释、插值、枚举载荷与运算符 |
| 既有发布矩阵覆盖不了 macOS/Windows，自动下载不可用 | 首版只走 `binary.path` 与 PATH 查找并在错误提示/README 给出安装路径；自动下载列作「分发增强」，先补发布矩阵再启用；不捆绑语言服务器 |
| 默认 `autoIndex = true` 在自举仓规模下冷索引约 29 s、峰值内存约 520 MB（既有画像读数） | 服务端后台非阻塞且已有磁盘缓存；扩展默认开启换开箱语义可用，README 明示关闭方式；交互不可接受时再评估默认值或更轻的显式触发入口 |
| 中文关键字与语法仓关键字表边界（`grammar.js` 仅英文关键字，与 Neovim 现状一致；`docs/spec/pini-reference.md` 的中文词表仍是 `TODO(中文关键字)`） | 首版保持与 Neovim 相同的语法边界，不扩大范围；若后续要支持中文关键字，先在 `tree-sitter-pini` 改语法并重生成，再同轮升扩展 rev 与查询 |
| 复验污染个人 Zed 配置不期望的改动 | 验收可用 `zed --user-data-dir` 隔离资料目录；工作区级参数放 `.zed/settings.json`（不写用户全局）；文档给出 dev extension 卸载与临时目录清理步骤 |

待决项：

- 扩展仓远端归属与维护者：本地仓已就绪，远端 `pini-lang/zed-pini` 未建；解冻上架时再定组织与 PR 操作人。
- 分发增强的优先级：是否投入补 macOS/Windows 发布包与自动下载，按需求另行排期。
- `line_comments` 是否保留 `# ` 文档注释前缀、`indents.scm` 与行模式兜底的最终组合、声明块体顶格写法下是否把声明块纳入 `@indent`：现行实现已通过界面验收，如需调整随查询改动定稿。
- 演示工作区（`zed-pini/tests/fixtures/demo-workspace`）语料清单与是否随扩展仓公开：随上架搁置暂留本地仓，解冻时再定。
- 是否把工作区级 `.zed/settings.json` 模板纳入示例或仓库文档，待用户使用方式明确后再定。

## 六、调研依据与已确认决策

调研依据：Zed 官方文档 Language Extensions、Developing Extensions、Configuring Supported Languages、Semantic Tokens、Extension Publishing Prerequisites 与 Publishing Guide；`zed_extension_api 0.7.0` API 文档；本机 Zed 1.33.0 已装扩展清单、可执行文件内的设置项文本与查询文件；`docs/spec/pini-reference.md` 语言规范；本仓 `tree-sitter-pini` 语法/查询与 `pini-bootstrap` 的 LSP 能力、配置、安装与发布脚本。

已确认决策：

- 采用独立扩展仓 `zed-pini`（扩展 ID `pini`、名称 `Pini`、MIT 许可），不改用仅靠用户自写 LSP 配置的路线，也不把 Zed 适配塞进 `pini.nvim` 或 `tree-sitter-pini`。
- 扩展使用 `zed_extension_api 0.7.0`、`wasm32-wasip2`；语法按 `extension.toml` 的 commit SHA 锁定（当前主干 `d1247986462d16bc98559a23abd308d3f9bc18a2`）；查询放扩展仓 `languages/pini/` 并按 Zed 白名单重写，不复用 Neovim 查询文件。
- 查询范围首版为高亮、括号、大纲、缩进四类与语言配置；不提供 `folds.scm`，折叠走 tree-sitter 与缩进兜底加 LSP 折叠范围（语言设置 `document_folding_ranges`，缺省关闭）；语义记号靠 Zed `semantic_tokens = "combined"` 开启，图例全标准名，不额外造语义记号规则。
- 二进制定位顺序为 `binary.path` 覆盖 → PATH 查找 → 可操作错误；首版不捆绑、不自动下载语言服务，自动下载留待发布矩阵补齐后作为分发增强。
- 扩展向服务端注入默认工作区配置 `autoIndex = true`、`profile = true`、`cache = true`，并归一化合并用户 `pini` 设置；不依赖 `initializationOptions`；配置与二进制路径支持工作区 `.zed/settings.json`，本地验收用 `--user-data-dir` 隔离。
- 本地 dev extension 验收与扩展仓门禁已通过；向 `zed-industries/extensions` 提交发布 PR 在语言稳定前搁置，解冻时沿用已备合规核对（英文、MIT、ID 不含 `zed`/`extension`、版本与子模块 commit 对齐）。
