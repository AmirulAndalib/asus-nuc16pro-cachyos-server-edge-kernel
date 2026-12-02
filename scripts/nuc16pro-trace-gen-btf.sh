#!/usr/bin/env bash
# nuc16pro-trace-gen-btf.sh [kernel source dir]
#
# scripts/gen-btf.sh (kernel 7.x) runs pahole, then resolve_btfids, then cc/objcopy under
# `set -e` with no tracing, so when one of them fails the build log only says "Failed to
# generate BTF for vmlinux" and nothing about which tool or why. That is all 7.3.7-2 gave us,
# on both the Ubuntu and the CachyOS toolchain, with and without the extra patches, and with
# 34G of swap unused (so not the OOM killer).
#
# (The cause was BBR v1 and BBRv3 both built in: a duplicate kfunc set; see config/.)
#
# This adds a failure report to gen-btf.sh: a failure prints its exit status, and if pahole's
# output exists resolve_btfids is run again with -vv so its quiet error paths speak. It only
# adds output, and only on failure; a build that passes produces the same kernel. Set
# NUC16PRO_BTF_XTRACE=1 to also echo every command (that is ~25 lines per module, ~6,600 modules).
set -euo pipefail

f="${1:-.}/scripts/gen-btf.sh"
[ -f "$f" ] || { echo "gen-btf trace: $f not present; nothing to do"; exit 0; }
grep -q 'nuc16pro-trace' "$f" && { echo "gen-btf trace: already in place"; exit 0; }
grep -q '^set -e$' "$f" || { echo "::warning::gen-btf trace: no 'set -e' line in $f; not added"; exit 0; }

block="$(mktemp)"
cat > "$block" <<'EOF'
# nuc16pro-trace: report a failure instead of stopping without a word
[ "${NUC16PRO_BTF_XTRACE:-0}" = 1 ] && set -x
nuc16pro_btf_exit() {
	rc=$?
	set +x
	[ "$rc" -eq 0 ] && return 0
	echo "gen-btf.sh: failed with exit status $rc" >&2
	if [ -n "${btf1:-}" ] && [ -f "${btf1}" ]; then
		echo "gen-btf.sh: running resolve_btfids again with -vv (last 120 lines):" >&2
		{ rc2=0
		  ${RESOLVE_BTFIDS} -vv ${RESOLVE_BTFIDS_FLAGS} ${BTF_BASE:+--btf_base ${BTF_BASE}} \
			--btf "${btf1}" "${ELF_FILE}" 2>&1 || rc2=$?
		  echo "gen-btf.sh: resolve_btfids -vv exit status: $rc2"; } | tail -n 120 >&2
		# Keep the inputs for a debugger run elsewhere: once per build, when the
		# build sets NUC16PRO_BTF_DUMP to a writable directory.
		d="${NUC16PRO_BTF_DUMP:-}"
		if [ -n "$d" ] && [ -d "$d" ] && [ ! -e "$d/saved" ]; then
			zstd -q -T0 -6 -f -o "$d/$(basename "${ELF_FILE}").zst" "${ELF_FILE}" &&
			zstd -q -T0 -6 -f -o "$d/$(basename "${btf1}").zst" "${btf1}" &&
			touch "$d/saved" &&
			echo "gen-btf.sh: saved ${ELF_FILE} and ${btf1} to $d" >&2
		fi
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
