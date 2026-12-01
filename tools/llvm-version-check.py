#!/usr/bin/env python3
# tools/llvm-version-check.py — 版本门禁：预提交与 CI 共用，声明与实际须同支线。
"""LLVM 版本门禁：声明值读 ci/llvm-version.txt，实际值由 llvm_toolchain 按同一份声明定位。

定位规则在 tools/llvm_toolchain.py：环境只能指路，不接受声明支线之外的版本，因此这条门禁
问的是「装的是不是仓库要的那一版」，而不是「PATH 里碰巧是哪一版」。补丁号不同只打印不拦；
缺工具链时看 PINI_REQUIRE_TOOLCHAIN：为 1 记失败，否则跳过并说明。退出码 0 通过或跳过，1 不符。
"""

import os
import sys

import llvm_toolchain

ROOT = llvm_toolchain.ROOT


def self_test():
    """阳性对照：同支线与补丁漂移放行，跨支线与读不出的形态拦下。"""
    cases = [
        ("23.1.6", "23.1.6", True),
        ("23.1.6", "23.1.9", True),
        ("23.1.6", "23.2.0", False),
        ("23.1.6", "22.1.6", False),
        ("", "23.1.6", False),
        ("23.1.6", "clang", False),
    ]
    for declared, actual, expected in cases:
        if llvm_toolchain.same_branch(actual, declared) != expected:
            return f"自检失败：声明 {declared!r} 对实际 {actual!r} 判错了"
    return ""


def main():
    if "--self-test" in sys.argv[1:]:
        problem = self_test()
        if problem:
            print(f" 行不通  [工具链] {problem}", file=sys.stderr)
            return 1
        print("自检通过：同支线与补丁漂移放行，跨支线与读不出的形态拦下")
        return 0
    declared = llvm_toolchain.declared_version()
    if not declared:
        rel = os.path.relpath(llvm_toolchain.DECLARED, ROOT)
        print(f" 行不通  [工具链] 读不到声明件 {rel}，版本无从判定", file=sys.stderr)
        return 1
    state, directory, version = llvm_toolchain.locate()
    if state == llvm_toolchain.MISMATCH:
        print(f" 行不通  [工具链] {llvm_toolchain.problem_text(state, directory, version)}",
              file=sys.stderr)
        if version:
            print("   装回声明的主次版本，或用 PINI_LLVM_BIN 指到该版的 bin；"
                  "确实要换版本时先改声明件，再重跑全量门禁。", file=sys.stderr)
        else:
            print("   PINI_LLVM_BIN 要指到含 clang / lli / opt 的 bin 目录。", file=sys.stderr)
        return 1
    if state == llvm_toolchain.ABSENT:
        reason = "找不到 LLVM（声明支线的目录、llvm-config、PATH、Homebrew 前缀都没有）"
        if os.environ.get("PINI_REQUIRE_TOOLCHAIN") == "1":
            print(f" 行不通  [工具链] {reason}；PINI_REQUIRE_TOOLCHAIN=1 不许跳过",
                  file=sys.stderr)
            return 1
        print(f" 跳过  [工具链] {reason}；LLVM 相关判据本轮不取")
        return 0
    note = "" if version == declared else f" · 补丁号不同（声明 {declared}），不拦"
    print(f"[工具链] LLVM {version}（{directory}）{note}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
