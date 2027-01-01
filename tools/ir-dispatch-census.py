#!/usr/bin/env python3
# tools/ir-dispatch-census.py — 分发契约：按 IR 节点变体核各分发点的显式覆盖。
# 判据面是 pini-swift 六处整表分发（矩阵差集要清零或登记豁免）；自举侧只记读数。
# 默认警告级退出码 0；`--strict` 下 Swift 差集非空即退出码 1；解析失败退出码 2。
"""IR 分发契约普查（只读）。

分母：`IRNode.swift` 的 `IRExpr` / `IRStmt` 变体；分子：六处分发点里 `case` 模式显式点名的变体。
自举侧（`node.pini` 的 `[IrExprKind]` / `[IrStmtKind]`）按变体同一口径记各点覆盖读数与
数字类别比较数，不判差集：自举后端按类别码整数分派，站点职责也不同（校验 / 降载 / 发射各覆盖一部分）。
豁免登记在 `tools/ir-dispatch-exempt.tsv`，列为 项 · 变体 · 分发点 · 理由。

用法：python3 tools/ir-dispatch-census.py [--workspace DIR] [--strict] [--matrix]
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

SWIFT_SITES = {
    "emitter": "Sources/PiniBackendLLVM/CodeGen/IREmitter.swift",
    "validator": "Sources/PiniIR/IR/IRValidator.swift",
    "embedded": "Sources/PiniBackendEmbedded/EmbeddedMinBackend.swift",
    "json": "Sources/PiniBackends/JSONBackend.swift",
    "printer": "Sources/PiniIR/IR/IRPrinter.swift",
    "async": "Sources/PiniIR/IR/AsyncStateMachine.swift",
}

BOOTSTRAP_NODE = "packages/ir/src/api/node.pini"
BOOTSTRAP_SITES = {
    "validate": "packages/ir/src/api/validate.pini",
    "expr": "packages/ir/src/api/expr.pini",
    "stmt": "packages/ir/src/api/stmt.pini",
    "share": "packages/ir/src/api/share.pini",
    "async_form": "packages/ir/src/api/async_form.pini",
    "eval_code": "packages/backend-eval/src/_internal/code.pini",
    "llvm_bodies": "packages/backend-llvm/src/_internal/bodies.pini",
}
NUMERIC_KIND_RE = re.compile(r"\.kind\s*==\s*\d+")


def swift_variants(path: Path, name: str):
    text = path.read_text(encoding="utf-8")
    m = re.search(r"enum " + name + r": Equatable \{(.*?)\n\}", text, re.S)
    if not m:
        raise ValueError("未找到枚举 %s" % name)
    return re.findall(r"\n    case ([A-Za-z_][A-Za-z0-9_]*)", m.group(1))


def pini_variants(path: Path, name: str):
    lines = path.read_text(encoding="utf-8").splitlines()
    out = []
    inside = False
    for line in lines:
        s = line.strip()
        if s == "[%s]" % name:
            inside = True
            continue
        if not inside:
            continue
        if not s:
            continue
        if s.startswith(";") or s.startswith("#"):
            continue
        if s.startswith("["):
            break
        out.append(s.split()[0])
    if not out:
        raise ValueError("未找到枚举 [%s]" % name)
    return out


def present_swift(text: str, variant: str) -> bool:
    """`case` 模式可跨行：行首 `case` 起到首个冒号止，期间的 `.变体` 都算显式点名。"""
    pat = re.compile(r"\." + re.escape(variant) + r"\b")
    in_case = False
    for line in text.splitlines():
        s = line.lstrip()
        if s.startswith("case ") or s.startswith("case\t"):
            in_case = True
        if in_case and pat.search(s):
            return True
        if in_case and ":" in s:
            in_case = False
    return False


def present_pini(text: str, variant: str) -> bool:
    return re.search(r"\." + re.escape(variant) + r"\b", text) is not None


def load_exempt(path: Path):
    out = set()
    if not path.is_file():
        return out
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) >= 4:
            out.add((parts[0], parts[1], parts[2]))
    return out


def resolve_root(workspace: Path, name: str, marker: str):
    """优先取 workspace/<name>，单仓检出（workspace 即仓根）按 marker 认领。"""
    cand = workspace / name
    if (cand / marker).exists():
        return cand
    if (workspace / marker).exists():
        return workspace
    return None


def main():
    here = Path(__file__).resolve().parent.parent
    default_ws = here.parent if (here.parent / "pini-bootstrap").exists() else here
    ap = argparse.ArgumentParser(description="IR 分发契约普查（只读）")
    ap.add_argument("--workspace", default=str(default_ws))
    ap.add_argument("--strict", action="store_true")
    ap.add_argument("--matrix", action="store_true")
    args = ap.parse_args()
    workspace = Path(args.workspace).resolve()
    exempt = load_exempt(here / "tools" / "ir-dispatch-exempt.tsv")
    if not workspace.is_dir():
        print("ir-dispatch-census: workspace 不存在: %s" % workspace, file=sys.stderr)
        return 2
    swift_root = resolve_root(workspace, "pini-swift", "Sources/PiniIR/IR/IRNode.swift")
    boot_root = resolve_root(workspace, "pini-bootstrap", BOOTSTRAP_NODE)
    if swift_root is None:
        print("ir-dispatch-census: 找不到 pini-swift 源码树于 %s" % workspace, file=sys.stderr)
        return 2
    try:
        node = swift_root / "Sources/PiniIR/IR/IRNode.swift"
        swift_enums = {
            "IRExpr": swift_variants(node, "IRExpr"),
            "IRStmt": swift_variants(node, "IRStmt"),
        }
        boot_enums = {}
        if boot_root is not None:
            boot_node = boot_root / BOOTSTRAP_NODE
            boot_enums = {
                "IrExprKind": pini_variants(boot_node, "IrExprKind"),
                "IrStmtKind": pini_variants(boot_node, "IrStmtKind"),
            }
        swift_texts = {}
        for site, rel in SWIFT_SITES.items():
            path = swift_root / rel
            if not path.is_file():
                raise ValueError("缺分发点文件: %s" % rel)
            swift_texts[site] = path.read_text(encoding="utf-8")
        boot_texts = {}
        if boot_root is not None:
            for site, rel in BOOTSTRAP_SITES.items():
                path = boot_root / rel
                if not path.is_file():
                    raise ValueError("缺分发点文件: %s" % rel)
                boot_texts[site] = path.read_text(encoding="utf-8")
    except (OSError, ValueError) as error:
        print("ir-dispatch-census: 解析失败（%s）" % error, file=sys.stderr)
        return 2

    total_swift = sum(len(v) for v in swift_enums.values())
    total_boot = sum(len(v) for v in boot_enums.values())
    gaps = []
    print("== pini-swift ==")
    for enum_name, variants in swift_enums.items():
        print("%s 变体: %d" % (enum_name, len(variants)))
    for site in SWIFT_SITES:
        hit = sum(
            1 for vs in swift_enums.values() for v in vs
            if present_swift(swift_texts[site], v))
        print("  %-10s %d/%d" % (site, hit, total_swift))
    for enum_name, variants in swift_enums.items():
        for variant in variants:
            for site in SWIFT_SITES:
                if present_swift(swift_texts[site], variant):
                    continue
                if ("swift", variant, site) not in exempt:
                    gaps.append((enum_name, variant, site))
    if boot_root is None:
        print("== pini-bootstrap（缺兄弟仓，跳过读数） ==")
    else:
        print("== pini-bootstrap（读数，不判差集） ==")
        for enum_name, variants in boot_enums.items():
            print("%s 变体: %d" % (enum_name, len(variants)))
        for site in BOOTSTRAP_SITES:
            hit = sum(
                1 for vs in boot_enums.values() for v in vs
                if present_pini(boot_texts[site], v))
            print("  %-12s %d/%d" % (site, hit, total_boot))
        numeric = len(NUMERIC_KIND_RE.findall(boot_texts["llvm_bodies"]))
        print("llvm_bodies 数字类别比较: %d 处" % numeric)
    if args.matrix:
        for enum_name, variants in swift_enums.items():
            for variant in variants:
                marks = "".join(
                    "o" if present_swift(swift_texts[s], variant) else "."
                    for s in SWIFT_SITES)
                print("M %-6s %-28s %s" % (enum_name, variant, marks))
    for enum_name, variant, site in gaps:
        print("GAP: %s.%s  缺于 %s" % (enum_name, variant, site))
    if not gaps:
        print("ir dispatch census: clean")
        return 0
    print("未豁免差集: %d 处（豁免表 %d 条）" % (len(gaps), len(exempt)))
    return 1 if args.strict else 0


if __name__ == "__main__":
    sys.exit(main())
