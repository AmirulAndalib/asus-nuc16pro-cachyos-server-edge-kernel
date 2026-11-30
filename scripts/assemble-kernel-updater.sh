#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

# Splices tracked config/unit files (modprobe.d/, sysctl.d/, udev/, systemd/)
# into the @@FILE:<path>@@ markers in each .in template, producing the single
# self-contained scripts that get fetched onto the device. Keep this in sync
# with the templates and source files - CI's sync-check step re-runs this
# and fails the build if the output drifts from what's committed.
#
# Two templates share the same sources: the Ubuntu updater, and the CachyOS updater kept
# ready on the beta/cachyos branch (absent elsewhere, so it is skipped when missing).
for SRC in scripts/nuc16pro-kernel-updater.sh.in scripts/nuc16pro-cachyos-updater.sh.in; do
  [ -f "$SRC" ] || continue
  OUT="${SRC%.in}"
  awk '
    /^@@FILE:.*@@$/ {
      path = $0
      sub(/^@@FILE:/, "", path)
      sub(/@@$/, "", path)
      n = (getline line < path)
      while (n > 0) { print line; n = (getline line < path) }
      if (n < 0) { print "assemble: cannot read " path > "/dev/stderr"; exit 1 }
      close(path)
      next
    }
    { print }
  ' "$SRC" > "$OUT"
  echo "assembled $OUT from $SRC"
done
