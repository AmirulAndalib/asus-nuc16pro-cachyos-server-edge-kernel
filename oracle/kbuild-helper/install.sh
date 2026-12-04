#!/usr/bin/env bash
# install.sh <ci public key file> - set up the kernel build helper on the Oracle A1 host.
# Run as root from this directory. Safe to re-run: it rebuilds the image (picking up the newest
# LLVM release, as Dockerfile.builder does) and replaces the container. Re-run it after each LLVM
# release, or whenever the build warns "distcc off" with a clang version mismatch.
#
# What it creates:
#   user kbci          no password, no shell: its key runs kbci-gate, and may open one tunnel,
#                      to 127.0.0.1:3632 (distccd). Owns the cache and nothing else; no sudo.
#   /srv/kbuild-cache  ccache and ThinLTO cache trees, one per cache key
#   kbuild-helper      container: distccd + clang pinned to x86_64, no mounts, published on the
#                      host's loopback only, restart unless-stopped
#   /etc/kbuild-helper.version  the container's clang version line, read by the gate
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
PUB="${1:?usage: install.sh <ci public key file>}"
grep -qE '^ssh-(ed25519|rsa) ' "$PUB" || { echo "not an ssh public key: $PUB" >&2; exit 1; }
cd "$(dirname "$0")"

# ccache on the host trims the cache as kbci (same ubuntu archive, so the same ccache).
command -v ccache >/dev/null || { apt-get update -qq && apt-get install -y -qq ccache >/dev/null; }

id kbci >/dev/null 2>&1 || useradd --system --create-home --shell /bin/sh kbci
passwd -l kbci >/dev/null
# kbci writes nowhere but the cache: its home and ~/.ssh belong to root.
chown root:root /home/kbci
chmod 0755 /home/kbci
install -d -o kbci -g kbci -m 0750 /srv/kbuild-cache
# The gate never lets a link into the cache; clear any left by an earlier version of it.
find -P /srv/kbuild-cache -xdev ! -type f ! -type d -print -delete
install -o root -g root -m 0755 kbci-gate /usr/local/sbin/kbci-gate
# Left by an earlier version of this helper.
rm -f /etc/sudoers.d/kbci /usr/local/sbin/kbci-docker

# Root-owned, so nothing kbci can write could ever change what its key is allowed to do.
install -d -o root -g root -m 0755 /home/kbci/.ssh
printf 'restrict,port-forwarding,permitopen="127.0.0.1:3632",command="/usr/local/sbin/kbci-gate" %s\n' \
  "$(cat "$PUB")" > /home/kbci/.ssh/authorized_keys
chown root:root /home/kbci/.ssh/authorized_keys
chmod 0644 /home/kbci/.ssh/authorized_keys

cat > /etc/ssh/sshd_config.d/60-kbci.conf <<'EOF'
# Kernel build helper: one connection per build carries the cache transfers and the distcc
# tunnel (authorized_keys limits the key to that one destination).
Match User kbci
    MaxSessions 16
    AllowTcpForwarding local
    PermitOpen 127.0.0.1:3632
    PasswordAuthentication no
    KbdInteractiveAuthentication no
EOF
sshd -t
systemctl reload ssh

# The newest LLVM release, resolved the way build-cachyos-server.yml resolves it for the builder,
# with the sha256 GitHub recorded for the arm64 archive.
command -v jq >/dev/null || { apt-get update -qq && apt-get install -y -qq jq >/dev/null; }
rel="$(curl -fsSL --retry 3 https://api.github.com/repos/llvm/llvm-project/releases/latest)"
llvm_version="$(printf '%s' "$rel" | jq -r '.tag_name' | sed -n 's/^llvmorg-\([0-9]\+\.[0-9]\+\.[0-9]\+\)$/\1/p')"
[ -n "$llvm_version" ] || { echo "could not resolve the newest LLVM release" >&2; exit 1; }
llvm_sha256="$(printf '%s' "$rel" | jq -r --arg n "LLVM-${llvm_version}-Linux-ARM64.tar.zst" \
  '.assets[] | select(.name == $n) | .digest' | sed -n 's/^sha256:\([0-9a-f]\{64\}\)$/\1/p')"
[ -n "$llvm_sha256" ] || { echo "no sha256 for LLVM-${llvm_version}-Linux-ARM64.tar.zst" >&2; exit 1; }
echo "LLVM ${llvm_version} (sha256 ${llvm_sha256})"

docker build --pull --build-arg LLVM_VERSION="$llvm_version" --build-arg LLVM_SHA256="$llvm_sha256" \
  -t kbuild-helper:latest .
docker rm -f kbuild-helper >/dev/null 2>&1 || true
# Its own network, so no other container on this host shares a bridge with distccd; the
# loopback-published port reaches it from this network's gateway, the only address it allows.
docker network inspect kbuild-net >/dev/null 2>&1 || docker network create kbuild-net >/dev/null
gw="$(docker network inspect kbuild-net --format '{{(index .IPAM.Config 0).Gateway}}')"
[ -n "$gw" ] || { echo "kbuild-net has no gateway" >&2; exit 1; }
docker run -d --name kbuild-helper --restart unless-stopped \
  --label com.centurylinklabs.watchtower.enable=false \
  --network kbuild-net -e KBUILD_ALLOW="${gw}/32" \
  --cpus 4 --memory 16g --read-only --tmpfs /tmp:size=4g \
  --cap-drop ALL --security-opt no-new-privileges \
  -p 127.0.0.1:3632:3632 \
  kbuild-helper:latest >/dev/null

docker exec kbuild-helper /usr/bin/clang -print-target-triple
docker exec kbuild-helper /usr/bin/clang --version | head -1 > /etc/kbuild-helper.version
chmod 0644 /etc/kbuild-helper.version
cat /etc/kbuild-helper.version
echo "kbuild-helper installed"
