#!/usr/bin/env bash
# build-firmware.sh - bundle the newest upstream firmware for the NUC 16 Pro.
#
#   build-firmware.sh fingerprint      print the upstream state the bundle would be built from
#   build-firmware.sh build <outdir>   build the bundle into <outdir>
#
# Ubuntu's firmware packages trail upstream by months on this hardware (on 2026-11-30 the box
# loaded Wi-Fi API c103 while upstream had c109, GSC build 1301 while PXP needs 1396, and no
# Panther Lake CPU microcode at all). This collects exactly the files in
# firmware/nuc16pro-firmware.list from the four upstream sources, at their newest state, into
# one tarball that nuc16pro-kernel-updater.sh installs.
#
# Needs no token: every source is public, and the build step deliberately runs without one,
# because it executes upstream's own copy-firmware.sh.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIST="$REPO_ROOT/firmware/nuc16pro-firmware.list"
SELF="$REPO_ROOT/scripts/build-firmware.sh"

LINUX_FIRMWARE_URL="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git"
REGDB_URL="https://git.kernel.org/pub/scm/linux/kernel/git/wens/wireless-regdb.git"
UCODE_REPO="intel/Intel-Linux-Processor-Microcode-Data-Files"
SOF_REPO="thesofproject/sof-bin"

msg() { echo ":: $*" >&2; }
die() { echo "error: $*" >&2; exit 1; }
get() { curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 20 --max-time 600 "$@"; }

head_commit() { git ls-remote "$1" HEAD | awk 'NR==1{print $1}'; }
latest_tag()  { get "https://api.github.com/repos/$1/releases/latest" | jq -r '.tag_name // empty'; }

# What a bundle is built from. Two runs that print the same value produce the same files, so the
# workflow skips publishing when it matches the newest release. UCODE_TAG and SOF_TAG may be
# passed in already resolved; the workflow does that so the build step makes no API calls.
resolve_sources() {
  LF_COMMIT="$(head_commit "$LINUX_FIRMWARE_URL")"
  REGDB_COMMIT="$(head_commit "$REGDB_URL")"
  UCODE_TAG="${UCODE_TAG:-$(latest_tag "$UCODE_REPO")}"
  SOF_TAG="${SOF_TAG:-$(latest_tag "$SOF_REPO")}"
  for v in LF_COMMIT REGDB_COMMIT UCODE_TAG SOF_TAG; do
    [ -n "${!v}" ] || die "could not resolve $v"
  done
  # The tags come from third-party API responses and end up in a URL, a git ref and the
  # manifest; accept only the plain shape they have always had.
  [[ "$UCODE_TAG" =~ ^microcode-[0-9]{8}$ ]] || die "unexpected microcode tag '$UCODE_TAG'"
  [[ "$SOF_TAG" =~ ^v[0-9]+(\.[0-9]+)+$ ]] || die "unexpected sof-bin tag '$SOF_TAG'"
  [[ "$LF_COMMIT$REGDB_COMMIT" =~ ^[0-9a-f]{80}$ ]] || die "unexpected commit id"
  fingerprint
}

fingerprint() {
  SELECTION_SHA256="$(cat "$LIST" "$SELF" | sha256sum | cut -d' ' -f1)"
  SOURCE_FINGERPRINT="$(printf '%s\n' "$LF_COMMIT" "$REGDB_COMMIT" "$UCODE_TAG" "$SOF_TAG" "$SELECTION_SHA256" |
    sha256sum | cut -d' ' -f1)"
}

# Copy everything matching one glob from a source tree into a destination tree, keeping
# relative paths and symbolic links. A link brings its target along, so nothing dangles.
select_into() {
  local src="$1" pattern="$2" dest="$3" match target n=0
  (
    cd "$src"
    shopt -s nullglob
    # shellcheck disable=SC2206  # the pattern is a glob on purpose
    local matches=($pattern)
    [ "${#matches[@]}" -gt 0 ] || die "pattern '$pattern' matched nothing in $(basename "$src")"
    for match in "${matches[@]}"; do
      cp -a --parents "$match" "$dest/"
      n=$((n + 1))
      while [ -L "$match" ]; do
        target="$(realpath -m --relative-to="$src" "$(dirname "$match")/$(readlink "$match")")"
        case "$target" in ../*|/*) die "link $match points outside the tree" ;; esac
        [ -e "$target" ] || die "link $match points at missing $target"
        cp -a --parents "$target" "$dest/"
        match="$target"
      done
    done
    msg "  $pattern: $n"
  )
}

build() {
  local out="$1" stage updates ucode
  mkdir -p "$out"
  out="$(cd "$out" && pwd)"
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $work must be the value the trap removes
  trap "rm -rf '$work'" EXIT
  stage="$work/stage"
  updates="$stage/lib/firmware/updates"
  ucode="$stage/lib/firmware/intel-ucode"
  mkdir -p "$updates" "$ucode"

  resolve_sources

  msg "linux-firmware $LF_COMMIT"
  git clone -q --depth=1 "$LINUX_FIRMWARE_URL" "$work/linux-firmware"
  LF_COMMIT="$(git -C "$work/linux-firmware" rev-parse HEAD)"
  LF_DATE="$(git -C "$work/linux-firmware" log -1 --format=%cs)"
  # upstream's installer produces the same layout, names and links as the distro package
  (cd "$work/linux-firmware" && ./copy-firmware.sh "$work/lf-installed" >/dev/null)

  msg "wireless-regdb $REGDB_COMMIT"
  git clone -q --depth=1 "$REGDB_URL" "$work/regdb"
  REGDB_COMMIT="$(git -C "$work/regdb" rev-parse HEAD)"

  msg "intel microcode $UCODE_TAG"
  git clone -q --depth=1 --branch "$UCODE_TAG" "https://github.com/$UCODE_REPO.git" "$work/ucode"

  msg "sof-bin $SOF_TAG"
  local sof_ver="${SOF_TAG#v}"
  get -o "$work/sof.tar.gz" "https://github.com/$SOF_REPO/releases/download/$SOF_TAG/sof-bin-$sof_ver.tar.gz"
  tar -xzf "$work/sof.tar.gz" -C "$work"
  # sof-bin publishes a sha256 for every file it ships; check them before using any. Its list
  # separates hash and path with a tab, which sha256sum -c does not accept.
  (cd "$work/sof-bin-$sof_ver" && tr '\t' ' ' < sha256sum.txt | sed 's/ /  /' | sha256sum --quiet --strict -c -)
  mkdir -p "$work/sof-installed/intel"
  for d in sof-ipc4 sof-ipc4-lib sof-ipc4-tplg; do
    cp -a "$work/sof-bin-$sof_ver/$d" "$work/sof-installed/intel/"
  done

  msg "selecting"
  local source pattern
  # shellcheck disable=SC2094  # $LIST is only read; basename takes its name, not its contents
  while read -r source pattern; do
    case "$source" in
      ''|'#'*) continue ;;
      linux-firmware) select_into "$work/lf-installed" "$pattern" "$updates" ;;
      sof)            select_into "$work/sof-installed" "$pattern" "$updates" ;;
      wireless-regdb) select_into "$work/regdb" "$pattern" "$updates" ;;
      intel-ucode)    select_into "$work/ucode/intel-ucode" "$pattern" "$ucode" ;;
      *) die "unknown source '$source' in $(basename "$LIST")" ;;
    esac
  done < "$LIST"

  [ -z "$(find "$stage" -xtype l)" ] || die "dangling links in the bundle: $(find "$stage" -xtype l)"
  # upstream may have moved between resolving and cloning; record what was actually used
  fingerprint

  msg "packing"
  (cd "$stage" && find lib \( -type f -o -type l \) | LC_ALL=C sort) > "$out/firmware-files.txt"
  tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="$LF_DATE" \
    -C "$stage" -cf - lib | zstd -q -19 -T0 -o "$out/nuc16pro-firmware.tar.zst"

  # Versions as upstream states them, for the release notes.
  {
    while read -r f; do
      rel="${f#lib/firmware/updates/}"
      awk -v f="$rel" '$0 == "File: " f || $0 == "File: \"" f "\"" {getline; if ($1 == "Version:") {sub(/^Version: */, ""); print f ": " $0}}' \
        "$work/linux-firmware/WHENCE"
    done < "$out/firmware-files.txt"
    (cd "$work/ucode/intel-ucode" && for f in 06-cc-*; do
      printf 'intel-ucode/%s: ' "$f"
      if command -v iucode_tool >/dev/null; then
        iucode_tool -l "$f" 2>/dev/null | sed -n 's/.*\(sig 0x[0-9a-f]*\).*\(rev 0x[0-9a-f]*\).*/\1 \2/p' | head -1
      else
        echo "see $UCODE_TAG release notes"
      fi
    done)
  } > "$out/firmware-versions.txt"

  cat > "$out/MANIFEST" <<MANIFEST
FIRMWARE_BUNDLE_FORMAT=1
LINUX_FIRMWARE_COMMIT=${LF_COMMIT}
LINUX_FIRMWARE_DATE=${LF_DATE}
WIRELESS_REGDB_COMMIT=${REGDB_COMMIT}
INTEL_UCODE_TAG=${UCODE_TAG}
SOF_BIN_TAG=${SOF_TAG}
SELECTION_SHA256=${SELECTION_SHA256}
SOURCE_FINGERPRINT=${SOURCE_FINGERPRINT}
FILE_COUNT=$(wc -l < "$out/firmware-files.txt")
BUILD_DATE_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
MANIFEST

  (cd "$out" && sha256sum nuc16pro-firmware.tar.zst firmware-files.txt firmware-versions.txt MANIFEST > SHA256SUMS)
  cat "$out/MANIFEST" >&2
  ls -l "$out" >&2
}

case "${1:-}" in
  fingerprint) resolve_sources; echo "$SOURCE_FINGERPRINT" ;;
  build) [ -n "${2:-}" ] || die "usage: $0 build <outdir>"; build "$2" ;;
  *) die "usage: $0 fingerprint | build <outdir>" ;;
esac
