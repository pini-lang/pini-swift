# Pini 的 Zed 编辑器支持调研与实施计划（2026-12-21）

判据一句话：让 `.pini` 工作区在 Zed 1.33.0 中具备语法高亮、括号匹配、大纲、缩进、折叠与 `pini-lsp` 语义能力，本地经 dev extension 验收通过，并按 `zed-industries/extensions` 准入要求提交注册材料。

本件为调研结论与实施计划。现况以本机 Zed 1.33.0、Zed 扩展 API 0.7.0、`tree-sitter-pini` 与 `pini-lsp` 当前能力为准；实施读数随轮次记入 `readings/`，本件不预填。

## 一、现况基线

### 1. 本机与仓库资产

| 项 | 现状 |
| --- | --- |
| 编辑器 | Zed 1.33.0，应用位于 `/Volumes/ZWTPSSD/MacAPP/Zed.app`，CLI `/opt/homebrew/bin/zed`；本机已装 lua、html、toml、dockerfile、swift 等扩展，清单中 `lib.version` 多为 `0.7.0`（swift 为 `0.6.0`），与 crates.io 已发布最高版本 `zed_extension_api 0.7.0` 一致（0.8.0 尚未发布） |
| 扩展构建链 | Zed 用 rustup 安装的 Rust 与 `wasm32-wasip2` 目标编译扩展，语法编译需 wasi-sdk（Zed 自动下载，也可用 `WASI_SDK_PATH` 指定）；本机仅有 `~/.rustup/toolchains/stable-x86_64-apple-darwin`（rustc/cargo 1.89.0），无 `rustup` 命令与 `wasm32-wasip2` 目标，宿主为 macOS arm64，开工前需先备好工具链 |
| 语法仓 | `tree-sitter-pini` 主干 `eabdf13ffdc0021dff76253061617a7b87d60fd1`；`grammar.js` 37 个英文关键字、外部记号 `INDENT`/`DEDENT`/`NEWLINE`、生成物 `src/parser.c` 与 `src/scanner.c` 入库；`tree-sitter` CLI 0.27.3；`queries/` 仅有 `highlights.scm` |
| 编辑器查询资产 | `pini.nvim/queries/pini/` 有 `highlights.scm`（与语法仓逐字一致）、`folds.scm`、`indents.scm`（Neovim `@indent.begin`/`@indent.end`/`@indent.dedent` 体系）与 `locals.scm`；Zed 不读取该目录，捕获名与文件集合需另适配 |
| 语言服务 | `pini-lsp` 0.56.0；缺省进 stdio 主循环，仅特判 `--version`/`-v`/`version`，无需 `--stdio` 参数；动态库经 `@loader_path/..` 与 `@loader_path/../lib` 相对 rpath 定位；前缀布局为 `<prefix>/bin/{pini,pini-lsp}`、`<prefix>/lib/libPiniRuntime.*`、`<prefix>/stdlib`，构建树 `.build/release/bin/pini-lsp` 与同级符号链接可用 |
| 发布包 | `tools/package-release.sh` 产出 `pini-<三元组>.tar.gz`（包内 `pini-<三元组>/bin/*`、`lib/libPiniRuntime.*`、`stdlib/`）；`release.yml` 仅在 Ubuntu 容器构建，三元组为 `linux-x86_64`，即现有资产只有 `pini-linux-x86_64.tar.gz`；macOS 与 Windows 暂无发布作业 |
| 验收语料 | 可复用工作区内含 `pini.toml` 的新语法演示工作区（枚举省略 `\|case`、`given` 块、空返回省略、闭包、`panic` 出口）、`pini-swift/examples` 与 `pini-bootstrap` 自有工作区 |

### 2. `pini-lsp` 既有能力与配置协议

- 能力面已覆盖：增量文本同步与保存通知、推式诊断（打开/编辑/保存即推）与拉取诊断（`textDocument/diagnostic`、`workspace/diagnostic`）、`documentSymbol`、`foldingRange`、`selectionRange`、`documentLink`、语义记号（`full` 与 `range`，图例为 20 个标准类型与 7 个标准修饰）、`hover`、`definition`、`declaration`、`typeDefinition`、`implementation`、`references`、`rename`（含 prepare）、`workspaceSymbol`、`completion`（`.` 触发、可 resolve）、`signatureHelp`（`(` 与 `,` 触发）、`inlayHint`、`codeLens`、`documentFormatting`、`documentRangeFormatting`、`onTypeFormatting`、`codeAction`、`executeCommand`（`pini.rebuildIndex`、`pini.fillTypes`、`pini.runTest`），以及多根与文件操作能力。
- 工作区根从 `initialize` 的 `workspaceFolders`、`rootUri`、`rootPath` 依次提取；`initialize` 不读取 `initializationOptions`。
- 配置在 `initialized` 后按客户端能力发起 `workspace/configuration` 请求（`items[0].section = "pini"`）；客户端声明 `workspace.configuration` 时才会拉取。回执处理兼容直接对象与数组首元素，设置对象支持 `pini` 嵌套或直接平铺，键含 `autoIndex`（缺省 `false`）、`profile`（缺省 `true`）、`cache`（缺省 `true`）、`cacheDir`（缺省空，相对工作区根或绝对路径）、`cacheEnabled`、`inlayHints`/`inlineHints`、`snippetSupport`、`diagnosticMode`、`memoryBudgetMb`；`workspace/didChangeConfiguration` 也按同一套键应用。
- 缺省 `autoIndex = false`：打开与编辑只标脏并推语法诊断，语义快照要经 `pini.rebuildIndex` 或显式开启自动索引才建立；后台索引走进程内任务与非阻塞主循环，配合磁盘缓存 `.build/lsp-cache/` 二次启动先服务已缓存包段。
- 语义记号图例全部是标准名，Zed 内置规则可直接消费，无需自定义 `semantic_token_rules.json` 才能成色。

### 3. Zed 扩展机制调研结论

- 扩展是含 `extension.toml` 的 Git 仓库；语言元数据与查询放 `languages/<语言>/`（`config.toml` 必填，查询按需），语法在 `extension.toml` 的 `[grammars.<名>]` 中按 `repository` 与不可变 `rev` 引用，本地开发可用 `file://` 指向语法仓。
- 只提供语法高亮/查询的语言扩展不需要 Rust；提供语言服务器、调试器或上下文服务器时需 Rust 代码编译为 `wasm32-wasip2`，依赖 `zed_extension_api`，在 `Extension` trait 实现 `language_server_command`、`language_server_workspace_configuration` 等回调。WASM 沙箱不能直接继承宿主文件系统与进程环境，二进制需用 `worktree.which(...)` 在 PATH 查找或用发布下载 API 落到扩展工作目录；Zed 禁止扩展捆绑语言服务器。
- 本机扩展清单与官方文档吻合：1.33.0 使用 `0.7.0` API 的扩展已可正常安装；官方文档仍以 `0.7.0` 为 crates.io 最高发布版。
- 本地开发与调试：命令面板执行 `zed: install dev extension` 选扩展目录即可加载，无需发布；同名发布版会被 dev extension 覆盖；日志看 `zed: open log`，语言服务日志看 `dev: open language server logs`，详细输出用 `zed --foreground` 起 Zed；CLI 支持 `--user-data-dir <目录>` 指定独立数据目录，可用于不污染日常配置的本地验收；项目级设置放工作区 `.zed/settings.json`。
- 语言配置项：`name`、`grammar`、`path_suffixes`、`line_comments`、`tab_size`、`hard_tabs`、`first_line_pattern`、`brackets`（含 `close`/`newline`/`not_in`）、`word_characters`、`increase_indent_pattern`、`decrease_indent_pattern`、`decrease_indent_patterns`（配 `@start.<名>` 命名捕获）、`[overrides.<scope>]` 等。
- Zed 查询文件与用途：`highlights.scm`（高亮）、`brackets.scm`（括号匹配与彩虹括号）、`outline.scm`（大纲）、`indents.scm`（自动缩进）、`injections.scm`、`overrides.scm`、`textobjects.scm`（Vim 模式文本对象）、`redactions.scm`、`runnables.scm`、`semantic_token_rules.json`（自定义语义记号样式）。**Zed 语言扩展文档没有 `folds.scm`**；折叠主线是缩进兜底与 LSP `textDocument/foldingRange`（Zed 侧由 `document_folding_ranges` 设置开启，1.33.0 实测其层级与默认值）。
- Zed 主题捕获是固定白名单：支持 `@keyword`、`@type`、`@function`、`@property`、`@variable`、`@variable.parameter`、`@variable.special`、`@constant`、`@constant.builtin`、`@number`、`@string`、`@string.escape`、`@string.special`、`@comment`、`@comment.doc`、`@embedded`、`@variant`、`@operator`、`@punctuation.bracket`、`@punctuation.delimiter` 等；**不支持** Neovim 形式的 `@comment.documentation`、`@variable.builtin`、`@string.interpolation`、`@number.float`、`@function.call`、`@function.method`。同一节点可写多个捕获作回退，Zed 从右向左取主题可用的第一个（如 `@type @variable` 先试 `@variable`，缺失再回退 `@type`）。
- 设置与二进制：用户设置位于 `lsp.<server-id>.settings`、`lsp.<server-id>.initialization_options`、`lsp.<server-id>.binary`（`path`、`arguments`、`env` 等）；扩展用 `zed_extension_api::settings::LspSettings::for_worktree(id, worktree)` 读取。`language_server_workspace_configuration` 的返回值用于应答服务端 `workspace/configuration`；`language_server_initialization_options` 对应 `initialize` 的 `initializationOptions`。
- 语义记号默认关闭，用户设置 `semantic_tokens = "combined"`（tree-sitter 叠加 LSP）或 `"full"`（仅 LSP）开启；可全局或按语言设置。
- 发布准入（`zed-industries/extensions`）：许可证须在白名单（MIT 可用）；仓库公开；用户面文本全英文；扩展 ID 唯一、kebab-case、不含 `zed` 或 `extension`；不得捆绑语言服务器；须在提交的 commit 上手动测试；PR 加子模块（HTTPS、commit 在分支上）并在顶层 `extensions.toml` 写入 `submodule` 与匹配的 `version`，运行 `pnpm sort-extensions`；每个 PR 只加/更一个扩展，最多 3 个 open，3 周内需回应维护者。

## 二、目标架构与落位

### 1. 组件划分

```text
Zed 1.33.0
├─ tree-sitter 展示层：tree-sitter-pini@<rev> + pini-zed/languages/pini/{config.toml, highlights, brackets, outline, indents}
├─ LSP 客户端 ── stdio ── pini-lsp（binary.path / PATH / 后续发布包下载）
│  ├─ 诊断：打开与编辑即推语法诊断；索引完成后语义诊断
│  ├─ 语义：hover/定义/引用/补全/签名/代码操作/重命名/工作区符号/格式化/内联提示/代码透镜
│  └─ 可选：语义记号（semantic_tokens = "combined"）、LSP 折叠范围
└─ pini-zed 扩展（WASM，zed_extension_api 0.7.0）
   ├─ 语言与语法声明：extension.toml pin 语法仓 rev；languages/pini 放 Zed 专属查询
   ├─ language_server_command：binary.path 覆盖 → PATH 查找 → 可操作错误提示
   └─ language_server_workspace_configuration：注入默认 autoIndex/profile/cache，合并用户 pini 设置
```

### 2. 独立扩展仓与清单

- 新建独立仓 `pini-zed`（建议 `https://github.com/pini-lang/pini-zed`），与 `pini.nvim`、`tree-sitter-pini` 平级，不放进既有仓；扩展 ID 用 `pini`，显示名 `Pini`，许可证 MIT。
- 仓库结构：
  ```text
  pini-zed/
    extension.toml
    Cargo.toml
    LICENSE
    README.md                 # 面向用户英文说明：安装、PATH/二进制覆盖、设置、开发与卸载
    src/lib.rs                # WASM 适配器：命令解析、配置归一化、二进制定位
    languages/pini/
      config.toml
      highlights.scm
      brackets.scm
      outline.scm
      indents.scm
    tests/                    # 查询捕获夹具、配置归一化单测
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
  repository = "https://github.com/pini-lang/pini-zed"
  authors = ["The Pini Project Contributors"]

  [grammars.pini]
  repository = "https://github.com/pini-lang/tree-sitter-pini"
  rev = "eabdf13ffdc0021dff76253061617a7b87d60fd1"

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
| 关键字与运算符 | `@keyword` / `@operator` | 原样 |
| 布尔、`nil` | `@constant.builtin` | 原样 |
| `self` | `@variable.builtin` | `@variable.special` |
| 注释与文档注释 | `@comment` / `@comment.documentation`（`#` 行） | `@comment` / `@comment.doc`（保留 `#match?` 谓词） |
| 字符串与插值 | `@string` / `@string.interpolation` | `@string` / `@string.special`（观感不佳再试 `@embedded`） |
| 数字 | `@number` / `@number.float` | `@number` |
| 类型名与声明名 | `@type` | 原样 |
| 函数、方法与调用 | `@function` / `@function.method` / `@function.call` | `@function` |
| 字段、成员、标签 | `@property` | 原样 |
| 参数、变量、捕获名 | `@variable.parameter` / `@variable` | 原样 |
| 枚举项与用例 | `@constant` | 多重捕获 `@constant @variant`（优先 `@variant`，缺题材回退 `@constant`） |
| 标点 | `@punctuation.bracket` / `@punctuation.delimiter` | 原样 |

**查询文件分工**：

| 文件 | 内容 | 要点 |
| --- | --- | --- |
| `config.toml` | 语言元数据与编辑器行为 | `name = "Pini"`、`grammar = "pini"`、`path_suffixes = ["pini"]`、`tab_size = 4`、`hard_tabs = false`、`line_comments = ["; ", "# "]`（若双前缀使切换注释行为不符预期再收敛为 `["; "]`）、`brackets` 配 `()`/`[]`/`{}`；`increase_indent_pattern`/`decrease_indent_patterns` 作为语法缩进的兜底，按 1.33.0 实测调准 |
| `highlights.scm` | 语法高亮 | 按上表改写；保留文档注释谓词与变量/字段/参数区分；用 `dev: open highlights tree view` 核对代表性节点 |
| `brackets.scm` | 括号匹配与彩虹括号 | `("(" @open ")" @close)`、`[]`、`{}` 成对；泛型尖括号用 `(generic_parameters "<" @open ">" @close)` 与 `(type_arguments "<" @open ">" @close)` 限定，不把比较运算符 `</>` 当括号 |
| `outline.scm` | 大纲条目 | `function_declaration`、`method_declaration`、`struct_declaration`、`object_declaration`、`enum_declaration`、`trait_declaration`、`impl_block`、`given_block` 的 `name` 配 `@name` 与整节点 `@item`；`field_declaration`、`variant_declaration` 及 `import_block`/`export_block`/`foreign_block` 的 `block_name` 也入大纲；局部变量不入大纲；必要时用字面关键字 `@context` 补种类标签 |
| `indents.scm` | 自动缩进 | 把 Neovim 的 `@indent.begin`/`@indent.end`/`@indent.dedent` 改写为 Zed 的 `@indent`/`@start`/`@end`/`@outdent`；候选节点为 `block`、声明块（struct/object/enum/trait/impl/given）、函数/方法/lambda、控制流块（if/while/for/match/case/unroll/defer）；`case_clause` 对齐用 `@start.case` 配 `decrease_indent_patterns`（`elif`/`else` 用 `@start.if` 命名块）；验收覆盖回车续行、`case`/`elif`/`else` 对齐与反缩进 |
| `folds.scm` | 不提供 | Zed 文档无此查询；折叠由缩进兜底与 LSP `foldingRange` 提供，验收时测 `document_folding_ranges` 开启与关闭两条路径 |
| 可选后续 | `textobjects.scm`（Vim 模式）、`overrides.scm`、`runnables.scm`、`redactions.scm` | 首版不做；`semantic_token_rules.json` 因图例全标准名也无需提供 |

四类查询草案已用本机 `tree-sitter query`（0.27.3）在演示工作区试编译通过；最终捕获与缩进表现以 Zed 1.33.0 实机验收为准。

### 4. 语言服务适配设计

- 二进制定位顺序：
  1. `LspSettings::for_worktree("pini-lsp", worktree)` 的 `binary.path` 非空时直接采用，并透传 `binary.arguments` 与 `binary.env`；本地开发把路径指向 `pini-bootstrap/.build/release/bin/pini-lsp` 或安装前缀的 `bin/pini-lsp`。
  2. 否则用 `worktree.which("pini-lsp")` 从 PATH 查找；经 `tools/install.sh` 安装并加入 PATH 的用户走这一路。
  3. 都没有时返回可操作错误，提示用 `tools/install.sh --prefix` 安装并把 `bin/` 加入 PATH，或在 `lsp.pini-lsp.binary.path` 指定路径（并说明需保留 `bin/`、`lib/`、`stdlib/` 同前缀布局）。
- 启动命令：`command` 取上述路径，`args` 透传用户参数或空数组（`pini-lsp` 缺省即 stdio，不依赖 `--stdio`），`env` 合并 `worktree.shell_env()` 与用户 `binary.env`。
- 工作区配置：实现 `language_server_workspace_configuration`，读取 `LspSettings.settings`；把用户对象归一化为规范形态 `{ "pini": { ... } }`（用户既可写 `settings.pini.*`，也可直接平铺在 `settings` 下），与扩展默认值深合并：默认 `autoIndex = true`、`profile = true`、`cache = true`、`cacheDir = ""`，其余键透传（用户显式值覆盖默认）。返回规范嵌套形态可同时适配 Zed 按 section 提取与直接传回整对象的两种应答处理。`language_server_initialization_options` 不承担配置职责（`pini-lsp` 的 `initialize` 不读该字段），仅按需透传用户值。
- 默认开启 `autoIndex` 的理由：Zed 没有通用面板执行自定义 `workspace/executeCommand`（`pini.rebuildIndex` 无手动入口），不开启时悬停/跳转/补全等语义能力只会长期降级；`pini-lsp` 的索引在后台非阻塞运行、有进度上报与磁盘缓存。README 需写明用户可设 `autoIndex = false` 关闭并说明重启语言服务后生效；配置修改是否即时生效以 1.33.0 实测为准（服务端另支持 `workspace/didChangeConfiguration`，扩展是否收到该通知需验证）。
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
        "semantic_tokens": "combined"
      }
    }
  }
  ```
- 分发策略：首版不实现 GitHub release 自动下载，扩展不捆绑任何二进制；待在 `pini-bootstrap` 发布矩阵补齐平台资产后再评估下载增强（当前只有 Linux x86_64 包，本机 macOS arm64 与 Windows 无资产；三元组由 `seed-bin-check.py` 规则生成，如 `linux-x86_64`、`arm64-apple-macosx`）。下载增强启用时走 `latest_github_release` + 对应 `pini-<三元组>.tar.gz`（`GzipTar`），解压后保留 `<目录>/bin/pini-lsp` 与 `lib/`、`stdlib/` 相对布局，并调 `make_file_executable`。

### 5. 服务能力与 Zed 对照

| 能力 | `pini-lsp` 现状 | Zed 侧对接与验收要点 |
| --- | --- | --- |
| 诊断 | 打开/编辑/保存推语法诊断；支持拉取诊断与工作区诊断 | 以推式诊断为主验收（打开即见语法诊断、编辑后刷新）；Zed 是否走拉取通道按实测记录，不依赖拉取才能用 |
| 导航与信息 | hover、definition、declaration、typeDefinition、implementation、references、documentSymbol、workspaceSymbol | 逐项在 Zed 1.33 实测命令；不可用的子项按 Zed 客户端能力留档，不改服务端语义 |
| 补全与签名 | completion（`.` 触发、可 resolve）、signatureHelp（`(`、`,` 触发） | 验收触发字符、补全文档与签名参数提示 |
| 编辑类 | rename（prepare）、codeAction、formatting/rangeFormatting/onTypeFormatting | 验收 F2 重命名、代码操作、保存格式化与选区格式化；保存格式化走 `formatter = "language_server"` + `format_on_save = "on"` |
| 内联提示与代码透镜 | inlayHint、codeLens（含 `pini.fillTypes`/`pini.runTest` 命令） | 验收是否显示与命令能否执行；`pini.rebuildIndex` 无通用 UI，靠默认 `autoIndex` |
| 语义记号 | 标准图例 `full` + `range`，不声明 delta | Zed 默认关闭；开启 `semantic_tokens = "combined"` 后验收标识符分类，与 tree-sitter 叠加无闪退 |
| 折叠 | `foldingRangeProvider`，按语法块返回范围 | 通过 Zed `document_folding_ranges` 开启验证 LSP 折叠范围；关闭时确认缩进折叠兜底可用 |
| 文件与工作区事件 | 工作区文件夹动态变更、文件操作事件、`workspace/didChangeWatchedFiles` 动态登记 | Zed 客户端声明与注册能力按实测；至少保证保存触发标脏与语义刷新，外部改文件后的刷新按实测记录 |

## 三、分批实施

| 主题 | 内容 | 验收 | 状态 |
| --- | --- | --- | --- |
| 扩展骨架 | 准备 rustup 工具链与 `wasm32-wasip2` 目标（必要时设 `WASI_SDK_PATH`）；新建 `pini-zed` 仓与 `extension.toml`、`Cargo.toml`、最小 `src/lib.rs`、MIT `LICENSE`、`languages/pini/config.toml` 与语法 rev pin；用独立 `--user-data-dir` 安装 dev extension | dev extension 编译加载成功；`.pini` 自动识别为 Pini；语法解析无 ERROR；Zed 日志无加载/查询错误 | 未开始 |
| 查询层 | 按捕获映射写 `highlights.scm`，补 `brackets.scm`、`outline.scm`、`indents.scm`；补 `config.toml` 的注释、括号与缩进兜底项 | 代表性语法（37 关键字、`given`、`\|case`、文档注释、插值、枚举载荷、字面量）高亮正确；括号匹配含泛型参数；大纲列出声明与成员；缩进与 `case`/`elif`/`else` 对齐正常；四查询在演示工作区与全量合法语料上无查询编译错误 | 未开始 |
| 服务适配 | 实现 `language_server_command`、`language_server_workspace_configuration`、`language_ids`；二进制 `binary.path → PATH → 错误提示` 顺序；设置归一化与默认合并；README 写本地路径覆盖、安装与配置示例 | Zed 1.33 能起 `pini-lsp`，语言服务日志显示初始化与 `workspace/configuration` 应答；`binary.path` 指向构建树与 PATH 指向安装前缀两种方式均生效；默认 `autoIndex` 启动后台索引，用户关闭后不再自动索引；日志无未处理错误 | 未开始 |
| 语义验收 | 在演示工作区、`pini-swift/examples` 与 `pini-bootstrap` 工作区跑诊断、导航、补全、签名、重命名、代码操作、格式化、符号、内联提示、语义记号与折叠；记录实测结果 | 打开/编辑后语法诊断即时出现且语义诊断在索引后可用；上表能力逐项标记通过/不支持并记录证据；二次打开命中磁盘缓存；多根与独立文件不崩；日志无异常 | 未开始 |
| 门禁建设 | 扩展仓 CI：`cargo fmt --check`、`cargo build --release --target wasm32-wasip2`、纯函数单测（配置归一化、路径/平台映射）、捕获白名单检查、`tree-sitter query` 夹具与语料检查、语法 rev 与查询一致性检查；跨仓更新清单 | CI 在 Linux 通过；本地脚本一条命令复跑查询与白名单；`tree-sitter-pini` 升 rev 时按清单同步扩展并过门禁 | 未开始 |
| 上架发布 | 补齐英文 README、许可证与版本 `0.1.0`；核对注册表无同名扩展；按准入要求向 `zed-industries/extensions` 提子模块与 `extensions.toml` 条目 PR 并跑 `pnpm sort-extensions` | PR 合规（单一扩展、版本与提交 commit 一致、commit 在分支、HTTPS 子模块、英文用户面、MIT 许可）；合并后注册表可安装；未合并时材料留档待跟 | 未开始 |
| 分发增强 | 视需要扩展 `pini-bootstrap` 发布矩阵（macOS arm64/x86_64、Linux arm64、Windows 等）并实现 release 自动下载、三元组映射、完整性校验与状态上报 | 有资产的平台可一键安装并由 Zed 自动管理版本；无资产平台给出与 PATH/二进制覆盖一致的清晰提示 | 未开始（按需） |
| 查询增强 | `textobjects.scm`（Vim 模式 text objects）、`overrides.scm`、`runnables.scm`（`main` 与 `\|test` 运行入口）、`redactions.scm`、`semantic_token_rules.json` | 按用户需求单独立项，分别验收 Vim 模式文本对象、注释/字符串作用域与运行按钮 | 未开始（按需） |

依赖顺序：扩展骨架 → 查询层 → 服务适配 → 语义验收 → 门禁建设 → 上架发布；分发增强与查询增强按需排在语义验收之后，不阻塞本地可用与注册表首版。

## 四、本地验收会话与判据

本地会话：用 `zed --user-data-dir /tmp/zed-pini-dev` 启动隔离资料目录，命令面板执行 `zed: install dev extension` 选择 `pini-zed` 目录；打开演示工作区或 `pini-bootstrap` 工作区；用 `dev: open language server logs` 与 `zed: open log` 核对加载与语言服务日志；改动扩展或查询后重装 dev extension（或重启 Zed）再复验；卸载在扩展页移除 dev extension 并删除源码目录即可，不影响日常资料目录。

| 判据 | 目标与核对方式 |
| --- | --- |
| 文件类型与解析 | `.pini` 自动识别为 Pini；语法仓 pin 的 rev 在 450 个合法文件上无 ERROR；扩展侧查询无编译/运行时错误 |
| 展示层 | 关键词、类型、函数、字段、枚举用例、文档注释、插值、字面量与运算符着色符合映射；括号匹配含泛型尖括号；大纲层级正确；回车缩进与子句对齐正常；切换注释可用 |
| 语言服务附着 | 通过 `binary.path` 指向 `.build/release/bin/pini-lsp` 与 PATH 指向 `tools/install.sh` 安装前缀两种路径均可附着；根目录正确识别 `pini.toml` 工作区；独立 `.pini` 文件走单文件通道不崩 |
| 配置 | 未写设置时默认 `autoIndex = true` 自动启动后台索引并在完成后可用语义能力；显式 `autoIndex = false` 后不自动索引；`cache`/`cacheDir`/`profile` 覆盖生效（以服务端行为或日志为证）；设置变更后的生效时机记录在验收读数 |
| 诊断 | 打开与编辑后语法诊断出现为目标 ≤1 s（演示工作区与自举工作区各测）；索引完成后语义诊断补出；错误示例与合法示例对照无漏报/误报新类别 |
| 语义能力 | 悬停、定义、引用、补全、签名帮助、重命名、代码操作、格式化、文档符号、工作区符号、内联提示、代码透镜逐项核对并记录通过/受限；语义记号在 `combined` 下叠加正常；`document_folding_ranges` 开启时 LSP 折叠范围正确、关闭时缩进折叠可用 |
| 工作区形态 | 演示工作区、自举工作区、独立单文件与多根（可选）均能附着；外部改文件后经保存/重建刷新语义结果符合服务端既有行为 |
| 隔离与文档 | 验收全程使用独立 `--user-data-dir`；README 覆盖安装（PATH/二进制覆盖）、设置、语义记号与折叠开启、dev extension 安装与卸载、常见故障（找不到 `pini-lsp`、缺运行时库、parser 编译失败、日志位置） |
| 上架材料 | MIT 许可证、英文 README、ID `pini`、版本与子模块 commit 对齐、单 PR 单扩展；提交前在目标 commit 手动跑完验收表 |

## 五、风险与待决项

| 风险 | 处置 |
| --- | --- |
| 本机 rustc 为 x86_64-apple-darwin 且无 rustup/`wasm32-wasip2`，Zed 编译 dev extension 会失败 | 扩展骨架先装 rustup 原生工具链并加 `wasm32-wasip2`（或提供 Zed 可用的 Rust 安装）；wasi-sdk 交给 Zed 自动下载，受限环境用 `WASI_SDK_PATH`；在 1.33.0 上先跑通空扩展再写业务 |
| Zed 对 `workspace/configuration` 的应答封装（按 section 取子对象或整对象返回）与预期不符 | 扩展统一返回规范 `{ "pini": { ... } }`，`pini-lsp` 已兼容直接对象、数组首元素与嵌套 `pini` 三种形态；验收以语言服务日志与实际 `autoIndex` 行为验证；若 Zed 不声明 `workspace.configuration`，只在 `pini-bootstrap/lsp` 与服务端能力匹配处补兼容并加测试，不另开第二套配置路径 |
| Zed 1.33 对 `pini-lsp` 的部分能力可能不支持或展示受限（拉取诊断、折叠范围、语义记号、代码透镜、内联提示、文件监视动态登记等） | 推式诊断与跳转/补全等核心路径先验收；逐项记录实际支持度，不支持项按 Zed 客户端能力留档，不为适配 Zed 改写服务端语义；评审以可用性与无不必要改服务端为准 |
| Zed 查询捕获名不在主题白名单或与 Neovim 漂移 | 捕获白名单写进门禁脚本；Zed 专属查询独立维护；语法仓 rev 与查询同轮更新；代表性捕获夹具覆盖 37 关键字、`given`、新枚举写法、文档注释、插值、枚举载荷与运算符 |
| 语法生成物 ABI 与 Zed 内置 tree-sitter 运行时或 wasi-sdk 编译不兼容 | 扩展骨架即用现有 rev 安装 dev extension 验证编译与加载；若失败，在 `tree-sitter-pini` 侧检查生成 CLI 版本与 ABI，跨仓同轮处理，不在扩展侧自带解析器副本 |
| 既有发布包覆盖不了 macOS/Windows，自动下载不可用 | 首版只走 `binary.path` 与 PATH 查找并在错误提示/README 给出安装路径；自动下载列作「分发增强」，先补发布矩阵再启用；不捆绑语言服务器以满足上架前提 |
| 默认 `autoIndex = true` 在自举仓规模下冷索引约 29 s、峰值内存约 520 MB | 服务端后台非阻塞且已有磁盘缓存；扩展默认开启换开箱语义可用，README 明示关闭方式；语义验收记录冷/热表现，若交互不可接受再评估默认值与更轻的显式触发入口 |
| 中文关键字与语法仓关键字表边界（`grammar.js` 仅英文关键字，与 Neovim 现状一致） | 首版保持与 Neovim 相同的语法边界，不扩大范围；若后续要支持中文关键字，先在 `tree-sitter-pini` 改语法并重生成，再同轮升扩展 rev 与查询 |
| 上架审核与维护成本：英文文案、许可证、ID、PR 规则、3 周响应、同名扩展占用 | 上架发布前逐条对照准入清单并先查注册表；PR 前在目标 commit 完成验收；未合并期间保留本地 dev extension 与 README 自装路径 |
| 验收污染个人 Zed 配置不期望的改动 | 全程用 `zed --user-data-dir` 隔离资料目录；工作区级参数放 `.zed/settings.json`（不写用户全局）；文档给出 dev extension 卸载与临时目录清理步骤 |

待决项：

- 扩展仓归属与维护者：建议放 `pini-lang` 组织并沿用项目贡献者；发布 PR 操作人按实际维护者确定。
- 分发增强的优先级：是否投入补 macOS/Windows 发布包与自动下载，待本地验收后按需求排期。
- `line_comments` 是否保留 `# ` 文档注释前缀、`document_folding_ranges` 在 1.33 的实际层级与默认值、缩进查询与行模式兜底的最终组合，均在查询层与语义验收实测后定稿。
- 是否把工作区级 `.zed/settings.json` 模板纳入示例或仓库文档，待用户使用方式明确后再定。

## 六、调研依据与已确认决策

调研依据：Zed 官方文档 Language Extensions、Developing Extensions、Configuring Supported Languages、Semantic Tokens、Extension Publishing Prerequisites 与 Publishing Guide；`zed_extension_api 0.7.0` API 文档；本机 Zed 1.33.0 已装扩展清单与查询文件；本仓 `tree-sitter-pini` 语法/查询与 `pini-bootstrap` 的 LSP 能力、配置、安装与发布脚本。

已确认决策：

- 采用独立扩展仓 `pini-zed`（扩展 ID `pini`、名称 `Pini`、MIT 许可），不改用仅靠用户自写 LSP 配置的路线，也不把 Zed 适配塞进 `pini.nvim` 或 `tree-sitter-pini`。
- 扩展使用 `zed_extension_api 0.7.0`、`wasm32-wasip2`；语法按 `extension.toml` 的 commit SHA 锁定；查询放扩展仓 `languages/pini/` 并按 Zed 白名单重写，不复用 Neovim 查询文件。
- 查询范围首版为高亮、括号、大纲、缩进四类与语言配置；不提供 `folds.scm`，折叠走缩进兜底与 LSP 折叠范围；语义记号靠 Zed `semantic_tokens = "combined"` 开启，图例全标准名，不额外造语义记号规则。
- 二进制定位顺序为 `binary.path` 覆盖 → PATH 查找 → 可操作错误；首版不捆绑、不自动下载语言服务，自动下载留待发布矩阵补齐后作为分发增强。
- 扩展向服务端注入默认工作区配置 `autoIndex = true`、`profile = true`、`cache = true`，并归一化合并用户 `pini` 设置；不依赖 `initializationOptions`；配置与二进制路径支持工作区 `.zed/settings.json`，本地验收用 `--user-data-dir` 隔离。
- 先完成本地 dev extension 验收与扩展仓门禁，再按 `zed-industries/extensions` 准入提交发布 PR；上架材料须英文、MIT、ID 不含 `zed`/`extension`、版本与子模块 commit 对齐。
