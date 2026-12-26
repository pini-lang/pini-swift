#!/usr/bin/env python3
"""诊断链路中文残留与内嵌句键面门禁。

WHY THIS EXISTS
---------------
诊断文案以英文为默认、可切中文；载荷已键化进 TOML。代码里再出现中文字面量
只该剩三类非诊断内容：语言标识符 / 内建名、运行时程序值（错误值正文）、
驱动与工具自己的错误描述。本门禁把这三类显式登记进白名单，其余一律拦截。

CHECKS
------
    cjk-residue        诊断链路源码里的中文字面量未登记白名单
    stale-allowlist    白名单条目已不再出现（应删行）
    bare-keyed-call    DiagnosticText("键") 被字符串字面量构造截成原样文本（须用 .key）
    unknown-key        键面不在两张资源表里（须先登记 TOML）

Usage:
    python3 tools/diagnostics-cjk-scan.py [--self-test]
Exit status is 0 when every check passes, 1 otherwise.
"""

import os
import re
import sys
import tomllib

ROOT = os.environ.get(
    "DIAGNOSTICS_CJK_ROOT",
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
)
ALLOWLIST = os.path.join(ROOT, "tools/diagnostics-cjk-allowlist.tsv")
TABLES = {
    "zh": os.path.join(ROOT, "Sources/PiniSemantics/Resources/Diagnostics.zh.toml"),
    "en": os.path.join(ROOT, "Sources/PiniSemantics/Resources/Diagnostics.en.toml"),
}
CJK = re.compile(r"[\u4e00-\u9fff]")
STRING_LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
KEY_PATTERN = re.compile(r"^E\d-\d{3}_[a-z]\d+$")
BARE_KEYED = re.compile(r'(?<!\.)(?<!key)DiagnosticText\("(E\d-\d{3}_[a-z]\d+)"\)')
EXCLUDED_PREFIXES = (
    "Sources/PiniCLI/",
    "Sources/PiniRuntime/",
    "Sources/PiniBackendEmbedded/",
    "Sources/PiniBackendLLVM/",
    "Sources/PiniBackends/",
    "Sources/PiniBackendKit/",
    "Sources/PiniHost/Module/",
    "Sources/PiniHost/Test/",
)
EXCLUDED_FILES = {
    "Sources/PiniHost/LSP/CompletionProvider.swift",
    "Sources/PiniHost/Build/BuildPlan.swift",
    "Sources/PiniHost/Build/BuildScript.swift",
    "Sources/PiniHost/Build/GeneratedModules.swift",
    "Sources/PiniHost/Build/BuildRunner.swift",
}


def scoped(rel):
    if rel in EXCLUDED_FILES:
        return False
    return not any(rel.startswith(prefix) for prefix in EXCLUDED_PREFIXES)


def occurrences(rel, text):
    found = []
    for number, line in enumerate(text.split("\n"), 1):
        stripped = line.strip()
        if stripped.startswith("//") or stripped.startswith("///"):
            continue
        for match in STRING_LITERAL.finditer(line):
            value = match.group(1)
            if CJK.search(value):
                found.append(("%s\t%s" % (rel, value), number))
    return found


def load_allowlist():
    entries = {}
    with open(ALLOWLIST, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            key, _, _reason = line.partition("\t")[0], None, None
            parts = line.split("\t")
            entries[parts[0] + "\t" + parts[1]] = True
    return entries


def scan(allowlist):
    failures = []
    used = set()
    for dirpath, _, names in os.walk(os.path.join(ROOT, "Sources")):
        for name in sorted(names):
            if not name.endswith(".swift"):
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, ROOT)
            if not scoped(rel):
                continue
            text = open(full, encoding="utf-8").read()
            for key, number in occurrences(rel, text):
                if key in allowlist:
                    used.add(key)
                    continue
                literal = key.split("\t", 1)[1]
                failures.append("cjk-residue: %s:%d: %s" % (rel, number, literal))
    for key in sorted(allowlist):
        if key not in used:
            failures.append("stale-allowlist: %s" % key.replace("\t", " | "))
    return failures


def keyed_call_failures():
    tables = {
        lang: tomllib.load(open(path, "rb")) for lang, path in TABLES.items()
    }
    known = set(tables["en"]) | set(tables["zh"])
    failures = []
    for dirpath, _, names in os.walk(os.path.join(ROOT, "Sources")):
        for name in sorted(names):
            if not name.endswith(".swift"):
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, ROOT)
            text = open(full, encoding="utf-8").read()
            for match in BARE_KEYED.finditer(text):
                failures.append(
                    "bare-keyed-call: %s: DiagnosticText(\"%s\") -> 用 DiagnosticText.key(...)"
                    % (rel, match.group(1))
                )
            for match in re.finditer(r'DiagnosticText(?:\.key)?\("(E\d-\d{3}_[a-z]\d+)"', text):
                key = match.group(1)
                if key in known:
                    continue
                failures.append("unknown-key: %s: %s" % (rel, key))
            for match in re.finditer(r'DiagnosticText\.key\("([^"]+)"\)', text):
                key = match.group(1)
                if key not in known:
                    failures.append("unknown-key: %s: %s" % (rel, key))
    return failures


def self_test():
    base = {"x\t任务": True}
    snippet = 'let a = "任务"\nlet b = "别的"\n'
    found = occurrences("x", snippet)
    assert [key for key, _ in found] == ["x\t任务", "x\t别的"]
    uncovered = [key for key, _ in found if key not in base]
    assert uncovered == ["x\t别的"], uncovered
    assert scoped("Sources/PiniHost/Diagnostics/ErrorFormatter.swift")
    assert not scoped("Sources/PiniCLI/main.swift")
    assert not scoped("Sources/PiniHost/LSP/CompletionProvider.swift")
    assert BARE_KEYED.search('DiagnosticText("E4-001_r06")')
    assert not BARE_KEYED.search('DiagnosticText.key("E4-001_r06")')
    print("self-test PASS")


def main():
    if "--self-test" in sys.argv:
        self_test()
        return 0
    allowlist = load_allowlist()
    failures = scan(allowlist) + keyed_call_failures()
    for line in failures:
        print(line)
    print(
        "diagnostics-cjk-scan: %d 处残留 · 白名单 %d 条 · %s"
        % (len(failures), len(allowlist), "clean" if not failures else "FAILED")
    )
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
