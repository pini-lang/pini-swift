# 自举 LSP 在 Neovim 流畅使用调研与后续计划（2026-12-16）

判据一句话：让 `pini-lsp` 在 Neovim 0.13 中打开工作区即可用（语法诊断即时、语法高亮/折叠/缩进本地化），并把自举仓自身规模下的语义首屏从分钟级压到可交互的秒级、单文件编辑后的语义刷新压到亚秒级，冷启动有缓存可复用、后台索引不阻塞编辑。

本件为实施计划；已落地内容作为现况基线，未收批次的实施要点与验收见「分批实施」。

## 一、现状与瓶颈

以下为当前自举仓与编辑器侧现况，详细读数见 `readings/` 下对应读数件。

- 协议层与单文件展示层已就绪：握手约 6–11 ms，打开到语法诊断约 26–34 ms；语法仓 `tree-sitter-pini` 的合法语料无 ERROR 门禁覆盖 413 个文件，Neovim 插件仓 `pini.nvim` 已提供文件类型、高亮/折叠/缩进查询、语义高亮开关与 Linux 文件监视兜底。
- 语义快照不再自动重建：打开、编辑、保存、关闭与文件监视事件只标脏并推语法诊断；全量索引是显式任务，未就绪或脏期间语义请求在 1 ms 内降级为空结果，自举仓打开不再冻结。
- 内存缓存已收口：语义刷新改走分段装配与包级缓存，未改包复用包段、出现表切片与诊断切片；磁盘单元缓存扩展记号与旁路注释并复用合成标准库单元，进程内按内容键保留已装载单元；`PackageSummary` 增加声明级失效键，出现目标改用稳定符号键，出现表扫描按单元局部范围与一次性声明位标记收窄。自举仓读数见 `readings/2026-12-16-lsp-memory-cache.md`：冷索引约 126.0 s、编辑后重建约 23.5 s；峰值 RSS 约 1.07 GB / 1.18 GB，常驻 RSS 约 1.07 GB / 1.18 GB；编辑轮语义装配只重算改动包，出现表索引由约 248 s 降到 1.6 s，冷索引出现表索引由约 245 s 降到 17.5 s。
- 语义层接口已收口：`packages/semantics` 具备包级导出摘要（`PackageSummary`，含源摘要、标准库摘要、依赖接口摘要、规范声明面与声明级失效键）、分段装配入口（`assemblePackages`/`assembleFresh`，按源摘要与依赖接口摘要复用包段、按受污链重算改动包及传递依赖方）与稳定符号键、类型池结构指纹/闭包/跨快照映射；函数体与局部变量不进接口摘要，检查口径不变。driver 用例覆盖同语料新旧通道诊断逐条一致、误差样例一致、单包体改写只重算本包、签名改动连带依赖方与带标准库泛型算法的真实夹具一致；LSP 用例覆盖增量通道与整工作区新通道诊断一致。
- 编辑器接入已收口：插件仓具备 `:checkhealth pini`、语料级 headless Neovim 冒烟（413 个合法文件，耗时 1.6–2.8 s、预算 120 s）、索引交互防重入/超时/失败提示、`LspProgress` 状态栏钩子、Linux 原生容器监视验证与 `upstream/` 收录材料；插件 CI 以最新环境 Neovim 0.13.0 为基线；上游收录受语法仓 upstream workflows 补齐与 `nvim-lspconfig` 准入条件约束。

## 二、调研结论

### 1. Neovim 0.13 侧可借力点

以下按本机 Neovim 0.13.0 运行时源码核对：

- 内置 LSP 默认开启增量同步（`flags.allow_incremental_sync` 缺省为真）与 150ms `didChange` 防抖（`flags.debounce_text_changes` 缺省 150ms）。两者都是客户端配置项，服务端不能替客户端调大防抖；服务端自身的 250ms 建快照去抖是另一层，需单独调整。
- 语义高亮的实际请求行为：服务器声明 `range` 且尚无全量结果时，内置高亮器会先发一次 `textDocument/semanticTokens/range`（可视区外扩），但同一入口同时会发 `textDocument/semanticTokens/full`（声明 delta 时改发 `/full/delta`）；每次 `didOpen`/`didChange` 后都会再发一次 full 或 delta，只有拿到全量结果后继续滚动才只发 range。服务端当前 `semanticTokensProvider` 声明 `full` 与 `range`、不声明 delta，故打开与每次变更后内置客户端发的是 `full`。因此「让客户端优先只发 `/range`」对内置客户端不成立。若以 tree-sitter 高亮为主，需在 `LspAttach` 清空 `server_capabilities.semanticTokensProvider`，或用 `vim.lsp.semantic_tokens.enable(false)` 关闭；服务端保留语义高亮时，应维持现在的语法层直出，不触碰语义快照。
- 拉取式诊断：客户端支持 `textDocument/diagnostic` 时，0.13 在挂载后自动启用按文档拉取，`didOpen`/`didChange` 后只对可见缓冲区发 `textDocument/diagnostic` 并带 `previousResultId`；`workspace/diagnostic` 只在服务器发 `workspace/diagnostic/refresh` 或显式调用命令时发起，不随编辑自动全仓拉取。服务器当前已声明拉取能力并实现结果编号，但 `diagnosticProvider` 未声明 `workDoneProgress`，拉取处理内部会同步重建快照，接入 0.13 后该阻塞路径会被自动触发。
- tree-sitter：核心提供 `vim.treesitter.start()` 高亮与 `vim.treesitter.foldexpr()` 折叠；`indentexpr` 与 `locals.scm` 的落地由 nvim-treesitter main 分支提供，main 要求 Neovim 0.12+、tree-sitter-cli 0.26.1+，不支持懒加载。增量选区与文本对象来自 nvim-treesitter-textobjects，属可选增强。本机 Neovim 为 0.13.0，满足要求；本机 tree-sitter-cli 为 0.27.3，满足要求。自行随仓库编 `parser/pini.so` 则只须与本机 libtree-sitter ABI 对齐。
- 配置形态：0.13 可用 `vim.lsp.config("pini-lsp", {...})` 加 `vim.lsp.enable("pini-lsp")`，`root_markers = { "pini.toml" }`；`.pini` 需 ftdetect 注册文件类型。
- 文件监视：0.13 的内置客户端仅在 macOS/Windows 声明 `workspace.didChangeWatchedFiles.dynamicRegistration`（Linux 不声明），登记后以 100ms 队列合并事件；macOS/Windows 无需额外 autocmd 补发，只有 Linux 才需要 Neovim 插件仓兜底。仓内目前没有编辑器插件，兜底脚本落在新建的 Neovim 插件仓（见「接入与分发」）。
- 进度：0.13 消费 `$/progress` 并提供 `LspProgress` 事件与状态栏接入；当前服务器没有发出任何进度创建请求或进度通知。

### 2. 主流语言服务器的缓存与增量实践

| 实现 | 关键做法与公开读数 | 对本项目的含义 |
| --- | --- | --- |
| gopls | 独立编译加文件缓存：每包导出数据、声明类型、交叉引用索引、方法集与序列化诊断落盘；导入摘要不变即剪枝，下游不重算；内存占用只与打开包及直接导入成正比（Go 官方博客说明）。x/tools 基准提交读数：常驻内存 432M 降至 50M（-88.5%），热启动 3.84 s 降至 1.33 s（-65.5%）；代价是磁盘索引让引用查询由 9.7 ms 升至 24.3 ms、实现查询由 4.0 ms 升至 60.2 ms，后续用内存解码缓存把引用查询耗时降约 34%。 | 内存与工作区规模脱钩靠的是打散全局指针图、按包保存可序列化摘要；磁盘索引不能直接当热查询数据源，热路径要保留内存解码结果。本仓类型池、符号表、解析表下标都是全局的，照搬前先要有稳定符号身份与映射。 |
| rust-analyzer | Salsa 查询式增量：输入带修订号，派生查询按依赖记忆化，重算结果与旧值相同则回退（backdating）阻断下游传播；durability 把标准库输入标高持久、工作区输入标低持久，改本地文件时跳过整段标准库查询子图（官方博客读数约 300 ms/次）。 | 包级缓存的失效键就是持久边界：依赖接口摘要不变就不向下游传播；标准库可视为高持久输入，不随工作区编辑失效。 |
| clangd | 后台索引默认开启：工作线程按编译单元建索引，按文件分片写 `<根>/.cache/clangd/index`（无项目根回退用户缓存目录）；`boostRelated` 优先索引与已打开文件相关的单元；重建按首批单元、每 100 个单元、队列空闲三类时机触发；已打开文件由内存动态索引覆盖；索引进度经 `window/workDoneProgress/create` 与 `$/progress` 上报百分比。 | 先打开文件所在包、再其余包、按包分片落盘、进度可见都有成熟先例；本语言单线程无线程，后台化只能走单元步进或子进程索引两条路线。 |
| sourcekit-lsp | 传输连接串行保序，不依赖会乱序的并发原语；上层按文档依赖追踪决定请求并发与自动取消；后台索引共享进程级调度器，编辑器触发任务按核数并发、后台索引按核数百分比限流，用文件修改时间记录已索引状态；进度同样走 workDoneProgress。 | 单线程天然保序，可省掉传输层并发设计；依赖追踪在本项目可简化为「快照版本加待办队列，过期结果丢弃」。 |

### 3. tree-sitter 能做什么、不能做什么

- 能做：单文件增量解析、语法高亮、折叠、缩进、选区/文本对象、局部变量标记；由编辑器本地完成，不受语义索引慢影响。
- 不能做：类型检查、跨文件引用/跳转/重命名、诊断、补全与签名帮助；这些仍由 `pini-lsp` 负责。
- 本语言缩进敏感，tree-sitter 需写外部扫描器产出 `INDENT`/`DEDENT`/`NEWLINE`，并序列化扫描器状态以支持增量重解析。
- 外部扫描器的实践要点（tree-sitter 官方 External Scanners 文档与 tree-sitter-python 源码）：
  - 必须实现 `create`/`destroy`/`serialize`/`deserialize`/`scan` 五个固定回调，`scanner.c` 中 token 枚举顺序与 `grammar` 的 `externals` 数组一致。
  - `serialize` 要把完整扫描器状态写进固定大小缓冲，上限常量 `TREE_SITTER_SERIALIZATION_BUFFER_SIZE` 为 1024 字节；反序列化须完整恢复，否则增量重解析会错位。
  - tree-sitter-python 的扫描器维护缩进栈、括号深度与字符串定界栈；把注释等也声明为外部符号，使扫描器在解析器不期待任何外部符号时仍被调用，错误恢复时可主动补发 `DEDENT`。其缩进栈序列化在深缩进叠加未闭合字符串时曾越过 1024 字节上限触发越界（tree-sitter-python issue #350），说明缩进栈必须压缩编码并显式守住缓冲上限。
  - 树无 ERROR 不代表缩进合法：tree-sitter-python 对越级缩进、不匹配反缩进、空块可给出无 ERROR 的树，而参考实现拒绝。故 tree-sitter 只作展示层，不作语义判据。
  - Pini 的 `;` 行注释、`#` 文档注释、括号内跨行、块携带 `(` 判定与未闭合字符串都要进入扫描器状态；缩进栈可按宽度增量存字节，超限时走保守退化而不是越界。

### 4. 本仓可行性核查

#### 协议与调度现状

- 主循环每 25 ms 轮询标准输入（`stdioReadLine(8192, 25)`），无输入时调用 `serviceWorkspaceAt`；脏标记满 250 ms 调一次 `refreshWorkspace` 同步跑完，期间不读输入，`$/cancelRequest` 也读不到（只在消息分派入口检查已取消编号表）。要让取消与进度在索引期间生效，必须把重建拆成可返回主循环的步骤或移出当前进程。
- `didOpen`/`didChange`/`didSave` 只标脏并推单文件语法快照诊断，当前 25 ms 路径成立；语义类请求（悬停、跳转、补全、格式、拉取诊断、工作区命令）都在入口调用 `ensureWorkspace`，快照脏或未就绪即同步重建。因此「打开即可编辑」只覆盖语法与语法层能力；要让语义请求不冻结，必须在快照未就绪时改为快速降级返回，而不是等待重建。`initialize` 同样标脏，`didClose`、工作区文件夹变更、文件监视与文件操作事件也走同一标脏入口。
- 语义高亮的 full 与 range 处理只读文档语法快照，不触发工作区重建；不需要把它当语义层负担。
- 能力表已声明语义高亮（`full` 加 `range`，不声明 delta）与拉取诊断（跨文件依赖与工作区诊断，未声明 `workDoneProgress`）；文件监视不在静态能力表，而是 `initialized` 后按客户端 `workspace.didChangeWatchedFiles.dynamicRegistration` 发出 `client/registerCapability` 动态登记（`**/*.pini` 与清单 `pini.toml`）。没有任何 `$/progress` 或 `window/workDoneProgress/create` 实现，进度属新增。
- 拉取诊断的两个入口内部都调用 `ensureWorkspace`，Neovim 自动按文档拉取时会同步阻塞；`workspace/diagnostic` 一次返回全部报告，未使用部分结果令牌。LSP 3.17 没有「计算中」报告类型，计划里「返回计算中状态」应改为快速返回语法结果，或用 `$/progress` 加 `partialResultToken` 流式回部分结果。

#### 快照内存与释放

- `refreshWorkspace` 入口置未就绪后，先经 `module_loader.loadWorkspaceGrouped` 全量重装，再逐单元 `syntax.lexText` 重取记号与旁路注释，随后整套跑注册、类型解析、成员环境、表达式填表、泛型实例、体检查、诊断与出现表重建。旧 `state.units`/`env`/`types`/`diagnostics` 直到函数末尾才被覆盖，重建全程旧结构仍在，峰值同时包含旧新两套与中间临时表。重建开始时先清掉可弃旧字段、每阶段结束立即丢弃中间产物是可行快赢；但这不是引用残留型泄漏，末尾置空收效有限。
- 已有可复用的磁盘单元缓存：`packages/module-loader` 的 `workspaceUnitCache` 位于 `<根>/.build/<profile>/units`，键为 `sha256(缓存身份 + 归一文)`，经 `syntax.encodeUnitPayload`/`decodeUnitPayload` 存语法树、词法段、展开诊断等，身份含编译器版本与 `unitCacheVersion`，且已在 `loadWorkspaceGrouped` 路径生效（本机 `.build/release/units` 约 55 MB）。这覆盖了计划中文件缓存的解析与语法部分；缺口是 LSP 仍需的记号与旁路注释表、内存 LRU，以及当前刷新无条件重跑一遍 `syntax.lexText` 的重复劳动。
- 该单元缓存写入直接用 `writeFile`、读取靠格式版本与容量头拒绝截断文件，是「非原子写加校验自愈」的既有先例。

#### 包缓存与语义层接缝

- 现有语义入口都是整工作区口径：`registerPackages(Array<PackageUnits>)` 按包注册后并成一张全局符号表；`resolvePackage(units, table)`、`makeMemberEnv(units, table, types)`、`fillExprTypes(env, units)`、`instantiateGenerics(env, units, fill)` 都以全量单元数组为参数，没有接受「依赖包预计算接口」的参数或分段入口。
- 符号身份 `S<符号表下标>`、局部 `L<单元下标>:<偏移>`、类型池下标都随全量装配变化；跨快照缓存必须先有稳定身份（如包名加限定名）或重建映射，否则引用、重命名、类型指向会错位。
- 接口文本生成在 `packages/semantics/src/api/interface.pini`（`interfaceText`/`interfaceRecord`，输入为单元与 `MemberEnv`），由 `packages/driver` 写为 `.build/<profile>/interfaces.toml` 与 `packages/<包>/interface.api.txt`，`packages/package` 负责记录格式与读写。文本只有公开声明名、`sig` 函数签名行与名义类型 `layout` 槽/用例行（面向接口漂移与 ABI），没有完整类型表、成员表、实例表，也不能回灌装配，不能直接当作语义层可消费的依赖接口。
- 结论：包缓存无法只靠 LSP 层包装完成，必须给 `packages/semantics` 增加包级接口注入或分段推进入口，或者把包摘要做成可序列化、可回灌的形态。这是内存缓存与目标读数的前置改造，影响范围超出 `lsp/` 包；语义层改造已确认授权，「语义层接口」批次列在内存缓存之前。

#### 磁盘缓存与文件原语

- 可复用资产：`package.sha256Hex` 与接口记录（版本号、源码摘要、依赖摘要、原子产物校验思路）在 `package` 包；JSON 读取与写出在 `support` 包；词法语法磁盘缓存见「快照内存与释放」。
- 原计划写「`support` 已有 SHA-256 与 JSON」不准确：SHA-256 在 `package`，`support` 提供 JSON 读写与字节工具。
- 缓存身份现状：`package.piniVersion()` 是常量版本号（当前 `0.56.0`），单元缓存身份由 `cacheIdentity`（追加键格式版本）与 `unitCacheVersion` 组成，不含编译器源码摘要；构建树里的 `.build/release/sources.sha256` 只是构建与取种脚本的落后判据，运行时读不到。新磁盘缓存要按编译器源码摘要换版本，须另设生成期注入或在构建/发布流程强制升版本号，否则改了编译器源码而版本号未变会读到旧缓存。
- 运行时内建目前没有重命名/移动文件：`docs/spec/runtime-abi.md` 的 IO 族只有读写、追加、`try*` 版本、`ensureDir`、存在性查询与目录枚举，`hostproc` 只多 `removeFile`。已确认原子写走新增重命名内建：按字节流内建同型顺序，先在宿主运行时段落地重命名内建与 ABI 契约、合并取哈希，再在自举侧升 `seed/pin.toml` 并接内建；磁盘缓存写入用同目录临时文件加改名替换。既有单元缓存的「按内容键直写加读时校验」只作对照，不作为新缓存路线。

#### 后台索引、切片与进度

- 刷新链在 Pini 中是若干大函数调用；按阶段切片只能在顶层调用之间让出，无法在 `resolvePackage`、`fillExprTypes`、`workspaceDiagnostics`、出现表扫描单次调用内部响应输入。也就是说，现有 API 下只有装载、收表、部分循环可切，语义核心不可切。
- 可行路线是单元步进与子进程索引：单元步进把语义层改为按单元推进的状态机（与包缓存接口改造同源）；子进程索引把整份索引放子进程。现状约束：`hostproc` 只有同步 `runProcess`/`runProcesses`（`spawn` 后立即阻塞 `wait`，退出后才从临时文件读回两路输出）；运行时 ABI 进程族 5 个符号（`pini_process_spawn`、`pini_process_wait`、`pini_process_stdout`、`pini_process_stderr`、`pini_process_release`）没有非阻塞轮询、终止或按进程管道，`pini_process_wait` 阻塞到退出，`stdout`/`stderr` 只在 `wait` 结算后可读，`release` 不终止仍在运行的子进程。主循环要边轮询输入边等子进程，只有两条路线，以下用主题词称呼：非阻塞 ABI 指扩 ABI 与 `hostproc` 加非阻塞查询与终止/回收；完成标记协议指子进程把索引产物写入磁盘缓存并写完成标记，主循环按 25ms 轮询检查标记存在后再读缓存，退出时回收子进程并清理孤儿。现有 ABI 下「结果经管道回传」不可行。子进程与主进程共享缓存时须用内容键与版本校验保证一致。在阶段画像拿到前，不应预设「单步数十毫秒」一定切得出来。
- 进度协议本身只是补 `window/workDoneProgress/create` 请求与 `$/progress` 通知编码；但在单线程模型下只有主循环真正让出或换子进程后才发得出去。

#### tree-sitter 与编辑器接入

- 仓内目前没有 `editors/` 与 tree-sitter 语法目录，已有 `tools/lsp-smoke.sh`（标准流）与 `tools/lsp-nvim-smoke.sh` 及配套 Lua；语法仓与 Neovim 插件仓均为独立仓新建，不在本仓建目录，且按 0.13 行为只需在 Linux 提供文件监视兜底。
- 语法契约以 `packages/syntax` 为准：词法布局在 `packages/syntax/src/_internal/scan.pini`，声明分派在 `packages/syntax/src/api/parser.pini`；行首消歧、三种块维度、括号携带与缩进栈规则细节列入「tree-sitter 语法与 Neovim 接入」。
- 语料资产与口径：`tests/conformance/cases/*/case.toml` 带 `category` 与 `kind`，但全量 70 例中 `category = legal` 且 `kind = pass` 只有 13 例，其他类别 `kind = pass` 5 例；`category = diagnostics` 的 25 例混有词法/语法诊断与非语法诊断（E3/E4 等）；非语法诊断与部分 `illegal` 样例语法本身合法，不能整类当预期 ERROR 语料。合法语料应以 13 例 legal/pass、`pini-swift/examples` 的 70 个顶层示例与自举仓自身 317 个 `.pini`（88,994 行，覆盖全部声明形态）为主；预期 ERROR 只取确实报词法/语法错误的样例（按码或逐例确认），非语法诊断类不作语法判据。`fixtures/lsp` 现有 5 个 `.pini` 夹具可并入冒烟。
- 环境满足：本机 Neovim 0.13.0 已安装；tree-sitter-cli 0.27.3 已安装，满足 nvim-treesitter main 安装路线，并用于生成最新 ABI 的入库生成物。

## 三、目标架构

```text
Neovim 0.13
├─ 内置 LSP 客户端 ── stdio ── pini-lsp
│   ├─ 单文件高频能力改由 tree-sitter 本地完成：高亮、折叠、缩进、选区
│   ├─ 语义能力仍走 LSP：悬停、跳转、引用、符号、重命名、补全、签名、代码操作
│   └─ 诊断分层：语法诊断即时推；语义诊断按打开文件先给，工作区诊断走拉取 + 进度
└─ 可选增强：blink.cmp 等仅作补全前端，不作为前置依赖

pini-lsp
├─ 事件循环：25ms 轮询 + 可让出任务切片（顶层阶段；语义核心单次调用内不可切，见可行性核查）
├─ 文档层：增量文本同步（已有）
├─ 文件缓存：内容摘要 → 词法/语法/旁路注释/单文件诊断（内存 LRU；解析与语法已有磁盘单元缓存）
├─ 包缓存：包源码摘要 + 依赖接口摘要 → 导出面、符号表、类型/成员摘要、交叉引用分片、诊断分片（依赖语义层接口改造，内存 + 磁盘）
├─ 工作区索引：符号/引用/实现的紧凑索引（按包分片，按需加载；需稳定符号身份）
├─ 渐进任务队列：先打开文件所在包，再依赖闭包，再其余成员包；每步带撤销检查与进度上报
└─ 现有语义分析各层：注册、类型解析、成员环境、泛型实例、体检查、诊断（不另起检查器）
```

## 四、服务端改造要点

### 1. 调度与生命周期

- 刷新链十二阶段打点（装载、词法语法、旁路记号、注册、类型解析、成员环境、填表、泛型实例、体检查、诊断、出现表索引、释放），画像由 `profile` 配置开关控制并在 `pini.rebuildIndex` 回执返回。
- `initialize`、打开、编辑、保存、关闭与工作区文件事件只标脏并推单文件语法诊断；全量索引移出空闲去抖与请求同步路径，由 `pini.rebuildIndex` 显式触发（`autoIndex` 缺省 `false`），快照未就绪或脏期间语义请求快速降级返回。
- 重建入口先清空可弃旧字段并按阶段丢弃中间表引用，降低旧新快照同时驻留的峰值；验收同时记录峰值 RSS 与索引后 RSS。
- 这一层只改调度、请求降级与生命周期，不改检查口径；诊断结果以同一语料逐条一致为判据。

### 2. 分层缓存与精确失效

- 文件缓存已落地：键为归一文内容 SHA-256 加缓存身份（编译器自述与格式版本）；`syntax` 单元缓存载荷扩展到记号与旁路注释；`module-loader` 增加进程内单元槽（按内容键最近使用淘汰，容量 1024），工作区装载、合成标准库与打开文档覆盖都先查内存槽；刷新链不再重取记号与注释，旁路记号阶段由单元直接带出，解析仅在未命中新内容时发生。
- 包缓存已落地（内存）：键为「包源摘要 + 标准库摘要 + 依赖接口摘要 + 格式号」，对应 `PackageSummary` 与包段装配键；函数体或行内注释改动不改接口摘要时，反向依赖包复用，改包只重算本包段、出现表切片与诊断切片；出现与诊断切片按包保存在快照状态，跨快照按装配键复用并按类型池映射回填局部类型下标。声明级失效键随 `PackageSummary` 输出，供后续细粒度失效使用。
- 包缓存的前置改造已落地：`packages/semantics` 提供包级导出摘要与分段装配入口，并把符号与类型身份改为稳定键与类型池闭包映射；`interfaceText` 仍只作文本台账，不作注入入口。语义层改造未改检查规则；内存缓存已在该接口上落地文件/包缓存与出现表、诊断切片复用。
- 工作区索引：跨包符号、引用、实现与顶层文档注释按包切片并保留内存态；压缩格式与磁盘分片待磁盘缓存批次，热查询所需分片在内存保留解码结果（避免 gopls 早期磁盘索引让引用与实现查询变慢的回退）。
- 磁盘缓存：默认落工作区 `.build/lsp-cache/<格式版本>/`，提供配置项切换目录与关闭。缓存版本取编译器身份与缓存格式号；注意  现有 `piniVersion()` 只是常量版本号且不含编译器源码摘要，若要让改编译器源码必换缓存，须另设生成期源码摘要注入或在流程中强制升版本，单靠 `sources.sha256` 构建标记不够（LSP 运行时读不到）。写入经宿主运行时段新增的重命名内建，先把内容写同目录临时文件再改名替换，重命名内建跨仓升种子后启用；读取仍做格式版本与摘要/容量校验，校验失败即弃用重算。
- 阶段画像已校准：分段装配与包段摘要承载内存缓存的包粒度复用；磁盘缓存的格式、版本与分片粒度在下一批次按同一装配键设计。

### 3. 任务切片、取消与进度

- 目标形态是每次推进都回到主循环检查待处理消息、取消请求与文档版本号，文档已变则丢弃过期结果。受现状约束，顶层可切的是装载、单元循环与诊断循环；语义核心的大调用点要么改为按单元步进，要么整体放子进程。
- 分阶段优先级：打开文件所在包 → 其直接依赖 → 其余工作区包 → 测试包；每阶段向客户端发 `window/workDoneProgress/create` 与 `workDoneProgress` 的 begin/report/end 通知（经 `$/progress` 下发），并支持 `$/cancelRequest` 在步骤之间立即生效。单线程下取消仍只能在让出点生效，处理器须保证中途不改动已发布快照。
- 拉取式诊断不设「计算中」报告类型：工作区诊断按包完成即用 `partialResultToken` 回报部分结果，单文档诊断在快照未就绪时先回语法结果或空报告加结果编号；进度用 workDoneProgress 展示，避免请求长时间悬挂。
- 若画像显示顶层单步仍过大，走子进程索引：`hostproc` 现有接口只有同步 `runProcess`（`spawn` 后立即阻塞 `wait`），直接调用会同样冻结主循环；需先落非阻塞 ABI（扩 ABI 与 `hostproc` 加非阻塞等待/终止），或采用完成标记协议（子进程写缓存并写完成标记，主循环轮询标记后读产物），建议优先完成标记协议以免再次跨仓扩展 ABI，退出时回收子进程。子进程产物写缓存时带内容键与版本，主进程加载前校验。

### 4. Neovim 协议侧取舍

- 语义高亮：服务端保留 `semanticTokens/full` 与 `/range` 语法层直出；Neovim 0.13 按缓冲区能力过滤关闭语义记号；缺省关闭、按缓冲区用 `:PiniSemanticTokens` 开启，不依赖客户端只发 range。
- 诊断：语法诊断即时推送；拉取式诊断在快照未就绪时只回语法层结果并更新编号；工作区诊断只在显式触发或 `workspace/diagnostic/refresh` 后按需拉取，按包回报部分结果。
- 文件监视：Neovim 0.13 在 macOS/Windows 动态登记 `workspace/didChangeWatchedFiles`；Linux 由插件仓按根目录递归监视并合并补发事件，服务端两入口共用同一标脏路径，真实 Linux 验证列在「监视兜底」课题。
- 进度：索引与重建期间用 workDoneProgress 显示原生进度，协议由「后台索引」批次落地；插件侧已由 `lua/pini/progress.lua` 监听 `LspProgress` 并提供状态栏文本，不提前订阅尚未实现的进度。

## 五、编辑器接入

### 1. 已落地基线

- 三仓分工保持既定决策：语法仓 `tree-sitter-pini` 负责 grammar、外部扫描器、生成物入库、reference 查询、corpus 与合法语料无 ERROR 门禁；Neovim 插件仓 `pini.nvim` 负责文件类型、ftplugin、`lsp/pini_lsp.lua`、`queries/pini/` 四类查询、语义高亮开关、Linux 文件监视兜底与 `:PiniSemanticTokens`、`:PiniRebuildIndex` 命令；自举仓保留 `pini-lsp` 协议与 `tools/` 下全链路冒烟，不建编辑器目录。
- 语法与查询维护口径：语法改动与 `packages/syntax` 跨仓同轮配对；生成物与 `grammar.js` 同提交，固定 `tree-sitter-cli` 0.27.3 与生成平台，跨机器重编号只告警；合法语料覆盖 13 例 `category = legal` 且 `kind = pass` 的 26 个 `.pini`、`pini-swift/examples` 70 个顶层示例与自举仓 317 个源文件，共 413 个，任一 ERROR/MISSING 即失败；树只作展示层，缩进合法性仍归编译器。查询单源在插件仓，语法仓 `queries/` 只作 reference；`indents.scm` 与 `locals.scm` 依赖 nvim-treesitter main 提供缩进与局部变量入口，核心高亮与折叠不依赖该插件。
- 服务端与编辑器契约：打开、编辑、保存、关闭只标脏并推语法诊断；全量索引是显式任务，`pini.rebuildIndex` 回执带十二阶段画像并推语义诊断；配置键为 `pini.autoIndex`（缺省 `false`）与 `pini.profile`（缺省 `true`）；未就绪语义请求快速降级；语义记号在 `pini_lsp` 附着缓冲区时默认关闭，按缓冲区开关。
- 平台与性能约束：只用 Neovim 0.13+ 内置 treesitter / LSP API，不改 Neovim 核心、不依赖私有插件；第三方补全与 picker 可选；解析器序列化守住 1024 字节上限，编辑中的错误恢复不得崩溃。

### 2. 收口结果

编辑器接入六个课题已收口，实现位于插件仓 `pini.nvim` 与语法仓 `tree-sitter-pini`：

- 安装体检：`lua/pini/health.lua` 提供 `:checkhealth pini`，逐项检查 Neovim 版本、parser 可加载与合法样例解析、四类查询、`lsp/pini_lsp.lua` 字段与 `pini-lsp` 可执行性、命令注册、语义高亮开关、Linux 监视根目录与失败记录、可选 nvim-treesitter；缺失环境给出可执行修复提示且不抛错。
- 语料冒烟：`scripts/corpus_smoke.sh` 与 `tests/corpus_smoke.lua` 在 headless Neovim 不启动 `pini-lsp` 时遍历 413 个合法文件，检查文件类型 `pini`、高亮器挂载、无 ERROR/MISSING，并在代表文件核对折叠层级与高亮捕获；内置坏语法正对照，`scripts/smoke.sh` 内置缺 parser 正对照；本地耗时 1.6–2.8 s，预算 120 s（`PINI_SMOKE_MAX_SECONDS` 可调）。
- 索引交互：`:PiniRebuildIndex` 具备在途防重入、超时（缺省 600000 ms，可经 `require('pini').setup({ rebuild_timeout_ms = ... })` 配置）、失败提示与超时后回执提示；`lsp/pini_lsp.lua` 的 `cmd`、`filetypes`、`root_markers`、`settings` 由健康检查逐项核对，README 写明 `vim.lsp.config` 与 `after/lsp` 覆盖方式；`lua/pini/progress.lua` 监听 `LspProgress` 并提供 `require('pini').progress_status()` 状态栏文本，未提前订阅 `$/progress`；语义高亮开关走 Neovim 0.13 按缓冲区能力过滤。
- 监视兜底：Linux 原生容器（arm64，Neovim 0.13）实测 `LspAttach` 自动起监视，覆盖新建/修改/删除、子目录内文件创建、排除目录、多根多客户端路由、停止清理与根目录缺失失败降级；新建后同窗口写入保留创建事件；失败记录进入 `:checkhealth pini` 与 `watch.errors()`。
- 插件验证：插件仓新增 `.github/workflows/ci.yml`，Ubuntu 上以最新环境 Neovim 0.13.0 与 tree-sitter-cli 0.27.3 运行快速冒烟与语料冒烟，覆盖 Linux 自动监视路径；可选 `nvim-treesitter` main 作业验证 `indentexpr`、`locals.scm` 与 `indents.scm` 接线。
- 上游收录：`upstream/` 提供 `nvim-treesitter` parser 注册片段（固定 revision `9898b37`）、`nvim-lspconfig` 配置副本（与插件 `lsp/pini_lsp.lua` 逐字一致，CI `diff -u` 校验）与文档条目，明确插件查询、上游查询与语法仓 reference 查询的维护边界；实际提交前需补齐语法仓 upstream workflows 与 `ts_query_ls` 校验，并满足 `nvim-lspconfig` 的仓库活跃度准入条件。

### 3. 语法与查询基线

- 语法源（`grammar.js`）：覆盖 Pini 的顶级声明与块形态、行首消歧、三种块维度、表达式与字面量，细则如下：
  - 声明与块头：`(名)` 结构、`{名}` 对象糖、`[名]` 枚举、`[名|object]`、`[名|given]`、`<名>` 特征、`((名))`/`{{名}}`/`[[名]]`/`<<名>>` 四类实现块、`名|func(...)` 与裸 `名(...)` 函数（`|` 后可带 `func`/`test`/`self`/`own`/`foreign`/`unsafe` 修饰，函数名后可带泛型形参表）、`[名|import]`/`[名|export]`/`[名|foreign]` 块、字段 `名: 类型 [= 初值]` 与 `实现: 特征`、方法 `名|self(...)`/`名|own(...)`；返回箭头 `->` 与 `=>`（异步）。
  - 行首消歧：`(` `[` `{` `<` 及双写 `((` `{{` `[[` `<<` 在行首是块声明定界符，非行首退回表达式/类型含义（元组、数组、集合/字典、泛型实参、比较）；语法须区分行首与非行首，不能把同名括号统一成一种节点。
  - 三种块维度：缩进块（INDENT/DEDENT，空行与注释行透明）、顶格块（体行可顶格或缩进，由下一个顶级声明隐式闭合）、括号内记号流（普通括号内 NEWLINE 等同空白、不发射缩进；例外是块携带 `(`：开括号同行紧跟 `func` 时内部照常发射行结构，仅限同行与未反引号转义）。
  - 词法与表达式：整数（二/八/十/十六进制）、浮点、`"..."` 插值 `\(...)` 按配平扫描（嵌套括号与内嵌字符串，外层字符串遇换行终止）、Unicode 标识符（Unicode 15.1 类表，中文名合法，NFC 由语义层管）、反引号转义标识符 `` `if` ``、37 个英文关键字（`packages/syntax` 另有中文关键字表但宿主未提供选择入口，语法按英文词表）、`;` 行注释与 `#` 文档注释。
  - 注释：两种注释在词法层都跳过、不产记号，纯注释行不参与缩进与块边界；树语法中由扫描器作为 extra 节点产出，供高亮、折叠与连续 `#` 文档注释显示。
- 外部扫描器（`src/scanner.c`）：维护缩进宽度栈与块携带括号栈（不只括号深度），产出 `INDENT`/`DEDENT`/`NEWLINE`，逐条对齐 `packages/syntax/src/_internal/scan.pini`：
  - 状态与序列化：括号栈每项记「是否块携带」（普通 `(`/`[`/`{` 压假，块携带 `(` 压真，`<` `>` 不入栈，不匹配闭括号一律弹栈，到 EOF 未闭合静默）；固定大小 1024 字节缓冲存缩进栈与括号栈，超限走保守退化不越界。
  - 行首：空行与纯注释行整行跳过，不发 NEWLINE 也不改缩进栈；缩进宽大于栈顶压栈发 INDENT，等于栈顶不发，小于则逐层弹栈发 DEDENT，弹后宽度大于新栈顶也不再压栈（与词法器一致，不照抄 tree-sitter-python 的补压行为）；制表符按 1 计宽，制表符诊断归编译器。
  - 块携带判定：`(` 后同行跳过空格紧跟 `func`（且不是标识符续字节）为真，其内部布局不抑制；注释由扫描器产出为 extra 节点；未闭合字符串按词法器口径在行尾终止，不崩溃。
  - 错误恢复按 tree-sitter-python 同型策略处理（含主动补 `DEDENT`），避免编辑中途整树崩坏；覆盖深缩进、未闭合字符串、括号内跨行、块携带括号用例。
- 查询分两处：
  - 语法仓 `queries/`：reference 查询，按官方语法仓惯例平铺 `queries/highlights.scm`（另可带 `tags.scm`），供 tree-sitter CLI 高亮与收录材料使用。
  - Neovim 插件仓 `queries/pini/`：Neovim 按 runtimepath 的 `queries/pini/` 发现，下列查询放此处，收录后由 nvim-treesitter 的 `runtime/queries/pini/` 按其 capture 规范分发：
    - `highlights.scm`：关键字、类型名、函数名、字段、枚举项、字符串与插值、数字、`;` 行注释与 `#` 文档注释、运算符与标点，捕获到 Neovim 标准分组（`@keyword`、`@function`、`@type`、`@property`、`@string.interpolation`、`@comment`/`@comment.documentation` 等）。
    - `folds.scm`：声明块、函数体、控制流块、实现块、枚举块与连续注释。
    - `indents.scm`：块起止 `@indent.begin` / `@indent.end` / `@indent.dedent`，配合 nvim-treesitter main 提供的 `indentexpr`（核心不提供缩进查询支持，需在插件侧接线）。
    - `locals.scm`：声明与引用捕获（实验特性，能开则开，失效即退）。
    - 可选 `textobjects.scm` 与 `injections.scm` 留给后续，不列入首版验收。
- 漂移判据：语法改动与编译器解析器改动跨仓同轮配对提交（两笔各自引用对方仓名与主题）；语法仓 CI 按固定 rev 拉取 `pini-bootstrap` 与 `pini-swift` 的合法语料跑「无 ERROR 节点」检查，覆盖 `tests/conformance/cases` 的 13 例 `category = legal` 且 `kind = pass`、`pini-swift/examples` 的 70 个顶层示例与自举仓自身 317 个 `.pini` 源文件（自举仓源文件覆盖全部声明形态，为主回归面）。注意  非语法诊断样例（E3/E4 码、`kind = reject` 等）语法可能合法，不作为预期 ERROR 语料；预期 ERROR 只取确实报词法/语法错误的样例，按诊断码或逐例确认后再入检查。高亮查询用 headless Neovim 冒烟覆盖关键字、类型、注释、插值四类捕获。树只作展示层，缩进合法性仍以编译器诊断与测试为准。

### 4. 接入与分发

- 采用「语法仓独立 + Neovim 插件仓独立」，两仓均不放进 `pini-bootstrap` 目录：
  - 语法仓 `tree-sitter-pini`：`grammar.js`、`tree-sitter.json`（scope 与 `file-types = ["pini"]`）、`package.json`（固定 `tree-sitter-cli` 0.27.3）、`src/scanner.c`、生成物入库（`src/parser.c`、`src/grammar.json`、`src/node-types.json`、`src/tree_sitter/*.h`）、`queries/` reference 查询、`test/corpus/` 与 CI；`.gitattributes` 把生成物标 `linguist-generated`。bindings 首版不生成，需要时按 `tree-sitter init` 的绑定模板后补。
  - Neovim 插件仓：`ftdetect/pini.lua`（`vim.filetype.add` 识别 `.pini`）、`ftplugin/pini.lua`（开 treesitter 高亮/折叠/缩进与语义高亮关闭开关）、`lsp/pini_lsp.lua`（返回配置 table，Neovim 按 runtimepath 的 `lsp/<name>.lua` 发现，`vim.lsp.enable('pini_lsp')` 启用）、`queries/pini/*.scm`、`lua/pini/`（Linux 文件监视兜底、切换语义高亮等）。
  - 生成物策略按语法仓主流：生成物与 `grammar.js` 同提交，固定 CLI 版本与生成平台（容器），跨机器重编号只告警；CI 跑 corpus 测试与固定 rev 语料无 ERROR 检查，不把 `generate` 差异作合并硬门禁。
  - 分发：parser 可本地编译为 `parser/pini.so`，或按 nvim-treesitter main（Neovim 0.12+、tree-sitter-cli 0.26.1+、不支持懒加载）的收录方式提交后 `:TSInstall pini`；`lsp/pini_lsp.lua` 可后续提交 nvim-lspconfig；本机 CLI 0.27.3 已满足。
- 不给 Neovim 打补丁、不依赖私有插件；只用 Neovim 0.13+ 内置 treesitter/LSP API，第三方补全与 picker 可选。
- 性能约束：单文件解析应在毫秒级，折叠/缩进查询不跨全文件重扫；超大文件保持 Neovim 原生机制可禁用高亮；扫描器序列化严格守住缓冲上限，避免越界崩溃。

## 六、分批实施

| 主题 | 内容 | 验收判据 |
| --- | --- | --- |
| 磁盘缓存 | 缓存格式/版本/校验（版本须含编译器源码摘要注入或强制升版本机制）；新增重命名内建并跨仓升种子，同目录临时文件加改名原子替换；默认目录 `.build/lsp-cache/`；启动读缓存并补变更包；清理策略 | 自举仓二次启动先用索引类能力（符号、引用）快速可用（目标 <2 s）；崩溃或中断不留下会被读入的半截缓存；类型类语义以缓存覆盖范围为准；缓存损坏能自愈 |
| 后台索引 | 单元步进与子进程索引定案与实现（子进程索引先定非阻塞 ABI 或完成标记协议）；让出与阶段边界取消；`$/progress` 进度；拉取诊断部分结果；语义请求降级；文件监视补齐与 Linux 兜底 | 后台索引期间语法诊断与编辑器可响应、取消在让出点生效；进度可见；语义请求在部分索引上按就绪范围回答或快速返回空 |
| 验收读数 | 自举仓自身冷/热/编辑读数与内存写入读数件；Neovim 全链路冒烟扩到自举仓代表文件；文档与适配说明 | 读数件成对记录；判据逐项对照；回归门禁接入 |

依赖与优先级：剩余批次从「磁盘缓存」起步，再按「后台索引」「验收读数」推进；「后台索引」在磁盘缓存后细化切片与子进程路线（进度协议与后台化此时落地，插件侧已保留 `LspProgress` 状态栏钩子）；重命名内建先于磁盘缓存原子写。

## 七、目标读数与核查结论

| 目标读数 | 现状 | 核查结论 |
| --- | --- | --- |
| 打开文件到语法诊断推送 ≤100 ms | 25–34 ms；打开只标脏不触发索引 | 可达，已满足；改动不得把语法诊断拉回语义重建路径 |
| 握手 ≤50 ms；打开即可编辑 | 5.8–10.7 ms；打开不冻结，未就绪语义请求 ≤1 ms 降级 | 握手与打开可编辑已满足；完整语义能力在显式索引完成后可用，后台化归「后台索引」 |
| 自举仓冷启动后台全量索引 ≤30 s | 显式索引冷约 126.0 s、编辑后重建约 23.5 s 同步；峰值 RSS 约 1.07–1.18 GB | 存疑：内存缓存后耗时降到约 126 s，仍集中于词法语法缓存读取、填表与体检查等语义大调用，单线程不可切；需磁盘缓存、子进程并行与索引结构继续压缩，不作编辑器接入硬判据 |
| 二次启动（磁盘缓存命中）可用语义 ≤2 s | 无磁盘语义缓存 | 有条件：命中索引类查询（符号、引用）较快可期；悬停、定义、补全需要类型与成员环境，须先让语义环境可序列化回灌，归「磁盘缓存」批次 |
| 单文件编辑后语义诊断 ≤1 s | 内存缓存后显式同步编辑重建约 23.5 s | 未达目标：未改动包与切片复用已成立，改动包重解析装配与全局诊断仍占主要耗时；需后台索引与更细粒度的增量检查继续压缩，当前只保证语法诊断亚秒 |
| 热请求悬停/定义/补全 ≤50 ms，工作区符号 ≤200 ms | 13.2 / 12.7 / 43.4 ms（热） | 可达，前提是热查询数据留在内存；参照 gopls 教训，磁盘索引直读会让引用与实现类查询明显回退 |
| 常驻内存 ≤500 MB，编辑后不持续上涨 | 冷索引常驻/峰值约 1.07 GB；编辑重建常驻/峰值约 1.18 GB | 内存缓存后明显下降；主因仍是全局出现表与语义环境结构，需结构拆解与后台索引批次继续校准 500 MB 目标 |
| tree-sitter 单文件增量解析毫秒级；合法语料（legal/pass、70 个顶层示例与自举仓 317 个源文件）无 ERROR；无 LSP 时高亮/折叠可用，装 nvim-treesitter 时缩进可用 | 语法仓与插件语料冒烟均覆盖 413 文件无 ERROR（插件侧 1.6–2.8 s，预算 120 s）；插件 CI 以最新环境 Neovim 0.13.0 为基线；Linux 原生容器监视与 nvim-treesitter 缩进冒烟通过 | 已达标；树只作展示层，缩进合法性仍以编译器为准 |

以上数字是目标而非预设承诺；核查存疑项在缓存与后台索引批次后校准，再决定是否作为封版硬判据。

## 八、风险

| 风险 | 后果 | 处置 |
| --- | --- | --- |
| 分段装配与整工作区通道诊断漂移 | 增量重算后的诊断与 `pini check` 不一致 | driver 用例覆盖语义通道诊断逐条一致与真实夹具；LSP 用例覆盖体错误、签名改动、新增声明与单元下标位移后的增量诊断与整工作区通道逐条一致 |
| 语义核心单次调用过大且不可切 | 切片后仍长时间阻塞，取消与进度无效 | 阶段画像确认单步耗时；优先把后台索引放子进程，或把语义层改为按单元步进；子进程索引先定非阻塞 ABI 或完成标记协议（现状 `hostproc` 只有同步 `wait`）；取消只在让出点生效并如实声明 |
| 重命名内建跨两仓落地链路 | 内建未完成前磁盘缓存无法启用原子写；顺序倒置会缺符号、遗漏 ABI 登记，半截文件可能被读入 | 按已确认决策先落宿主运行时段与 ABI 契约、合并取哈希，再升 `seed/pin.toml` 且自举侧接内建；重命名内建作磁盘缓存批次首笔跨仓交付，各自成笔并跑改动面门禁；完成前磁盘缓存只做格式与校验设计，保持关闭 |
| 磁盘索引直读热路径 | 引用、实现类查询回退（gopls 早期实测回退数倍到十余倍） | 热分片保留内存解码结果并设上限；磁盘只服务冷启动与跨会话 |
| Neovim 内置客户端仍请求语义高亮 full | 每次编辑或打开都发全量语义高亮请求 | 服务端保持语法层直出；以 tree-sitter 为主时编辑器侧关闭语义高亮能力；不依赖客户端只发 range |
| Linux 不禁用文件监视却未声明动态登记 | 外部改动不触发索引失效 | 插件已按根递归监视并合并补发事件；已在 Linux 原生容器实测自动起监视、子目录、多根路由、停止清理与失败降级 |
| Linux 大仓监视句柄耗尽或事件洪泛 | 外部改动漏报或编辑器卡顿 | 监视跳过 `.git`、`.build`、`node_modules` 等目录，事件按 100ms 合并；启动失败在健康检查与日志提示，必要时降级为手动重建 |
| 显式索引仍长时间阻塞服务端 | 用户手动重建期间语义请求排队，进度不可见 | 缺省 `autoIndex=false`，命令具备防重入、超时与失败提示；插件侧已就绪 `LspProgress` 状态栏钩子，后台化与 `$/progress` 由「后台索引」批次解决 |
| nvim-treesitter 上游查询 capture 规范与插件查询不同 | 收录后高亮/折叠回退或漂移 | 插件 `queries/pini/` 为单一维护源；上游收录时按上游规范适配并固定 parser revision；语法仓 `queries/` 仅作 reference，不整份照搬 |
| 缓存失效键设计不全 | 诊断与 `pini check` 漂移 | 内存包键覆盖包源摘要、标准库摘要、依赖接口摘要与格式号，声明级失效键随包摘要输出；磁盘缓存另需覆盖编译器身份（现有 `piniVersion()` 为常量版本号，按源码摘要取版本须先落生成期注入或强制升版本机制）；校验失败即重算；同一语料双通道比对 |
| tree-sitter 语法与编译器解析器漂移 | 编辑器高亮/折叠与真实语法不一致 | 合法语料按 legal/pass、70 个顶层示例与自举仓 317 个源文件做无 ERROR 门禁（语法仓 CI 固定 rev 拉取两仓语料）；非语法诊断样例不作预期 ERROR 判据；语法与解析器跨仓同轮配对更新；树只作展示层，缩进合法性仍以编译器为准 |
| tree-sitter 缩进扫描器边界错误与序列化越界 | 错误恢复时整树或折叠错位，深缩进加未闭合字符串可能越界崩溃 | 参考 tree-sitter-python 扫描器与测试并逐条对齐 `packages/syntax/src/_internal/scan.pini`；状态含缩进宽度栈与块携带括号栈；缩进栈增量编码并守 1024 字节缓冲上限；覆盖注释、空行、括号内换行、块携带括号、不匹配反缩进、未闭合字符串、深缩进用例 |
| 语法仓生成物过期或跨机器重编号 | 消费端拿到旧 `parser.c`，或 generate 比对出现大量噪声差异 | 生成物与 `grammar.js` 同提交；固定 `tree-sitter-cli` 0.27.3 与生成平台（容器）；generate 差异比对只在固定容器跑且重编号只告警 |
| 缓存占盘与旧快照内存 | 磁盘膨胀或内存回升 | 内存槽容量上限 1024 按最近使用淘汰，快照刷新清可弃字段并读数监控峰值与常驻；磁盘缓存按版本目录与大小上限清理 |
| 目标读数超出当前架构能力 | 30 s 冷索引、1 s 语义诊断、500 MB 常驻未达成，被误当硬失败 | 按「目标读数与核查结论」分级：编辑器接入只定语法诊断、无 LSP 可编辑、降级响应与热请求不回退等可达判据；其余在内存缓存后继续校准，剩余目标由磁盘缓存与后台索引推进 |
| 依赖 Neovim 新版本特性与工具链版本 | 旧客户端体验退化；CLI 过旧装不上语法 | 新仓以最新环境为基线：只依赖 Neovim 0.13+ 正式特性，不保留 0.11/0.12 兼容分支；文档写明固定 tree-sitter-cli 0.27.3（nvim-treesitter main 要求 0.26.1+），自编解析器不受限 |

## 九、已确认决策

- 语义层接口：`packages/semantics` 提供包级导出摘要、分段装配入口与稳定身份/池映射，检查口径与整工作区通道逐条一致；内存缓存与磁盘缓存基于该接口实现，不改检查规则。
- 内存缓存：分段装配按包源摘要、标准库摘要与依赖接口摘要复用包段；`PackageSummary` 带声明级失效键；`module-loader` 单元缓存扩展记号与旁路注释并加进程内内容键文件槽；LSP 按包复用出现表与诊断切片，出现目标改用稳定符号键；出现表扫描按单元局部范围与一次性声明位标记收窄；与整工作区通道诊断逐条一致。
- 磁盘缓存目录：默认工作区 `.build/lsp-cache/`（随构建目录忽略），保留配置项切换目录与关闭。
- 缓存原子写：新增重命名内建并跨仓升级种子；先落宿主运行时段与 ABI 契约并合并取哈希，再升 `seed/pin.toml` 且自举侧接内建；磁盘缓存写入用同目录临时文件加改名替换。
- 语法仓落位：按主流独立成 `tree-sitter-pini` 仓（grammar、扫描器、生成物、corpus、reference 查询），不在 `pini-bootstrap` 建语法目录；与编译器解析器改动跨仓同轮配对。
- 生成物策略：按语法仓主流，`src/parser.c`、`src/grammar.json`、`src/node-types.json`、`src/tree_sitter/*.h` 与手写 `src/scanner.c` 入库，`.gitattributes` 标 `linguist-generated`；生成物由固定平台与固定 `tree-sitter-cli` 0.27.3 产出。
- Neovim 插件仓形态：按 Neovim 生态主流，Neovim 适配独立成插件仓（ftdetect、ftplugin、`lsp/pini_lsp.lua`、`queries/pini/`、`lua/pini/`），不放进 `pini-bootstrap`；另备 nvim-treesitter 与 nvim-lspconfig 的收录材料。
- 编辑器接入：语料冒烟采用全量遍历（413 个合法文件，预算 120 s）并入插件 CI；新仓以最新环境为基线：最低支持 Neovim 0.13.0，CI 只跑 0.13.0，不保留 0.12 兼容分支与能力表回退；README 仅把 blink.cmp 列为可选推荐（不作依赖），textobjects 与 injections 留待上游收录后再议；语法诊断、握手、降级响应、热请求与 tree-sitter 项作编辑器接入硬判据，冷索引 30 s、二次启动 2 s、编辑语义诊断 1 s、常驻 500 MB 留待语义层接口与缓存批次校准。
- 称呼约定：本计划内可枚举项统一用主题词，不用代号。缓存分层称文件缓存、包缓存、工作区索引；实施主题称编辑器接入、语义层接口、内存缓存、磁盘缓存、后台索引、验收读数；后台路线称单元步进、子进程索引；子进程实现路线称非阻塞 ABI、完成标记协议；语法与编辑器落位称语法仓（`tree-sitter-pini`）与 Neovim 插件仓。

