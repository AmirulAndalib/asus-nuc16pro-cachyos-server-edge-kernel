#!/usr/bin/env bash
# install.sh <ci public key file> - set up the kernel build helper on the Oracle A1 host.
# Run as root from this directory. Safe to re-run: it rebuilds the image (picking up the newest
# clang, to stay in step with Dockerfile.builder) and replaces the container.
#
# What it creates:
#   user kbci        no password, no shell login: its key can only run /usr/local/sbin/kbci-gate
#   /srv/kbuild-cache  ccache and ThinLTO cache trees, one per cache key, owned by kbci
#   kbuild-helper    container (distccd + clang pinned to x86_64), restart unless-stopped
#   sudoers          kbci may run /usr/local/sbin/kbci-docker as root, nothing else
#   sshd drop-in     enough sessions for distcc multiplexed over one connection
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
PUB="${1:?usage: install.sh <ci public key file>}"
grep -qE '^ssh-(ed25519|rsa) ' "$PUB" || { echo "not an ssh public key: $PUB" >&2; exit 1; }
cd "$(dirname "$0")"

id kbci >/dev/null 2>&1 || useradd --system --create-home --shell /bin/sh kbci
passwd -l kbci >/dev/null

install -d -o kbci -g kbci -m 0750 /srv/kbuild-cache
install -m 0755 kbci-gate   /usr/local/sbin/kbci-gate
install -m 0755 kbci-docker /usr/local/sbin/kbci-docker

install -d -o kbci -g kbci -m 0700 /home/kbci/.ssh
printf 'restrict,command="/usr/local/sbin/kbci-gate" %s\n' "$(cat "$PUB")" \
  > /home/kbci/.ssh/authorized_keys
chown kbci:kbci /home/kbci/.ssh/authorized_keys
chmod 0600 /home/kbci/.ssh/authorized_keys

printf 'kbci ALL=(root) NOPASSWD: /usr/local/sbin/kbci-docker\n' > /etc/sudoers.d/kbci
chmod 0440 /etc/sudoers.d/kbci
visudo -cf /etc/sudoers.d/kbci >/dev/null

cat > /etc/ssh/sshd_config.d/60-kbci.conf <<'EOF'
# Kernel build helper: distcc runs one ssh session per compile over a shared connection.
Match User kbci
    MaxSessions 64
    PasswordAuthentication no
    KbdInteractiveAuthentication no
EOF
sshd -t
systemctl reload ssh

docker build --pull -t kbuild-helper:latest .
docker rm -f kbuild-helper >/dev/null 2>&1 || true
docker run -d --name kbuild-helper --restart unless-stopped \
  --label com.centurylinklabs.watchtower.enable=false \
  --cpus 4 --memory 16g \
  -v /srv/kbuild-cache:/cache \
  kbuild-helper:latest >/dev/null

docker exec kbuild-helper /usr/bin/clang -print-target-triple
docker exec kbuild-helper /usr/bin/clang --version | head -1
echo "kbuild-helper installed"
