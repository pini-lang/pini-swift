

## 自举构建分份并行发射与接口缓存补齐（2026-12-18）

### 落地结构

- 分份发射（`backend-llvm` `emitPartition` + `driver` `build_leg.pini`）：每个目标只定义本包选中源函数与被引用的合成函数（闭包/适配器），requires 闭包内他包函数以 `declOnly` 签名出 `declare`；胶水与给定槽/初始化、任务体、惰性包装在分份模式下改 `linkonce_odr`（给定槽由 `internal global` 改 `linkonce_odr global`），`partitionGluesOf` 合并三张胶水表并修正原有 `@@` 重复符号与重复计算。
- 跨任务值快照（`ir/src/api/snapshot.pini`）：`IrModuleSnap` 把 IR 模块折成纯值字段与数组，恢复时重建节点池/声明表/槽表对象；`buildEmitWorker` 只收快照、本目标源路径、依赖路径、合成函数名表与产物路径，任务内发射并落盘；`runEmitChunk`/`runBuildEmits` 按四路分块并发、结果按任务序回填。
- 可执行合链（`commands.pini` `linkArgsMany` + `build_leg.pini` `buildLinkIrPaths`）：可执行目标以本目标 `.ll` 在前，串接 requires 闭包各包库目标 `.ll`，两可执行用 `hostproc.runProcesses(limit=4)` 并行链接；`linkArgs` 改委托单元素 `linkArgsMany`。
- 发射热路径去给定锁（`backend-llvm`）：内部 `using el/bk/codes` 的发射助手改显式参数，调用点直传或构造 `EmitLiterals()`/`ShapeCodes()`，去掉 `pini_given_get` 在发射热路径上的调用。
- 自举接口缓存补齐：`semantics.interfaceRecordWithShapes`/`interfaceTextWithShapes` 复用前半段形态表；`build_leg.writeSelfInterfacesCache` 以与 `pini interfaces` 同口径写 `.build/<profile>/interfaces.toml` 与逐包 `interface.api.txt`（键含编译器摘要戳、源码、依赖摘要与生成面，旧记录按输入键与产物摘要复用）；`allPackagesClean` 要求自举接口记录与产物在位，缺失时回落装配补齐。
- 检查与接口形态表复用：`check.packageInterfaces` 与 `writeInterfaces` 各只建一次 `makeShapeTable(env)` 再逐包 `interfaceRecordWithShapes`；`tools/test-gate.sh` 增 build 后自举接口文件、`interfaces --graph` 全 clean、首次 check 落报告缓存与二次命中通过断言。

### 读数

- 自举仓干净工作区副本（20 包，`--no-stdlib`，`pini build .`）：墙钟 **84.52 s**（宿主同命令 77.03 s，**1.097×**，达成 ≤1.25×）；峰值 RSS 2394 MB；用户 105.80 s / 系统 15.05 s。产出 21 份逐目标 `.ll` 合计约 61 MB（宿主 211 MB），20 份 `interface.txt` 与 `interfaces.host.toml` 同宿主构建逐字节一致，`bin/pini`、`bin/pini-lsp` 链接成功并运行（`version` 答 `Pini 0.56.0`）；二次构建全干净 **1.36 s**。
- 分份发射前后对照：旧闭包整模块发射 21 份合计 251 MB、墙钟 154.8 s；本轮分份+四路块任务+并行链接后 61 MB / 84.52 s。实验记录：显式数组本地化每任务（`localizeModule`）使系统时间升至 50 s、墙钟反升 98.5 s，已撤销；发射块并发试过 1/2/4 路（1/2 路读数在胶水去重前取得，非同源对照），最终取 4 路配胶水去重读数 84.52 s。
- 接口缓存：新鲜构建自举接口段 18.59 s → 2.05 s（复用 `frontHalf` 形态表），增量复用 0.68 s；`pini interfaces` 32.98 → 14.7 s（20 包全复用 `interfaces-ok 20 0 20`）；build 后 `interfaces . --graph` 20 包全 `clean`。
- 检查：自举仓 `pini check . --no-stdlib` 冷首跑 **45.65 s**（原 59.3 s；接口漂移段复用单份形态表后缩短约 14 s；此前分段读数：装载 7.3 s、`buildEnv` 4.4 s、`inferWorkspaceDeep` 17.4 s、`exprs` 6.35 s、漂移 17.9 s、体检查 2.45 s），同源二次 **1.37 s**（命中 `check-report.cache`）；build 后首次 check 即 `workspace-ok` 并写报告缓存。
- 夹具 `interfaces-cache`：build 出双 `.ll`、自举接口缓存与宿主台账；`interfaces --graph` 报 `support clean`/`app clean`；首次 `check` 通过并落 `check-report.cache`；二次 `check` 通过；二次 `build` 双目标报未变。
- 门禁：`tools/build.sh` 重建通过；`tools/test.sh . --target driver` 59/59、`--target backend_llvm` 38/38、`--target semantics` 468/468 通过；注释门禁与格式门禁通过。

### 余下

- 发射并行度仍受构建前端/降载（约 53 s 串行）与共享 IR 数组引用计数争用约束：四路发射块与并行链接已落，但墙钟距宿主仍有 7.5 s；后续要再压需按包独立装配/降载（包段自足）或把每包胶水裁剪到仅被引用类型。
- 检查冷启动仍整工作区串行：`inferWorkspaceDeep` 17.4 s、`exprs` 6.35 s 等占主，按包并行检查/缓存仍待包段自足通道；同源二次命中报告缓存 1.37 s。
- 含翻译步/宏的工作区（`build.pini` / `generated`）仍只落计划并保留 `build-ok`，C 头翻译与宏求值未接入自举 build。
