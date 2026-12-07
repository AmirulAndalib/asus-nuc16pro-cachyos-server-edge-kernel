# Kernel builder for build-cachyos-server.yml.
#
# The compiler is LLVM's own release build, not Ubuntu's clang: the archive stays on one major for
# the life of the release (26.04 ships clang 21), while CachyOS's packages already moved on. The
# workflow resolves the newest release of llvm/llvm-project and passes its version and the sha256
# GitHub recorded for the asset, so a new LLVM release is picked up by the next build and nothing
# is pinned here. The release binaries are statically linked against LLVM, are built with Polly
# (clang/cmake/caches/Release.cmake), and print the same version line on x86-64 and arm64, which
# is what lets the Oracle helper (oracle/kbuild-helper) run the identical compiler.

# Stage 1: fetch, verify and unpack the part of the release the kernel build uses (about 820 MB
# of the 11.8 GB tree). Cached by the version, so it is downloaded once per LLVM release.
# LLVM_SHA256 is the digest of the archive for the build host's architecture (Linux-X64 on the
# GitHub runner, Linux-ARM64 for the dormant Oracle workflow).
FROM ubuntu:26.04 AS llvm
ARG LLVM_VERSION
ARG LLVM_SHA256
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl zstd tar && \
    rm -rf /var/lib/apt/lists/*
# The archive is zstd with a 1 GiB window, hence --long=31. Ubuntu 26.04's sha256sum does not
# read a checksum list from stdin, so the list goes to a file.
RUN set -eu; \
    case "${LLVM_VERSION:-}" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "LLVM_VERSION not set" >&2; exit 1 ;; esac; \
    case "${LLVM_SHA256:-}" in ????????????????????????????????????????????????????????????????) ;; *) echo "LLVM_SHA256 not set" >&2; exit 1 ;; esac; \
    case "$(dpkg --print-architecture)" in amd64) a=X64 ;; arm64) a=ARM64 ;; *) echo "unsupported arch" >&2; exit 1 ;; esac; \
    curl -fsSL --retry 3 --retry-delay 5 -o /tmp/llvm.tar.zst \
      "https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/LLVM-${LLVM_VERSION}-Linux-${a}.tar.zst"; \
    printf '%s  %s\n' "${LLVM_SHA256}" /tmp/llvm.tar.zst > /tmp/llvm.sha256; \
    sha256sum -c /tmp/llvm.sha256; \
    major="${LLVM_VERSION%%.*}"; \
    mkdir -p /opt/llvm; \
    zstd -dc --long=31 /tmp/llvm.tar.zst | tar -xf - -C /opt/llvm --strip-components=1 --wildcards \
      "*/bin/clang" "*/bin/clang++" "*/bin/clang-${major}" "*/bin/lld" "*/bin/ld.lld" \
      "*/bin/llvm-ar" "*/bin/llvm-ranlib" "*/bin/llvm-nm" "*/bin/llvm-objcopy" "*/bin/llvm-strip" \
      "*/bin/llvm-objdump" "*/bin/llvm-readobj" "*/bin/llvm-readelf" "*/bin/llvm-size" \
      "*/bin/llvm-symbolizer" "*/bin/llvm-addr2line" "*/bin/llvm-dwarfdump" "*/lib/clang/*"; \
    rm -f /tmp/llvm.tar.zst /tmp/llvm.sha256; \
    /opt/llvm/bin/clang --version | head -1

# Stage 2: the build environment.
FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive
ENV TZ=Pacific/Auckland

# APT_REFRESH (the date, from the workflow) is here only to change the layer's cache key. Without
# it the GitHub Actions layer cache served the same apt snapshot to every build, so pahole,
# binutils and the rest stayed at whatever they were when the cache entry was first written.
ARG APT_REFRESH=unset
RUN echo "apt refresh: ${APT_REFRESH}" && \
    apt-get update && \
    apt-get full-upgrade -y && \
    apt-get install -y \
      git curl wget ca-certificates jq \
      build-essential bc kmod cpio rsync xz-utils zstd tar \
      flex bison libncurses-dev \
      libssl-dev \
      libelf-dev libdw-dev elfutils dwarves pahole \
      debhelper devscripts fakeroot \
      ccache distcc python3 perl gawk gettext \
      libudev-dev libpci-dev lz4 bsdutils \
      file xxd pkg-config \
      rustc cargo cmake make ninja-build protobuf-compiler bpftool \
      zlib1g-dev libzstd-dev && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Into /usr/bin so the compiler path ccache hands to distcc is /usr/bin/clang, the name the
# helper maps to its x86_64-pinned wrapper. Nothing in the apt list installs an LLVM of its own.
COPY --from=llvm /opt/llvm /opt/llvm
RUN set -e; \
    for f in /opt/llvm/bin/*; do ln -sf "$f" "/usr/bin/$(basename "$f")"; done; \
    clang --version | head -1; ld.lld --version; llvm-ar --version | head -2
