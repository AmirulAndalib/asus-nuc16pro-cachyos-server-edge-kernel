# kbuild-helper: the Oracle A1 (arm64) side of the kernel build's distcc.
#
# It compiles C for the GitHub-hosted builder and holds nothing else: no cache, no mounts.
# install.sh publishes its port on the host's loopback only; the builder reaches it through an
# ssh tunnel that the CI key is allowed to open and nothing more. Same base and packages as
# Dockerfile.builder, so the clang here is the clang the builder runs (the ubuntu archive
# carries one version per arch). The builder checks that on every run and stops using distcc
# if the two ever differ.
FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get full-upgrade -y && \
    apt-get install -y --no-install-recommends \
      clang lld llvm distcc ca-certificates && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# The kernel's LLVM=1 build passes no --target on an x86 host, and clang on this arm64 box
# would otherwise emit arm64 code. Every name a client can send ("clang", "clang-NN", or the
# /usr/bin path) resolves to a wrapper that pins x86_64. distccd only runs compilers listed in
# /usr/lib/distcc, so the same names go there.
RUN set -e; real="$(readlink -f /usr/bin/clang)"; \
    printf '#!/bin/sh\nexec %s --target=x86_64-linux-gnu "$@"\n' "$real" > /usr/local/bin/kbuild-clang; \
    chmod 755 /usr/local/bin/kbuild-clang; \
    for n in /usr/bin/clang /usr/bin/clang-[0-9]*; do \
      case "$n" in *-cpp*|*-tblgen*) continue ;; esac; \
      ln -sf /usr/local/bin/kbuild-clang "$n"; \
      ln -sf /usr/bin/distcc "/usr/lib/distcc/$(basename "$n")"; \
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
