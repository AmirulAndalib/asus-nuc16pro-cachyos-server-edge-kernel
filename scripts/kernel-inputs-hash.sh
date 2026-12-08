#!/usr/bin/env bash
# Print one sha256 over the repo files that change the kernel this repo builds: the extra
# patches, the Kconfig fragment and the scripts that apply them and set the compiler flags.
#
# Usage: kernel-inputs-hash.sh [repo root]   (default: the directory above this script)
#
# The build writes the value into BUILD_MANIFEST as INPUTS_SHA256, and the pre-flight of both
# kernel build workflows compares it with the newest release. Without it, a commit that only
# touched a patch or the config left the kernel version and CachyOS pkgrel unchanged, so the
# nightly pre-flight skipped and the change waited for the next upstream release or a forced
# build.
#
# Only file contents and repo-relative paths go into the hash, never timestamps or modes, so a
# runner checkout and the same tree mounted at /work in the build container agree. This script
# is not in its own list: changing how the hash is taken must not rebuild the kernel.
set -euo pipefail

cd "${1:-$(dirname "$0")/..}"

files=()
while IFS= read -r -d '' f; do
  files+=("$f")
done < <(find patches -maxdepth 1 -type f -name '*.patch' -print0)
files+=(config/servermax.config scripts/build-cachyos-server.sh scripts/nuc16pro-trace-gen-btf.sh)

for f in "${files[@]}"; do
  [ -f "$f" ] || { echo "kernel-inputs-hash: missing $f" >&2; exit 1; }
done

# Each line is written here as "<sha256>  <path>", the GNU sha256sum text format, rather than
# taken from sha256sum's own output: Git for Windows' sha256sum prints "<sha256> *<path>", which
# would give a different hash for the same tree.
sums="$(printf '%s\n' "${files[@]}" | LC_ALL=C sort | while IFS= read -r f; do
  printf '%s  %s\n' "$(sha256sum < "$f" | cut -d' ' -f1)" "$f"
done)"
printf '%s\n' "$sums" | sha256sum | cut -d' ' -f1
