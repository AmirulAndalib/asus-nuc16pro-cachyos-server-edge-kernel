#!/usr/bin/env bash
# install.sh <ci public key file> - set up the kernel build helper on the Oracle A1 host.
# Run as root from this directory. Safe to re-run: it rebuilds the image with the newest LLVM
# release, as Dockerfile.builder does, and replaces the container. After that the timer follows
# LLVM releases by itself; re-run this only when a file in this directory changes.
#
# What it creates:
#   user kbci          no password, no shell: its key runs kbci-gate, and may open one tunnel,
#                      to 127.0.0.1:3632 (distccd). Owns the cache and nothing else; no sudo.
#   /srv/kbuild-cache  ccache and ThinLTO cache trees, one per cache key
#   kbuild-helper      container: distccd + clang pinned to x86_64, no mounts, published on the
#                      host's loopback only, restart unless-stopped
#   /etc/kbuild-helper.version  the container's clang version line, read by the gate
#   kbuild-helper-update.timer  runs update.sh every three hours (copies in /usr/local/lib/kbuild-helper)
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

# The updater runs from these root-owned copies: the newest-release filter the workflow uses (so run
# this from a full checkout), the image and the timer. A push to the repo changes nothing here.
command -v jq >/dev/null || { apt-get update -qq && apt-get install -y -qq jq >/dev/null; }
pick=../../scripts/newest-llvm-release.jq
[ -r "$pick" ] || { echo "missing $pick: run install.sh from a full checkout of the repo" >&2; exit 1; }
install -d -o root -g root -m 0755 /usr/local/lib/kbuild-helper
install -o root -g root -m 0755 update.sh /usr/local/lib/kbuild-helper/update.sh
install -o root -g root -m 0644 Dockerfile "$pick" /usr/local/lib/kbuild-helper/
install -o root -g root -m 0644 kbuild-helper-update.service kbuild-helper-update.timer /etc/systemd/system/

/usr/local/lib/kbuild-helper/update.sh --force
docker exec kbuild-helper /usr/bin/clang -print-target-triple

systemctl daemon-reload
systemctl enable --now kbuild-helper-update.timer
echo "kbuild-helper installed"
