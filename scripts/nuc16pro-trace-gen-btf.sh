#!/usr/bin/env bash
# nuc16pro-trace-gen-btf.sh [kernel source dir]
#
# scripts/gen-btf.sh (kernel 7.x) runs pahole, then resolve_btfids, then cc/objcopy under
# `set -e` with no tracing, so when one of them fails the build log only says "Failed to
# generate BTF for vmlinux" and nothing about which tool or why. That is all 7.3.7-2 gave us,
# on both the Ubuntu and the CachyOS toolchain, with and without the extra patches, and with
# 34G of swap unused (so not the OOM killer).
#
# This adds tracing to gen-btf.sh: every command is echoed, a failure prints its exit status,
# and if pahole's output exists resolve_btfids is run again with -v so its quiet error paths
# speak. It only adds output; a build that passes produces the same kernel.
set -euo pipefail

f="${1:-.}/scripts/gen-btf.sh"
[ -f "$f" ] || { echo "gen-btf trace: $f not present; nothing to do"; exit 0; }
grep -q 'nuc16pro-trace' "$f" && { echo "gen-btf trace: already in place"; exit 0; }
grep -q '^set -e$' "$f" || { echo "::warning::gen-btf trace: no 'set -e' line in $f; not added"; exit 0; }

block="$(mktemp)"
cat > "$block" <<'EOF'
# nuc16pro-trace: name the command that fails instead of stopping without a word
set -x
nuc16pro_btf_exit() {
	rc=$?
	set +x
	[ "$rc" -eq 0 ] && return 0
	echo "gen-btf.sh: failed with exit status $rc" >&2
	if [ -n "${btf1:-}" ] && [ -f "${btf1}" ]; then
		echo "gen-btf.sh: running resolve_btfids again with -v (last 120 lines):" >&2
		{ ${RESOLVE_BTFIDS} -v ${RESOLVE_BTFIDS_FLAGS} ${BTF_BASE:+--btf_base ${BTF_BASE}} \
			--btf "${btf1}" "${ELF_FILE}" 2>&1
		  echo "gen-btf.sh: resolve_btfids -v exit status: $?"; } | tail -n 120 >&2
	fi
	return 0
}
EOF
# gen-btf.sh sets its own `trap cleanup EXIT`, and cleanup deletes pahole's output, so the
# report has to run first, inside that same trap.
grep -q '^trap cleanup EXIT$' "$f" || { echo "::warning::gen-btf trace: no 'trap cleanup EXIT' line in $f; not added"; rm -f "$block"; exit 0; }
awk -v blk="$block" '
  !done && /^set -e$/ { print; while ((getline l < blk) > 0) print l; done = 1; next }
  /^trap cleanup EXIT$/ { print "trap \047nuc16pro_btf_exit; cleanup\047 EXIT"; next }
  { print }
' "$f" > "$f.new"
cat "$f.new" > "$f"
rm -f "$f.new" "$block"
echo "gen-btf trace: added to $f"
