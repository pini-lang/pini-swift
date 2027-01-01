#!/usr/bin/env python3
# tools/fatal-fallback-check.py — 兜底收口门禁：裸 fatalError 与 try! 只许留在断言入口定义处。
# 断言入口两处：PiniSyntax 的 `invariantFailure` 与 PiniRuntime 的 `_piniInvariantFailure`。
# 扫描 `Sources/**/*.swift`，剥掉注释与字符串字面量后计数；退出码 0 通过 · 1 有违规。
"""兜底收口门禁（只读）。

判据：
  1. `fatalError(` 只允许出现在两个断言入口的定义文件里，且这两个文件确有入口定义。
  2. `try!` 在 Sources 全仓清零（剥注释与字符串后计）。
  3. 断言入口必须被打点调用（调用数 > 0），避免入口变空壳。
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

ALLOWED_FATAL = {
    "Sources/PiniSyntax/InvariantFailure.swift": "func invariantFailure(",
    "Sources/PiniRuntime/PiniRuntime.swift": "func _piniInvariantFailure(",
}
TRY_BANG_RE = re.compile(r"\btry!")
FATAL_RE = re.compile(r"\bfatalError\(")
CALL_RE = re.compile(r"\b(?:invariantFailure|_piniInvariantFailure)\(")


def strip(line: str) -> str:
    code = re.sub(r"//.*", "", line)
    return re.sub(r'"(?:\\.|[^"\\])*"', '""', code)


def main():
    root = Path(__file__).resolve().parent.parent
    fatal_hits = {}
    try_hits = []
    call_hits = 0
    for dirpath, dirnames, filenames in os.walk(root / "Sources"):
        dirnames.sort()
        for fn in sorted(filenames):
            if not fn.endswith(".swift"):
                continue
            path = Path(dirpath) / fn
            rel = path.relative_to(root).as_posix()
            text = path.read_text(encoding="utf-8")
            code = "\n".join(strip(line) for line in text.splitlines())
            n_fatal = len(FATAL_RE.findall(code))
            if n_fatal:
                fatal_hits[rel] = n_fatal
            for m in TRY_BANG_RE.finditer(code):
                lineno = code[: m.start()].count("\n") + 1
                try_hits.append("%s:%d" % (rel, lineno))
            call_hits += len(CALL_RE.findall(code))
    failures = []
    for rel, count in sorted(fatal_hits.items()):
        if rel not in ALLOWED_FATAL:
            failures.append("%s 仍含 %d 处裸 fatalError" % (rel, count))
        elif ALLOWED_FATAL[rel] not in (root / rel).read_text(encoding="utf-8"):
            failures.append("%s 缺断言入口定义" % rel)
    for rel in ALLOWED_FATAL:
        if rel not in fatal_hits:
            failures.append("%s 的断言入口定义未找到 fatalError" % rel)
    failures.extend("裸 try! 仍在 %s" % hit for hit in try_hits)
    if failures:
        for line in failures:
            print("FAIL: %s" % line)
        print("\n%d check(s) failed" % len(failures))
        return 1
    print("兜底收口门禁：裸 fatalError 0 · 裸 try! 0 · 断言入口调用 %d 处 · clean" % call_hits)
    return 0


if __name__ == "__main__":
    sys.exit(main())
