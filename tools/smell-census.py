#!/usr/bin/env python3
# tools/smell-census.py — 坏味道普查：按类给出工作区各项目的只读读数。
# 五类：大文件 / 长函数 / 名称串分派 / 致命兜底 / 各项目体量。判据只看读数，不改源码。
"""坏味道普查（只读）。

默认扫描仓库所在的整个工作区（父目录中带 `.git` 的兄弟项目一并纳入），
也可以 `--workspace DIR` 指定根、`--project NAME` 只扫一个项目。
输出按项目分块，块内按数值降序、同值按路径升序，保证两次运行逐字节一致。

退出码：0 正常 · 2 参数或目录不满足。

用法：python3 tools/smell-census.py [--workspace DIR] [--project NAME] [--top N]
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

BIG_FILE_LINES = 600
LONG_FUNC_LINES = 150

# 每个项目：扫描根（相对项目目录，可用通配）、扩展名、跳过目录名、统计口径的语言。
PROJECTS = {
    "pini-swift": {
        "roots": ["Sources"],
        "exts": {".swift"},
        "skip": {".build", ".git", "__pycache__"},
    },
    "pini-bootstrap": {
        "roots": ["packages/*/src", "stdlib/src", "lsp/src"],
        "exts": {".pini"},
        "skip": {".build", ".git", "dist", "seed", "__pycache__"},
        # 生成物由脚本产出，不按手写源码计坏味道。
        "generated": {"packages/diagnostics/src/_internal/messages.pini"},
    },
    "tree-sitter-pini": {
        "roots": ["grammar.js", "queries"],
        "exts": {".js", ".scm"},
        "skip": {"node_modules", ".git", "src"},
    },
    "pini.nvim": {
        "roots": ["lua", "plugin", "ftplugin", "ftdetect", "lsp", "queries"],
        "exts": {".lua", ".scm"},
        "skip": {".git", "upstream", "tests"},
    },
    "zed-pini": {
        "roots": ["src", "scripts"],
        "exts": {".rs", ".py"},
        "skip": {"target", ".git", "grammars", "languages"},
    },
}

SWIFT_FUNC_RE = re.compile(
    r"^(\s*)(?:private |internal |public |fileprivate |static |final |override |mutating |@\w+ )*"
    r"(?:func|init|deinit)\s+([A-Za-z_][A-Za-z0-9_]*)"
)
PINI_FUNC_RE = re.compile(r"^(\s*)([^\s;:#]+)::(?:func|self|own|test|unsafe)\b")
SWIFT_STRING_CASE_RE = re.compile(r'\bcase\s+"(?:[^"\\]|\\.)*"')
PINI_STRING_CASE_RE = re.compile(r'\bcase\s+"(?:[^"\\]|\\.)*"')
SWIFT_FATAL_RE = re.compile(r"fatalError\(")
SWIFT_TRY_BANG_RE = re.compile(r"try!")
PINI_TRAP_RE = re.compile(r"\btrap\(")


def discover_projects(workspace: Path, only: str | None):
    names = [only] if only else []
    if not names:
        if (workspace / "Package.swift").is_file() and (workspace / "Sources").is_dir():
            names = ["pini-swift"]
        elif workspace.name in PROJECTS:
            names = [workspace.name]
        else:
            for entry in sorted(workspace.iterdir()):
                if entry.is_dir() and entry.name in PROJECTS and (entry / ".git").exists():
                    names.append(entry.name)
    out = []
    for name in names:
        single = (name == "pini-swift" and (workspace / "Sources").is_dir()
                  and (workspace / "tools").is_dir())
        path = workspace if (workspace.name == name or single) else workspace / name
        if (path / ".git").exists() and name in PROJECTS:
            out.append((name, path))
    return out


def collect_files(project: str, root: Path):
    spec = PROJECTS[project]
    files = []
    for pattern in spec["roots"]:
        for path in sorted(root.glob(pattern)):
            if path.is_file():
                if path.suffix in spec["exts"]:
                    files.append(path)
                continue
            for dirpath, dirnames, filenames in os.walk(path):
                dirnames[:] = sorted(d for d in dirnames if d not in spec["skip"])
                for fn in sorted(filenames):
                    p = Path(dirpath) / fn
                    if p.suffix in spec["exts"]:
                        files.append(p)
    return sorted(set(files))


def strip_swift_noise(line: str) -> str:
    code = re.sub(r"//.*", "", line)
    return re.sub(r'"(?:\\.|[^"\\])*"', '""', code)


def swift_functions(lines):
    """产出 (行数, 名称, 起始行) —— 花括号配对，含嵌套函数体。"""
    out = []
    i = 0
    while i < len(lines):
        m = SWIFT_FUNC_RE.match(lines[i])
        if not m:
            i += 1
            continue
        depth = 0
        started = False
        j = i
        while j < len(lines):
            code = strip_swift_noise(lines[j])
            depth += code.count("{") - code.count("}")
            if "{" in code:
                started = True
            if started and depth <= 0:
                break
            j += 1
        if started:
            out.append((j - i + 1, m.group(2), i + 1))
        i = j + 1
    return out


def pini_functions(lines):
    """产出 (行数, 名称, 起始行) —— 缩进配对；签名可跨行，止于以冒号结尾的声明行。"""
    out = []
    i = 0
    while i < len(lines):
        m = PINI_FUNC_RE.match(lines[i])
        if not m:
            i += 1
            continue
        indent = len(m.group(1))
        j = i
        while j < len(lines) and not lines[j].rstrip().endswith(":"):
            j += 1
        if j >= len(lines):
            i = j + 1
            continue
        k = j + 1
        end = j
        while k < len(lines):
            raw = lines[k]
            if raw.strip() == "":
                k += 1
                continue
            if len(raw) - len(raw.lstrip(" ")) <= indent:
                break
            end = k
            k += 1
        out.append((end - i + 1, m.group(2), i + 1))
        i = j + 1
    return out


def scan_project(name: str, root: Path, top: int):
    files = [
        p for p in collect_files(name, root)
        if p.relative_to(root).as_posix() not in PROJECTS[name].get("generated", set())
    ]
    stats = {
        "name": name,
        "root": root,
        "files": len(files),
        "lines": 0,
        "sizes": [],
        "functions": [],
        "name_cases": 0,
        "name_case_files": [],
        "fatal": 0,
        "try_bang": 0,
        "trap": 0,
    }
    for path in files:
        rel = path.relative_to(root).as_posix()
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        lines = text.split("\n")
        n = text.count("\n")
        stats["lines"] += n
        stats["sizes"].append((n, rel))
        if path.suffix == ".swift":
            stats["functions"].extend((ln, fn, rel) for ln, fn, _ in swift_functions(lines))
            stats["fatal"] += len(SWIFT_FATAL_RE.findall(text))
            stats["try_bang"] += len(SWIFT_TRY_BANG_RE.findall(text))
            cases = len(SWIFT_STRING_CASE_RE.findall(text))
        elif path.suffix == ".pini":
            stats["functions"].extend((ln, fn, rel) for ln, fn, _ in pini_functions(lines))
            stats["trap"] += len(PINI_TRAP_RE.findall(text))
            cases = len(PINI_STRING_CASE_RE.findall(text))
        else:
            cases = 0
        if cases:
            stats["name_cases"] += cases
            stats["name_case_files"].append((cases, rel))
    stats["sizes"].sort(key=lambda x: (-x[0], x[1]))
    stats["functions"].sort(key=lambda x: (-x[0], x[2], x[1]))
    stats["name_case_files"].sort(key=lambda x: (-x[0], x[1]))
    stats["big"] = [x for x in stats["sizes"] if x[0] > BIG_FILE_LINES][:top]
    stats["long"] = [x for x in stats["functions"] if x[0] > LONG_FUNC_LINES][:top]
    stats["big_total"] = sum(1 for x in stats["sizes"] if x[0] > BIG_FILE_LINES)
    stats["long_total"] = sum(1 for x in stats["functions"] if x[0] > LONG_FUNC_LINES)
    stats["name_files_top"] = stats["name_case_files"][:top]
    return stats


def render(stats, top: int):
    out = []
    out.append("== %s ==" % stats["name"])
    out.append("files: %d  lines: %d" % (stats["files"], stats["lines"]))
    out.append("big-files(>%d): %d total" % (BIG_FILE_LINES, stats["big_total"]))
    for n, rel in stats["big"]:
        out.append("  %5d  %s" % (n, rel))
    out.append("long-functions(>%d): %d total" % (LONG_FUNC_LINES, stats["long_total"]))
    for n, fn, rel in stats["long"]:
        short = rel.split("/")[-1]
        out.append("  %5d  %s  (%s)" % (n, fn, short))
    out.append("name-string-case: %d" % stats["name_cases"])
    for n, rel in stats["name_files_top"]:
        out.append("  %5d  %s" % (n, rel))
    if stats["name"] == "pini-bootstrap":
        out.append("fatal: trap=%d" % stats["trap"])
    else:
        out.append("fatal: fatalError=%d try!=%d" % (stats["fatal"], stats["try_bang"]))
    return "\n".join(out)


def main():
    here = Path(__file__).resolve().parent.parent
    default_ws = here.parent if (here.parent / "pini-bootstrap").exists() else here
    ap = argparse.ArgumentParser(description="坏味道普查（只读）")
    ap.add_argument("--workspace", default=str(default_ws))
    ap.add_argument("--project", default=None)
    ap.add_argument("--top", type=int, default=12)
    args = ap.parse_args()

    workspace = Path(args.workspace).resolve()
    if not workspace.is_dir():
        print("smell-census: workspace 不存在: %s" % workspace, file=sys.stderr)
        return 2
    projects = discover_projects(workspace, args.project)
    if not projects:
        print("smell-census: 未发现带 .git 的目标项目于 %s" % workspace, file=sys.stderr)
        return 2
    blocks = [render(scan_project(name, root, args.top), args.top) for name, root in projects]
    print("\n\n".join(blocks))
    return 0


if __name__ == "__main__":
    sys.exit(main())
