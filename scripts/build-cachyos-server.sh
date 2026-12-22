#!/usr/bin/env bash
# shellcheck disable=SC2016  # _pkgbuild_subshell takes code in single quotes; the PKGBUILD shell expands it
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export TZ=Pacific/Auckland

WORK="/work"
BUILD="$WORK/build"
DIST="$WORK/dist"
CACHY_PKG="$BUILD/cachy-pkg"

# linux-cachyos-server = stable server variant with server-optimized base config (default)
# linux-cachyos-rc     = bleeding-edge RC/mainline (override via CACHY_VARIANT env)
CACHY_VARIANT="${CACHY_VARIANT:-linux-cachyos-server}"

msg() { echo ":: $*"; }

# Taken before anything else runs, from the same tree the pre-flight hashed, and written to
# BUILD_MANIFEST so the next pre-flight can tell a patch- or config-only commit from no change.
INPUTS_SHA256="$(bash "$WORK/scripts/kernel-inputs-hash.sh" "$WORK")"
msg "kernel inputs sha256: ${INPUTS_SHA256}"

msg "container info"
date
uname -a
dpkg --print-architecture
df -h
free -h

msg "toolchain"
clang --version       || true
ld.lld --version      || true
pahole --version      || true
ccache --version      || true
make --version | head -2 || true

msg "ccache setup"
# /kcache is the runner's ~/.cache/kbuild: pulled from the Oracle helper before the build and
# pushed back after it (or the GitHub cache when the helper is unreachable). One full build with
# debug info outgrew the old 8G and evicted itself (0.8% hits), hence 24G.
export CCACHE_DIR="${CCACHE_DIR:-/kcache/ccache}"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-24G}"
# A pulled cache tree must never carry ccache settings (prefix_command or compiler would run code
# in this build); every setting comes from the environment. The helper never serves one either.
rm -f "${CCACHE_DIR}/ccache.conf"
# Level 1: fastest compression; ccache objects are already zstd-compressed
# so outer compression gains little regardless of level.
export CCACHE_COMPRESSLEVEL="${CCACHE_COMPRESSLEVEL:-1}"
# time_macros: kernel uses KBUILD_BUILD_TIMESTAMP for reproducibility so
# __DATE__/__TIME__ macros are already neutralised.
# locale: no locale-dependent output from clang for kernel builds.
export CCACHE_SLOPPINESS="${CCACHE_SLOPPINESS:-time_macros,locale}"
export CCACHE_COMPILERCHECK=content
ccache --zero-stats || true
ccache -s           || true

msg "fetching cachyos pkgbuild"
rm -rf "$BUILD"
mkdir -p "$CACHY_PKG"
git clone --depth=1 https://github.com/CachyOS/linux-cachyos.git "$CACHY_PKG"

CACHY_COMMIT="$(git -C "$CACHY_PKG" rev-parse --short HEAD)"
PKGBUILD_DIR="$CACHY_PKG/$CACHY_VARIANT"

if [ ! -d "$PKGBUILD_DIR" ]; then
  echo "error: variant directory not found: $PKGBUILD_DIR"
  echo "available variants:"
  find "$CACHY_PKG" -maxdepth 1 -type d -name 'linux-cachyos*' -printf '  %f\n' | sort
  exit 1
fi

echo "commit:  $CACHY_COMMIT"
echo "variant: $CACHY_VARIANT"

msg "parsing pkgbuild"
# Source PKGBUILD in an isolated subshell so bash expands pkgver=${_major}.${_minor}
# and similar composed variables. Lifecycle functions are stubbed.
_pkgbuild_subshell() {
  bash -c "
    cd '$PKGBUILD_DIR'
    prepare() { true; }
    build()   { true; }
    package() { true; }
    source PKGBUILD 2>/dev/null || true
    $1
  " 2>/dev/null
}

KVER="$(   _pkgbuild_subshell 'printf "%s" "${pkgver:-}"' | tr -d $'\n')"
PKGREL="$( _pkgbuild_subshell 'printf "%s" "${pkgrel:-1}"' | tr -d $'\n')"
PKGREL="${PKGREL:-1}"

if [ -z "${KVER:-}" ]; then
  echo "error: pkgver could not be expanded - check PKGBUILD"
  head -50 "$PKGBUILD_DIR/PKGBUILD"
  exit 1
fi

echo "kernel: ${KVER}-${PKGREL}"

mapfile -t SOURCE_ITEMS < <(
  _pkgbuild_subshell 'printf "%s\n" "${source[@]+${source[@]}}"'
)

echo "pkgbuild source items:"
printf '  %s\n' "${SOURCE_ITEMS[@]}"

mapfile -t PATCH_URLS < <(
  printf '%s\n' "${SOURCE_ITEMS[@]}" |
    grep -oP 'https://[^\s"'"'"']+\.patch([?#][^\s"'"'"']*)?' || true
)

TARBALL_URL="$(
  printf '%s\n' "${SOURCE_ITEMS[@]}" |
    grep -oP 'https://[^\s"'"'"']+\.tar\.(xz|gz|bz2)([?#][^\s"'"'"']*)?' |
    head -1 || true
)"

if [ -z "${TARBALL_URL:-}" ]; then
  echo "error: no tarball URL in PKGBUILD source array"
  printf '%s\n' "${SOURCE_ITEMS[@]}"
  exit 1
fi

echo "tarball: $TARBALL_URL"
echo "patches (${#PATCH_URLS[@]}):"
printf '  %s\n' "${PATCH_URLS[@]+"${PATCH_URLS[@]}"}"

# The PKGBUILD records a checksum for every source entry, in the same order as source=().
# Find the tarball's position and take the checksum at that index, so the kernel source is
# verified against a value published in a different repository from the one serving the
# download. Fail closed: a tarball that cannot be verified is not built, because what comes
# out of this script is installed unattended on an internet-exposed machine.
TARBALL_SUM=""
TARBALL_SUM_TOOL=""
for i in "${!SOURCE_ITEMS[@]}"; do
  # makepkg allows a "name::url" form, so match the bare URL or that suffix.
  case "${SOURCE_ITEMS[$i]}" in
    "$TARBALL_URL"|*"::$TARBALL_URL") ;;
    *) continue ;;
  esac
  for algo in b2 sha512 sha256; do
    sum="$(_pkgbuild_subshell "printf '%s' \"\${${algo}sums[$i]:-}\"" | tr -d $'\n')"
    if [[ "$sum" =~ ^[0-9a-f]{64,128}$ ]]; then
      TARBALL_SUM="$sum"
      TARBALL_SUM_TOOL="${algo}sum"
      break
    fi
  done
  break
done
if [ -z "$TARBALL_SUM" ]; then
  echo "error: the PKGBUILD carries no usable checksum for $TARBALL_URL - refusing to build an unverified kernel source"
  exit 1
fi

msg "downloading kernel source"
cd "$BUILD"
TARBALL_FILE="$(basename "$TARBALL_URL" | sed 's/[?#].*//')"
wget -q --show-progress --tries=3 -O "$TARBALL_FILE" "$TARBALL_URL"
echo "verifying $TARBALL_FILE against the PKGBUILD ${TARBALL_SUM_TOOL}"
echo "${TARBALL_SUM}  ${TARBALL_FILE}" | "$TARBALL_SUM_TOOL" --check --strict
echo "extracting $TARBALL_FILE..."
tar -xf "$TARBALL_FILE"
rm -f "$TARBALL_FILE"

msg "detecting kernel source tree"
LINUX_SRC="$(
  find "$BUILD" -mindepth 1 -maxdepth 2 -type f -name Makefile \
    ! -path "$CACHY_PKG/*" \
    -printf '%h\n' |
    while read -r candidate; do
      if [ -f "$candidate/scripts/config" ]; then
        printf '%s\n' "$candidate"
        break
      fi
    done
)"

if [ -z "${LINUX_SRC:-}" ]; then
  echo "error: kernel source directory not found after extraction"
  ls -la "$BUILD"
  find "$BUILD" -maxdepth 5 -type f -path '*/scripts/config' -print
  exit 1
fi

echo "source: $LINUX_SRC"
cd "$LINUX_SRC"
# Normalise the version-specific directory prefix out of ccache hash keys so
# objects from linux-7.0.11 are reused for linux-7.0.12 when source is identical.
# Without this every kernel version bump = 0% cache hits because the source path
# embeds the version (e.g. /work/build/linux-7.0.12/...).
export CCACHE_BASEDIR="$LINUX_SRC"

msg "applying cachyos patches"
PATCH_FAIL=0
if [ "${#PATCH_URLS[@]}" -eq 0 ]; then
  echo "no patch URLs in PKGBUILD"
else
  for url in "${PATCH_URLS[@]}"; do
    name="$(basename "$url" | sed 's/[?#].*//')"
    echo "  -> $name"
    if ! curl -fsSL --retry 3 --retry-delay 5 -o "/tmp/${name}" "$url"; then
      echo "warn: download failed: $url"; PATCH_FAIL=1; continue
    fi
    if ! patch -p1 --forward --fuzz=3 -r /dev/null < "/tmp/${name}"; then
      echo "warn: patch failed or already applied: $name"; PATCH_FAIL=1
    fi
  done
fi
[ "$PATCH_FAIL" -ne 0 ] && echo "warn: partial patchset - continuing"

msg "applying custom patches"
# patches/*.patch are applied in version-sort order after the CachyOS patchset, at fuzz 0.
# They are performance patches, so one that no longer applies is skipped, not fatal: a stable
# point release that shifts a context line must not hold back a security kernel on a box that
# faces the internet. A dry run first means a skipped patch never leaves half its hunks behind.
# Skips are warned in the CI log and recorded in BUILD_MANIFEST and the release notes, and
# version-drift-check.yml turns red on them. A patch whose exact change is already in the tree
# (it reverses cleanly) has been merged upstream: nothing is missing, the file can be deleted.
SKIPPED_PATCHES=""
APPLIED_PATCHES=""
MERGED_PATCHES=""
while IFS= read -r -d '' patch_file; do
  name="$(basename "$patch_file")"
  if patch -p1 --forward --fuzz=0 --dry-run -s < "$patch_file" >/dev/null 2>&1; then
    echo "  -> $name"
    patch -p1 --forward --fuzz=0 -s < "$patch_file"
    APPLIED_PATCHES="${APPLIED_PATCHES:+$APPLIED_PATCHES }$name"
  elif patch -p1 -R --fuzz=0 --dry-run -s < "$patch_file" >/dev/null 2>&1; then
    echo "::notice title=Patch already merged::$name is already in this kernel; delete it"
    MERGED_PATCHES="${MERGED_PATCHES:+$MERGED_PATCHES }$name"
  else
    echo "::warning title=Patch skipped::$name does not apply to this kernel; rebase it"
    SKIPPED_PATCHES="${SKIPPED_PATCHES:+$SKIPPED_PATCHES }$name"
  fi
done < <(find /work/patches -maxdepth 1 -name '*.patch' -type f -print0 | sort -zV)
echo "custom patches: done (skipped: ${SKIPPED_PATCHES:-none}; already merged: ${MERGED_PATCHES:-none})"

# Diagnostics only: make scripts/gen-btf.sh name the tool that fails (see the helper).
bash /work/scripts/nuc16pro-trace-gen-btf.sh .

msg "base config"
if [ ! -f "$PKGBUILD_DIR/config" ]; then
  echo "error: base config missing: $PKGBUILD_DIR/config"
  find "$PKGBUILD_DIR" -maxdepth 2 -type f | sort
  exit 1
fi
cp "$PKGBUILD_DIR/config" .config
chmod +x ./scripts/config

msg "applying servermax config tweaks"

# LOCALVERSION must be set via scripts/config (string, not boolean)
./scripts/config --set-str LOCALVERSION "-cachyos-edge-nuc16pro-servermax"

# Use merge_config.sh for everything else - it processes the fragment through
# Kconfig and resolves choice blocks properly. scripts/config does not understand
# Kconfig choice semantics; olddefconfig can revert choice transitions.
cp /work/config/servermax.config /tmp/servermax.config

echo "merging servermax fragment..."
chmod +x ./scripts/kconfig/merge_config.sh
./scripts/kconfig/merge_config.sh -m .config /tmp/servermax.config

msg "olddefconfig"
make ARCH=x86_64 LLVM=1 LLVM_IAS=1 olddefconfig

# merge_config.sh -m does not check its result, so a symbol that upstream renamed, dropped or
# made depend on something else would sit in the fragment doing nothing. Name each one.
while IFS= read -r line; do
  case "$line" in
    CONFIG_*=*)                sym="${line%%=*}"; want="${line#*=}" ;;
    "# CONFIG_"*" is not set") sym="${line#\# }"; sym="${sym%% *}"; want=n ;;
    *) continue ;;
  esac
  got="$(sed -n "s/^${sym}=//p" .config)"
  [ "${got:-n}" = "$want" ] ||
    echo "::notice title=Config line ignored::$sym is ${got:-n}, servermax.config asks for $want"
done < /tmp/servermax.config

msg "verifying critical config options"
FAILED=0

_check_eq() {
  if ! grep -qE "^${1}=${2}$" .config; then
    echo "config fail: ${1}=${2} not found - got: $(grep "^${1}=" .config 2>/dev/null || echo '(not set)')"
    FAILED=1
  fi
}
_check_ym() {
  if ! grep -qE "^${1}=[ym]$" .config; then
    echo "config fail: ${1} not =y or =m - got: $(grep "^${1}=" .config 2>/dev/null || echo '(not set)')"
    FAILED=1
  fi
}
_warn_ym() {
  grep -qE "^${1}=[ym]$" .config || \
    echo "warn: ${1} absent - $(grep "^${1}=" .config 2>/dev/null || echo '(not set)')"
}

_check_eq  CONFIG_HZ_100                      y
_check_eq  CONFIG_HZ                          100
_check_eq  CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS y
_check_eq  CONFIG_LTO_CLANG_THIN              y

# -O3 and the v3 baseline are reported, not enforced: a kernel that came out -O2 is slower,
# not wrong, and must not block a security update from shipping. What they resolved to is
# read back from the final .config and written into BUILD_MANIFEST, so the release notes
# state what was actually built instead of what the fragment asked for.
OPT_LEVEL=O2
grep -qE '^CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3=y$' .config && OPT_LEVEL=O3
X86_LEVEL="$(sed -n 's/^CONFIG_X86_64_VERSION=//p' .config)"
[ "$OPT_LEVEL" = O3 ] || echo "warn: CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3 did not apply, this kernel is -O2"
[ "${X86_LEVEL:-}" = 3 ] || echo "warn: CONFIG_X86_64_VERSION is '${X86_LEVEL:-unset}', expected 3 (KCFLAGS still sets the Panther Lake target)"

_check_ym  CONFIG_TCP_CONG_BBR
# Performance options merged from XanMod, CachyOS and zen: reported, never fatal.
for opt in CONFIG_TCP_CONG_BBR3 CONFIG_DEFAULT_BBR3 CONFIG_DEFAULT_FQ CONFIG_MQ_IOSCHED_ADIOS \
           CONFIG_RCU_EXP_KTHREAD; do
  _warn_ym "$opt"
done
grep -E '^CONFIG_DEFAULT_(TCP_CONG|NET_SCH)=' .config
grep -qE '^CONFIG_NUMA=y' .config && echo "warn: CONFIG_NUMA still enabled (a dependency selects it)"
_check_ym  CONFIG_IWLWIFI
# The box's BE211 binds the iwlmld op mode; iwlmvm is only for older Wi-Fi 6/6E parts.
_check_ym  CONFIG_IWLMLD
_warn_ym   CONFIG_IWLMVM
_check_ym  CONFIG_OVERLAY_FS
_check_ym  CONFIG_VETH
_check_ym  CONFIG_BRIDGE
_check_ym  CONFIG_BPF
_check_ym  CONFIG_BPF_SYSCALL
_check_ym  CONFIG_BPF_JIT
_check_ym  CONFIG_DEBUG_INFO_BTF
_check_ym  CONFIG_SCHED_CLASS_EXT
_check_ym  CONFIG_IO_URING
_check_ym  CONFIG_MEMCG
_check_ym  CONFIG_CFS_BANDWIDTH
_check_ym  CONFIG_ZSWAP

# PREEMPT_RT is incompatible with server throughput - fail hard.
# PREEMPT_BUILD / PREEMPT_DYNAMIC are acceptable: the box boots preempt=lazy and
# the sched_ext scheduler (scx_bpfland) makes the placement decisions either way.
# CachyOS server 7.x uses PREEMPT_BUILD as its base; PREEMPT_NONE_BUILD is
# not a valid Kconfig symbol in this kernel tree.
if grep -qE '^CONFIG_PREEMPT_RT=y' .config; then
  echo "config fail: PREEMPT_RT enabled - incompatible with server throughput"
  grep -E '^CONFIG_PREEMPT' .config || true
  FAILED=1
else
  PREEMPT_STATE="$(grep -E '^CONFIG_PREEMPT' .config | tr '\n' ' ' || echo '(none)')"
  echo "preemption: $PREEMPT_STATE"
fi

_warn_ym CONFIG_NET_SCH_FQ
_warn_ym CONFIG_NF_TABLES
_warn_ym CONFIG_BRIDGE_NETFILTER
_warn_ym CONFIG_MQ_IOSCHED_ADIOS
_warn_ym CONFIG_TLS
_warn_ym CONFIG_XDP_SOCKETS
_warn_ym CONFIG_NVME_MULTIPATH
_warn_ym CONFIG_BLK_WBT
_warn_ym CONFIG_CHECKPOINT_RESTORE
_warn_ym CONFIG_INTEL_RAPL
_warn_ym CONFIG_POWERCAP
_warn_ym CONFIG_INTEL_RAPL_CORE
_warn_ym CONFIG_ACPI_PLATFORM_PROFILE
_warn_ym CONFIG_ASUS_WMI
_warn_ym CONFIG_HWMON
_warn_ym CONFIG_SENSORS_CORETEMP
# NUC 16 Pro / Panther Lake specific, soft checks (CachyOS base config may vary)
_warn_ym CONFIG_DRM_XE
_warn_ym CONFIG_DRM_I915
_warn_ym CONFIG_IGC
_warn_ym CONFIG_DRM_ACCEL_IVPU
_warn_ym CONFIG_INTEL_UNCORE_FREQ_CONTROL
_warn_ym CONFIG_INTEL_SPEED_SELECT_INTERFACE
_warn_ym CONFIG_NET_SCH_MULTIQ

if [ "$FAILED" -ne 0 ]; then
  echo "aborting: critical config failure"
  grep -E \
    'CONFIG_HZ=|CONFIG_PREEMPT|CONFIG_LTO|CONFIG_CC_OPTIMIZE|CONFIG_X86_64_VERSION|CONFIG_TRANSPARENT_HUGEPAGE|CONFIG_DRM_XE|CONFIG_DRM_I915|CONFIG_BBR|CONFIG_IWLWIFI|CONFIG_BPF|CONFIG_DEBUG_INFO_BTF|CONFIG_SCHED_CLASS_EXT|CONFIG_ZSWAP|CONFIG_MQ_IOSCHED_ADIOS|CONFIG_IGC' \
    .config || true
  exit 1
fi
echo "critical config ok"

msg "config summary"
grep -E \
  'CONFIG_HZ=|CONFIG_HZ_100|CONFIG_PREEMPT|CONFIG_CC_IS_CLANG|CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE|CONFIG_X86_64_VERSION=|CONFIG_LTO_CLANG_THIN|CONFIG_TRANSPARENT_HUGEPAGE=|CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS|CONFIG_DEFAULT_TCP_CONG|CONFIG_TCP_CONG_BBR=|CONFIG_DRM_XE=|CONFIG_DRM_I915=|CONFIG_IGC=|CONFIG_DRM_ACCEL_IVPU=|CONFIG_IWLWIFI=|CONFIG_IWLMVM=|CONFIG_NET_SCH_FQ=|CONFIG_LOCALVERSION|CONFIG_OVERLAY_FS=|CONFIG_VETH=|CONFIG_BRIDGE=|CONFIG_BPF=|CONFIG_BPF_JIT=|CONFIG_DEBUG_INFO_BTF=|CONFIG_SCHED_CLASS_EXT=|CONFIG_ZSWAP=|CONFIG_IOSCHED_ADIOS=|CONFIG_RCU_LAZY=|CONFIG_INTEL_UNCORE_FREQ_CONTROL=' \
  .config || true

msg "build"
# distcc: the Oracle A1 helper (oracle/kbuild-helper) compiles C alongside this runner. The
# workflow holds an ssh tunnel to its distccd at $KBUILD_DISTCC_HOST and passes the helper's
# clang version line; no key reaches this container. ccache runs first, so only misses travel.
# It is used only when that version line is exactly ours: objects from another compiler build
# could differ from a local compile. Unreachable or different -> local only, same kernel.
DISTCC=off
if [ -n "${KBUILD_DISTCC_HOST:-}" ]; then
  local_cc="$(clang --version | head -1)"
  if [ "${KBUILD_REMOTE_CC:-}" = "$local_cc" ]; then
    DISTCC=on
    # The runner preprocesses every file before it travels, and on the 4-vCPU runner that work
    # alone kept Oracle half idle (load ~2 of 4, 2026-12-03) while 4 local compiles competed for
    # the same CPU. So Oracle gets 8 slots (it is otherwise idle; queued work hides the network)
    # and the runner keeps 2. No lzo: the link is 4 Gbps and compressing costs the runner CPU.
    # "localhost" is distcc's name for running here; the tunnel address counts as remote.
    export DISTCC_HOSTS="${KBUILD_DISTCC_HOST}/8 localhost/2"
    export DISTCC_IO_TIMEOUT=600
    export CCACHE_PREFIX=distcc
  else
    echo "::warning title=distcc off::Oracle helper clang '${KBUILD_REMOTE_CC:-unknown}' vs local '${local_cc}'; building locally"
  fi
fi
echo "distcc: ${DISTCC}"

# Parallel jobs = nproc (4 vCPUs on GHA ubuntu-latest), or 12 with distcc: 8 Oracle slots, 2
# local, and 2 more preprocessing so a slot is never waiting. The pahole/BTF peak is
# single-process; OOM comes from that spike, not from parallel compilation. BUILD_JOBS lets a
# caller dial down parallelism without editing this script.
if [ "$DISTCC" = on ]; then JOBS_DEFAULT=12; else JOBS_DEFAULT=$(nproc); fi
JOBS="${BUILD_JOBS:-$JOBS_DEFAULT}"
echo "build jobs: ${JOBS} (nproc=$(nproc), BUILD_JOBS=${BUILD_JOBS:-unset})"

# With ThinLTO the machine code is generated when lld links bitcode into vmlinux.o and into each
# module's .o, which ccache never sees. lld's own ThinLTO cache keeps that code for bitcode that
# did not change; it lives beside ccache in /kcache. Those links all read KBUILD_LDFLAGS, which
# the top Makefile resets, so the flags are appended there. (LDFLAGS_MODULE, used until
# 2026-12-22, only reaches the final .ko link, after the code exists: the cache stayed empty.)
mkdir -p /kcache/thinlto
LTO_CACHE_FLAGS="--thinlto-cache-dir=/kcache/thinlto --thinlto-cache-policy=cache_size_bytes=4g"
LTO_ANCHOR='^KBUILD_LDFLAGS += -mllvm -import-instr-limit'
if grep -q "$LTO_ANCHOR" Makefile; then
  sed -i "/$LTO_ANCHOR/a KBUILD_LDFLAGS += \$(LTO_CACHE_FLAGS)" Makefile
else
  echo "::warning title=ThinLTO cache off::the LTO linker flags moved in the top Makefile; this build links without the cache"
fi

# Code generation targets the Core Ultra 7 356H itself. clang's pantherlake target enables
# four extensions this SKU does not have (ENQCMD, PCONFIG, PREFETCHI, SGX) and omits one it
# does (WBNOINVD); with those five corrections the predefined feature macros are identical to
# `clang -march=native` run on the box (clang 21.1.8, 2026-11-30; re-checked with LLVM's clang
# 23.1.7 on 2026-12-04: identical, and that clang no longer puts PREFETCHI in pantherlake, so
# -mno-prefetchi is now a no-op kept for older compilers). KCFLAGS is appended after
# the arch Makefile's -march=x86-64-v3, so it is the one that applies to every C object.
# Kconfig stays at GENERIC_CPU / X86_64_VERSION=3 on purpose: that is the floor for the
# boot-time required-feature check and the Rust target, and it needs no source patch that
# could stop applying when CachyOS edits Kconfig.cpu.
CPU_FLAGS=(-march=pantherlake -mno-enqcmd -mno-pconfig -mno-prefetchi -mno-sgx -mwbnoinvd)
CPU_CFLAGS="${CPU_FLAGS[*]}"
echo "cpu flags: ${CPU_CFLAGS}"
# Fail before a multi-hour build if this clang does not know one of the flags.
clang "${CPU_FLAGS[@]}" -Werror=unused-command-line-argument -E -x c /dev/null -o /dev/null

# LLVM Polly polyhedral loop optimiser, the flag set XanMod builds its kernels with. It only
# exists in a clang built with Polly, so it is probed by compiling a real loop; a clang without
# it leaves the build exactly as before (POLLY=absent in BUILD_MANIFEST).
POLLY_FLAGS=(-mllvm -polly -mllvm -polly-ast-use-context -mllvm -polly-invariant-load-hoisting
             -mllvm -polly-loopfusion-greedy -mllvm -polly-run-inliner
             -mllvm -polly-vectorizer=stripmine -mllvm -polly-run-dce)
if printf 'void f(int *a,int n){for(int i=0;i<n;i++)a[i]+=i;}\n' |
     clang -O3 "${POLLY_FLAGS[@]}" -Werror=unused-command-line-argument -x c -c - -o /dev/null 2>/dev/null; then
  POLLY=enabled
  CPU_CFLAGS="${CPU_CFLAGS} ${POLLY_FLAGS[*]}"
else
  POLLY=absent
fi
echo "polly: ${POLLY}"

# ARCH=x86_64         - explicit target (matches KBUILD_DEBARCH, prevents ambiguity)
# LLVM=1 LLVM_IAS=1   - full LLVM toolchain (clang + lld + llvm-ar etc.)
# CC                  - ccache wraps clang transparently; no cross target needed
# KCFLAGS             - the Panther Lake code generation flags above
# KBUILD_DEBARCH=amd64 - ensures amd64-tagged debs on the native x86-64 host
# LTO_CACHE_FLAGS     - lld's ThinLTO cache, read by the line added to the top Makefile above
# DEB_BUILD_PROFILES  - skip linux-image-*-dbg: never published, and building it re-reads
#                       every module's debug info (13 of the 2h44m on 2026-12-02)
# KDEB_COMPRESS=zstd  - dpkg-deb compression for the packages we do ship
build_debs() {
  DEB_BUILD_PROFILES=pkg.linux-upstream.nokerneldbg \
  make ARCH=x86_64 LLVM=1 LLVM_IAS=1 \
    CC="ccache clang" \
    KCFLAGS="${CPU_CFLAGS}" \
    LTO_CACHE_FLAGS="${LTO_CACHE_FLAGS}" \
    KDEB_COMPRESS=zstd \
    KBUILD_DEBARCH=amd64 \
    KDEB_PKGVERSION="${KVER}-${PKGREL}-cachyos" \
    KBUILD_BUILD_USER=github \
    KBUILD_BUILD_HOST=actions \
    -j"${JOBS}" bindeb-pkg
}

# A patch can apply cleanly and still fail to compile against a newer point release. The extra
# patches and Polly are performance work; they must never stop a security kernel from shipping.
# If the full build fails, reverse the extra patches, drop Polly and build the plain CachyOS
# kernel with the same config, and say so in the manifest and the release notes.
BUILD_FALLBACK=none
if ! build_debs; then
  if [ -z "${APPLIED_PATCHES}" ] && [ "${POLLY}" != enabled ]; then
    echo "error: kernel build failed with no extra patches or Polly to remove"; exit 1
  fi
  echo "::warning title=Kernel fell back to unpatched::the build with the extra patches failed; rebuilding without them"
  for name in $(tr ' ' '\n' <<< "${APPLIED_PATCHES}" | tac); do
    patch -p1 -R --fuzz=0 -s < "/work/patches/${name}" || { echo "error: could not reverse ${name}"; exit 1; }
  done
  SKIPPED_PATCHES="${SKIPPED_PATCHES:+$SKIPPED_PATCHES }${APPLIED_PATCHES}"
  APPLIED_PATCHES=""
  CPU_CFLAGS="${CPU_FLAGS[*]}"
  POLLY=dropped-after-failed-build
  BUILD_FALLBACK=unpatched
  build_debs
fi

msg "verifying cpu target"
# Read the flags an object was really compiled with, not what was asked for: the last -march
# on the command line wins, so that is the one checked. Reported, not enforced, like OPT_LEVEL.
CPU_TARGET=unknown
CMD_FILE="kernel/sched/.core.o.cmd"
if [ -f "$CMD_FILE" ]; then
  CPU_TARGET="$(grep -oE -- '-march=[a-z0-9-]+' "$CMD_FILE" | tail -1 | sed 's/^-march=//')"
fi
echo "cpu target in ${CMD_FILE}: ${CPU_TARGET:-unknown}"
[ "$CPU_TARGET" = pantherlake ] || echo "warn: objects were not built for pantherlake (got '${CPU_TARGET:-unknown}')"

msg "collecting release assets"
rm -rf "$DIST"
mkdir -p "$DIST"
find "$BUILD" -maxdepth 3 -type f -name "*.deb" ! -name "*-dbg_*" -exec cp -v {} "$DIST/" \;

cd "$DIST"
ls linux-image-*.deb   >/dev/null 2>&1 || { echo "error: no linux-image deb"; exit 1; }
ls linux-headers-*.deb >/dev/null 2>&1 || { echo "error: no linux-headers deb"; exit 1; }
sha256sum -- *.deb > SHA256SUMS

msg "build manifest"
CLANG_VER="$(clang   --version 2>/dev/null | head -1 | grep -oP '\d+\.\d+\.\d+' | head -1 || echo "unknown")"
LLD_VER="$(  ld.lld  --version 2>/dev/null | head -1 | grep -oP '\d+\.\d+\.\d+' | head -1 || echo "unknown")"

cat > BUILD_MANIFEST << MANIFEST
CLANG_VERSION=${CLANG_VER}
LLD_VERSION=${LLD_VER}
KERNEL_VERSION=${KVER}
PKGREL=${PKGREL}
CACHY_COMMIT=${CACHY_COMMIT}
CACHY_VARIANT=${CACHY_VARIANT}
INPUTS_SHA256=${INPUTS_SHA256}
BUILD_DATE_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
KERNEL_LOCALVERSION=-cachyos-edge-nuc16pro-servermax
SCHEDULER=eevdf-base
SCHED_EXT=compiled-in-schedulers-loaded-from-userspace
CPU_TARGET=${CPU_TARGET:-unknown}
CPU_CFLAGS="${CPU_CFLAGS}"
POLLY=${POLLY}
DISTCC=${DISTCC}
KCONFIG_CPU_FLOOR=x86-64-v${X86_LEVEL:-unset}
OPT_LEVEL=${OPT_LEVEL}
TIMER_HZ=100
LTO=ThinLTO
THP=always
PREEMPT=preempt_dynamic-boot_lazy
ZSWAP=zstd-zsmalloc-default-on-shrinker-off
IO_SCHEDULER=adios-best-effort
CPU_POLICY=powersave-governor-hwp-epp-performance
IO_URING=enabled
TLS_OFFLOAD=enabled
XDP_SOCKETS=enabled
NVME_MULTIPATH=enabled
CGROUP_V2=full
RCU_LAZY=disabled
BASE=cachyos-server
GPU_DRIVER=xe-pantherlake-xe3lp
ETH_DRIVER=igc-i226v-2500mbps
NPU=ivpu-pantherlake
WIFI=iwlwifi-be211-wifi7
POWER_LIMITS=bios-owned-mtp80w-cap
PLATFORM_PROFILE=set-by-updater
USB_AUTOSUSPEND=disabled
APPLIED_PATCHES="${APPLIED_PATCHES}"
BUILD_FALLBACK=${BUILD_FALLBACK}
SKIPPED_PATCHES="${SKIPPED_PATCHES}"
MERGED_PATCHES="${MERGED_PATCHES}"
MANIFEST

cat BUILD_MANIFEST

msg "ccache stats"
ccache -s || true
echo "distcc: ${DISTCC}"
du -sh /kcache/ccache /kcache/thinlto 2>/dev/null || true

msg "final assets"
ls -lh
cat SHA256SUMS

msg "fixing ownership"
if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
  chown -R "${HOST_UID}:${HOST_GID}" /work || true
  # The runner user tars the caches back up to the Oracle helper after the build.
  chown -R "${HOST_UID}:${HOST_GID}" /kcache || true
fi
