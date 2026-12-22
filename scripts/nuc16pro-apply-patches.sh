#!/usr/bin/env bash
# nuc16pro-apply-patches.sh <patch dir> <report file>
#
# Runs inside the CachyOS PKGBUILD's prepare(), in the kernel source tree, after CachyOS has
# applied its own patches. Applies the repository's extra patches (patches/*.patch, the same set
# the Ubuntu build uses) in version order. Each one is dry-run first at fuzz 0 and applied only if
# it fits exactly; one that no longer fits is skipped and reported, never forced, so a CachyOS
# point release that moves code under a patch costs that patch, not the build.
#
# NUC16PRO_NO_PATCHES=1 applies nothing: build-cachyos-pacman.sh sets it for the fallback rebuild
# after a patched build fails, so a security update still ships.
#
# Writes APPLIED_PATCHES=, SKIPPED_PATCHES= and MERGED_PATCHES= lines to the report file for BUILD_MANIFEST.
set -euo pipefail

dir="$1"
report="$2"
applied=""
skipped=""
merged=""

while IFS= read -r -d '' f; do
  name="$(basename "$f")"
  if [ "${NUC16PRO_NO_PATCHES:-0}" = 1 ]; then
    skipped="${skipped:+$skipped }$name"
  elif patch -p1 --forward --fuzz=0 --dry-run -s < "$f" >/dev/null 2>&1; then
    echo "  -> $name"
    patch -p1 --forward --fuzz=0 -s < "$f"
    applied="${applied:+$applied }$name"
  elif patch -p1 -R --fuzz=0 --dry-run -s < "$f" >/dev/null 2>&1; then
    # The exact change is in the tree already: merged upstream, nothing is missing.
    echo "  == $name is already in this kernel; delete it"
    merged="${merged:+$merged }$name"
  else
    echo "  !! $name does not apply to this kernel; skipped"
    skipped="${skipped:+$skipped }$name"
  fi
done < <(find "$dir" -maxdepth 1 -name '*.patch' -type f -print0 | sort -zV)

printf 'APPLIED_PATCHES="%s"\nSKIPPED_PATCHES="%s"\nMERGED_PATCHES="%s"\n' "$applied" "$skipped" "$merged" > "$report"

# Diagnostics only, in the fallback rebuild too: make scripts/gen-btf.sh name the tool that
# fails. Installed next to this script by build-cachyos-pacman.sh.
bash "$(dirname "$0")/nuc16pro-trace-gen-btf.sh" .
echo "nuc16pro patches: applied $(wc -w <<< "$applied"), skipped: ${skipped:-none}, already merged: ${merged:-none}"
