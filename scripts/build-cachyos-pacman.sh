#!/usr/bin/env bash
# build-pacman.sh - build the NUC 16 Pro ServerMax kernel as CachyOS/Arch pacman packages.
#
# Beta. The Ubuntu pipeline (scripts/build-cachyos-server.sh) turns the CachyOS PKGBUILD into
# .debs; this runs the PKGBUILD itself with makepkg, so the result installs on CachyOS the way
# CachyOS's own linux-cachyos-server does, with the same tuning as the Ubuntu build:
# config/servermax.config merged in, Panther Lake code generation, -O3, ThinLTO.
#
# Runs as root inside the cachyos/cachyos-v3 container (CachyOS's own repositories, so the
# PKGBUILD's makedepends resolve exactly as on the target), with the repository at /work.
# Output: /work/dist.
set -euo pipefail

WORK=/work
DIST="$WORK/dist"
BUILD_USER=builder
CACHY_REPO=https://github.com/CachyOS/linux-cachyos.git
VARIANT=linux-cachyos-server
PKGBASE=linux-cachyos-nuc16pro
CPU_CFLAGS="-march=pantherlake -mno-enqcmd -mno-pconfig -mno-prefetchi -mno-sgx -mwbnoinvd"

msg() { echo ":: $*"; }

msg "toolchain"
pacman -Syu --noconfirm --needed base-devel git sudo clang llvm lld pahole bc cpio python \
  perl tar xz zstd libelf rust rust-bindgen rust-src gnupg ccache >/dev/null
clang --version | head -1

msg "build user"
id "$BUILD_USER" >/dev/null 2>&1 || useradd -m "$BUILD_USER"
echo "$BUILD_USER ALL=(ALL) NOPASSWD: /usr/bin/pacman" > /etc/sudoers.d/90-builder
chmod 0440 /etc/sudoers.d/90-builder

B="/home/$BUILD_USER/build"
rm -rf "$B"
sudo -u "$BUILD_USER" git clone -q --depth=1 "$CACHY_REPO" "$B/linux-cachyos"
CACHY_COMMIT="$(sudo -u "$BUILD_USER" git -C "$B/linux-cachyos" rev-parse --short HEAD)"
P="$B/linux-cachyos/$VARIANT"
install -o "$BUILD_USER" -m 0644 "$WORK/config/servermax.config" "$P/servermax.config"
# The extra patches (patches/*.patch, shared with the Ubuntu build) and the hook that applies
# them inside prepare().
install -d -o "$BUILD_USER" "$P/nuc16pro-patches"
find "$WORK/patches" -maxdepth 1 -name '*.patch' -type f \
  -exec install -o "$BUILD_USER" -m 0644 {} "$P/nuc16pro-patches/" \;
install -o "$BUILD_USER" -m 0755 "$WORK/scripts/nuc16pro-apply-patches.sh" "$P/nuc16pro-apply-patches.sh"
install -o "$BUILD_USER" -m 0755 "$WORK/scripts/nuc16pro-trace-gen-btf.sh" "$P/nuc16pro-trace-gen-btf.sh"

msg "adapting the PKGBUILD (commit $CACHY_COMMIT)"
# Own package name, so it installs next to CachyOS's own kernels instead of replacing one.
sed -i "s/^pkgbase=\"linux-\$_pkgsuffix\"$/pkgbase=\"$PKGBASE\"/" "$P/PKGBUILD"
grep -q "^pkgbase=\"$PKGBASE\"$" "$P/PKGBUILD" || { echo "error: pkgbase line not found"; exit 1; }
# Apply the extra patches, then merge the servermax fragment, at the end of prepare(): after
# CachyOS has applied its own patches and knobs and before the config is saved, so the fragment
# has the final word and sees any Kconfig options the patches add.
# shellcheck disable=SC2016  # $startdir and BUILD_FLAGS are written into the PKGBUILD literally
sed -i '/### Save configuration for later reuse/i\
    echo "Applying the nuc16pro extra patches..."\
    bash "$startdir/nuc16pro-apply-patches.sh" "$startdir/nuc16pro-patches" "$startdir/nuc16pro-patch-report"\
    echo "Merging the nuc16pro servermax fragment..."\
    scripts/kconfig/merge_config.sh -m .config "$startdir/servermax.config"\
    make "${BUILD_FLAGS[@]}" olddefconfig\
' "$P/PKGBUILD"
grep -q 'nuc16pro servermax fragment' "$P/PKGBUILD" || { echo "error: prepare() hook not inserted"; exit 1; }
grep -q 'nuc16pro-apply-patches.sh' "$P/PKGBUILD" || { echo "error: patch hook not inserted"; exit 1; }

# The PKGBUILD's b2sums list matches its default sources. ThinLTO appends dkms-clang.patch, which
# has no sum, and makepkg stops on the length mismatch. Pad with SKIP for exactly the appended
# entries, so every source the list does cover is still checked, and fail if anything other than
# that patch (and the signature files, which are always SKIP) goes unchecked.
cat >> "$P/PKGBUILD" <<'PAD'

# nuc16pro: sums for the sources the chosen options append (ThinLTO adds dkms-clang.patch)
while [ "${#b2sums[@]}" -lt "${#source[@]}" ]; do b2sums+=('SKIP'); done
PAD
EXTRA="$(sudo -u "$BUILD_USER" env -u CI -u GITHUB_RUN_ID _use_llvm_lto=thin bash -c '
  cd "$1"; source ./PKGBUILD >/dev/null 2>&1
  for ((i = 0; i < ${#source[@]}; i++)); do [ "${b2sums[$i]}" = SKIP ] && echo "${source[$i]##*/}"; done | grep -vE "\.(asc|sig)$" || true' _ "$P")"
echo "sources without a checksum: ${EXTRA:-none}"
case "$EXTRA" in
  ""|"dkms-clang.patch") ;;
  *) echo "error: unexpected unchecked sources: $EXTRA"; exit 1 ;;
esac
# The kernel tarball must come with a detached signature for makepkg to check against
# validpgpkeys; the PKGBUILD writes it as a {,.asc} brace pair, so look in the sourced array.
SIGS="$(sudo -u "$BUILD_USER" bash -c 'cd "$1"; source ./PKGBUILD >/dev/null 2>&1
  printf "%s\n" "${source[@]}" | grep -cE "\.(asc|sig)$"' _ "$P" || true)"
[ "${SIGS:-0}" -ge 1 ] || { echo "error: no source signature in the PKGBUILD"; exit 1; }

msg "signing keys"
# The PKGBUILD's source tarball comes with a detached signature from the keys in validpgpkeys.
mapfile -t KEYS < <(sed -n '/^validpgpkeys=(/,/)/p' "$P/PKGBUILD" | grep -oE '[0-9A-F]{40}')
[ "${#KEYS[@]}" -gt 0 ] || { echo "error: no validpgpkeys in the PKGBUILD"; exit 1; }
for k in "${KEYS[@]}"; do
  sudo -u "$BUILD_USER" gpg --batch --keyserver hkps://keys.openpgp.org --recv-keys "$k" ||
    sudo -u "$BUILD_USER" gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys "$k"
done

msg "polly"
# LLVM Polly polyhedral loop optimiser, the flag set XanMod builds its kernels with, probed the
# same way as in the Ubuntu build: a clang without it leaves the build exactly as before.
POLLY_FLAGS=(-mllvm -polly -mllvm -polly-ast-use-context -mllvm -polly-invariant-load-hoisting
             -mllvm -polly-loopfusion-greedy -mllvm -polly-run-inliner
             -mllvm -polly-vectorizer=stripmine -mllvm -polly-run-dce)
BASE_CFLAGS="$CPU_CFLAGS"
if printf 'void f(int *a,int n){for(int i=0;i<n;i++)a[i]+=i;}\n' |
     clang -O3 "${POLLY_FLAGS[@]}" -Werror=unused-command-line-argument -x c -c - -o /dev/null 2>/dev/null; then
  POLLY=enabled
  CPU_CFLAGS="${CPU_CFLAGS} ${POLLY_FLAGS[*]}"
else
  POLLY=absent
fi
echo "polly: ${POLLY}"

msg "build"
# _is_ci_build in the PKGBUILD switches to -Os and reduced debug info whenever CI or
# GITHUB_RUN_ID is set; both are cleared so a CI build is the same -O3 kernel CachyOS ships.
# KCFLAGS is read by the kernel Makefile after the arch -march, so it sets code generation.
cd "$P"
# A failing BTF step leaves its inputs here (nuc16pro-trace-gen-btf.sh); the workflow uploads it.
install -d -o "$BUILD_USER" "$WORK/btf-debug"
build_pkgs() {  # $1 = NUC16PRO_NO_PATCHES, $2 = KCFLAGS
  sudo -u "$BUILD_USER" env -u CI -u GITHUB_RUN_ID -u GITHUB_ACTIONS \
    NUC16PRO_NO_PATCHES="$1" KCFLAGS="$2" NUC16PRO_BTF_DUMP="$WORK/btf-debug" \
    _cc_harder=yes _HZ_ticks=100 _preempt=lazy _hugepage=always _use_llvm_lto=thin \
    _use_lto_suffix=no _processor_opt=GENERIC_V3 _cpusched=eevdf _build_debug=no \
    makepkg -s --noconfirm --cleanbuild
}
# A patched build that fails falls back to CachyOS's own tree (no extra patches, no Polly), so a
# patch that breaks on a new point release never blocks a security update.
BUILD_FALLBACK=none
if ! build_pkgs 0 "$CPU_CFLAGS"; then
  # shellcheck disable=SC1091
  . "$P/nuc16pro-patch-report" 2>/dev/null || APPLIED_PATCHES=""
  if [ -z "${APPLIED_PATCHES:-}" ] && [ "$POLLY" != enabled ]; then
    echo "error: the build failed with no extra patches or Polly to drop"; exit 1
  fi
  echo "::warning title=Kernel fell back to unpatched::the patched build failed; rebuilding without the extra patches and Polly"
  CPU_CFLAGS="$BASE_CFLAGS"; POLLY=dropped-after-failed-build; BUILD_FALLBACK=unpatched
  build_pkgs 1 "$CPU_CFLAGS"
fi
# shellcheck disable=SC1091
. "$P/nuc16pro-patch-report"
[ -n "$SKIPPED_PATCHES" ] && [ "$BUILD_FALLBACK" = none ] &&
  echo "::warning title=Patches skipped::${SKIPPED_PATCHES} do not apply to this kernel; rebase them"

msg "verifying what was built"
SRC="$(find "$P/src" -maxdepth 1 -type d -name 'cachyos-*' | head -1)"
CFG="$SRC/.config"
OPT_LEVEL=O2; grep -qE '^CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3=y$' "$CFG" && OPT_LEVEL=O3
CPU_TARGET="$(grep -oE -- '-march=[a-z0-9-]+' "$SRC/kernel/sched/.core.o.cmd" | tail -1 | sed 's/^-march=//')"
HZ="$(sed -n 's/^CONFIG_HZ=//p' "$CFG")"
for want in CONFIG_LTO_CLANG_THIN=y CONFIG_HZ_100=y CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS=y \
            CONFIG_SCHED_CLASS_EXT=y CONFIG_DEBUG_INFO_BTF=y; do
  grep -qx "$want" "$CFG" || { echo "error: $want missing from the built config"; exit 1; }
done
[ "$OPT_LEVEL" = O3 ] || { echo "error: the kernel came out $OPT_LEVEL"; exit 1; }
[ "$CPU_TARGET" = pantherlake ] || { echo "error: objects built for '$CPU_TARGET'"; exit 1; }
# Options the fragment and patches set; a miss is reported, not fatal, so a renamed option in a
# new CachyOS release does not block a security build.
for want in CONFIG_TCP_CONG_BBR3=y CONFIG_DEFAULT_BBR3=y CONFIG_DEFAULT_FQ=y \
            CONFIG_MQ_IOSCHED_ADIOS=y CONFIG_RCU_EXP_KTHREAD=y; do
  grep -qx "$want" "$CFG" || echo "::warning title=Config option missing::$want is not in the built config"
done
grep -q '^CONFIG_NUMA=y' "$CFG" && echo "::warning title=NUMA on::CONFIG_NUMA=y in the built config"
grep -E '^CONFIG_DEFAULT_(TCP_CONG|NET_SCH)=' "$CFG" || true
echo "opt=$OPT_LEVEL cpu=$CPU_TARGET hz=$HZ"

msg "collecting"
rm -rf "$DIST"; mkdir -p "$DIST"
cp -v "$P"/*.pkg.tar.zst "$DIST/"
KVER="$(sed -n 's/^_major=//p' "$P/PKGBUILD").$(sed -n 's/^_minor=//p' "$P/PKGBUILD")"
PKGREL="$(sed -n 's/^pkgrel=//p' "$P/PKGBUILD")"
cat > "$DIST/BUILD_MANIFEST" <<MANIFEST
TARGET_OS=cachyos
PKGBASE=${PKGBASE}
KERNEL_VERSION=${KVER}
PKGREL=${PKGREL}
CACHY_COMMIT=${CACHY_COMMIT}
CACHY_VARIANT=${VARIANT}
CLANG_VERSION=$(clang --version | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
BUILD_DATE_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
CPU_TARGET=${CPU_TARGET}
CPU_CFLAGS="${CPU_CFLAGS}"
KCONFIG_CPU_FLOOR=x86-64-v3
OPT_LEVEL=${OPT_LEVEL}
TIMER_HZ=${HZ}
LTO=ThinLTO
POLLY=${POLLY}
APPLIED_PATCHES="${APPLIED_PATCHES}"
SKIPPED_PATCHES="${SKIPPED_PATCHES}"
MERGED_PATCHES="${MERGED_PATCHES}"
BUILD_FALLBACK=${BUILD_FALLBACK}
MANIFEST
(cd "$DIST" && sha256sum ./*.pkg.tar.zst > SHA256SUMS)
cat "$DIST/BUILD_MANIFEST" "$DIST/SHA256SUMS"

if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
  chown -R "${HOST_UID}:${HOST_GID}" "$DIST"
fi
