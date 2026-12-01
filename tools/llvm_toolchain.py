#!/usr/bin/env python3
# tools/llvm_toolchain.py — LLVM 定位：版本取自仓库声明，环境只能指路。
"""LLVM 工具链定位：版本来自 ci/llvm-version.txt，候选目录由声明推导后逐个复核。

环境变量 PINI_LLVM_BIN 只用来指路：它指的目录版本不符时直接判不符，不再另找——显式指错
应当被看见，而不是被悄悄绕开。凡需要 clang / lli / opt 的仓库脚本都从这里取，免得各自
硬编码宿主路径、各自认一套工具链。命令行只有一处用法：`工具名` 打印声明版本下的绝对路径。
"""

import os
import re
import subprocess
import sys

OK, MISMATCH, ABSENT = "ok", "mismatch", "absent"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DECLARED = os.path.join(ROOT, "ci", "llvm-version.txt")
VERSION_RE = re.compile(r"\b(\d+\.\d+(?:\.\d+)?)\b")


def declared_version(path=DECLARED):
    """读声明件：第一行非空且非注释的内容即版本；读不到返回空串。"""
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                text = line.split("#", 1)[0].strip()
                if text:
                    return text
    except OSError:
        return ""
    return ""


def version_key(text):
    """主次两段；不是数字形态返回 None。"""
    parts = text.split(".")
    if len(parts) < 2 or not all(part.isdigit() for part in parts[:2]):
        return None
    return int(parts[0]), int(parts[1])


def same_branch(actual, declared):
    """主次版本相同即同支线，补丁号不参与判定。"""
    left, right = version_key(actual), version_key(declared)
    return left is not None and left == right


def clang_version(bindir):
    """目录里 clang 的版本号；该目录没有可用 clang 时返回空串。"""
    path = os.path.join(bindir, "clang")
    if not os.access(path, os.X_OK):
        return ""
    try:
        found = subprocess.run(
            [path, "--version"], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return ""
    if found.returncode != 0 or not found.stdout:
        return ""
    match = VERSION_RE.search(found.stdout.split("\n", 1)[0])
    return match.group(1) if match else ""


def candidate_directories(version):
    """按声明推导候选目录，再接环境线索：顺序即优先次序，重复项去掉。

    发行版布局、brew 的支线与具体 keg 都按声明拼出；`/opt/*/opt/llvm/bin` 这类无版本
    别名也留着，但它同样要过版本复核，别名指向别版时不会被当成命中。
    """
    major = version.split(".")[0]
    directories = [
        "/usr/lib/llvm-%s/bin" % major,
        "/opt/homebrew/opt/llvm@%s/bin" % major,
        "/usr/local/opt/llvm@%s/bin" % major,
        "/opt/homebrew/Cellar/llvm/%s/bin" % version,
        "/usr/local/Cellar/llvm/%s/bin" % version,
        "/opt/homebrew/opt/llvm/bin",
        "/usr/local/opt/llvm/bin",
    ]
    try:
        found = subprocess.run(
            ["llvm-config", "--bindir"], capture_output=True, text=True, timeout=10)
        if found.returncode == 0 and found.stdout.strip():
            directories.append(found.stdout.strip())
    except (OSError, subprocess.SubprocessError):
        pass
    directories += [entry for entry in os.environ.get("PATH", "").split(os.pathsep) if entry]
    unique = []
    for directory in directories:
        if directory not in unique:
            unique.append(directory)
    return unique


def locate():
    """返回 (状态, 目录, 版本)：显式指定却版本不符时判不符，不再继续找别处。"""
    declared = declared_version()
    if not declared:
        return ABSENT, "", ""
    explicit = os.environ.get("PINI_LLVM_BIN", "")
    if explicit:
        version = clang_version(explicit)
        if same_branch(version, declared):
            return OK, explicit, version
        return MISMATCH, explicit, version
    fallback = ("", "")
    for directory in candidate_directories(declared):
        version = clang_version(directory)
        if not version:
            continue
        if same_branch(version, declared):
            return OK, directory, version
        if not fallback[0]:
            fallback = (directory, version)
    if fallback[0]:
        return MISMATCH, fallback[0], fallback[1]
    return ABSENT, "", ""


def bin_directory():
    """声明支线下的工具目录；没有或不符都答 None，由调用方按自己的口径报缺。"""
    state, directory, _ = locate()
    return directory if state == OK else None


def problem_text(state, directory, version):
    """未命中的原因句：没装、目录里没工具、版本不符，三种毛病的修法不同。"""
    if state == ABSENT:
        return "未找到声明版本的 LLVM（%s）" % (declared_version() or "声明件缺失")
    if not version:
        return "PINI_LLVM_BIN 指的目录没有可用 clang：%s" % directory
    return "主次版本不符：声明 %s，实际 %s（%s）" % (declared_version(), version, directory)


def tool_path(name):
    """声明支线下某个工具的绝对路径；找不到返回空串。"""
    directory = bin_directory()
    if not directory:
        return ""
    path = os.path.join(directory, name)
    return path if os.access(path, os.X_OK) else ""


def main(argv):
    if len(argv) != 2:
        print("用法: llvm_toolchain.py <clang|lli|opt>", file=sys.stderr)
        return 2
    path = tool_path(argv[1])
    if not path:
        declared = declared_version() or "声明件缺失"
        print(" 行不通  [工具链] 未找到声明版本的 %s（%s）" % (argv[1], declared), file=sys.stderr)
        return 1
    print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
