# Pini 自举计划（摘要件）

归档于 2026-11-30。自举验收线已关闭，全文移入 `docs/plans/archive/2026-11-12-self-hosting-plan.md`；
解释执行不在自举线内，已摘出为 `docs/plans/2026-11-30-interpreter-backend-plan.md`。

本件正文冻结，只写三样：结论、终态目录、未收项承接。**未收项承接** 一张表仍活，随收口删行——
它是关档纪律要求的那张台账；其余各节随归档定格。未收项的**设计要点**以归档全文对应节为源，
改设计时改归档件，同时改本表指针。

## 结论

用 Pini 写一个编译器，让它编译自身，并在连续自产之间达到确定性不动点。四条总判据已满足：
程序表、命令表与通道表、诊断表、执行表逐格处置完毕；全部成员包全量检查、降载、发射零缺口；
两代自产对同一输入产出逐字节相同的 LLVM 文本，各跑同一套测试且报告逐字节相同。

执行只留一条真源：发射通道。自产产物不提供 `run`、`repl`、`debug`，三者留壳打印「本版不提供」
并以非零退出；即时代理由宿主承担，宿主走 Swift 侧引擎，不读自举的 `ir` 包。

## 建成了什么

| 面 | 现在是什么 |
|---|---|
| 工作区与构建 | 根 `pini.toml` 登记十八包；依赖图、拓扑计划、target 源码集与产物路径统一由 `WorkspaceBuilder` 出。未声明依赖、反向依赖、跨包 `_internal/` 引用、循环依赖均为构建错误 |
| 自举闭环 | 自洽与不动点两层。门禁入口参数化，次代跑同一套四段判据：门禁报告、计划文本、净化 `PATH` 下的 `build`、语料与发射文本 |
| 语法与语义 | 语法覆盖面与宿主同集；查找键 NFC 归语义层，类型判定只在语义层；调用点实参标签三码同义，无过渡开关 |
| IR 与后端 | 单层 IR：节点单池加类别码分段，六张表让模块只凭自己发射，`backend-dump` 作接缝见证；四后端共用 `backend-kit`，十四族能力按三列普查 |
| 构建形态 | `build.pini` 只声明翻译步，计划落 `plan.toml` 并带脚本哈希与输入指纹；接口与产物记录即构建身份，缓存按内容命中；分波计划与内容寻址缓存交外部脚本 |
| 标准库 | 独立源码包，成员形态十八个、函数形态泛型，按实例单态化；编译器自身 `--no-stdlib` |
| 对齐宿主 | `tools/parity.py` 出四张机读表，五张人工来源表缺行即拒生成；`c`、`json`、`dump` 三通道接通，`llvm` 全文按保留差异登记 |
| 迁移进度 | 编译器侧已具备，执行面停在发射通道一层；工具侧 `dap`、`lsp` 未接。当前段是冻结种子 |

## 终态目录

```text
pini-bootstrap/
  pini.toml
  packages/
    support/
    unicode/
    diagnostics/
    syntax/
    semantics/
    ir/
    backend-kit/
    backend-llvm/
    backend-dump/
    backend-c/
    backend-json/
    runtime-api/
    package/
    module-loader/
    hostproc/
    driver/
    testkit/
  stdlib/
    pini.toml
    src/
  tooling/
    formatter/
    language-server/
    debugger/
  tests/
    architecture/
    integration/
    conformance/
    selfhost/
  runtime/
    abi/
  tools/
  .build/
```

根 `pini.toml` 是工作区清单，不是把全部源码装在一起的包清单。包内统一形态为 `pini.toml`、
`src/api/`、`src/_internal/`、`tests/` 四件：`api/` 是包间契约，`_internal/` 包外不可见，跨包测试
只走 `api/`。

本版终态不含解释后端。`packages/evaluator` 已删除；`backend-eval` 是另一件，目录、依赖面与文件
划分按解释后端计划，不按被删包的位置放文件。

十八包中其一仍是骨架：`backend-eval` 已建 `api/` 两文件与 `_internal/` 六件，`code.pini` 未落，
三个入口一律答未实现，不参与驱动分派与 `--target`。

## 未收项承接

承接只取两个值：**在办** 是归档前登记的本件批次；**不做** 是裁定放弃。设计要点按指针读归档全文，
行随收口删除，不留「已收」记录。

| 主题词 | 现状 | 承接 | 重开条件 |
|---|---|---|---|
| **并发检查** | `E4-013` 未发出：任务形参收引用类型不拒 | 在办 · 待办批次 · 并发检查 | — |
| **特征一致性** | `E4-007`、`E4-008` 未发出；`错误` 特征仍靠文本匹配实现 | 在办 · 待办批次 · 特征一致性 | — |
| **泛型类型面** | 泛型类型声明、实例化与扩展归并缺，`E6-006` 未发出 | 在办 · 待办批次 · 泛型类型面 | — |
| **异步检查** | `E6-009`、`E6-010` 未发出 | 在办 · 待办批次 · 异步检查 | — |
| **运行时 C 化** | `PiniRuntime` 仍是 Swift 实现；符号面见 `docs/spec/runtime-abi.md` | 在办 · 待办批次 · 运行时 C 化 | — |
| **解释执行** | 本版无自举通道：`run`、`repl`、`debug` 报「本版不提供」，`test --interpret` 取消 | 不做 | 已按解释后端计划立项 |
| **诊断保留四条** | `E4-014`、`E7-001`、`E7-002` 仅宿主实现，`E6-008` 设计预留 | 不做 | 参考件补条款，或成环检测落地 |
| **命令行对照** | `run-llvm-hello` 在种子 `a628e69` 上退步：宿主从仓外目录执行该示例失败 | 不做 | 宿主修好路径解析，或下次升种子时重取读数 |
| **dap 与 lsp** | 命令表两条「无」 | 不做 | 有人认领协议面 |
| **embedded_min** | 通道表五格「无」 | 不做 | 运行器接到解释后端 |
| **llvm 全文** | 两侧产物不可混链，差分分类见 `docs/plans/readings/2026-11-25-llvm-parity.md` | 不做 | 宿主函数顺序确定性且有人认领发射器重写 |
| **种子预置** | `pini-bootstrap/tools/seed.sh` 仍克隆并构建宿主 | 不做 | 首个 release 上线后一次真实取种 |

「在办」五行四条在编译器面、一条在运行时面，次序即上表次序：语义面四条先做，运行时 C 化在后。
语义面每条都先补参考件条款再补检查——条款没写的形态不判红，只登记，免得实现变成规范。

## 仍然生效的约定

四条，与归档前的裁定一致，不随归档失效：

- **种子矩阵**：宿主编译器、运行时库、LLVM 与 clang、Unicode 数据、目标三元组、语言版本、种子二进制逐项登记；改任一项即整组重取读数、重跑全量，不拿旧读数补新差。
- **门禁分级**：提交前自检、合并前改包及下游、发版前全量、种子变更后全量并重取读数；未重取不得宣称通过。
- **受限源码**：编译器自身不用结构化并发、`LazyRef`、弱引用与无主引用；不用字典遍历顺序、文件系统顺序或哈希种子决定输出；临时内建只用 `temp` 前缀。
- **三域与三轨**：文本按 UTF-8 字节、Unicode 标量、字素簇三域分开，词法器不得用 `split`、`replace` 或字素下标扫源码；标识符原始拼写保留、NFC 负责身份、混淆骨架只作诊断。

## 指针

- 语言面：`docs/spec/pini-reference.md`
- IR 契约：`docs/spec/ir-contract.md`
- 运行时 ABI：`docs/spec/runtime-abi.md`
- C 互操作：`docs/spec/c-interop-design.md`
- 缺口读数：`pini-bootstrap/tests/parity/` 的四张机读表与五张来源表，按表读，正文不复述
- 读数件：`docs/plans/readings/`
- 未收项设计源：`docs/plans/archive/2026-11-12-self-hosting-plan.md`
