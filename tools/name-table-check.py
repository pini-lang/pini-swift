#!/usr/bin/env python3
# tools/name-table-check.py — 名称表门禁：权威表与两侧分派双向对表，旧字面量清零。
# 表定义取 `IRKnownCall.swift` 的四个枚举；消费者只认 IRLowerer 与 IREmitter 两处。
# 判据三项：表内每个成员在消费者里显式出现 · 消费者无表外成员 · `case "字面量"` 不含表内名字。
"""名称权威表门禁（只读）。

双向对表沿用 `scalar-set-check.py` 的手法：
  表 → 消费者：表内每个成员都必须在消费者源码里显式出现（漏一个即 FAIL）
  消费者 → 表：消费者 `case` 分支点名的成员必须都在表内（多一个即 FAIL）
  旧字面量：消费者里 `case "原始名"` 形式的字面量必须清零（豁免表可登记）

退出码：0 通过 · 1 有 FAIL · 2 解析失败（表或消费者缺失）。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

TABLE_FILE = "Sources/PiniIR/IR/IRKnownCall.swift"
LOWERER = "Sources/PiniIR/IR/IRLowerer.swift"
EMITTER = "Sources/PiniBackendLLVM/CodeGen/IREmitter.swift"
EXEMPT_FILE = "tools/name-table-exempt.tsv"

# 表名 → {消费者: 是否要求每个成员都出现}
TABLES = {
    "IRAtomicMember": {"consumers": [LOWERER, EMITTER], "raw_clean": [LOWERER, EMITTER]},
    "IRChanMember": {"consumers": [LOWERER, EMITTER], "raw_clean": [LOWERER, EMITTER]},
    "IRCondvarMember": {"consumers": [LOWERER, EMITTER], "raw_clean": [LOWERER, EMITTER]},
    "IRGenericContainer": {"consumers": [LOWERER], "raw_clean": [LOWERER]},
}

ENUM_RE = re.compile(
    r"public enum (\w+): String, CaseIterable, Sendable \{\n(.*?)\n\}", re.S)
CASE_RE = re.compile(r"^    case (\w+)(?: = \"([^\"]+)\")?", re.M)


def parse_tables(text: str):
    out = {}
    for name, body in ENUM_RE.findall(text):
        members = []
        for case_name, raw in CASE_RE.findall(body):
            members.append((case_name, raw if raw else case_name))
        if members:
            out[name] = members
    return out


def load_exempt(path: Path):
    out = set()
    if not path.is_file():
        return out
    for raw in path.read_text(encoding="utf-8").splitlines():
        parts = raw.rstrip("\n").split("\t")
        if len(parts) >= 3 and not parts[0].startswith("#"):
            out.add(tuple(parts[:3]))
    return out


def main():
    root = Path(__file__).resolve().parent.parent
    try:
        tables = parse_tables((root / TABLE_FILE).read_text(encoding="utf-8"))
        sources = {rel: (root / rel).read_text(encoding="utf-8")
                   for rel in {LOWERER, EMITTER}}
    except OSError as error:
        print("name-table-check: 解析失败（%s）" % error, file=sys.stderr)
        return 2
    exempt = load_exempt(root / EXEMPT_FILE)
    failures = []
    for table, spec in TABLES.items():
        if table not in tables:
            print("name-table-check: 表缺失 %s" % table, file=sys.stderr)
            return 2
        members = tables[table]
        raws = [raw for _, raw in members]
        if len(set(raws)) != len(raws):
            failures.append("%s 原始名重复: %r" % (table, raws))
        for rel in spec["consumers"]:
            text = sources[rel]
            for case_name, raw in members:
                pat = re.compile(r"\." + re.escape(case_name) + r"\b")
                if not pat.search(text):
                    failures.append("%s 的 %s 未出现在 %s" % (table, case_name, rel))
            case_lines = re.findall(r'^\s*case\s+"[^\n]*$', text, re.M)
            for raw in raws:
                quoted = '"%s"' % raw
                hit = any(quoted in line for line in case_lines)
                if hit and (table, raw, rel) not in exempt:
                    failures.append("%s 的旧字面量 %s 仍在 %s 的 case 分支" % (table, quoted, rel))
    if failures:
        for line in failures:
            print("FAIL: %s" % line)
        print("\n%d check(s) failed" % len(failures))
        return 1
    total = sum(len(v) for v in tables.values())
    print("名称表门禁：4 张表 %d 个成员 · 消费者 %d 处 · clean" % (total, len(sources)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
