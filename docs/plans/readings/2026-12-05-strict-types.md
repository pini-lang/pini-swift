# 严格类型读数

本件是交付证据，不是筹划载体：判据与分批写在 `docs/plans/2026-12-05-strict-types-plan.md`，
这里只存本次用到的探针与原始读数。

注意 读数易腐。它们绑定当次的机器、种子与语料规模；实现一变即失去可比性，引用时只可作
「当时是多少」的依据，不可当作验收判据。

## 环境

| 项 | 值 |
|---|---|
| 机器 | macOS，arm64 |
| 种子 | 自举仓 `seed/pin.toml` 钉的宿主提交 |
| 自举编译器 | `pini-bootstrap/.build/release/bin/pini`，构型 release |
| 语料 | 整仓工作区：265 个单元、19 个包 |

## 读数

| 项 | 默认模式 | `--strict-types` |
|---|---|---|
| `pini check .` | `workspace-ok 19 true`，约 91 秒 | `workspace-ok 19 true` 加 `strict-gaps 0` |
| `pini lower .` | 4324 函数、缺口 0、已定型槽 233916 | 不用这条腿 |
| `pini check fixtures/strict-types` | `workspace-ok 1 true` | 3 条 `E4-047`、`strict-gaps 3` |
| 自举用例 | — | 955 通过、0 失败 |

整仓在两个模式下都是零缺口。这既是收口判据之一，也说明现存的穷尽写法不依赖未定型：
默认模式下未定被逐处跳过这件事，在自家语料上没有暴露成错误。

## 探针一 闭包形参省标注

```pini
main|func() -> ():
    var f = func (n,) -> (I32,): return n * n
    print(f(3))
    return
```

- 改动前：`check` 报 `workspace-ok`；`lower` 报 `缺口 1 表达式类型未定 函数字面量 a.pini:106`；
  `emit` 退出码仍为 0，函数被丢下。
- 改动后：`check --strict-types` 报一条 `E4-047`，位置在形参 `n`，`check` 判失败。
- 补成 `func (n: I32,)` 后，两种模式都干净。

## 探针二 匹配臂同名绑定

```pini
[值]
none
整数(I64,)
浮点(F64,)

同值|func(left: 值, right: 值,) -> (Bool,):
    match left:
        case .整数(first,):
            match right:
                case .整数(second,):
                    return first == second
                case _:
                    return false
        case .浮点(first,):
            match right:
                case .浮点(second,):
                    return first == second
                case _:
                    return false
        case _:
            return false
```

- 改动前：第二支的 `first` 与上一支同名异型，名字表按拼写合并后标歧义，`first == second` 因此未定；
  `--strict-types` 把缺口报在 `return` 那一行，而那一行写不出标注，属假错。
- 改动后：臂内绑定在下一臂开始前撤回，两支都定型，缺口为零。
- 成因：名字表按拼写合并，臂之间原本没有边界；边界应在臂，不在函数。

## 探针三 三处定型位的口径

- 形参位：函数字面量的形参不进任何作用域，检查面的走查看不到它；缺口由类型表反查函数类型的分量。
- 返回值位与初值位：两处走查本来就在读类型，只在读到未定时追加一条。
- 判「有没有类型」读类型表，不看 `checkInitializer` 的返回值：容器与字面量在那里恒为未定，
  那是值位比对的旧口径；拿它判缺口会把 `let xs = [1]` 全报成缺口（首次实现 33 条，其中 30 条属这一类）。
- 名字查不到不记缺口：那一处已有 `E5-001`，同一句话不报两遍。
