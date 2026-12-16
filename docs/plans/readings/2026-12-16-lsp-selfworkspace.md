# LSP 自工作区读数（2026-12-16）

## 环境

- 机器：Apple M1 Max，32 GB 内存，macOS 27.2.1。
- 产物：Pini 0.56.0，`pini` 与 `pini-lsp` 版本同源，release 构建，源码摘要 `500a3dbf78f02586`。
- 冒烟客户端：Neovim 0.12.6（headless，`-u NONE`）。

## 对象与方法

- 被测工作区是自举仓 `pini-bootstrap` 自身：20 个成员包，`packages/`、`lsp/`、`stdlib/` 源根下共 316 个 `.pini` 文件、88,718 行。
- 客户端经标准流走真实协议：`initialize` → `initialized` → `didOpen`（`lsp/src/api/server.pini`）→ 首个 `hover` 触发整工作区装配与索引 → 预热后逐项重复请求 → `didChange` 在文末追加一处类型错误并等待语义诊断推送。
- 三次独立进程各跑一遍；下表为三次中位数，括号内为三次范围。

## 读数

| 读数 | 中位数 | 三次范围 |
| --- | --- | --- |
| 握手 `initialize` 往返 | 6.8 ms | 5.3–7.4 ms |
| `didOpen` 到语法诊断推送 | 25.0 ms | 24.2–25.0 ms |
| 首个语义请求（首次全量索引） | 322.0 s | 320.2–322.4 s |
| 热悬停 `hover`（20 次中位） | 13.2 ms | 13.0–13.7 ms |
| 热定义 `definition`（10 次中位） | 12.7 ms | 12.6–12.8 ms |
| 热文档符号 `documentSymbol`（10 次中位） | 1.4 ms | 1.4 ms |
| 热工作区符号 `workspace/symbol`（5 次中位） | 43.4 ms | 43.1–45.0 ms |
| 编辑到语义诊断推送 | 323.1 s | 320.8–325.7 s |
| 重建后热悬停 | 16.3 ms | 14.2–16.4 ms |
| 索引后常驻内存 RSS | 4771.1 MB | 4770.1–4776.3 MB |
| 编辑重建后常驻内存 RSS | 8336.5 MB | 6126.5–9277.7 MB |

## 结论

- 协议握手与语法层能力不依赖全量索引：握手约 7 毫秒，打开即推语法诊断约 25 毫秒，文档符号等语法结果可立即使用。
- 语义层首次索引与每次编辑后的重建都走整工作区同步重算，在本仓规模上约 5 分 22 秒、常驻约 4.7 GB；连续编辑重建后内存升至 6–9 GB，期间单线程不处理其它消息，取消只在阶段边界生效。
- 以上与计划风险「单线程无抢占，全工作区检查会阻塞后续消息」相符；本版不把该风险记为已销账，转入后续事项：按包与文件增量失效、阶段边界取消息与查取消、重建后释放上一代快照。本件只记实测读数，不预设数字承诺。

## Neovim 冒烟记录

- 命令 `bash tools/lsp-nvim-smoke.sh`：Neovim 0.12.6 headless 起内置 LSP 客户端，工作区为 `fixtures/lsp/workspaces/semantic` 的临时副本（真实路径口径），一次全链路实测 1.11 秒。
- 十四项判据全部通过：`start`、`initialized`、`encoding`（协商为 utf-8）、`diagnostics-clean`、`hover`、`definition`、`completion`、`signature`、`symbols`、`formatting`、`rename-cursor`、`rename`、`rename-lib-untouched`、`diagnostics-push`。
- 链路覆盖：打开文档并收到空语法诊断推送；悬停带出库侧文档注释；定义跳到库包文件；成员补全列出字段与方法并带文档；签名帮助给形参标签；文档符号列出入口；整文件格式化改写缓冲；字段重命名只改本侧三处且库侧同名成员不动；类型错误经去抖重建后以 `E4-001` 推送到诊断。
