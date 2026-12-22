#!/usr/bin/env bash
# kbuild-helper-update [--force] - keep the helper's clang on the newest LLVM release.
#
# kbuild-helper-update.timer runs it every three hours and install.sh runs it with --force. The
# kernel builder takes the newest LLVM release on every run, and distcc is only used when both
# sides print the same version line, so a helper left behind turns distcc off: the first 7.4
# build ran without it for 3 hours because 23.1.8 was out and the helper still had 23.1.7.
#
# It runs from root-owned copies (install.sh puts them in /usr/local/lib/kbuild-helper), not from
# a checkout, so nothing pushed to the repo reaches this host until someone runs install.sh.
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1
cd "$(dirname "$(readlink -f "$0")")"
VERSION_FILE=/etc/kbuild-helper.version

exec 9> /run/lock/kbuild-helper-update.lock
if [ "$FORCE" -eq 1 ]; then
  flock -w 1800 9 || { echo "another update has held the lock for 30 minutes" >&2; exit 1; }
else
  flock -n 9 || { echo "another update is running"; exit 0; }
fi

llvm_version="" llvm_sha256=""
read -r llvm_version llvm_sha256 < <(curl -fsSL --retry 3 --max-time 60 \
  'https://api.github.com/repos/llvm/llvm-project/releases?per_page=40' |
  jq -r --arg arch ARM64 -f newest-llvm-release.jq) || true
[ -n "$llvm_sha256" ] || { echo "no LLVM release with a Linux-ARM64 archive and digest" >&2; exit 1; }

have="$(sed -n '1s/^clang version \([0-9.]*\) .*/\1/p' "$VERSION_FILE" 2>/dev/null || true)"
running="$(docker inspect -f '{{.State.Running}}' kbuild-helper 2>/dev/null || true)"
if [ "$FORCE" -eq 0 ] && [ "$have" = "$llvm_version" ] && [ "$running" = true ]; then
  echo "clang ${have} is the newest LLVM release"
  exit 0
fi

# Its own network, so no other container on this host shares a bridge with distccd; the
# loopback-published port reaches it from this network's gateway, the only address it allows.
docker network inspect kbuild-net >/dev/null 2>&1 || docker network create kbuild-net >/dev/null
gw="$(docker network inspect kbuild-net --format '{{(index .IPAM.Config 0).Gateway}}')"
[ -n "$gw" ] || { echo "kbuild-net has no gateway" >&2; exit 1; }

start() {  # start <image>
  docker rm -f kbuild-helper >/dev/null 2>&1 || true
  docker run -d --name kbuild-helper --restart unless-stopped \
    --label com.centurylinklabs.watchtower.enable=false \
    --network kbuild-net -e KBUILD_ALLOW="${gw}/32" \
    --cpus 4 --memory 16g --read-only --tmpfs /tmp:size=4g \
    --cap-drop ALL --security-opt no-new-privileges \
    -p 127.0.0.1:3632:3632 \
    "$1" >/dev/null
}

# Docker reports a container in a restart loop as running, so the restart count has to be 0 too.
stays_up() {
  sleep 5
  [ "$(docker inspect -f '{{.State.Running}} {{.State.Restarting}} {{.RestartCount}}' kbuild-helper 2>/dev/null)" = "true false 0" ]
}

echo "updating clang ${have:-none} to ${llvm_version} (sha256 ${llvm_sha256})"
docker build --pull --build-arg LLVM_VERSION="$llvm_version" --build-arg LLVM_SHA256="$llvm_sha256" \
  -t kbuild-helper:next .
line="$(docker run --rm --network none --entrypoint /usr/bin/clang kbuild-helper:next --version | head -1)"
case "$line" in
  "clang version ${llvm_version} "*) ;;
  *) echo "the new image prints '${line}', expected clang ${llvm_version}" >&2; exit 1 ;;
esac

# A build holds one ssh connection as kbci from start to finish. Swapping under it would mix two
# compilers in one kernel, so leave the running container alone; the next timer run finishes this
# from the image cache.
if [ "$FORCE" -eq 0 ] && pgrep -u kbci >/dev/null; then
  echo "a kernel build is connected; switching to ${llvm_version} at the next run"
  exit 0
fi

previous="$(docker inspect -f '{{.Image}}' kbuild-helper 2>/dev/null || true)"
if ! start kbuild-helper:next || ! stays_up; then
  docker logs --tail 20 kbuild-helper >&2 || true
  if [ -n "$previous" ]; then
    start "$previous" && echo "the new container did not stay up; back on the previous image" >&2
  fi
  exit 1
fi
docker tag kbuild-helper:next kbuild-helper:latest
docker rmi kbuild-helper:next >/dev/null
if [ -n "$previous" ] && [ "$previous" != "$(docker inspect -f '{{.Image}}' kbuild-helper)" ]; then
  docker rmi "$previous" >/dev/null 2>&1 || true
fi

# Written last and by rename: the gate never reports a version the container does not have yet.
printf '%s\n' "$line" > "${VERSION_FILE}.new"
chmod 0644 "${VERSION_FILE}.new"
mv "${VERSION_FILE}.new" "$VERSION_FILE"
echo "kbuild-helper: ${line}"
