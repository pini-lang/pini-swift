#!/usr/bin/env python3
"""Print each channel's result, byte-exact, for one or more .pini files.

The companion to tools/ir-parity-probe.py for single-fixture inspection: the
probe answers "how does the whole corpus classify", this answers "what exactly
did each channel print for this file".

TWO CHANNELS AND AN INSTRUMENT (G-6c, 2026-09-18) — the filename is historical
--------------------------------------------------------------------------
This tool used to print three channels, the first of them `interp-ast`, the AST
walk, held as a frozen reference. G-6c deleted the walk, so that channel and the
thing it referenced are both gone. What is left:

    interp-ir  `pini run <file>`        IR execution engine
    llvm-ir    `pini run-llvm <file>`   IR -> LLVM
    frontend    `pini check <file>`      runs nothing; prints the shared front
                                         end's diagnostics, which is how a
                                         warning's origin is established

The name was not changed with the arity: dated batch records and tickets cite
this tool by name, and rewriting those would falsify them. The header says what
it does now; the filename says what it did then.

Usage: python3 tools/three-channel.py <fixture.pini> [more.pini ...]
"""

import os
import shutil
import signal
import subprocess
import sys
import tempfile

import llvm_toolchain

BIN = os.environ.get(
    "PINI_SWEEP_BIN", "/tmp/pini-build/arm64-apple-macosx/release/pini"
)
# 工具链按仓库声明定位；版本不符时整条探针不跑，换一版 lli 读出来的差集不可比。
_TOOLCHAIN_STATE, _TOOLCHAIN_DIR, _TOOLCHAIN_VERSION = llvm_toolchain.locate()
LLVM_BIN = _TOOLCHAIN_DIR if _TOOLCHAIN_STATE == llvm_toolchain.OK else ""
RUN_TIMEOUT = 10


def run(args, extra_env=None, cwd=None):
    env = dict(os.environ)
    if LLVM_BIN:
        env.setdefault("PINI_LLVM_BIN", LLVM_BIN)
        # Drop any inherited engine: every channel states its engine explicitly, and
        # there is only one engine to label.
    if extra_env:
        env.update(extra_env)
    # Own process group so a timeout takes down lli (pini's child) too —
    # a plain kill on pini orphans lli, which then spins forever.
    proc = subprocess.Popen(
        args, env=env, cwd=cwd,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        stdin=subprocess.DEVNULL, start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=RUN_TIMEOUT)
        return proc.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.communicate()
        return 124, "", "TIMEOUT after %ss" % RUN_TIMEOUT


def show(label, rc, out, err):
    print(f"--- {label}: rc={rc}")
    print(f"    stdout={out!r}")
    if err.strip():
        lines = err.strip().splitlines()
        print(f"    stderr[0]={lines[0]!r}  ({len(lines)} line(s))")


def probe(path):
    path = os.path.abspath(path)
    print(f"===== {path}")
        # Run the copy in a scratch dir: pini resolves relative I/O against the source
        # file's directory, so an unreplaced placeholder would litter the fixture dir.
    with tempfile.TemporaryDirectory() as scratch:
        copy = os.path.join(scratch, os.path.basename(path))
        shutil.copy(path, copy)
        show("frontend  ", *run([BIN, "check", copy], cwd=scratch))
        show("interp-ir", *run([BIN, "run", copy], cwd=scratch))
        show("llvm-ir  ", *run([BIN, "run-llvm", copy], cwd=scratch))
    print()


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    if _TOOLCHAIN_STATE != llvm_toolchain.OK:
        # 差集只在同一版工具链下可比：没装到声明那一版就直说，不拿环境里的版本凑。
        sys.exit(" 行不通  [工具链] "
                 + llvm_toolchain.problem_text(_TOOLCHAIN_STATE, _TOOLCHAIN_DIR,
                                               _TOOLCHAIN_VERSION))
    for path in sys.argv[1:]:
        probe(path)


if __name__ == "__main__":
    main()
