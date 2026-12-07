# kbuild-helper: the Oracle A1 (arm64) side of the kernel build's distcc.
#
# It compiles C for the GitHub-hosted builder and holds nothing else: no cache, no mounts.
# install.sh publishes its port on the host's loopback only; the builder reaches it through an
# ssh tunnel that the CI key is allowed to open and nothing more. The compiler is the arm64 build
# of the same LLVM release Dockerfile.builder uses (install.sh resolves the newest release the
# same way the workflow does), and LLVM's release binaries print the same version line on both
# architectures. The builder checks that line on every run and stops using distcc if the two
# ever differ, for example in the hours between a new LLVM release and the next install.sh run.
FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive

ARG LLVM_VERSION
ARG LLVM_SHA256

RUN apt-get update && \
    apt-get full-upgrade -y && \
    apt-get install -y --no-install-recommends \
      distcc ca-certificates curl zstd tar && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Only clang and its resource headers: the helper compiles, it never links. --long=31 because
# the archive uses a 1 GiB zstd window; the checksum list goes to a file because Ubuntu 26.04's
# sha256sum does not read one from stdin.
RUN set -eu; \
    case "${LLVM_VERSION:-}" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "LLVM_VERSION not set" >&2; exit 1 ;; esac; \
    case "${LLVM_SHA256:-}" in ????????????????????????????????????????????????????????????????) ;; *) echo "LLVM_SHA256 not set" >&2; exit 1 ;; esac; \
    curl -fsSL --retry 3 --retry-delay 5 -o /tmp/llvm.tar.zst \
      "https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/LLVM-${LLVM_VERSION}-Linux-ARM64.tar.zst"; \
    printf '%s  %s\n' "${LLVM_SHA256}" /tmp/llvm.tar.zst > /tmp/llvm.sha256; \
    sha256sum -c /tmp/llvm.sha256; \
    major="${LLVM_VERSION%%.*}"; \
    mkdir -p /opt/llvm; \
    zstd -dc --long=31 /tmp/llvm.tar.zst | tar -xf - -C /opt/llvm --strip-components=1 --wildcards \
      "*/bin/clang" "*/bin/clang-${major}" "*/lib/clang/*"; \
    rm -f /tmp/llvm.tar.zst /tmp/llvm.sha256

# The kernel's LLVM=1 build passes no --target on an x86 host, and clang on this arm64 box
# would otherwise emit arm64 code. Every name a client can send ("clang", "clang-NN", or the
# /usr/bin path) resolves to a wrapper that pins x86_64. distccd only runs compilers listed in
# /usr/lib/distcc, so the same names go there.
RUN set -e; real="$(readlink -f /opt/llvm/bin/clang)"; \
    printf '#!/bin/sh\nexec %s --target=x86_64-linux-gnu "$@"\n' "$real" > /usr/local/bin/kbuild-clang; \
    chmod 755 /usr/local/bin/kbuild-clang; \
    for n in clang "$(basename "$real")"; do \
      ln -sf /usr/local/bin/kbuild-clang "/usr/bin/$n"; \
      ln -sf /usr/bin/distcc "/usr/lib/distcc/$n"; \
    done; \
    /usr/bin/clang -print-target-triple | grep -q '^x86_64'

# Watchtower on this host updates containers by itself; this one is rebuilt by install.sh so it
# stays in step with the builder image.
LABEL com.centurylinklabs.watchtower.enable="false"

# install.sh puts this container on its own docker network and passes that network's gateway
# as KBUILD_ALLOW: the published loopback port arrives from there and nothing else may connect,
# so the host's other containers cannot reach distccd. The box exists for this, so no nice and
# 8 jobs on its 4 cores (the builder sends 8): queued work hides the network round trip.
USER nobody
EXPOSE 3632
CMD ["/bin/sh", "-c", "[ -n \"$KBUILD_ALLOW\" ] || { echo 'KBUILD_ALLOW unset' >&2; exit 1; }; exec distccd --daemon --no-detach --listen 0.0.0.0 --port 3632 --allow \"$KBUILD_ALLOW\" --jobs 8 --log-stderr --log-level error"]
