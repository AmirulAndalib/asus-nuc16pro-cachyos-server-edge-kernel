#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

WORK="/work"
BUILD="$WORK/build/scx"
DIST="$WORK/dist"

SCX_TAG="${SCX_TAG:?SCX_TAG env var required, e.g. v1.1.1}"

# These schedulers come from sched-ext/scx. scx_loader/scxctl live in the separate
# sched-ext/scx-loader repo and are built in a dedicated step further down. The device's
# start script still runs a scheduler directly as a fallback if scx_loader is absent.
# REQUIRED must exist in every tag. OPTIONAL are built only while the tag still has them:
# upstream removed scx_flash and scx_beerland as unmaintained on 2026-11-26, so they are not built.
SCX_REQUIRED=(scx_cosmos scx_bpfland scx_p2dq scx_rusty scx_lavd)
SCX_OPTIONAL=(scx_cake scx_pandemonium)

msg() { echo ":: $*"; }

msg "container info"
date
uname -a
clang --version || true

msg "installing rustup"
# Distro rustc lags crates.io MSRV (apt rustc 1.93 vs sysinfo crate in scx's
# own Cargo.lock requiring rustc 1.95+, observed 2026-06-21). rustup's stable
# channel is installed fresh here every run rather than baked into the image,
# so a Docker layer-cache hit can never serve a stale toolchain.
export RUSTUP_HOME="${RUSTUP_HOME:-/root/.rustup}"
export CARGO_HOME="${CARGO_HOME:-/root/.cargo}"
curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs | \
  sh -s -- -y --profile minimal --default-toolchain stable
export PATH="$CARGO_HOME/bin:$PATH"
rustc --version
cargo --version

msg "cloning sched-ext/scx at $SCX_TAG"
mkdir -p "$WORK/build"
rm -rf "$BUILD"
# Bleeding edge by design, like the kernel: SCX_TAG "main-<sha>" builds sched-ext/scx main
# (the workflow default); any other value is taken as a tag or branch name.
case "$SCX_TAG" in main-*) SCX_REF=main ;; *) SCX_REF="$SCX_TAG" ;; esac
if [ "$SCX_REF" = main ] && [ -n "${SCX_COMMIT_FULL:-}" ]; then
  # Fetch the commit the workflow resolved, not whatever main is by now: the tag names it.
  [ "main-${SCX_COMMIT_FULL:0:12}" = "$SCX_TAG" ] ||
    { echo "error: SCX_COMMIT_FULL $SCX_COMMIT_FULL does not match $SCX_TAG"; exit 1; }
  git init -q "$BUILD"
  git -C "$BUILD" fetch -q --depth=1 https://github.com/sched-ext/scx.git "$SCX_COMMIT_FULL"
  git -C "$BUILD" checkout -q FETCH_HEAD
else
  git clone --depth=1 --branch "$SCX_REF" https://github.com/sched-ext/scx.git "$BUILD"
fi
SCX_COMMIT="$(git -C "$BUILD" rev-parse --short HEAD)"
echo "scx commit: $SCX_COMMIT"
SCX_BINARIES=("${SCX_REQUIRED[@]}")
for b in "${SCX_OPTIONAL[@]}"; do
  if [ -f "$BUILD/scheds/rust/$b/Cargo.toml" ]; then
    SCX_BINARIES+=("$b")
  else
    echo "$b is not in $SCX_TAG (removed upstream); not built"
  fi
done

# The BPF programs are compiled by BPF_CLANG (scx_cargo's knob). Use the newest versioned
# clang the image has, matching upstream CI's LLVM 22; fail rather than fall back silently.
BPF_CLANG="$(for c in /usr/bin/clang-[0-9]*; do
  case "${c##*/clang-}" in *[!0-9]*) ;; *) echo "$c" ;; esac
done | sort -V | tail -1)"
[ -n "$BPF_CLANG" ] || { echo "error: no versioned clang for BPF in the image"; exit 1; }
export BPF_CLANG
echo "BPF compiler: $BPF_CLANG ($("$BPF_CLANG" --version | head -1))"

msg "building: ${SCX_BINARIES[*]}"
cd "$BUILD"
PKG_ARGS=()
for b in "${SCX_BINARIES[@]}"; do
  PKG_ARGS+=(-p "$b")
done
cargo build --release --locked "${PKG_ARGS[@]}"

msg "building scx_loader + scxctl (sched-ext/scx-loader control plane)"
# scx_loader is the DBus on-demand scheduler loader; scxctl is its CLI. They live in a
# separate repo. A main build of scx gets scx-loader main as well (the owner's choice on
# 2026-12-02: the whole stack tracks upstream heads, not releases); a tagged scx build gets
# the matching loader tag, or the newest loader release when there is none.
LOADER_SRC="$WORK/build/scx-loader"
LOADER_REPO="https://github.com/sched-ext/scx-loader.git"
rm -rf "$LOADER_SRC"
LOADER_TAG="$SCX_TAG"
if [ "$SCX_REF" = main ]; then
  LOADER_TAG=main
elif ! git ls-remote --exit-code --tags "$LOADER_REPO" "refs/tags/$SCX_TAG" >/dev/null 2>&1; then
  LOADER_TAG="$(git ls-remote --tags --refs "$LOADER_REPO" 'v[0-9]*' |
    sed 's#.*refs/tags/##' | grep -E '^v[0-9]+(\.[0-9]+)*$' | sort -V | tail -n1)"
  if [ -z "$LOADER_TAG" ]; then
    echo "error: could not resolve a release tag for sched-ext/scx-loader"
    exit 1
  fi
  echo "scx-loader has no $SCX_TAG tag; using its newest release tag $LOADER_TAG"
fi
git clone --depth=1 --branch "$LOADER_TAG" "$LOADER_REPO" "$LOADER_SRC"
LOADER_COMMIT="$(git -C "$LOADER_SRC" rev-parse --short HEAD)"
( cd "$LOADER_SRC" && cargo build --release --locked -p scx_loader -p scxctl )

msg "collecting binaries"
rm -rf "$DIST"
mkdir -p "$DIST"
MISSING=()
for b in "${SCX_BINARIES[@]}"; do
  if [ -x "target/release/$b" ]; then
    cp -v "target/release/$b" "$DIST/"
  else
    MISSING+=("$b")
  fi
done

if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "error: missing expected binaries after build: ${MISSING[*]}"
  find target/release -maxdepth 1 -type f -perm -u+x -exec ls -la {} + 2>/dev/null || true
  exit 1
fi

msg "collecting scx_loader + scxctl + service/dbus/polkit files"
install -m755 "$LOADER_SRC/target/release/scx_loader" "$DIST/scx_loader"
install -m755 "$LOADER_SRC/target/release/scxctl"     "$DIST/scxctl"
# Ship upstream's systemd unit + DBus activation/policy + polkit action, patched from
# /usr/bin -> /usr/local/bin to match where the updater installs the binaries.
sed 's#/usr/bin/scx_loader#/usr/local/bin/scx_loader#g' "$LOADER_SRC/services/scx_loader.service"     > "$DIST/scx_loader.service"
sed 's#/usr/bin/scx_loader#/usr/local/bin/scx_loader#g' "$LOADER_SRC/services/org.scx.Loader.service" > "$DIST/org.scx.Loader.service"
cp "$LOADER_SRC/configs/org.scx.Loader.conf"   "$DIST/org.scx.Loader.conf"
cp "$LOADER_SRC/configs/org.scx.Loader.policy" "$DIST/org.scx.Loader.policy"

msg "smoke test (does each binary even start)"
for b in "${SCX_BINARIES[@]}"; do
  "$DIST/$b" --help >/dev/null 2>&1 || "$DIST/$b" --version >/dev/null 2>&1 || {
    echo "error: $b did not respond to --help or --version"
    exit 1
  }
  echo "  ok: $b"
done
for b in scx_loader scxctl; do
  "$DIST/$b" --help >/dev/null 2>&1 || "$DIST/$b" --version >/dev/null 2>&1 || {
    echo "error: $b did not respond to --help or --version"
    exit 1
  }
  echo "  ok: $b"
done

cd "$DIST"
sha256sum -- * > SHA256SUMS

msg "build manifest"
RUST_VER="$(rustc --version)"
CLANG_VER="$("$BPF_CLANG" --version 2>/dev/null | head -1 || echo unknown) (BPF_CLANG=$BPF_CLANG)"
cat > BUILD_MANIFEST << MANIFEST
SCX_TAG="${SCX_TAG}"
SCX_COMMIT="${SCX_COMMIT}"
RUST_VERSION="${RUST_VER}"
CLANG_VERSION="${CLANG_VER}"
BUILD_DATE_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
TARGET="x86_64-unknown-linux-gnu"
BASE_IMAGE="ubuntu:26.04"
BINARIES="${SCX_BINARIES[*]} scx_loader scxctl"
SCX_LOADER_TAG="${LOADER_TAG}"
SCX_LOADER_COMMIT="${LOADER_COMMIT}"
MANIFEST

cat BUILD_MANIFEST

msg "final assets"
ls -lh
cat SHA256SUMS

msg "fixing ownership"
if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
  chown -R "${HOST_UID}:${HOST_GID}" "$WORK" || true
fi
