#!/usr/bin/env python3
# tools/typed-pointer-check.py — 指针拼写门禁：发射产物里指针只许写 `ptr`。
"""指针拼写门禁：examples/ 下每个单文件与包各发射一次，按五族找带类型的指针拼写。

带类型的指针拼写（`i8*` / `%pini_array*` / `%struct.X*` …）在 LLVM 里已废，clang 仍静默接受，
故漏写一处不会有任何读数变红——本判据就是那处会红的地方。字符串字面量先剔除再找，否则常量里
的星号会误报。工作区根不按单包发射：复制到临时目录 `pini build`，再扫各包生成的 `.ll`。
退出码 0 通过，1 有泄漏，2 环境不满足。
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXAMPLES = os.path.join(ROOT, "examples")
DEFAULT_BIN = os.path.join(ROOT, ".build/release/pini")
TIMEOUT = 60
POINTER = re.compile(
    r"\bi[0-9]+\*+"
    r"|%pini_[a-z0-9_]+\*"
    r"|%(?:struct|object|enum)\.[A-Za-z0-9_.]+\*"
)
# IR 里的串常量是 `c"..."`，转义只有 `\xx`，不含引号；整段剔掉再找。
STRING = re.compile(r'c"[^"]*"')


def hits(text):
    """返回 (行号, 行) 列表：命中带类型指针拼写的行。"""
    found = []
    for number, line in enumerate(text.split("\n"), 1):
        if POINTER.search(STRING.sub('c""', line)):
            found.append((number, line.strip()))
    return found


def entries():
    """examples/ 下的单文件与带 pini.toml 的包：包按清单路径发射，`emit` 认那份清单。"""
    found = []
    for name in sorted(os.listdir(EXAMPLES)):
        path = os.path.join(EXAMPLES, name)
        if name.endswith(".pini") and os.path.isfile(path):
            found.append((name, path))
        elif name != "golden" and os.path.isdir(path) and os.path.isfile(
            os.path.join(path, "pini.toml")
        ):
            found.append((name, os.path.join(path, "pini.toml")))
    return found


def is_workspace(directory):
    """目录的清单含 [workspace] 表头时答真：工作区根要整树构建，不能按单包发射。"""
    manifest = os.path.join(directory, "pini.toml")
    if not os.path.isfile(manifest):
        return False
    try:
        with open(manifest, encoding="utf-8") as handle:
            return any(line.strip() == "[workspace]" for line in handle)
    except OSError:
        return False


def self_test():
    """阳性对照：带类型的指针必报，`ptr` 与串常量里的星号必不报。"""
    cases = [
        ('define i8* @f(i8* %a)', True),
        (" %t1 = call ptr @f(ptr %a)", False),
        (" %s = getelementptr [17 x i8], ptr @.s, i32 0, i32 16", False),
        ('@.s = private constant [4 x i8] c"i8*"', False),
        (" %slot = alloca %pini_array*", True),
        (" %p = getelementptr %struct.P, ptr %q, i32 0, i32 1", False),
        (" %e = call ptr @g(%enum.E* %x)", True),
    ]
    for text, expected in cases:
        if bool(hits(text)) != expected:
            return f"自检失败：{text!r} 判错了"
    return ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        problem = self_test()
        if problem:
            print(f" 行不通  [指针拼写] {problem}", file=sys.stderr)
            return 1
        print("指针拼写门禁：自检通过（带类型的指针必报，`ptr` 与串常量不报）")
        return 0
    binary = os.environ.get("PINI_BIN") or DEFAULT_BIN
    if not os.access(binary, os.X_OK):
        print(f" 行不通  [指针拼写] 缺可执行的 pini（{binary}）；先 swift build -c release",
              file=sys.stderr)
        return 2
    leaked, failed = [], []
    with tempfile.TemporaryDirectory(prefix="pini-typed-pointer-") as scratch:
        for name, source in entries():
            directory = os.path.dirname(source)
            needs_build = not name.endswith(".pini") and (
                is_workspace(directory) or os.path.isfile(os.path.join(directory, "build.pini"))
            )
            if needs_build:
                workspace = os.path.join(scratch, name.replace("/", "_"))
                shutil.copytree(directory, workspace,
                                ignore=shutil.ignore_patterns(".build"))
                done = subprocess.run(
                    [binary, "build", workspace],
                    stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=TIMEOUT)
                if done.returncode != 0:
                    detail = (done.stderr or done.stdout).strip().splitlines()
                    failed.append((name, detail[0] if detail else "构建失败"))
                    continue
                for dirpath, dirnames, filenames in os.walk(os.path.join(workspace, ".build")):
                    dirnames.sort()
                    for filename in sorted(filenames):
                        if not filename.endswith(".ll"):
                            continue
                        full = os.path.join(dirpath, filename)
                        rel = os.path.relpath(full, workspace)
                        with open(full, encoding="utf-8") as handle:
                            text = handle.read()
                        for number, line in hits(text)[:3]:
                            leaked.append((f"{name}/{rel}", number, line))
                continue
            out = os.path.join(scratch, name.replace("/", "_") + ".ll")
            done = subprocess.run(
                [binary, "emit", source, "-o", out],
                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=TIMEOUT)
            if done.returncode != 0:
                detail = (done.stderr or done.stdout).strip().splitlines()
                failed.append((name, detail[0] if detail else "发射失败"))
                continue
            with open(out, encoding="utf-8") as handle:
                text = handle.read()
            for number, line in hits(text)[:3]:
                leaked.append((name, number, line))
    if not leaked and not failed:
        print(f"指针拼写门禁：通过（{len(entries())} 个产物里指针只写 `ptr`）")
        return 0
    for name, number, line in leaked:
        print(f"{name}:{number}: [带类型的指针] {line}", file=sys.stderr)
    for name, detail in failed:
        print(f"{name}: [发射失败] {detail}", file=sys.stderr)
    print(" 行不通  [指针拼写] 指针在文本里一律写 `ptr`：标签进文本前要过 IRBuilder.printed",
          file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
