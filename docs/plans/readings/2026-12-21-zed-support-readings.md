# Zed 语言支持实施读数（2026-12-21）

对应计划：docs/plans/2026-12-21-zed-language-support-plan.md。本件记录已完成的自动检查、性能读数、人工界面验收清单、上架材料状态与搁置决定。

## 一、已落地状态

- 本地扩展仓 `/Volumes/ZWTPSSD/Projects/Pini语言/zed-pini`，分支 `main`：
  - `05445e8` 扩展骨架、四类查询、演示工作区、WASM 适配器、README、门禁脚本与 CI；
  - `d6277f3` 语法清单字段改为上游使用的 `commit`，演示工作区加入项目级 `.zed/settings.json`；
  - `637d278` 新增 `pini-lsp` 配置契约检查并接入 `scripts/check.sh`。
- 工具链：rustup 1.29.4 已装 `stable-aarch64-apple-darwin`（rustc/cargo 1.100.1）与 `wasm32-wasip2` 目标；`~/.cargo/bin` 未写入 shell 启动脚本（按 `--no-modify-path` 安装），扩展构建经 rust-toolchain 声明生效。
- 语言服务：`bash pini-bootstrap/tools/install.sh --prefix "$HOME/.local"` 已装 `~/.local/bin/{pini,pini-lsp}`、`~/.local/lib/libPiniRuntime.dylib` 与 `~/.local/stdlib`，`pini-lsp --version` 为 `Pini 0.56.0`；Zed 日志中的子进程 PATH 含 `/Users/zhangwentao/.local/bin`。
- 计划修订提交在 pini-swift 分支 `dev-agent-pini-zed-plan-revision`（`0c81201d`，后续提交补 readings 与 `commit` 字段订正）；未合 main。

## 二、自动门禁与契约检查

- `cargo fmt --check` 通过；`cargo build --release --target wasm32-wasip2` 产出 `pini_zed.wasm` 331402 字节；`cargo test` 9 项通过（配置归一化、嵌套覆盖、平铺归一化、环境合并、二进制定位与错误提示）。
- `PATH="$HOME/.local/bin:$PATH" bash scripts/check.sh` 全部通过（合计约 12 s）：
  - 捕获白名单：highlights 18、outline 2、brackets 2、indents 3（含 `@start.<名>` 命名锚点）；
  - 语法一致性：extension.toml `commit` 等于 tree-sitter-pini main `d1247986462d16bc98559a23abd308d3f9bc18a2`；highlights 覆盖全部 40 个关键字（`nil`/`pass` 走节点捕获）；
  - 夹具：演示工作区 3 个 `.pini` 解析无 ERROR；四份查询在夹具输出 1155/171/162/83 行捕获；
  - 全工作区语料：`pini-bootstrap` 与 `pini-swift` 排除 `.build`/`.seed` 的 592 个 `.pini` 上四份查询均成功执行（另 `pini.nvim` 1 个，总计 593）；查询门禁本体（不含契约检查）耗时 11.2 s；
  - 契约检查（`scripts/check_lsp_contract.py`）：以扩展注入的规范形态 `{"pini":{"autoIndex":true,"profile":true,"cache":true,"cacheDir":...}}` 应答 `workspace/configuration`（数组首元素），服务端接受并自动索引：进度 begin/end 107.9 ms、悬停可用 108.3 ms、收到 `workspace/configuration`、`window/workDoneProgress/create`、`client/registerCapability` 三类服务器请求，诊断推送 1 次（语法诊断）；`autoIndex:false` 时无进度通知、悬停为空，仅语法诊断推送。
- 语法生成物：`src/parser.c` 的 `LANGUAGE_VERSION 15`；演示夹具经当前语法解析零 ERROR/MISSING。

## 三、性能读数

- 演示工作区（`pini-lsp` 0.56.0，`/tmp` 拷贝，`tools/lsp-profile.py --rebuilds 1`）：
  - 初始化 4.0 ms、didOpen 到语法诊断 2.5 ms、降级悬停 0.7 ms；常驻 5.5 MB；
  - 显式重建索引墙钟 163.0 ms（服务端报告 111 ms），峰值 RSS 12.8 MB，4 个单元、152 个符号，诊断 0；
  - 二次启动复用缓存后重建墙钟 238.4 ms（`cached_units` 3，峰值 13.0 MB；小样本波动，量级不变）。
- 自举仓（`pini-bootstrap`，`--rebuilds 1`）：
  - 初始化 4.4 ms、didOpen 到语法诊断 9.7 ms、降级悬停 11.0 ms；
  - 显式冷索引墙钟 29.2 s（服务端报告 27.6 s），峰值 RSS 517.9 MB、结束后 494.5 MB，350 个单元、21602 个符号；与计划既有画像（约 29 s / 约 520 MB）一致。
- `tools/lsp-acceptance.py --check`（自举仓，安装前缀二进制）9 项硬判据全过：
  - 握手 4.3 ms、打开到语法诊断 9.8 ms、降级响应 1.8 ms；
  - 热悬停 0.6 ms、热定义 0.6 ms、热补全 7.4 ms、热工作区符号 30.2 ms、文档符号 2.15 ms；
  - 编辑后语义诊断 481.7 ms（编辑前常驻 482.3 MB）；
  - 二次启动首查询 125.2 ms（定义 4.1 ms、引用 3.5 ms；悬停仍为空属服务端既有行为）。

## 四、人工界面验收清单（已由用户完成）

自动验证无法覆盖 Zed 界面层（辅助访问与屏幕录制被系统拒绝、单实例端口被运行中的 Zed 占用）；按用户决定由人工在界面完成；用户于 2026-12-21 在 Zed 1.33.0 界面完成验收，未回传异常项。

1. 命令面板执行 `zed: install dev extension`，选择 `/Volumes/ZWTPSSD/Projects/Pini语言/zed-pini`；首次构建会由 Zed 自动获取 wasi-sdk。
2. 打开 `/Volumes/ZWTPSSD/Projects/Pini语言/zed-pini/tests/fixtures/demo-workspace` 作为项目（自带 `.zed/settings.json` 开启格式化、语义记号与 LSP 折叠）；再分别验证 `pini-swift/examples` 与 `pini-bootstrap`。
3. 若提示找不到 `pini-lsp`，在项目设置把 `lsp.pini-lsp.binary.path` 指到 `/Users/zhangwentao/.local/bin/pini-lsp`（保持同前缀 `bin/`、`lib/`、`stdlib/`）。
4. 验收项：
   - 展示层：`.pini` 识别为 Pini；关键字/类型/函数/字段/文档注释/插值/反引号转义着色；括号匹配含泛型尖括号、trait 糖形与实现块糖形头；大纲含声明、成员、变体与块头；回车缩进与 `case`/`elif`/`else` 对齐；切换注释可用。
   - 语言服务：打开与编辑即出语法诊断；默认 `autoIndex` 后台索引后悬停、定义、引用、补全、签名、重命名、代码操作、格式化、文档/工作区符号、内联提示、代码透镜可见；`semantic_tokens = "combined"` 叠加正常；`document_folding_ranges` 开/关两条路径表现；日志无异常。
5. 日志位置：`zed: open log`、`dev: open language server logs`、`zed --foreground`。

## 五、上架材料与注册核对

- 注册表核对：`zed-industries/extensions` 的 extensions.toml 中检索 `pini` 命中 0 条，扩展 ID `pini` 未被占用。
- 扩展仓合规自查：MIT LICENSE、英文用户面 README、ID `pini`（kebab-case、不含 `zed`/`extension`）、名称 `Pini`、版本 `0.1.0`、不捆绑语言服务器、语法与清单均为公开 HTTPS 仓库地址。
- 远端未创建：`https://github.com/pini-lang/zed-pini` 尚不存在；本机 SSH 可认证为 WinterArch，无 gh CLI 与 token，按用户决定先留本地。
- 之后提交注册时顶层 `extensions.toml` 条目：
  ```toml
  [pini]
  submodule = "extensions/pini"
  version = "0.1.0"
  ```
  并执行：在 `zed-industries/extensions` 以 HTTPS 子模块加入该仓到 `extensions/pini`，运行 `pnpm sort-extensions`，遵守单 PR 单扩展、最多 3 个 open、3 周内回应；提交前在目标 commit 手动跑完验收表。

## 六、遗留与风险

- Zed 界面验收已由用户完成（见第四节），未回传异常项；扩展 wasm 与语法编译接入 Zed 1.33.0、`document_folding_ranges`/`semantic_tokens` 叠加表现与 `indents.scm` 声明块体顶格写法按现行实现保留，如需调整随查询改动定稿。
- 上架 PR 已按用户决定搁置（语言尚未稳定）；解冻时尚需创建公开仓库 `pini-lang/zed-pini` 并推送本地 main；CI 在工作流文件内按 `extension.toml` 的 `commit` 检出语法仓，尚未在 GitHub Actions 实际运行。
- 本地验证用副本 `/tmp/ZedPiniDev.app`、`/tmp/zed-pini-dev`、`/tmp/zed-pini-work` 为临时目录，可删。

## 七、界面安装失败排查与实机加载（18:46）

- 用户界面重试 `zed: install dev extension` 的两次失败原因：
  - 18:29 日志 `running rustc: No such file or directory`：当时 PATH 中无可用 rustc；
  - 18:39 日志 `the wasm32-wasip2 target is not installed, and rustup is not available`：Zed 找到 `/opt/homebrew/bin/{cargo,rustc}`（Homebrew Rust 1.100.1，无 `wasm32-wasip2` 目标库），而 `rustup` 不在 PATH（rustup 装于 `~/.cargo/bin`，按 `--no-modify-path` 未写入 shell 配置）；同时 Zed 下载 wasi-sdk 因 GitHub Releases 不可达而无法完成。
- 本机修复（可回退）：
  - `/usr/local/bin/{cargo,rustc,rustup,rustfmt}` 软链到 `~/.cargo/bin/*`；`/etc/paths` 首位为 `/usr/local/bin`，Zed 的命令查找优先命中 rustup 工具链（`rustc --print target-libdir --target wasm32-wasip2` 指向 `~/.rustup/toolchains/stable-aarch64-apple-darwin/...`）；
  - 用 `brew install lld wasi-libc` 后，在 `~/Library/Application Support/Zed/extensions/build/wasi-sdk` 放置 `VERSION=34.0` 与 `bin/clang` 包装脚本（调用 Homebrew LLVM 23.1.8 + lld + wasi-libc，按 wasm32-wasip1 目标编译并链接 `crt1-reactor.o` 与 `libc.so`），Zed 不再触发 wasi-sdk 下载；
  - 顺带把 Homebrew `z3`/`llvm` 升到 23.1.8；`pini-swift` 的 `tools/llvm-version-check.py` 对补丁号差异不拦，已复核通过。
- 命令行安装（Zed CLI 无扩展安装子命令；复现 `install_dev_extension` 的落盘方式）：
  - 在 `zed-pini` 根目录生成 `extension.wasm`（331402 字节，release 产物）与 `grammars/pini.wasm`（537769 字节，dylink.0 段、导入 `libc.so` 与导出 `tree_sitter_pini`/`_initialize`，与已装 lua 语法同构）；
  - 建立软链 `~/Library/Application Support/Zed/extensions/installed/pini -> /Volumes/ZWTPSSD/Projects/Pini语言/zed-pini`，由 Zed 索引扫描识别为 dev 扩展（`dev: true`、`languages = ["languages/pini"]`、`lib.kind = Rust`、`Pini` 语言项已写入 index.json）。
- 实机加载证据（运行中的 Zed 1.33.0，无需重启）：
  - 18:46:50 日志 `[extension_host] rebuilt extension index in 11.45ms`、`extensions updated. loading 1, reloading 0, unloading 0`；
  - 18:46:50 `[lsp] starting language server process. binary path: "/Users/zhangwentao/.local/bin/pini-lsp", working directory: "/Volumes/ZWTPSSD/Projects/Pini语言", args: []`（PATH 查找路径生效）；
  - 18:47:05 用 `zed -n tests/fixtures/demo-workspace` 打开演示工作区并打开 `pkg/src/api.pini`，该工作区同样启动 `pini-lsp`（工作目录为演示工作区），两个 `pini-lsp` 进程常驻约 11–13 MB；日志无扩展加载或语言服务错误。
- 以上完成后，界面层的高亮、括号、大纲、缩进与交互项由用户人工验收。

## 八、界面验收与上架搁置（用户决定）

- 用户在 Zed 1.33.0 界面完成验收，未回传异常项。
- 向 `zed-industries/extensions` 推此扩展搁置，原因：语言尚未稳定。本地 dev extension（`extensions/installed/pini` 软链到扩展仓）与上架材料保留，解冻后按第五节继续。
