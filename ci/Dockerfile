# Pini Linux CI 镜像：钉死工具链，不为每次运行安装任何东西。
#
# 基础镜像取 swift:6.4-noble —— 与 Package.swift 的 swift-tools-version:6.4 对齐。
# 版本不符时 CI 在第一步就响亮失败（见 ci/entrypoint.sh 的工具链自检），不留半懂不懂的报错。
FROM swift:6.4-noble

# 固定 locale 与时区：诊断文案含中文，排序与格式化不得随宿主环境漂移。
# PATH 前置 LLVM 目录：让 lli 与 clang 同一版本成对出现，不让「新 clang 产 IR、旧 lli 解析」发生。
ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=UTC \
    PINI_LLVM_BIN=/usr/lib/llvm-23/bin \
    PATH=/usr/lib/llvm-23/bin:${PATH}

# LLVM 版本只在 ci/llvm-version.txt 声明一次，下面每一步都从它推出支线，不写第二份。
# 取 apt.llvm.org 的 noble 支线：Ubuntu 自带的 18 已旧，两边的 IR 与 lli 行为会分叉。
# 钉主次版本、不钉补丁：上游补丁会推进补丁号，钉死补丁会让镜像在某次源更新后无法重建。
COPY ci/llvm-version.txt /usr/local/share/pini/llvm-version.txt

# python3：四道门禁脚本的解释器。
# clang 与 llvm 成对安装：lli 与 clang 同源，避免「用新 clang 产 IR、让旧 lli 解析」。
# 装完当场核对声明与实际，不符即构建失败，不让镜像带着错的工具链出闸。
RUN set -eu; \
    version="$(tr -d '[:space:]' < /usr/local/share/pini/llvm-version.txt)"; \
    major="${version%%.*}"; \
    rest="${version#*.}"; \
    minor="${rest%%.*}"; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates wget; \
    wget -qO- https://apt.llvm.org/llvm-snapshot.gpg.key \
        | tee /etc/apt/trusted.gpg.d/apt.llvm.org.asc > /dev/null; \
    printf 'deb https://apt.llvm.org/noble/ llvm-toolchain-noble-%s main\n' "$major" \
        > /etc/apt/sources.list.d/llvm.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends python3 "clang-$major" "llvm-$major"; \
    rm -rf /var/lib/apt/lists/*; \
    actual="$("/usr/lib/llvm-$major/bin/llvm-config" --version)"; \
    case "$actual" in \
        "$major.$minor"*) ;; \
        *) echo "装到的 LLVM 是 $actual，声明件是 $version：核对 apt 支线后重建镜像" >&2; exit 1 ;; \
    esac; \
    case "$PINI_LLVM_BIN" in \
        "/usr/lib/llvm-$major/bin") ;; \
        *) echo "PINI_LLVM_BIN=$PINI_LLVM_BIN 与声明的 $major 支线不一致" >&2; exit 1 ;; \
    esac; \
    printf 'LLVM %s（声明件 %s）\n' "$actual" "$version"

# 容器内 UID 与宿主不一致时 git 会拒绝读仓（dubious ownership），门禁因此误红。
RUN git config --system --add safe.directory '*'

WORKDIR /src

# 无 ENTRYPOINT 的默认动作：跑完整流水线。CI 与本地用同一条命令。
CMD ["bash", "ci/entrypoint.sh"]
