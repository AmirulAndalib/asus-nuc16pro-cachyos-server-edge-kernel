#!/usr/bin/env bash
set -euo pipefail

OWNER_REPO="${OWNER_REPO:-AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel}"

STATE_DIR="/var/lib/nuc16pro-kernel-updater"
LOG_DIR="/var/log/nuc16pro-kernel-updater"
# Root-owned, and deliberately not under /tmp. This script runs as root, writes fixed file
# names here and then installs what it downloaded; with a world-writable parent any local user
# could pre-create the directory and swap a package between the checksum and dpkg.
WORK_DIR="/var/cache/nuc16pro-kernel-updater"
LOCK_FILE="/run/nuc16pro-kernel-updater.lock"

mkdir -p "$STATE_DIR" "$LOG_DIR"
install -d -m 0700 -o root -g root "$WORK_DIR"

# LVM tools warn about every inherited descriptor; grub-probe runs vgs, which would otherwise
# print "File descriptor 9 ... leaked" for this lock on every grub update.
export LVM_SUPPRESS_FD_WARNINGS=1
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "another instance is already running"
  exit 0
fi

LOG="$LOG_DIR/install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

msg() { echo ":: $*"; }

# Every network read goes through here: bounded, retried, and loud on failure. A bare curl has
# no timeout, and this runs from a oneshot unit with no start timeout, so one stalled
# connection would hold the lock and quietly stop every later timer run.
fetch() { curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 20 --max-time 1800 "$@"; }

# Each run leaves one log and one grub backup behind. Keep the newest of each: the box had
# 164 logs and 158 backup directories after five months with nothing pruning them.
prune_keep_newest() {
  local dir="$1" keep="$2"
  [ -d "$dir" ] || return 0
  find "$dir" -mindepth 1 -maxdepth 1 -printf '%T@ %p\0' | sort -zrn | tail -zn +"$((keep + 1))" |
    cut -zd' ' -f2- | xargs -0r rm -rf --
}

# What the initramfs and grub.cfg are built from, as far as this script can change it: the
# files it edits, plus the set of installed kernels.
boot_inputs_fingerprint() {
  {
    cat /etc/default/grub /etc/crypttab /etc/initramfs-tools/modules \
        /etc/modprobe.d/xe-nuc16pro.conf /etc/modprobe.d/nuc16pro-wifi.conf 2>/dev/null || true
    find /boot -maxdepth 1 -name 'vmlinuz-*' | sort
    # CPU microcode is early-loaded from the initramfs, so a new microcode file needs a rebuild
    find /usr/lib/firmware/intel-ucode -maxdepth 1 -type f -printf '%f %s %T@\n' 2>/dev/null | sort
  } | sha256sum | cut -d' ' -f1
}

# Provenance. SHA256SUMS ships in the same release as the files it lists, so it proves a
# download was not damaged, not who built it: anyone able to replace release assets could
# replace both. Every kernel package, the updater, the scx binaries and the firmware bundle are
# also attested by the workflow that built them (actions/attest-build-provenance, Sigstore's
# public instance because this repository is public). This checks that attestation: the file's
# digest was signed by the named workflow of this repository, run from master.
#
# The bundle comes from the public attestations API (no login; 60 requests an hour per address)
# and gh checks it against Sigstore's trust root. Anything that fails, including an attestation
# not published yet, returns non-zero and the caller keeps what is installed; the next run tries
# again. NUC16PRO_VERIFY_PROVENANCE=0 skips the check for one manual run.
ATTEST_DIR="$STATE_DIR/attest"
verify_provenance() {
  local file="$1" workflow="$2" digest bundle
  if [ "${NUC16PRO_VERIFY_PROVENANCE:-1}" != 1 ]; then
    echo "provenance: check skipped for $(basename "$file") (NUC16PRO_VERIFY_PROVENANCE=0)"
    return 0
  fi
  if ! gh attestation verify --help >/dev/null 2>&1; then
    echo "warn: provenance: gh with 'attestation verify' is not installed"
    return 1
  fi
  install -d -m 0700 "$ATTEST_DIR"
  digest="$(sha256sum "$file" | cut -d' ' -f1)"
  bundle="$ATTEST_DIR/sha256-$digest.jsonl"
  if ! fetch "https://api.github.com/repos/${OWNER_REPO}/attestations/sha256:${digest}" |
       jq -ce '.attestations[].bundle' > "$bundle" || [ ! -s "$bundle" ]; then
    echo "warn: provenance: no attestation found for $(basename "$file") (not published yet, or the API is unreachable)"
    rm -f "$bundle"
    return 1
  fi
  if ! env -u GH_TOKEN -u GITHUB_TOKEN HOME="$ATTEST_DIR" GH_CONFIG_DIR="$ATTEST_DIR/gh" \
       gh attestation verify "$file" --bundle "$bundle" --repo "$OWNER_REPO" \
       --signer-workflow "$OWNER_REPO/.github/workflows/$workflow" \
       --source-ref refs/heads/master >/dev/null; then
    echo "warn: provenance: $(basename "$file") is not attested by $workflow on master"
    rm -f "$bundle"
    return 1
  fi
  rm -f "$bundle"
  echo "provenance: $(basename "$file") built by $workflow on master"
}

# Keep newest installed cachyos-nuc16pro kernel + currently running kernel.
# Purge all other cachyos-nuc16pro image and header packages.
# Must run before update-initramfs to avoid regenerating for kernels about to be removed.
purge_old_custom_kernels() {
  local target_kver="$1"
  msg "purging old custom kernels"

  mapfile -t ALL_CUSTOM_IMG < <(
    dpkg -l | awk '/^ii/ && /linux-image-.*cachyos.*nuc16pro/ {print $2}' | sort -V
  )

  if [ "${#ALL_CUSTOM_IMG[@]}" -le 1 ]; then
    echo "  only ${#ALL_CUSTOM_IMG[@]} custom kernel installed, nothing to purge"
    return 0
  fi

  # Keep the kernel that matches the current release version, not the highest sort order.
  # RC kernels (e.g. 7.1.0-rc2) sort higher than stable (7.0.10) but are not the target.
  KEEP_TARGET=""
  for pkg in "${ALL_CUSTOM_IMG[@]}"; do
    if [[ "$pkg" == *"$target_kver"* ]]; then
      KEEP_TARGET="$pkg"
      break
    fi
  done
  [ -z "$KEEP_TARGET" ] && KEEP_TARGET="${ALL_CUSTOM_IMG[-1]}"

  RUNNING_PKG="linux-image-$(uname -r)"

  PKGS_TO_PURGE=()
  for pkg in "${ALL_CUSTOM_IMG[@]}"; do
    if [ "$pkg" = "$KEEP_TARGET" ]; then
      echo "  keep (target):  $pkg"
      continue
    fi
    if [ "$pkg" = "$RUNNING_PKG" ]; then
      echo "  keep (running): $pkg"
      continue
    fi
    PKGS_TO_PURGE+=("$pkg")
    HDR="${pkg/linux-image-/linux-headers-}"
    if dpkg -l "$HDR" 2>/dev/null | grep '^ii' >/dev/null; then
      PKGS_TO_PURGE+=("$HDR")
    fi
  done

  if [ "${#PKGS_TO_PURGE[@]}" -eq 0 ]; then
    echo "  nothing to purge"
    return 0
  fi

  echo "  purging: ${PKGS_TO_PURGE[*]}"
  apt-get purge -y "${PKGS_TO_PURGE[@]}" || true
}

msg "nuc16pro kernel updater"
date
uname -a

msg "ensuring tools"
# apt-daily runs right after boot, so a manual or catch-up run can find the apt lists lock
# held and die on "Could not get lock" (2026-12-04). Wait up to 10 minutes for the apt and
# dpkg locks; after that apt runs anyway and reports the real error.
for _ in $(seq 1 60); do
  fuser /var/lib/apt/lists/lock /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1 || break
  echo "  waiting for another apt/dpkg process to release its lock"
  sleep 10
done
apt-get update -qq
apt-get install -y curl jq ca-certificates ethtool lm-sensors zstd iucode-tool

# gh checks the build attestations (verify_provenance). 'gh attestation' arrived in gh 2.49 and
# Ubuntu's archive carries an older gh (2.46 on 26.04), so take gh from GitHub's own apt
# repository, set up the way cli.github.com documents. Without it the provenance check fails and
# nothing new is installed, so a failure here is loud but not fatal.
if ! grep -rqs 'cli.github.com/packages' /etc/apt/sources.list /etc/apt/sources.list.d/; then
  install -d -m 0755 /etc/apt/keyrings
  if fetch -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
       https://cli.github.com/packages/githubcli-archive-keyring.gpg; then
    chmod 0644 /etc/apt/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list
    apt-get update -qq || true
  fi
fi
apt-get install -y gh || echo "warn: gh could not be installed; new releases will not pass the provenance check"

msg "ensuring media (VA-API) + diagnostic userspace"
# The kernel alone does not provide VA-API: hardware transcode needs the Intel iHD userspace
# media driver, validated 2026-07 (vainfo failed with "va_openDriver() returns -1" until these
# were installed). Kept in a SEPARATE, non-fatal apt call so an unavailable package on a given
# release degrades gracefully instead of aborting the kernel install. Deliberately NOT installing
# intel-gsc: it is absent from the Ubuntu 26.04 repos and, bundled into one transaction, aborts
# the whole install (apt validates the full package list up front, so one missing name kills it).
# GSC firmware loads kernel-side from xe/ptl_gsc_1.bin regardless of this userspace package.
# smartmontools + nvme-cli back the post-boot health-check's drive-SMART section.
# mesa-vulkan-drivers ships the lavapipe (lvp_icd.json) software Vulkan ICD that the
# RDP software-Vulkan workaround below pins gnome-remote-desktop to on Xe3.
apt-get install -y \
  intel-media-va-driver-non-free libigdgmm12 libmfx-gen1.2 libvpl-tools vainfo \
  smartmontools nvme-cli mesa-vulkan-drivers \
  || echo "warn: some media/diagnostic packages unavailable on this release, continuing"

msg "fetching latest release"
# Use list endpoint, not /releases/latest, so RC prereleases are included.
# This repo publishes three streams: kernels (v*), schedulers (scx-*) and firmware (fw-*), so
# each one is selected by its own tag prefix.
# Take the newest by published_at, never .[0]. GitHub orders this list by created_at, which is
# the date of the tagged commit, not of the release. Every release built from one commit ties,
# and ties are listed by tag name: scx-main-db16... stayed ahead of eight newer scx releases for
# four days in December 2026, and v7.3.9 would sit above v7.3.10.
# per_page=100: the default page is 30 releases, and the streams publish at very different
# rates, so the slowest one can fall off a short first page and read as "no release found".
fetch "https://api.github.com/repos/${OWNER_REPO}/releases?per_page=100" > "$WORK_DIR/releases.json"
jq '[.[] | select(.tag_name | startswith("v"))] | max_by(.published_at)' "$WORK_DIR/releases.json" > "$WORK_DIR/latest-release.json"

TAG="$(jq -r '.tag_name' "$WORK_DIR/latest-release.json")"

if [ -z "$TAG" ] || [ "$TAG" = "null" ]; then
  echo "error: no release tag found"
  exit 1
fi

# upstream kernel version extracted from tag: v7.0.10-cachyos-... -> 7.0.10
TAG_KVER="$(echo "$TAG" | sed 's/^v//; s/-cachyos.*//')"
echo "latest release: $TAG ($TAG_KVER)"

# Self-update. The box runs a local copy of this script from a timer, so a fix pushed to the
# repo never used to reach it: someone had to copy the new script over by hand, and until they
# did, every 04:00 run re-applied whatever the stale copy embedded. Each kernel release now
# carries the updater that was on master when it was built, plus its sha256, and a release
# this box has not seen before replaces the local copy when the two differ.
#
# This grants no new authority: whoever can publish a release here can already ship the .debs
# this script installs as root. The new copy is checksum-verified and syntax-checked, swapped
# in with a rename (the running script keeps its old inode) and first runs at the next start.
# The previous copy stays beside it as .prev.
#
# Only an unseen release triggers it, so a copy deployed by hand for testing survives until
# the next kernel release, and the first run after a manual install just records the current
# tag. NUC16PRO_SELF_UPDATE=0 turns it off.
self_update() {
  local self="/usr/local/sbin/nuc16pro-kernel-updater.sh"
  local seen="$STATE_DIR/updater-release-tag"
  local name="nuc16pro-kernel-updater.sh"
  local url sum_url want new="$WORK_DIR/nuc16pro-kernel-updater.sh.new"

  [ "${NUC16PRO_SELF_UPDATE:-1}" = 1 ] || return 0
  [ -f "$self" ] || return 0
  if [ ! -f "$seen" ]; then
    echo "$TAG" > "$seen"
    return 0
  fi
  [ "$(cat "$seen")" != "$TAG" ] || return 0

  url="$(jq -r --arg n "$name" '.assets[] | select(.name == $n) | .browser_download_url' "$WORK_DIR/latest-release.json")"
  sum_url="$(jq -r --arg n "$name.sha256" '.assets[] | select(.name == $n) | .browser_download_url' "$WORK_DIR/latest-release.json")"
  if [ -z "$url" ] || [ -z "$sum_url" ]; then
    echo "self-update: $TAG carries no updater asset, keeping the installed copy"
    echo "$TAG" > "$seen"
    return 0
  fi

  fetch -o "$new" "$url" || return 1
  want="$(fetch "$sum_url" | awk '{print $1; exit}')" || return 1
  if [ -z "$want" ] || [ "$(sha256sum "$new" | cut -d' ' -f1)" != "$want" ]; then
    echo "warn: self-update: checksum mismatch for $name in $TAG"
    return 1
  fi
  if ! bash -n "$new"; then
    echo "warn: self-update: $name from $TAG does not parse"
    return 1
  fi
  # This file replaces the script that runs as root every night, so it gets the same provenance
  # check as the kernel. On failure the tag is not recorded as seen, and the next run retries.
  verify_provenance "$new" build-cachyos-server.yml || return 1

  echo "$TAG" > "$seen"
  if cmp -s "$new" "$self"; then
    echo "self-update: installed updater already matches $TAG"
    return 0
  fi
  cp -p "$self" "$self.prev"
  install -m 0700 "$new" "$self.tmp"
  mv -f "$self.tmp" "$self"
  echo "self-update: installed the updater from $TAG; it runs from the next start (previous copy: $self.prev)"
}
self_update || echo "warn: self-update did not complete, keeping the installed copy"

LAST_TAG_FILE="$STATE_DIR/last-installed-tag"

CURRENT_KERNEL="$(uname -r)"
echo "running: $CURRENT_KERNEL"

NEED_REBOOT_ONLY=0

if [ -f "$LAST_TAG_FILE" ] && [ "$(cat "$LAST_TAG_FILE")" = "$TAG" ]; then
  echo "$TAG already recorded as installed"

  if [[ "$CURRENT_KERNEL" == *cachyos*nuc16pro* ]]; then
    echo "already running custom kernel, re-applying tuning and checking SCX"
    NEED_REBOOT_ONLY=2
  # grep >/dev/null, not grep -q, after any pipe in this script: -q exits at the first match,
  # dpkg -l (445 KB here) then dies of SIGPIPE, and under pipefail a match reads as no match.
  # Measured on the box: wrong 200 times out of 200, so this branch had never run.
  elif dpkg -l | grep -E '^ii[[:space:]]+linux-image-.*cachyos.*nuc16pro' >/dev/null; then
    echo "custom kernel installed but not running, will set GRUB default and reboot"
    NEED_REBOOT_ONLY=1
  fi
fi

# Verify the specific kernel version from this tag is actually present.
# The state file can lie if the package was never installed or was purged.
if [ "$NEED_REBOOT_ONLY" -ne 0 ]; then
  if ! dpkg -l 2>/dev/null | grep -E "^ii[[:space:]]+linux-image-${TAG_KVER}" >/dev/null && \
     ! compgen -G "/boot/vmlinuz-${TAG_KVER}*" >/dev/null; then
    echo "warn: state file says $TAG installed but kernel ${TAG_KVER} not found in dpkg/boot, reinstalling"
    NEED_REBOOT_ONLY=0
  fi
fi

# Boot fallback state (see nuc16pro-boot-confirm). boot-pending names a kernel that was booted
# once and not yet confirmed; failed-tag names a release whose kernel did not come up. The
# confirm timer normally settles both at boot; this repeats the check in case it did not run.
BOOT_PENDING_FILE="$STATE_DIR/boot-pending"
FAILED_TAG_FILE="$STATE_DIR/failed-tag"
if [ -s "$BOOT_PENDING_FILE" ]; then
  read -r PENDING_TAG PENDING_KERNEL < "$BOOT_PENDING_FILE" || true
  if [ -n "${PENDING_KERNEL:-}" ] && [ "$CURRENT_KERNEL" != "$PENDING_KERNEL" ]; then
    echo "warn: $PENDING_TAG ($PENDING_KERNEL) was booted once and did not come up"
    echo "$PENDING_TAG" > "$FAILED_TAG_FILE"
    rm -f "$BOOT_PENDING_FILE"
  fi
fi
# A failed release is not tried again: no download, no GRUB change, no reboot (mode 3). The rest
# of the run (tuning, schedulers, firmware) goes ahead. A newer release clears this; deleting
# failed-tag retries the same one.
if [ -s "$FAILED_TAG_FILE" ] && [ "$(cat "$FAILED_TAG_FILE")" = "$TAG" ]; then
  echo "warn: $TAG did not boot here before; staying on $CURRENT_KERNEL (rm $FAILED_TAG_FILE to retry it)"
  NEED_REBOOT_ONLY=3
elif [ -s "$FAILED_TAG_FILE" ]; then
  echo "a newer release than $(cat "$FAILED_TAG_FILE") (which failed to boot) is out; trying $TAG"
  rm -f "$FAILED_TAG_FILE"
fi
# provenance-failed names a release whose packages did not pass verify_provenance. Unlike
# failed-tag it is retried on every run (a GitHub outage clears itself), and the health check
# flags it while it stands. SKIP_REASON words the mode 3 messages further down.
PROVENANCE_FAILED_FILE="$STATE_DIR/provenance-failed"
PROVENANCE_FAILED=0
SKIP_REASON="$TAG failed to boot here"
if [ -s "$PROVENANCE_FAILED_FILE" ] && [ "$(cat "$PROVENANCE_FAILED_FILE")" != "$TAG" ]; then
  rm -f "$PROVENANCE_FAILED_FILE"
fi

if [ "$NEED_REBOOT_ONLY" -eq 0 ]; then
  msg "downloading release assets"
  rm -rf "$WORK_DIR/assets"
  mkdir -p "$WORK_DIR/assets"

  jq -r '.assets[] | select(.name | test("^(linux-(image|headers).*\\.deb|linux-libc-dev_.*\\.deb|SHA256SUMS|BUILD_MANIFEST)$")) | .browser_download_url' \
    "$WORK_DIR/latest-release.json" > "$WORK_DIR/urls.txt"

  cat "$WORK_DIR/urls.txt"

  grep -q 'linux-image'   "$WORK_DIR/urls.txt" || { echo "error: no linux-image asset";   exit 1; }
  grep -q 'linux-headers' "$WORK_DIR/urls.txt" || { echo "error: no linux-headers asset"; exit 1; }
  grep -q 'SHA256SUMS'    "$WORK_DIR/urls.txt" || { echo "error: no SHA256SUMS asset";    exit 1; }

  cd "$WORK_DIR/assets"
  while IFS= read -r url; do
    [ -z "$url" ] && continue
    echo "  -> $url"
    fetch -JO "$url"
  done < "$WORK_DIR/urls.txt"

  ls -lh

  cat BUILD_MANIFEST 2>/dev/null || true

  msg "verifying checksums"
  sha256sum -c SHA256SUMS

  msg "verifying build provenance"
  # Fail closed: nothing is installed and the running kernel stays. If the release was built by
  # build-cachyos-server-oracle.yml (disabled; no runner registered) this check rejects it, and
  # that workflow has to be named here before it is brought back. This used to exit the whole
  # run, which also skipped tuning, schedulers and firmware; now only the kernel is skipped
  # (mode 3), the tag is not recorded as installed, and the next run checks it again. The build
  # workflow deletes a release whose attestation does not verify, so a lasting failure here
  # means something else is wrong.
  for deb in *.deb; do
    verify_provenance "$deb" build-cachyos-server.yml || {
      echo "error: $deb from $TAG failed the provenance check; kernel not installed, the next run retries"
      PROVENANCE_FAILED=1
      break
    }
  done
  if [ "$PROVENANCE_FAILED" -eq 1 ]; then
    echo "$TAG" > "$PROVENANCE_FAILED_FILE"
    NEED_REBOOT_ONLY=3
    SKIP_REASON="$TAG did not pass the provenance check"
  else
    rm -f "$PROVENANCE_FAILED_FILE"
  fi
fi

if [ "$NEED_REBOOT_ONLY" -eq 0 ]; then
  msg "verifying package architecture"
  for deb in *.deb; do
    ARCH="$(dpkg --info "$deb" | awk '/Architecture:/ {print $2}')"
    if [ "$ARCH" != "amd64" ] && [ "$ARCH" != "all" ]; then
      echo "error: unexpected architecture for $deb: $ARCH"
      exit 1
    fi
    dpkg --info "$deb" | grep -E 'Package:|Version:|Architecture:'
  done

  msg "installing fallback kernel"
  apt-get install -y linux-image-generic linux-headers-generic || true

  msg "installing kernel packages"
  mapfile -t DEBS < <(
    find . -maxdepth 1 -type f \
      \( -name 'linux-headers-*.deb' -o -name 'linux-image-*.deb' -o -name 'linux-libc-dev_*.deb' \) |
      sort
  )

  if [ "${#DEBS[@]}" -eq 0 ]; then
    echo "error: no .deb kernel packages found"; exit 1
  fi

  dpkg -i "${DEBS[@]}"
  apt-get -f install -y
fi

msg "system tuning"

BACKUP_DIR="$STATE_DIR/backups/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
cp -a /etc/default/grub "$BACKUP_DIR/grub.bak" 2>/dev/null || true
prune_keep_newest "$STATE_DIR/backups" 30
prune_keep_newest "$LOG_DIR" 60

# Intel Xe3 LP (Panther Lake iGPU, device 0xB0A0): xe driver, no i915 options needed
# xe driver auto-enables GuC firmware submission; no modprobe options required
install -Dm644 /dev/stdin /etc/modprobe.d/xe-nuc16pro.conf <<'MODPROBE'
# Intel Xe3 LP (Panther Lake, device 0xB0A0): xe driver
# GuC firmware submission is enabled by default in xe; no options needed.
# i915 is kept as fallback module but Panther Lake iGPU will bind to xe at boot.
MODPROBE

# Intel Wi-Fi 7 BE211: disable power save for max throughput on AC
install -Dm644 /dev/stdin /etc/modprobe.d/nuc16pro-wifi.conf <<'MODPROBE_WIFI'
options iwlwifi power_save=0
# The BE211 runs under the iwlmld op mode on 7.x kernels; iwlmvm is not loaded for it, so its
# power_scheme option alone never applied. Both are kept for older kernels that bind iwlmvm.
options iwlmld power_scheme=1
options iwlmvm power_scheme=1
MODPROBE_WIFI

# server sysctl tuning
install -Dm644 /dev/stdin /etc/sysctl.d/99-nuc16pro-servermax.conf <<'SYSCTL'
# TCP: BBRv3 + FQ. The kernel already defaults to bbr3; this line keeps it explicit. The leading
# "-" lets systemd-sysctl skip it quietly on an older kernel that has only bbr (v1).
net.core.default_qdisc             = fq
-net.ipv4.tcp_congestion_control   = bbr3
net.ipv4.tcp_fastopen              = 3

# large socket buffers (Plex, LAN transfers, Docker)
net.core.rmem_max                  = 134217728
net.core.wmem_max                  = 134217728
net.ipv4.tcp_rmem                  = 4096 87380 134217728
net.ipv4.tcp_wmem                  = 4096 65536 134217728

# inotify limits for Docker/containers
fs.inotify.max_user_watches        = 1048576
fs.inotify.max_user_instances      = 1024

# server memory bias
vm.swappiness                      = 10
vm.vfs_cache_pressure              = 50
vm.dirty_background_ratio          = 5
vm.dirty_ratio                     = 20

# le9uo (patch 0600): keep the anon floor, drop the hard clean-file floor. With clean_min_ratio=15
# two boots on this box (both 2026-12-04) went global OOM within 3 minutes with 26-29 GB of swap
# free: clean file pages sat exactly on the 15% floor, under MGLRU le9uo then makes anon the only
# type reclaim may take, and anon reclaim made no progress. clean_low_ratio is left at 0 too:
# under MGLRU it forces anon the same way (docs/TUNING-FINDINGS.md section 23).
# Leading "-": a kernel built without the patch has no such keys.
-vm.anon_min_ratio                 = 15
-vm.clean_low_ratio                = 0
-vm.clean_min_ratio                = 0

# ASLR: the maximum 32 bits of mmap randomisation on x86-64 (the default is 28). Free hardening
# for an internet-facing box; linux-tkg sets the same as its Kconfig default.
vm.mmap_rnd_bits                   = 32

# high-load limits (fs.file-max is not set: systemd already raises it to the maximum at boot)
net.core.netdev_max_backlog        = 16384

# Multi-homed box (2.5GbE bond + WiFi on the same subnet): loose reverse-path filter.
# With rp_filter=1 (strict) a packet arriving on the interface that does not hold the best
# route back to its source is dropped, which is exactly what happens whenever one link
# carries the default route and the peer answers ARP on the other.
# ip_forward is not set here: Docker enables forwarding itself for its bridges.
net.ipv4.conf.all.rp_filter        = 2
net.ipv4.conf.default.rp_filter    = 2
# Same subnet on two links also means ARP flux: with arp_ignore=0 the WiFi NIC answers ARP
# for the bond's address, so the router or a LAN client can learn the WiFi MAC for it and
# send traffic in on wlo1, where UFW's LAN rules (bound to bond0) do not match. Answer ARP
# only for addresses on the receiving interface, and source ARP requests from the address
# of the interface they leave on.
net.ipv4.conf.all.arp_ignore       = 1
net.ipv4.conf.default.arp_ignore   = 1
net.ipv4.conf.all.arp_announce     = 2
net.ipv4.conf.default.arp_announce = 2
SYSCTL

# I/O scheduler: ADIOS for SSDs/NVMe, BFQ for spinning disks
install -Dm644 /dev/stdin /etc/udev/rules.d/60-nuc16pro-ioschedulers.rules <<'UDEV'
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
ACTION=="add|change", KERNEL=="sd[a-z]|mmcblk[0-9]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="adios", ATTR{queue/rq_affinity}="2"
ACTION=="add|change", KERNEL=="nvme[0-9]n[0-9]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="adios", ATTR{queue/rq_affinity}="2"
UDEV

# adios is built in now (CONFIG_MQ_IOSCHED_ADIOS=y in config/servermax.config), so this entry is
# a safety net. On a kernel that builds it as a module it is needed: unlike bfq, the module has
# no "<name>-iosched" autoload alias, so the udev rule's ATTR{queue/scheduler}="adios" write
# silently no-ops when adios is not already loaded (SSD/NVMe then fall back to mq-deadline or
# none). Loading it at boot registers it before udev coldplug applies the rule.
install -Dm644 /dev/stdin /etc/modules-load.d/nuc16pro-adios.conf <<'MODLOAD'
# adios I/O scheduler. Built in since config/servermax.config set CONFIG_MQ_IOSCHED_ADIOS=y, so
# this line is a safety net for a kernel that builds it as a module: that module lacks the
# "<name>-iosched" autoload alias bfq has, so the udev rule's queue/scheduler write
# (60-nuc16pro-ioschedulers.rules) would no-op until adios is loaded, leaving SSD/NVMe on
# mq-deadline/none.
adios
MODLOAD

# Hardware watchdog (2026-12-09). The board's ACPI WDAT table gives a real reset timer through
# wdat_wdt, but Ubuntu deny-lists every watchdog driver for automatic loading, so
# /dev/watchdog0 never existed and a hang that did not panic needed a power cycle. A oneshot unit
# loads it by name early in boot (see the unit for why not modules-load.d). systemd arms it as
# soon as the device appears, and daemon-reload applies the system.conf.d drop-in (checked on
# systemd 259), so no reexec is needed. Not covered: a hang before systemd starts, and a kdump
# capture that runs past the timeout (the crash kernel does not feed it, so the board resets
# mid-dump).
rm -f /etc/modules-load.d/nuc16pro-watchdog.conf   # an earlier attempt; deny-listed, never loaded
install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-watchdog.service <<'WDT_UNIT'
# /etc/systemd/system/nuc16pro-watchdog.service
# Loads the board's hardware watchdog (wdat_wdt, from the ACPI WDAT table) early in boot so
# systemd can arm it (RuntimeWatchdogSec in system.conf.d/nuc16pro-watchdog.conf).
# Not a modules-load.d entry: Ubuntu's kernel packages ship /lib/modprobe.d/blacklist_linux_*.conf,
# which deny-lists every watchdog driver, and systemd-modules-load honours that list ("Module
# 'wdat_wdt' is deny-listed (by kmod)"). An explicit modprobe by name does not, so this does.
[Unit]
Description=Load the ACPI WDAT hardware watchdog - ASUS NUC 16 Pro
DefaultDependencies=no
After=systemd-modules-load.service
Before=sysinit.target
ConditionPathExists=/sys/firmware/acpi/tables/WDAT

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/modprobe wdat_wdt

[Install]
WantedBy=sysinit.target
WDT_UNIT
install -Dm644 /dev/stdin /etc/systemd/system.conf.d/nuc16pro-watchdog.conf <<'WDT_CONF'
# /etc/systemd/system.conf.d/nuc16pro-watchdog.conf
# PID 1 feeds the hardware watchdog (wdat_wdt, loaded by nuc16pro-watchdog.service) every half timeout. If
# the kernel or PID 1 stops for 2 minutes, the board resets; after a one-shot boot of a new
# kernel that lands on the previous GRUB default (nuc16pro-boot-confirm). RebootWatchdogSec
# bounds a reboot that hangs. Tested 2026-12-09: an unfed 30 s timeout reset the board.
# A reset is a hard power-off: Docker may lose a container's writable layer ("RWLayer ... is
# unexpectedly nil"); remove that container and let its unit recreate it.
[Manager]
RuntimeWatchdogSec=2min
RebootWatchdogSec=10min
WDT_CONF
systemctl daemon-reload
systemctl enable nuc16pro-watchdog.service 2>/dev/null || true
systemctl start nuc16pro-watchdog.service || echo "warn: wdat_wdt did not load; no hardware watchdog"

# power-profiles-daemon owns scaling_governor/EPP on intel_pstate and starts after
# our oneshot at boot, overriding it (a boot-time race). Mask it so the cpupower
# service below is the single, deterministic owner of EPP. This drops the GNOME
# power-profile toggle, which is fine on a performance server (EPP=performance fixed).
systemctl mask --now power-profiles-daemon.service 2>/dev/null || true

# CPU performance policy (EPP=performance) via systemd oneshot
# Panther Lake: 4P + 8E + 4LP-E = 16C/16T, no HT
# All CPU* loops cover P/E/LP-E uniformly; Intel Thread Director + HFI
# handles per-core-type scheduling automatically at the firmware level.
install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-servermax-cpupower.service <<'SERVICE'
[Unit]
Description=NUC 16 Pro ServerMax CPU performance policy (EPP + HWP boost + platform_profile, Panther Lake P/E/LP-E)
# Was After=multi-user.target, which measured as a real bug on this box: multi-user.target
# only became active at 42.8s into boot (it waits on the slowest thing in the graph, here
# crowdsec-firewall-bouncer at ~10.6s of its own start time), while docker.service started at
# 19.5s. So ~70 containers spent the first 23 seconds of their life running under the
# firmware's cold-boot power policy - platform_profile=balanced, EPP=balance_performance,
# hwp_dynamic_boost=0 - which is exactly the window where the container storm needs turbo the
# most. Same anti-pattern that used to delay the sched_ext attach until mid-storm.
# basic.target is late enough that cpufreq/intel_pstate sysfs is fully populated and early
# enough to beat docker.service (which waits on network-online.target). No cycle: nothing
# pulled in by basic.target wants docker.
After=basic.target
Before=docker.service

[Service]
Type=oneshot
# intel_pstate active mode. The powersave governor is the right default on this
# power-limited package (firmware clamps PL1 low under load): light cores drop
# frequency and release budget so loaded cores turbo higher. We do NOT pin the
# performance governor; it would hold idle cores at max P-state and steal that budget.
# Three knobs are asserted instead:
#  - EPP=performance: bias every core toward max under load.
#  - hwp_dynamic_boost=1: ramp frequency faster on task wakeup (lower latency).
#  - platform_profile=performance: firmware DPTF power slider to max. The cold-boot
#    firmware default here is balanced, and PPD (which used to assert this) is masked,
#    so nothing else sets it.
# power-profiles-daemon is masked by the updater, so this oneshot is the single owner
# of EPP / platform_profile (no boot-time race over those knobs).
ExecStart=/bin/sh -c 'for e in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do [ -w "$e" ] && echo performance > "$e" || true; done'
ExecStart=/bin/sh -c '[ -w /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost ] && echo 1 > /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost || true'
ExecStart=/bin/sh -c '[ -w /sys/firmware/acpi/platform_profile ] && echo performance > /sys/firmware/acpi/platform_profile || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable nuc16pro-servermax-cpupower.service || true
# restart, not just enable: RemainAfterExit=yes means an already-active oneshot
# won't re-run ExecStart just because the unit file changed underneath it
systemctl restart nuc16pro-servermax-cpupower.service || true

# Runtime device tuning within the BIOS power envelope: energy_perf_bias, NVMe queue depth, igc rings, TjMax passive trip (BIOS owns PL1/PL2/Tau, platform_profile, and fan curves)
install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-servermax-power.service <<'POWER_SVC'
[Unit]
Description=NUC 16 Pro ServerMax device tuning (BIOS owns power limits and fan curves)
# Moved off After=multi-user.target for the same measured reason as the cpupower unit: that
# target only went active at 42.8s while docker.service started at 19.5s, so the NVMe queue
# depth, NIC ring sizes and thermal trip points were all still at their defaults while the
# container fleet was starting. See the cpupower unit for the full timing breakdown.
# The devices this unit touches (block queues, igc NICs, thermal zones) are all created by
# udev during sysinit, well before basic.target, so nothing here races an absent sysfs path.
After=basic.target
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
# msr: lets turbostat read per-core MHz / package watts for diagnostics. Non-fatal.
# (Uncore/mesh frequency pinning was evaluated and dropped: this Panther Lake mobile SoC
# exposes intel_uncore_frequency sysfs but ignores min_freq_khz writes - HWP owns uncore
# scaling here - so a pin is inert. HWP already ramps uncore under load.)
ExecStartPre=-/sbin/modprobe msr
# Power limits (PL1/PL2/Tau) are deliberately NOT written here. The 356H is hard-capped
# at its 80W Maximum Turbo Power (Intel spec), confirmed on-device (package stays <=80W
# under stress even with RAPL raised to 104W). A write above 80W is inert and below it
# would only throttle, so there is nothing to gain; BIOS owns PL1/PL2/Tau, and the
# updater still reads the RAPL constraints for status so they stay visible. (The ACPI
# platform_profile IS set to performance, but by the cpupower service, not here.)
# Everything below tunes devices WITHIN the BIOS envelope and never changes power
# limits or fan curves.
# energy_perf_bias=0: no microarchitecture power-saving bias on any core
ExecStart=/bin/sh -c 'for b in /sys/devices/system/cpu/cpu*/power/energy_perf_bias; do [ -w "$b" ] && printf 0 > "$b"; done; true'
# NVMe: maximize request queue depth per namespace for Gen4/Gen5 throughput
ExecStart=/bin/sh -c 'for q in /sys/block/nvme*/queue/nr_requests; do [ -w "$q" ] && printf 1023 > "$q"; done; true'
# igc (dual I226-V 2.5GbE): maximize ring buffers on EVERY igc NIC. The box has two
# (enp86s0 + enp87s0, both UP); the old grep -m1 "^e" tuned only the first. Match by driver
# so docker bridges/veths are skipped and only real igc ports are touched.
ExecStart=/bin/sh -c 'for n in /sys/class/net/*; do [ -e "$n/device/driver" ] || continue; [ "$(basename "$(readlink "$n/device/driver")")" = igc ] || continue; ethtool -G "$(basename "$n")" rx 4096 tx 4096 2>/dev/null || true; done; true'
# Thermal: set x86 package passive trip point to 100C = TjMax for Panther Lake 356H.
# This lets the CPU run at full turbo until hardware PROCHOT fires at TjMax.
# Only type=passive trips are touched; type=critical (emergency shutdown) is left untouched.
# Millidegrees: 100000. Writable unconditionally in kernel 6.14+ (no CONFIG_THERMAL_WRITABLE_TRIPS needed).
# NOTE: the loop index is written $${i} so systemd emits a literal ${i} to the shell.
# An unescaped ${i} is expanded by systemd itself to an empty string (journal warns
# "unset environment variable ... i"), which silently breaks the trip-setting loop.
ExecStart=/bin/sh -c 'for zone in /sys/class/thermal/thermal_zone*; do ztype=$(cat "$zone/type" 2>/dev/null || true); [ "$ztype" = "x86_pkg_temp" ] || continue; for i in 0 1; do ttype=$(cat "$zone/trip_point_$${i}_type" 2>/dev/null || true); ttemp="$zone/trip_point_$${i}_temp"; [ "$ttype" = "passive" ] || continue; [ -w "$ttemp" ] && printf 100000 > "$ttemp" 2>/dev/null && echo "thermal: $ttemp=100000" || true; done; done; true'

[Install]
WantedBy=multi-user.target
POWER_SVC

systemctl daemon-reload
systemctl enable nuc16pro-servermax-power.service || true
# restart, not just enable: RemainAfterExit=yes means an already-active oneshot
# won't re-run ExecStart just because the unit file changed underneath it.
# This is what pushes a changed device setting live on a machine that is already on the
# target kernel (no kernel change -> no reboot -> the service would never re-fire).
systemctl restart nuc16pro-servermax-power.service || true

# Memory policy: multi-size THP mid orders on, zswap shrinker off, KSM and DAMON reclaim
# asserted off. Measured motivation (see the unit for the numbers): with only the 2MB PMD
# order enabled, 81% of THP faults on this box fell back to 4K pages because a 30GB machine
# running ~70 containers is too fragmented to serve 2MB contiguous allocations. Enabling
# 16k/32k/64k gave the fault path somewhere to land and produced ~700k successful huge-page
# allocations in ~10 minutes, 64k succeeding 87.6% of the time.
install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-servermax-mm.service <<'MM_SVC'
[Unit]
Description=NUC 16 Pro ServerMax memory tuning (multi-size THP orders on, zswap shrinker off, KSM and DAMON reclaim off)
# Ordered like the scx_loader drop-in, NOT After=multi-user.target. The mm policy has to be
# in place before dockerd forks the container fleet, otherwise ~70 containers fault in their
# anonymous memory under the old policy and only inherit the new one for later allocations.
# basic.target is late enough that /sys/kernel/mm is fully populated and the damon_reclaim
# module parameters exist, and early enough to land ahead of docker.service (which waits on
# network-online.target). No ordering cycle: nothing in basic.target wants docker.
After=basic.target
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes

# --- multi-size THP (mTHP) ---------------------------------------------------------------
# Measured on this box: with only the PMD (2MB) order enabled, 81% of THP faults FELL BACK to
# 4K pages (thp_fault_alloc 172801 vs thp_fault_fallback 1573192) because 30GB of RAM running
# ~70 containers plus a 14GB page cache is far too fragmented to hand out 2MB contiguous
# blocks on demand. The kernel defaults every non-PMD order to "never"
# (Documentation/admin-guide/mm/transhuge.rst: "By default, PMD-sized hugepages have
# enabled=inherit and all other hugepage sizes have enabled=never"), so those faults had no
# middle ground to land on.
#
# Enabling the mid orders gives the fault path somewhere to go before it gives up on huge
# pages entirely. Re-measured on this box ~10 minutes after enabling:
#   64kB  alloc 363443 / fallback  51554  = 87.6% success
#   16kB  alloc 215758 / fallback  85548  = 71.6% success
#   32kB  alloc 123649 / fallback  70767  = 63.6% success
#   2048kB (PMD, unchanged) alloc 36299 / fallback 152647 = 19.2% success
# ~700k huge-page allocations succeeded that would previously have been 4K pages. Fewer,
# larger mappings mean fewer page faults and less TLB pressure for the same working set.
#
# Only 16k/32k/64k are enabled. 128k-1024k are left at "never" on purpose: they are rarely
# a natural fit for allocation sizes, and every extra enabled order adds internal
# fragmentation and another rung for the allocator to try and fail on. The PMD order keeps
# "inherit" so it continues to follow the global enabled=always.
ExecStart=/bin/sh -c 'for o in 16 32 64; do e=/sys/kernel/mm/transparent_hugepage/hugepages-$${o}kB/enabled; [ -w "$e" ] && echo always > "$e" || true; done; true'
# THP defrag: defer+madvise (zen and linux-tkg default). A fault in an madvise region may
# compact directly as before; every other fault that misses a huge page wakes kcompactd to
# defragment in the background instead of falling straight back to small pages for good.
# Measured before the change (2026-12-02, 23h uptime): thp_fault_alloc 225267 against
# thp_fault_fallback 3007842, so most huge-page faults were falling back.
ExecStart=/bin/sh -c '[ -w /sys/kernel/mm/transparent_hugepage/defrag ] && echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag || true'
# Let the kernel reclaim THPs that are mostly zero-filled instead of pinning the memory.
# Matters more once the mid orders are live, since there are simply more THPs around.
ExecStart=/bin/sh -c '[ -w /sys/kernel/mm/transparent_hugepage/shrink_underused ] && echo 1 > /sys/kernel/mm/transparent_hugepage/shrink_underused || true'

# --- zswap shrinker: OFF, measured -------------------------------------------------------
# The shrinker writes compressed pages back to the swap device under memory pressure. That
# suits a machine whose pressure comes and goes. This one is under permanent page-cache
# pressure (a torrent client reading hundreds of GB a day), so the shrinker never stopped.
# Counters after 11.6h of uptime, 2026-11-13:
#   zswpwb 5372462 == pswpout 5372462   every disk swap-out on the box was zswap writeback
#   pool_limit_hit 0, pool 484MB        1.5% of RAM in use against a 30% ceiling
#   pswpin 4032292                      75% of what it wrote out was faulted back from disk
# That is 20GB written to and 15GB read back from the LUKS NVMe for pages zswap had room to
# keep compressed in RAM at roughly 4:1. With the shrinker off, writeback over the next 240s
# was exactly 0 pages, against 5257 in the 120s before. zswap still evicts by LRU if the
# pool ever reaches max_pool_percent, so this removes the early eviction, not the limit.
# Also on the kernel command line; asserted here so it applies without a reboot.
ExecStart=/bin/sh -c '[ -w /sys/module/zswap/parameters/shrinker_enabled ] && echo N > /sys/module/zswap/parameters/shrinker_enabled || true'

# --- KSM: deliberately OFF ---------------------------------------------------------------
# Tested on this box, not assumed. KSM was enabled with advisor_mode=scan-time and left to
# run: after 436 full scans and 1.6M pages scanned it had merged FIFTEEN pages, and
# general_profit read -1884032, i.e. KSM's own metadata cost ~1.8MB MORE than it saved.
# Reason: KSM only ever looks at memory a process has opted in via madvise(MADV_MERGEABLE)
# or prctl(PR_SET_MEMORY_MERGE), and Docker/containerd do neither. Containers already share
# their read-only image layers through the overlayfs page cache, which is where the real
# duplication would have been. So KSM has nothing to merge here and is pure scan overhead.
# Asserted off rather than left at the default so a future distro/kernel default flip cannot
# quietly re-enable a known-negative feature. Re-test with general_profit if the container
# runtime ever starts setting PR_SET_MEMORY_MERGE.
ExecStart=/bin/sh -c '[ -w /sys/kernel/mm/ksm/run ] && echo 0 > /sys/kernel/mm/ksm/run || true'

# --- DAMON proactive reclaim: TRIED, MEASURED, DROPPED -----------------------------------
# DAMON_RECLAIM was enabled here for ~19 hours with min_age=60s, quota_sz=128MiB/s,
# quota_ms=10 and always-on watermarks (high=1000 mid=1000 low=0, because this box runs at
# ~1.5% free with most of RAM as page cache, so the documented example wmarks_low=200 would
# have parked it below its own low watermark and it would never have run at all).
#
# Result: bytes_reclaimed_regions=0, nr_reclaimed_regions=0, while nr_quota_exceeds=2 proved
# the kdamond was alive and actually hitting its quota, and the box was still sitting on
# 6.6GB of swap with 2.09M zswap writeouts this boot. So it ran, it cost CPU, and it
# reclaimed nothing measurable. The reason is that there is no idle cold anonymous memory to
# find: MGLRU (fully enabled, 0x0007) plus the zswap shrinker are already draining cold
# anon continuously, so by the time a page is 60s idle it has usually been dealt with.
# DAMON is aimed at workloads where reclaim is bursty and latency-sensitive; a media server
# that swaps steadily is not that shape.
#
# Left OFF rather than tuned down further: a shorter min_age would just make it compete with
# MGLRU for the same pages. Asserted N so a leftover module parameter from an earlier boot
# cannot silently restart it. Reverting is one line if the workload ever changes shape.
ExecStart=-/bin/sh -c 'test -w /sys/module/damon_reclaim/parameters/enabled && echo N > /sys/module/damon_reclaim/parameters/enabled || true'

[Install]
WantedBy=multi-user.target
MM_SVC

systemctl daemon-reload
systemctl enable nuc16pro-servermax-mm.service || true
# restart for the same RemainAfterExit reason as the units above: an already-active oneshot
# will not re-run ExecStart just because the unit file changed on disk.
systemctl restart nuc16pro-servermax-mm.service || true

# dm-crypt: bypass the internal read/write workqueues. dm-crypt defaults to queueing crypto
# work onto an unbound workqueue and, for writes, offloading again to a second thread; on a
# machine with AES-NI/VAES (this box exposes vaes and uses aes-xts-plain64, so xts(aes) runs
# in hardware) the crypto itself is far cheaper than that scheduling round-trip, and the
# queues just add latency and context switches. no-read-workqueue / no-write-workqueue make
# dm-crypt process requests synchronously instead (crypttab(5), kernel 5.9+, cryptsetup 2.2+).
# This matters here because the root LV and both data disks are all LUKS, so every container
# read and write pays the dm-crypt path.
#
# Auto-detected, never hardcoded: the loop rewrites whatever crypttab entries the box has, so
# no UUID or device name from this machine ends up in the repo. Idempotent (skips lines that
# already carry the flags) and backs up once before the first edit. Applied live with
# `cryptsetup refresh` where a keyfile is available, which reloads the dm table without
# unmounting; entries that unlock from the TPM or a passphrase (typically root) just pick the
# flags up on the next boot. The crypttab edit is what makes it durable, so initramfs is
# regenerated when the root device's entry changes.
if [ -f /etc/crypttab ] && command -v cryptsetup >/dev/null 2>&1; then
  CRYPTTAB_CHANGED=0
  cp -n /etc/crypttab /etc/crypttab.nuc16pro-servermax.bak 2>/dev/null || true
  # Loop over a snapshot: the sed below rewrites the file the loop would otherwise be reading.
  CRYPTTAB_SNAPSHOT="$(cat /etc/crypttab)"
  while read -r CT_NAME _ CT_KEY CT_OPTS; do
    case "$CT_NAME" in ''|\#*) continue ;; esac
    [ -n "$CT_OPTS" ] || continue
    case "$CT_OPTS" in *no-read-workqueue*) continue ;; esac
    sed -i "s|^\([[:space:]]*${CT_NAME}[[:space:]].*\)\$|\1,no-read-workqueue,no-write-workqueue|" /etc/crypttab
    CRYPTTAB_CHANGED=1
    # Live-apply where we can unlock non-interactively; harmless if it fails.
    if [ -n "$CT_KEY" ] && [ "$CT_KEY" != "none" ] && [ -f "$CT_KEY" ]; then
      cryptsetup refresh --key-file "$CT_KEY" \
        --perf-no_read_workqueue --perf-no_write_workqueue "$CT_NAME" 2>/dev/null \
        && echo "dm-crypt: $CT_NAME refreshed live with no_read/no_write_workqueue" \
        || echo "dm-crypt: $CT_NAME will pick up the flags on next boot"
    else
      echo "dm-crypt: $CT_NAME unlocks without a keyfile, flags apply on next boot"
    fi
  done <<< "$CRYPTTAB_SNAPSHOT"
  if [ "$CRYPTTAB_CHANGED" = 1 ]; then
    # Root's crypttab entry is consumed from the initramfs, so it has to be rebuilt.
    command -v update-initramfs >/dev/null 2>&1 && update-initramfs -u >/dev/null 2>&1 || true
  fi
fi

# Docker log rotation. The daemon defaults to json-file with NO size limit, so a chatty
# container can grow a single log file until the filesystem fills - on a box with ~70 of them
# that is a real availability risk, and the writes land on the LUKS root LV. 50MB x 3
# compressed caps total log usage at a bounded figure per container. Merged into any existing
# daemon.json rather than overwriting it, because this box legitimately sets "dns" there.
# Deliberately NOT restarting dockerd: that would bounce every container. The new limits
# apply to containers as they are next recreated, and unconditionally after the next reboot.
# live-restore is set at the same time so a future dockerd restart leaves containers running.
if [ -d /etc/docker ] && command -v python3 >/dev/null 2>&1; then
  cp -n /etc/docker/daemon.json /etc/docker/daemon.json.nuc16pro-servermax.bak 2>/dev/null || true
  python3 - <<'DOCKER_JSON' || echo "docker: daemon.json untouched (parse failure, left as-is)"
import json, os, tempfile
p = "/etc/docker/daemon.json"
try:
    old = json.load(open(p)) if os.path.exists(p) and os.path.getsize(p) else {}
except Exception:
    raise SystemExit(1)
if not isinstance(old, dict):
    raise SystemExit(1)
new = json.loads(json.dumps(old))
new.setdefault("log-driver", "json-file")
opts = new.get("log-opts") if isinstance(new.get("log-opts"), dict) else {}
opts.update({"max-size": "50m", "max-file": "3", "compress": "true"})
new["log-opts"] = opts
new.setdefault("live-restore", True)
# Written only when something changed, and through a rename: dockerd reads this file at
# start, so a write cut short by a crash must not be able to leave half a JSON document.
if new != old:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".daemon.json.")
    with os.fdopen(fd, "w") as f:
        json.dump(new, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o644)
    os.replace(tmp, p)
DOCKER_JSON
fi

# Headless-server plymouth deadlock: plymouth-quit-wait.service runs `plymouth --wait` with
# TimeoutStartUSec=infinity and is ordered Before=multi-user.target. On a server with no
# graphical/display-manager handoff plymouthd never quits, so the unit blocks forever and
# multi-user.target never completes - starving every After=multi-user.target unit (the
# servermax tuning oneshots above) and leaving no getty console fallback. A drop-in replaces
# ExecStart with /usr/bin/true so the oneshot succeeds instantly: nothing that Wants it
# breaks, the target completes, tuning fires, and plymouth-quit.service tears down plymouthd
# normally. Reversible (rm the drop-in), no GRUB/cmdline change. Guarded so it is a no-op on
# systems without plymouth.
if systemctl cat plymouth-quit-wait.service >/dev/null 2>&1; then
  install -Dm644 /dev/stdin /etc/systemd/system/plymouth-quit-wait.service.d/10-headless-noop.conf <<'PLY_NOOP'
# Headless server: plymouthd never gets a graphical/display-manager handoff, so the stock
# ExecStart `plymouth --wait` blocks with TimeoutStartUSec=infinity. plymouth-quit-wait is
# ordered Before=multi-user.target, so the whole target stalls and every
# After=multi-user.target unit (the servermax tuning oneshots) plus the getty console never
# start. Replace the wait with a no-op: the oneshot still runs and succeeds instantly, so
# nothing that Wants it breaks, the target completes, and plymouth-quit.service then tears
# down plymouthd normally.
[Service]
ExecStart=
ExecStart=/usr/bin/true
PLY_NOOP
  systemctl daemon-reload
fi

msg "installing sched_ext schedulers"

LAST_SCX_TAG_FILE="$STATE_DIR/last-installed-scx-tag"

install_scx_from_release() {
  echo "checking latest scx-* release..."

  local scx_work="$WORK_DIR/scx-assets"
  local scx_json="$WORK_DIR/latest-scx-release.json"

  # Same repo as the kernel releases; filter to the scx-* tag stream since
  # /releases/latest would resolve to whichever stream published most recently.
  # max_by(published_at), not .[0]: see the note at "fetching latest release".
  fetch "https://api.github.com/repos/${OWNER_REPO}/releases?per_page=100" | \
    jq '[.[] | select(.tag_name | startswith("scx-"))] | max_by(.published_at)' > "$scx_json"

  local scx_tag
  scx_tag="$(jq -r '.tag_name' "$scx_json")"

  if [ -z "$scx_tag" ] || [ "$scx_tag" = "null" ]; then
    echo "warn: no scx-* release found in ${OWNER_REPO}"
    return 1
  fi

  if [ -f "$LAST_SCX_TAG_FILE" ] && [ "$(cat "$LAST_SCX_TAG_FILE")" = "$scx_tag" ]; then
    echo "scx $scx_tag already installed, skipping"
    return 0
  fi

  echo "installing scx schedulers: $scx_tag"

  rm -rf "$scx_work"
  mkdir -p "$scx_work"

  jq -r '.assets[] | select(.name | test("^(scx_cosmos|scx_cake|scx_pandemonium|scx_bpfland|scx_p2dq|scx_rusty|scx_lavd|scx_loader|scxctl|scx_loader[.]service|org[.]scx[.]Loader[.]service|org[.]scx[.]Loader[.]conf|org[.]scx[.]Loader[.]policy|SHA256SUMS|BUILD_MANIFEST)$")) | .browser_download_url' \
    "$scx_json" > "$scx_work/urls.txt"

  grep -q 'SHA256SUMS' "$scx_work/urls.txt" || { echo "error: no SHA256SUMS asset in $scx_tag"; return 1; }

  # Every failure in here needs its own "|| exit 1". The subshell sits on the left of
  # "|| return 1", and bash ignores set -e for everything inside such a command, so before this
  # was spelled out a failed download or checksum went on to install the binaries anyway.
  (
    cd "$scx_work" || exit 1
    while IFS= read -r url; do
      [ -z "$url" ] && continue
      echo "  -> $url"
      fetch -JO "$url" || exit 1
    done < urls.txt

    ls -lh
    cat BUILD_MANIFEST 2>/dev/null || true

    sha256sum -c SHA256SUMS || exit 1

    # Everything installed below runs as root or sets root's policy (the polkit action), so each
    # file must be attested by the scx workflow on master. Releases before 2026-12-04 did not
    # attest the DBus and polkit files, so such a tag is refused and the installed schedulers
    # stay until the next scx build publishes one that passes.
    for f in scx_cosmos scx_cake scx_pandemonium scx_bpfland scx_p2dq scx_rusty scx_lavd \
             scx_loader scxctl scx_loader.service org.scx.Loader.service org.scx.Loader.conf \
             org.scx.Loader.policy; do
      [ -f "$f" ] || continue
      verify_provenance "$f" build-scx-schedulers.yml || exit 1
    done

    # Each scheduler is installed if the release carries it; at least one must be there,
    # or the release is broken.
    n=0
    for b in scx_cosmos scx_cake scx_pandemonium scx_bpfland scx_p2dq scx_rusty scx_lavd; do
      [ -f "$b" ] || { echo "  note: $b not in $scx_tag assets"; continue; }
      install -Dm755 "$b" "/usr/local/bin/$b"
      n=$((n + 1))
    done
    [ "$n" -gt 0 ] || { echo "error: no scheduler binaries in $scx_tag assets"; exit 1; }
    # scx_loader (DBus scheduler loader) + scxctl (CLI) + their systemd/DBus/polkit files.
    # Guarded so older scx-* releases without them still install cleanly.
    if [ -f scx_loader ] && [ -f scxctl ]; then
      install -Dm755 scx_loader "/usr/local/bin/scx_loader"
      install -Dm755 scxctl     "/usr/local/bin/scxctl"
      [ -f scx_loader.service ]     && install -Dm644 scx_loader.service     /etc/systemd/system/scx_loader.service
      [ -f org.scx.Loader.service ] && install -Dm644 org.scx.Loader.service /usr/share/dbus-1/system-services/org.scx.Loader.service
      [ -f org.scx.Loader.conf ]    && install -Dm644 org.scx.Loader.conf    /usr/share/dbus-1/system.d/org.scx.Loader.conf
      [ -f org.scx.Loader.policy ]  && install -Dm644 org.scx.Loader.policy  /usr/share/polkit-1/actions/org.scx.Loader.policy
      # Boot-order drop-in: attach the scheduler before the docker container storm (the
      # guarantee the direct nuc16pro-scx-server.service carried). Kept as a .d/
      # override because the line above overwrites the upstream unit each run.
      install -Dm644 /dev/stdin /etc/systemd/system/scx_loader.service.d/10-nuc16pro-boot-order.conf <<'SCX_ORDER'
# Drop-in for scx_loader.service (installed to
# /etc/systemd/system/scx_loader.service.d/10-nuc16pro-boot-order.conf).
#
# Kept separate from the upstream unit because the updater overwrites
# /etc/systemd/system/scx_loader.service from the scx-* release asset on every run;
# a drop-in survives that and systemd merges After=/Before= additively.
[Unit]
# Attach the sched_ext scheduler before dockerd launches the container fleet, the
# same guarantee the direct nuc16pro-scx-server.service carried before scx_loader
# took over. scx_loader is gated only on dbus.socket + basic.target, so it comes up
# ~6-7s into boot and attaches the scheduler ahead of docker.service, which waits on
# network-online.target (~13-14s in) before starting ~47 containers. Attaching
# pre-storm avoids the boot-time ops.cgroup_init() -ENOMEM that hit the old late
# (~68s, mid-storm) attach. SOFT order (scx_loader is Type=dbus, marked started at
# bus-name acquisition, not at scheduler-attach), but the scheduler wins by margin in
# practice: measured scx_flash attach 7.1s vs docker 13.7s on this box (2026-11).
After=basic.target
Before=docker.service

[Service]
# Upstream ships Restart=no. Bring the loader back if the daemon dies so the box
# never sits with no control plane, matching the direct unit's on-failure policy.
Restart=on-failure
RestartSec=10
SCX_ORDER
      echo "installed scx_loader + scxctl control plane"
    fi
  ) || return 1

  echo "$scx_tag" > "$LAST_SCX_TAG_FILE"
  SCX_UPDATED=1
}

SCX_UPDATED=0
install_scx_from_release || echo "warn: scx install/update failed, existing binaries (if any) kept"

# Upstream removed scx_flash and scx_beerland as unmaintained on 2026-11-26 (sched-ext/scx
# 488d8758118a for beerland), so no release carries them and nothing would ever update the
# copies older releases installed. Move them off PATH into an archive rather than delete
# them: they cannot be rebuilt.
for b in scx_flash scx_beerland; do
  if [ -f "/usr/local/bin/$b" ]; then
    install -d -m755 /usr/local/lib/nuc16pro/retired-scx
    mv -f "/usr/local/bin/$b" "/usr/local/lib/nuc16pro/retired-scx/$b"
    echo "retired $b to /usr/local/lib/nuc16pro/retired-scx/"
  fi
done

msg "scx binaries"
for b in scx_cosmos scx_cake scx_pandemonium scx_bpfland scx_p2dq scx_rusty scx_lavd scx_loader scxctl; do
  if command -v "$b" >/dev/null 2>&1; then
    echo "  found:   $b -> $(command -v "$b")"
  else
    echo "  missing: $b"
  fi
done

msg "configuring sched_ext server mode"
# Primary: scx_bpfland -s 20000, the flags scx_loader's Server profile gave it when it was
#   measured. Since 2026-12-09 (TUNING-FINDINGS section 25): against cosmos it cut HTTP p99
#   with every CPU busy about 3x and raised loopback (container-to-container) throughput
#   about 50%, in three separate runs, for about 52 us more on a typical request and fewer
#   context switches in a synthetic ping-pong. p2dq and pandemonium lose on several metrics,
#   so they are not in the chain. scx_rusty does not load on this !NUMA kernel.
#   Falls through to cosmos -> bpfland with its own defaults -> lavd if bpfland is absent OR
#   fails to attach. (bpfland 1.1.5 no longer accepts -S, so the old "-s 20000 -S" rung
#   always failed at argument parsing.)
#
# scx_lavd is topology-aware for Panther Lake P/E/LP-E but has a documented E-core
# over-prioritization issue (observed on Lunar Lake, sibling arch), so it stays last.
#
# Unlike a plain exec chain, this VERIFIES each scheduler actually attaches to
# sched_ext before committing to it. A primary that dies or never attaches degrades
# to the proven fallback, never to "no scheduler".

install -Dm755 /dev/stdin /usr/local/sbin/scx-servermax-start.sh <<'SCX_WRAPPER'
#!/bin/sh
set -u

OPS=/sys/kernel/sched_ext/root/ops

# sched_ext attaches exactly one scheduler at a time, and root/ops exists only
# while one is attached (the whole root/ dir is absent when none is - verified on
# this kernel). We launch exactly one scheduler, so a non-empty root/ops means it
# attached. Deliberately NOT matching the reported name: schedulers name themselves
# differently (bpfland_1.1.1_..., cosmos_..., etc.) and a wrong needle would kill a
# working scheduler every boot and silently fall back - the exact failure this guard
# exists to prevent.
attached() { [ -n "$(cat "$OPS" 2>/dev/null)" ]; }

try() {
  s="$1"; a="$2"
  command -v "$s" >/dev/null 2>&1 || return 1
  echo "starting $s $a"
  # shellcheck disable=SC2086  # word-splitting $a into args is intentional
  "$s" $a &
  pid=$!
  trap 'kill "$pid" 2>/dev/null' TERM INT
  n=0
  while [ "$n" -lt 12 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "$s exited during startup"; wait "$pid" 2>/dev/null; trap - TERM INT; return 1
    fi
    if attached; then
      echo "$s attached"
      wait "$pid"        # stay foregrounded so systemd tracks the running scheduler
      exit $?
    fi
    n=$((n + 1)); sleep 1
  done
  echo "$s did not attach within 12s, trying next"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; trap - TERM INT
  return 1
}

# The primary can transiently fail ops.cgroup_init() with -ENOMEM during
# the boot container storm: ~20 docker-compose services mass-launch and extract images
# in parallel and the kernel briefly cannot satisfy the scheduler's cgroup BPF
# allocation (measured on this box: the scheduler unit starts ~68s into boot while
# image work runs past ~2.5min). It attaches cleanly once the storm eases, so retry
# the primary on a backed-off window before demoting to the proven fallback. try()
# exits the script on attach, so this loop only returns on failure; while it retries
# the kernel's own EEVDF scheduler runs (the box stays scheduled, just not yet on the
# custom scheduler). Tradeoff: if the primary never attaches, the fallback lands one
# full retry window later (~135s) than a single-attempt chain, so a boot where every
# retry fails is mildly worse (longer EEVDF), not neutral; a boot where a retry catches
# runs the primary for the whole session.
try_primary() {  # try_primary <scheduler> <args>
  command -v "$1" >/dev/null 2>&1 || return 1
  i=1
  while [ "$i" -le 8 ]; do
    try "$1" "$2"
    [ "$i" -eq 8 ] && break
    d=$((i * 5)); [ "$d" -gt 30 ] && d=30
    echo "$1 attempt $i did not attach; retrying in ${d}s (boot memory pressure?)"
    sleep "$d"
    i=$((i + 1))
  done
  echo "$1 did not attach after 8 attempts, falling back"
  return 1
}

try_primary scx_bpfland "-s 20000" || \
try scx_cosmos   ""               || \
try scx_bpfland  ""               || \
try scx_lavd     ""               || \
{ echo "no scx scheduler attached, kernel EEVDF remains active"; exit 0; }
SCX_WRAPPER

install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-scx-server.service <<'SCX_SVC'
[Unit]
Description=sched_ext server scheduler - ASUS NUC 16 Pro (Panther Lake)
Documentation=https://github.com/sched-ext/scx
# Attach the scheduler before dockerd starts the container fleet. sched_ext runs
# ops.cgroup_init() once per existing cgroup at attach time; attaching after the
# ~20 docker-<app>.service units launch means ~175 cgroups are initialized in one
# batch under boot slab pressure, which transiently fails -ENOMEM (cgroup_init -12)
# and demotes the scheduler to the fallback. Attaching before docker.service inits
# only a handful of cgroups up front, then each container's cgroup is initialized
# incrementally as it starts. After=basic.target keeps /usr/local/bin and the cgroup
# hierarchy ready; Before=docker.service makes scx's ExecStart fire before dockerd's. This is
# a SOFT order, not a hard gate: Type=simple marks the unit started at fork, so docker is not
# held until the scheduler has attached - in practice it wins because docker also waits on
# network-online.target (~13-14s in) while it attaches in ~1s (a few s more if attempt 1
# hits the early-boot ENOMEM and retries), and the try_primary retry below covers any miss.
# (Was After=multi-user.target, which fired the unit ~68s in, mid-storm, behind a
# plymouth-gated target, and left a queued-but-unrun start job.)
After=basic.target
Before=docker.service
ConditionPathIsDirectory=/sys/kernel/sched_ext

[Service]
Type=simple
Restart=on-failure
RestartSec=10
ExecStart=/usr/local/sbin/scx-servermax-start.sh

[Install]
WantedBy=multi-user.target
SCX_SVC

# scx_loader stays active even when its scheduler fails to load (it gives up after five
# attempts and idles), so "the unit is active" does not mean "a scheduler is attached".
# 2026-12-04: a scheduler rejected by the BPF verifier left the box on EEVDF under an
# active loader. Check sched_ext itself, and hand over to the direct unit, whose chain
# tries the next scheduler, when nothing attached.
scx_attached_within() {  # scx_attached_within <seconds>
  n=0
  while [ "$n" -lt "$1" ]; do
    [ "$(cat /sys/kernel/sched_ext/state 2>/dev/null)" = enabled ] && return 0
    sleep 1
    n=$((n + 1))
  done
  return 1
}
scx_loader_or_direct() {
  if scx_attached_within 20; then
    echo "sched_ext: $(cat /sys/kernel/sched_ext/root/ops 2>/dev/null)"
    return 0
  fi
  echo "warn: scx_loader is up but no scheduler attached within 20s; handing sched_ext to the direct scx service"
  systemctl disable --now scx_loader.service 2>/dev/null || true
  systemctl enable --now nuc16pro-scx-server.service || true
}

# prefer scx_loader when available (handles kernel upgrades without service restart)
systemctl daemon-reload
if systemctl cat scx_loader.service >/dev/null 2>&1; then
  mkdir -p /etc/scx_loader
  # The flags are written here, not left to scx_loader's built-in Server profile, so a
  # nightly scx build cannot move the box onto flags that were never measured. A server_mode
  # array replaces the loader's flags; the key must be the full binary name.
  SCX_CFG='default_sched = "scx_bpfland"
default_mode  = "Server"

[scheds.scx_bpfland]
server_mode = ["-s", "20000"]'
  SCX_CFG_CHANGED=0
  if [ "$(cat /etc/scx_loader/config.toml 2>/dev/null)" != "$SCX_CFG" ]; then
    printf '%s\n' "$SCX_CFG" > /etc/scx_loader/config.toml
    SCX_CFG_CHANGED=1
  fi
  systemctl reload dbus 2>/dev/null || true   # apply org.scx.Loader.conf policy (reload, not restart)
  systemctl daemon-reload
  # Release sched_ext from the direct service before scx_loader attaches (only one
  # scheduler can attach at a time), then hand over. If scx_loader fails to come up,
  # fall back to the direct service so the box never lands on no scheduler.
  systemctl stop nuc16pro-scx-server.service 2>/dev/null || true
  if systemctl enable --now scx_loader.service && systemctl is-active --quiet scx_loader.service; then
    systemctl disable nuc16pro-scx-server.service 2>/dev/null || true
    # enable --now leaves an already running loader on the scheduler it started with, so a
    # changed default_sched only takes effect after a restart.
    if [ "$SCX_CFG_CHANGED" -eq 1 ]; then
      echo "scx_loader config changed, restarting it"
      systemctl restart scx_loader.service || true
    fi
    echo "scx_loader active (scxctl available)"
    scx_loader_or_direct
  else
    echo "warn: scx_loader.service failed to start; reverting to direct scx service"
    systemctl enable --now nuc16pro-scx-server.service || true
  fi
else
  systemctl enable --now nuc16pro-scx-server.service || true
fi

# Modes 2 and 3 do not reboot, so a scheduler update has to be picked up live.
if [ "$NEED_REBOOT_ONLY" -ge 2 ]; then
  SCX_ACTIVE=0
  systemctl is-active --quiet nuc16pro-scx-server.service 2>/dev/null && SCX_ACTIVE=1 || true
  systemctl is-active --quiet scx_loader.service          2>/dev/null && SCX_ACTIVE=1 || true
  # enable --now above is a no-op if the unit is already running, so a same-day
  # scx binary update would otherwise sit on disk unused until the next
  # kernel-driven reboot (weeks out). Restart whenever a new tag just landed,
  # not just when nothing is running at all.
  if [ "$SCX_ACTIVE" -eq 0 ] || [ "$SCX_UPDATED" -eq 1 ]; then
    echo "SCX not active or just updated, (re)starting..."
    # Restart the unit that owns sched_ext. This used to try the direct unit first, which is
    # disabled once scx_loader has taken over. That restart "succeeded" by starting a second,
    # redundant launcher, so the fallback never ran and scx_loader kept the old binary loaded.
    if systemctl is-enabled --quiet scx_loader.service 2>/dev/null; then
      systemctl restart scx_loader.service || true
      scx_loader_or_direct
    else
      systemctl restart nuc16pro-scx-server.service || true
    fi
  else
    echo "SCX active, no update"
  fi
fi

msg "installing firmware"
# Ubuntu's firmware packages trail upstream by months on this hardware. build-firmware.yml
# publishes the upstream firmware this box loads as fw-* releases; this installs the newest.
# Everything but microcode goes to /lib/firmware/updates/, which the kernel searches before
# /lib/firmware/ and which no package writes to, so a package upgrade cannot undo it. Microcode
# goes to /lib/firmware/intel-ucode/, where dracut builds the early microcode image from, and only when it is newer
# than what is there. Changes load at the next boot; nothing is reloaded live.
# NUC16PRO_FIRMWARE=0 turns this off.
FW_TAG_FILE="$STATE_DIR/firmware-release-tag"
FW_FILES_STATE="$STATE_DIR/firmware-files.txt"

ucode_rev() { iucode_tool -l "$1" 2>/dev/null | sed -n 's/.*rev \(0x[0-9a-f]*\).*/\1/p' | head -1; }

install_firmware_from_release() {
  local dir="$WORK_DIR/firmware" fw_json="$WORK_DIR/latest-firmware.json" fw_tag name url
  local rel src dst new_rev old_rev changed=0 removed=0

  [ "${NUC16PRO_FIRMWARE:-1}" = 1 ] || { echo "firmware: disabled by NUC16PRO_FIRMWARE=0"; return 0; }
  jq '[.[] | select(.tag_name | startswith("fw-"))] | max_by(.published_at)' "$WORK_DIR/releases.json" > "$fw_json"
  fw_tag="$(jq -r '.tag_name // empty' "$fw_json")"
  [ -n "$fw_tag" ] || { echo "firmware: no fw- release published yet"; return 0; }
  if [ -f "$FW_TAG_FILE" ] && [ "$(cat "$FW_TAG_FILE")" = "$fw_tag" ]; then
    echo "firmware: $fw_tag already installed"
    return 0
  fi

  rm -rf "$dir"
  mkdir -p "$dir/root"
  for name in nuc16pro-firmware.tar.zst firmware-files.txt firmware-versions.txt MANIFEST SHA256SUMS; do
    url="$(jq -r --arg n "$name" '.assets[] | select(.name == $n) | .browser_download_url' "$fw_json")"
    [ -n "$url" ] || { echo "warn: firmware: $fw_tag has no $name"; return 1; }
    fetch -o "$dir/$name" "$url" || return 1
  done
  (cd "$dir" && sha256sum --strict -c SHA256SUMS) || { echo "warn: firmware: checksum mismatch in $fw_tag"; return 1; }
  verify_provenance "$dir/nuc16pro-firmware.tar.zst" build-firmware.yml || return 1
  verify_provenance "$dir/firmware-files.txt" build-firmware.yml || return 1

  # Accept only the two destinations this step owns, and no path that climbs out of them.
  if zstd -dc "$dir/nuc16pro-firmware.tar.zst" | tar -tf - |
       grep -vE '^lib/(firmware/((updates|intel-ucode)(/.*)?)?/?)?$' | grep . >/dev/null; then
    echo "warn: firmware: $fw_tag contains paths outside lib/firmware/updates and intel-ucode"
    return 1
  fi
  if zstd -dc "$dir/nuc16pro-firmware.tar.zst" | tar -tf - | grep -E '(^|/)\.\.(/|$)' >/dev/null; then
    echo "warn: firmware: $fw_tag contains a .. path"
    return 1
  fi
  zstd -dc "$dir/nuc16pro-firmware.tar.zst" | tar -xf - -C "$dir/root" --no-same-owner || return 1
  while IFS= read -r -d '' src; do
    case "$(realpath -m "$src")" in
      "$dir/root/lib/firmware/updates/"*) ;;
      *) echo "warn: firmware: link $src points outside the bundle"; return 1 ;;
    esac
  done < <(find "$dir/root" -type l -print0)

  while IFS= read -r rel; do
    src="$dir/root/$rel"
    dst="/$rel"
    case "$rel" in
      lib/firmware/intel-ucode/*)
        new_rev="$(ucode_rev "$src")"
        [ -n "$new_rev" ] || { echo "warn: firmware: cannot read the revision of ${rel##*/}, skipped"; continue; }
        old_rev="$( [ -f "$dst" ] && ucode_rev "$dst" || true)"
        if [ -n "$old_rev" ] && [ $((new_rev)) -le $((old_rev)) ]; then
          continue
        fi
        echo "  microcode ${rel##*/}: ${old_rev:-none} -> $new_rev"
        ;;
      *)
        if [ -L "$src" ] && [ -L "$dst" ] && [ "$(readlink "$src")" = "$(readlink "$dst")" ]; then continue; fi
        if [ -f "$src" ] && [ ! -L "$src" ] && [ -f "$dst" ] && [ ! -L "$dst" ] && cmp -s "$src" "$dst"; then continue; fi
        ;;
    esac
    install -d -m 0755 "$(dirname "$dst")" || return 1
    cp -a "$src" "$dst.nuc16pro-new" || return 1
    mv -fT "$dst.nuc16pro-new" "$dst" || return 1
    changed=$((changed + 1))
  done < "$dir/firmware-files.txt"

  # Remove what an earlier bundle installed and this one no longer carries. Microcode is never
  # removed here: once Ubuntu ships a file for this CPU, the package owns it.
  if [ -f "$FW_FILES_STATE" ]; then
    while IFS= read -r rel; do
      case "$rel" in lib/firmware/updates/*) ;; *) continue ;; esac
      grep -qxF "$rel" "$dir/firmware-files.txt" && continue
      rm -f "/$rel"
      removed=$((removed + 1))
    done < "$FW_FILES_STATE"
  fi
  rm -f /lib/firmware/updates/README.nuc16pro

  cp "$dir/firmware-files.txt" "$FW_FILES_STATE"
  echo "$fw_tag" > "$FW_TAG_FILE"
  grep -E '^(LINUX_FIRMWARE_COMMIT|INTEL_UCODE_TAG|SOF_BIN_TAG|WIRELESS_REGDB_COMMIT)=' "$dir/MANIFEST" | sed 's/^/  /'
  echo "firmware: $fw_tag installed, $changed file(s) changed, $removed removed; loads at the next boot"
}
install_firmware_from_release || echo "warn: firmware step did not complete, the files already in place stay"

msg "installing post-boot health-check"
# Read-only status report (kernel, failed units, scx attach + cgroup_init count, xe/firmware,
# VA-API, bond, memory, thermal, NVMe SMART, docker health) run ~5 min post-boot and daily by a
# timer; output lands in the journal (journalctl -u nuc16pro-healthcheck). Recommended by the
# Panther Lake validation report. Never changes state.
install -Dm755 /dev/stdin /usr/local/sbin/nuc16pro-healthcheck <<'HEALTHCHECK'
#!/usr/bin/env bash
# ASUS NUC 16 Pro ServerMax - post-boot health report (read-only).
# Run by nuc16pro-healthcheck.timer (~5 min post-boot + daily); output goes to the journal:
#   journalctl -u nuc16pro-healthcheck.service
# Manual run: sudo nuc16pro-healthcheck
# Never changes system state. Always exits 0 (a report, not a gate); [WARN] lines flag anything off.
set -u

warn=0
note() { printf '  %s\n' "$*"; }
flag() { printf '  [WARN] %s\n' "$*"; warn=$((warn + 1)); }
sec()  { printf '[%s]\n' "$1"; }

echo "==== nuc16pro health $(date -u +%Y-%m-%dT%H:%M:%SZ) ===="

sec kernel
note "running: $(uname -r)"
case "$(uname -r)" in
  # Ubuntu .deb: ...-cachyos-edge-nuc16pro-servermax; CachyOS pacman package: ...-cachyos-nuc16pro
  *cachyos*nuc16pro*servermax* | *-cachyos-nuc16pro) note "custom servermax kernel: yes" ;;
  *) flag "not running the custom servermax kernel" ;;
esac
note "uptime:$(uptime -p 2>/dev/null | sed 's/^up//' || true)"
# Boot fallback (nuc16pro-boot-confirm): a release whose kernel did not come up, or a one-shot
# boot still waiting for confirmation.
st=/var/lib/nuc16pro-kernel-updater
[ -s "$st/failed-tag" ] && flag "release $(cat "$st/failed-tag") failed to boot; staying on $(uname -r) until a newer release (rm $st/failed-tag to retry)"
[ -s "$st/provenance-failed" ] && flag "release $(cat "$st/provenance-failed") did not pass the provenance check; staying on $(uname -r), the updater retries it every run"
[ -s "$st/boot-pending" ] && note "kernel booted once, awaiting confirmation: $(cat "$st/boot-pending")"
note "kernel.panic: $(cat /proc/sys/kernel/panic) s (0 means a panic hangs instead of rebooting)"
# Hardware watchdog (wdat_wdt from the ACPI WDAT table): systemd feeds it, so a hang that never
# panics still resets the board.
wd=/sys/class/watchdog/watchdog0
if [ -e "$wd" ]; then
  wd_id=$(cat "$wd/identity" 2>/dev/null)
  if [ "$(cat "$wd/state" 2>/dev/null)" = active ]; then
    note "hardware watchdog: ${wd_id:-unknown} armed, $(cat "$wd/timeout" 2>/dev/null)s timeout"
  else
    flag "hardware watchdog ${wd_id:-unknown} present but not armed (is RuntimeWatchdogSec set?)"
  fi
else
  flag "no hardware watchdog device (systemctl status nuc16pro-watchdog.service); a hang that never panics needs a power cycle"
fi
# Both reported, neither flagged. The kdump reservation is RAM the box cannot use, which is
# worth seeing on a machine whose tightest resource is memory, but keeping crash dumps on a
# remotely administered server is an operator decision.
ck=$(cat /sys/kernel/kexec_crash_size 2>/dev/null || echo 0)
if [ "${ck:-0}" -gt 0 ] 2>/dev/null; then
  note "crashkernel reservation: $((ck / 1048576))MB held for kdump (crash kernel loaded: $(cat /sys/kernel/kexec_crash_loaded 2>/dev/null))"
fi
if [ -f /run/reboot-required ]; then
  note "reboot required by: $(sort -u /run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ')"
fi

sec systemd
failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
if [ -z "$failed" ]; then
  note "failed units: 0"
else
  flag "failed units: $(printf '%s\n' "$failed" | wc -l)"
  printf '%s\n' "$failed" | sed 's/^/         /'
fi

sec sched_ext
state=$(cat /sys/kernel/sched_ext/state 2>/dev/null || echo n/a)
ops=$(cat /sys/kernel/sched_ext/root/ops 2>/dev/null || echo "")
note "state: $state   attached: ${ops:-<none>}"
if [ "$state" = enabled ] && [ -n "$ops" ]; then
  note "scheduler attached: ok"
else
  flag "no scx scheduler attached (kernel EEVDF is active)"
fi
# Ask the unit that actually owns sched_ext: scx_loader once it has taken over, the direct
# unit otherwise. The direct unit is disabled under scx_loader and always answers 0.
scxu=nuc16pro-scx-server.service
systemctl is-active --quiet scx_loader.service 2>/dev/null && scxu=scx_loader.service
nr=$(systemctl show "$scxu" -p NRestarts --value 2>/dev/null || echo '?')
note "$scxu restarts this boot: $nr"
cg=$(journalctl -b -k 2>/dev/null | grep -ciE 'cgroup_init\(\) failed')
note "cgroup_init ENOMEM events this boot: $cg (early-boot transient; the scheduler is relaunched until it attaches)"

sec gpu-xe
if [ -d /sys/bus/pci/drivers/xe ]; then note "xe driver bound: yes"; else flag "xe driver not bound"; fi
if [ -e /dev/dri/renderD128 ]; then note "render node: present"; else flag "render node /dev/dri/renderD128 missing"; fi
fw=$(journalctl -b -k 2>/dev/null | grep -oE 'GSC firmware from [^ ]+ version [0-9.]+' | tail -1)
[ -n "$fw" ] && note "$fw"
if journalctl -b -k 2>/dev/null | grep -q 'PXP requires PTL GSC build'; then
  note "PXP: unavailable (loaded GSC firmware below the kernel's PXP minimum; VA-API transcode unaffected)"
fi

sec firmware
# The fw-* release the updater installed, and what the drivers actually loaded from it this boot.
fwtag=$(cat /var/lib/nuc16pro-kernel-updater/firmware-release-tag 2>/dev/null || echo "none")
note "firmware release installed: $fwtag ($(find /lib/firmware/updates \( -type f -o -type l \) 2>/dev/null | wc -l) files in /lib/firmware/updates)"
journalctl -b -k 2>/dev/null | grep -oE 'loaded firmware version [^ ]+ [^ ]+|Using (GuC|HuC|GSC) firmware from [^ ]+ version [0-9.]+|Finished loading DMC firmware [^ ]+ \([^)]*\)' |
  sort -u | sed 's/^/  /'
# Microcode the CPU runs against the newest file on disk for its signature. A newer file that
# is not running yet means the initramfs or a reboot is still pending.
ucur=$(sed -n 's/^microcode[[:space:]]*: //p' /proc/cpuinfo 2>/dev/null | head -1)
ufile="/lib/firmware/intel-ucode/$(awk -F: '/^cpu family/{f=$2} /^model[[:space:]]*:/{m=$2} /^stepping/{s=$2; exit} END{printf "%02x-%02x-%02x", f, m, s}' /proc/cpuinfo)"
urev=""
[ -f "$ufile" ] && command -v iucode_tool >/dev/null 2>&1 &&
  urev=$(iucode_tool -l "$ufile" 2>/dev/null | sed -n 's/.*rev \(0x[0-9a-f]*\).*/\1/p' | head -1)
if [ -z "$urev" ]; then
  note "microcode: running ${ucur:-?}, no OS-supplied file for this CPU (${ufile##*/}), so the BIOS copy is in use"
elif [ $((urev)) -gt $((ucur)) ]; then
  flag "microcode: running $ucur, $urev is on disk (${ufile##*/}) and loads after an initramfs rebuild and reboot"
else
  note "microcode: running $ucur, file on disk $urev"
fi
# BIOS against ASUS's newest for this board. Reported, never flashed: a BIOS update needs
# someone at the box. Read-only HTTPS query, bounded to 15 s; skipped quietly when offline.
board=$(cat /sys/class/dmi/id/board_name 2>/dev/null)
bios=$(cat /sys/class/dmi/id/bios_version 2>/dev/null)
if [ -n "$board" ] && command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  latest=$(curl -fsS --max-time 15 "https://www.asus.com/support/api/product.asmx/GetPDBIOS?website=us&model=${board}&pdhashedid=&cpu=" 2>/dev/null |
    jq -r '[.Result.Obj[]? | select(.Name == "BIOS") | .Files[]? | .Version] | first // empty' 2>/dev/null)
  if [ -z "$latest" ]; then
    note "bios: $bios (could not read ASUS's newest for $board)"
  elif printf '%s' "$bios" | grep -q "\.0*${latest#0}\."; then
    note "bios: $bios (newest ASUS release for $board)"
  else
    flag "bios: $bios, ASUS publishes $latest for $board (flash it at the console, F7 or the BIOS update menu)"
  fi
fi

sec va-api
if [ -e /usr/lib/x86_64-linux-gnu/dri/iHD_drv_video.so ]; then
  note "host iHD driver: present"
  if command -v vainfo >/dev/null 2>&1; then
    p=$(vainfo 2>/dev/null | grep -c VAProfile)
    if [ "${p:-0}" -gt 0 ]; then note "vainfo profiles: $p"; else flag "vainfo returned no profiles"; fi
  fi
else
  flag "host iHD VA-API driver absent (host-side hardware transcode unavailable)"
fi

sec remote-desktop
if systemctl cat gnome-remote-desktop.service >/dev/null 2>&1; then
  note "gnome-remote-desktop: $(systemctl is-active gnome-remote-desktop.service 2>/dev/null)"
  # Xe3 workaround: RDP --handover daemon SIGSEGVs in the Intel Vulkan driver unless
  # pinned to software Vulkan (lavapipe). Flag if that pin ever disappears (regression).
  if grep -qs 'lvp_icd' /etc/environment /etc/systemd/system/gnome-remote-desktop.service.d/*.conf; then
    note "RDP software-Vulkan workaround: present"
  else
    flag "RDP software-Vulkan workaround missing (Xe3 RDP handover will SIGSEGV)"
  fi
  bt=$(date -d "$(uptime -s)" +%s 2>/dev/null || echo 0)
  nc=0
  for f in /var/crash/_usr_libexec_gnome-remote-desktop-daemon.*.crash; do
    [ -e "$f" ] || continue
    [ "$(stat -c %Y "$f" 2>/dev/null || echo 0)" -gt "$bt" ] && nc=$((nc + 1))
  done
  if [ "$nc" -eq 0 ]; then note "no RDP daemon crashes since boot"; else flag "gnome-remote-desktop crashed $nc time(s) since boot"; fi
else
  note "gnome-remote-desktop: not installed"
fi

sec network
if [ -d /sys/class/net/bond0 ]; then
  mode=$(cat /sys/class/net/bond0/bonding/mode 2>/dev/null)
  slaves=$(cat /sys/class/net/bond0/bonding/slaves 2>/dev/null)
  up=0; tot=0
  for s in $slaves; do
    tot=$((tot + 1))
    [ "$(cat /sys/class/net/"$s"/operstate 2>/dev/null)" = up ] && up=$((up + 1))
  done
  note "bond0: mode ${mode%% *}; slaves up: $up/$tot (${slaves:-none})"
  { [ "$tot" -gt 0 ] && [ "$up" -eq "$tot" ]; } || flag "bond0 has slaves down ($up/$tot up)"
else
  note "bond0: not configured"
fi

sec memory
free -h | awk '/^Mem:/{printf "  mem used %s / %s (avail %s)\n",$3,$2,$7} /^Swap:/{printf "  swap used %s / %s\n",$3,$2}'
oom=$(awk '/oom_kill/{print $2}' /proc/vmstat 2>/dev/null)
oom=${oom:-0}
if [ "$oom" -eq 0 ] 2>/dev/null; then note "oom kills since boot: $oom"; else flag "oom kills since boot: $oom"; fi

sec thermal
tt=0
for c in /sys/devices/system/cpu/cpu*/thermal_throttle/core_throttle_count; do
  [ -r "$c" ] && tt=$((tt + $(cat "$c" 2>/dev/null || echo 0)))
done
note "core throttle events (cumulative): $tt"

sec storage
if command -v nvme >/dev/null 2>&1; then
  for d in /dev/nvme[0-9]n[0-9]; do
    [ -e "$d" ] || continue
    s=$(nvme smart-log "$d" 2>/dev/null | awk -F: '
      /critical_warning/ {gsub(/[ \t]/,"",$2); cw=$2}
      /percentage_used/  {gsub(/[ \t]/,"",$2); pu=$2}
      /media_errors/     {gsub(/[ \t]/,"",$2); me=$2}
      END{printf "crit=%s used=%s media_err=%s", cw, pu, me}')
    note "$(basename "$d"): $s"
    case "$s" in *crit=0*) : ;; *) flag "$(basename "$d") SMART critical_warning nonzero or unread" ;; esac
  done
else
  note "nvme-cli absent (skip NVMe SMART)"
fi
if command -v smartctl >/dev/null 2>&1; then
  for d in /dev/sd[a-z]; do
    [ -e "$d" ] || continue
    h=$(smartctl -H "$d" 2>/dev/null | grep -iE 'overall-health|SMART Health Status|test result' | head -1 | sed 's/.*: *//')
    [ -z "$h" ] && h=$(smartctl -H -d sat "$d" 2>/dev/null | grep -iE 'overall-health|test result' | head -1 | sed 's/.*: *//')
    note "$(basename "$d"): SMART ${h:-n/a}"
    case "$h" in *FAIL*) flag "$(basename "$d") SMART: $h" ;; esac
  done
fi

sec docker
if command -v docker >/dev/null 2>&1; then
  r=$(docker ps -q 2>/dev/null | wc -l)
  u=$(docker ps --filter health=unhealthy -q 2>/dev/null | wc -l)
  note "containers running: $r   unhealthy: $u"
  [ "$u" -eq 0 ] || flag "$u unhealthy container(s)"
else
  note "docker not present"
fi

sec memory-tuning
# multi-size THP. The point of this section is the RATIO, not the absolute counters: if the
# mid orders regress to "never" the fallback rate climbs back toward the ~81% that was
# measured before they were enabled, and that is the signal worth catching.
mthp_on=""
for o in 16 32 64; do
  e="/sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/enabled"
  [ -f "$e" ] || continue
  case "$(cat "$e")" in *"[always]"*|*"[inherit]"*) mthp_on="$mthp_on ${o}k" ;; esac
done
if [ -n "$mthp_on" ]; then
  note "mTHP orders enabled:$mthp_on"
else
  flag "mTHP mid orders (16k/32k/64k) all disabled - THP faults will fall back to 4k (nuc16pro-servermax-mm.service not applied?)"
fi
for o in 16 32 64 2048; do
  s="/sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/stats"
  [ -d "$s" ] || continue
  a=$(cat "$s/anon_fault_alloc" 2>/dev/null || echo 0)
  f=$(cat "$s/anon_fault_fallback" 2>/dev/null || echo 0)
  t=$((a + f))
  if [ "$t" -gt 0 ]; then
    note "mTHP ${o}kB: alloc=$a fallback=$f ($((a * 100 / t))% success)"
  fi
done
# KSM is asserted off on purpose: measured general_profit was NEGATIVE on this box because
# Docker never opts memory in via MADV_MERGEABLE, so ksmd scans without merging.
if [ -f /sys/kernel/mm/ksm/run ]; then
  k=$(cat /sys/kernel/mm/ksm/run)
  if [ "$k" = "0" ]; then
    note "KSM: off (intended - measured negative general_profit on this workload)"
  else
    p=$(cat /sys/kernel/mm/ksm/general_profit 2>/dev/null || echo n/a)
    flag "KSM enabled (run=$k, general_profit=$p) - it merged ~15 pages at a net loss when last tested here"
  fi
fi
# DAMON proactive reclaim
if [ -f /sys/module/damon_reclaim/parameters/enabled ]; then
  de=$(cat /sys/module/damon_reclaim/parameters/enabled 2>/dev/null || echo '?')
  if [ "$de" = "Y" ]; then
    db=$(cat /sys/module/damon_reclaim/parameters/bytes_reclaimed_regions 2>/dev/null || echo 0)
    dq=$(cat /sys/module/damon_reclaim/parameters/nr_quota_exceeds 2>/dev/null || echo 0)
    note "DAMON reclaim: enabled, reclaimed=$((db / 1024 / 1024))MiB quota_exceeds=$dq"
  else
    note "DAMON reclaim: disabled (enabled=$de)"
  fi
fi
if [ -f /sys/module/zswap/parameters/max_pool_percent ]; then
  note "zswap pool: $(cat /sys/module/zswap/parameters/max_pool_percent)% compressor=$(cat /sys/module/zswap/parameters/compressor 2>/dev/null)"
fi
# zswap, by the counters that separate "working" from "leaking to disk". zswpin against
# zswpout only says compressed pages get reused from RAM, which is zswap doing its job. The
# numbers that cost something are zswpwb (compressed pages evicted to the swap device) and
# pswpin (pages read back from that device). With the shrinker on, this box wrote 20GB to
# disk in 11.6h while the pool sat at 1.5% of RAM, so the shrinker is asserted off and
# flagged if it comes back.
if [ -f /sys/module/zswap/parameters/shrinker_enabled ]; then
  zs=$(cat /sys/module/zswap/parameters/shrinker_enabled)
  zwb=$(awk '/^zswpwb /{print $2}' /proc/vmstat)
  dsi=$(awk '/^pswpin /{print $2}' /proc/vmstat)
  zpool=$(awk '/^Zswap:/{print int($2 / 1024)}' /proc/meminfo)
  zheld=$(awk '/^Zswapped:/{print int($2 / 1024)}' /proc/meminfo)
  note "zswap: ${zheld:-0}MB held in a ${zpool:-0}MB pool; shrinker=$zs; since boot ${zwb:-0} pages written back to disk, ${dsi:-0} swapped in from disk"
  [ "$zs" = N ] || flag "zswap shrinker is on - it evicts to disk long before the pool is full on this box (nuc16pro-servermax-mm.service not applied?)"
fi
# le9uo (patch 0600). With a clean-file floor of 15% this box went global OOM at boot twice with
# 26-29 GB of swap free (docs/TUNING-FINDINGS.md section 23); under MGLRU either clean knob
# makes anon the only reclaimable type while file sits below it, so both ship at 0.
if [ -r /proc/sys/vm/clean_min_ratio ]; then
  cmin=$(cat /proc/sys/vm/clean_min_ratio)
  clow=$(cat /proc/sys/vm/clean_low_ratio 2>/dev/null || echo 0)
  note "le9uo: anon_min_ratio=$(cat /proc/sys/vm/anon_min_ratio 2>/dev/null) clean_low_ratio=$clow clean_min_ratio=$cmin"
  { [ "$cmin" = 0 ] && [ "$clow" = 0 ]; } ||
    flag "le9uo clean-file floor is set (clean_low=$clow clean_min=$cmin): it caused boot-time OOMs with free swap here (99-nuc16pro-servermax.conf not applied?)"
fi

sec block-perf
for d in /sys/block/nvme[0-9]n[0-9] /sys/block/sd[a-z]; do
  [ -d "$d" ] || continue
  [ "$(cat "$d/queue/rotational" 2>/dev/null)" = "0" ] || continue
  n=$(basename "$d")
  w=$(cat "$d/queue/wbt_lat_usec" 2>/dev/null || echo n/a)
  ra=$(cat "$d/queue/rq_affinity" 2>/dev/null || echo n/a)
  s=$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$d/queue/scheduler" 2>/dev/null)
  # wbt_lat_usec and rq_affinity are REPORTED, not asserted. Both were set to 0/2 in an
  # earlier round on mechanism grounds, then benchmarked with fio over 5 interleaved pairs
  # against the kernel defaults: read 161358 vs 164477 KB/s mean, write 133294 vs 131533,
  # with per-config spread wider than the difference. wbt went back to the kernel default;
  # rq_affinity=2 came back in the udev rule on 2026-12-02 as a sound small gain below the
  # noise floor. Left visible here so a future change is noticed; there is nothing to flag.
  note "$n: sched=$s wbt_lat_usec=$w rq_affinity=$ra nr_requests=$(cat "$d/queue/nr_requests" 2>/dev/null)"
done

sec crypt-perf
if command -v dmsetup >/dev/null 2>&1; then
  ct=$(dmsetup table --target crypt 2>/dev/null)
  if [ -n "$ct" ]; then
    # Count crypt targets that are missing the workqueue-bypass flags. Every LUKS device on
    # this box sits under either the root LV or the media disks, so all container I/O pays
    # the dm-crypt path and the flags are worth asserting.
    tot=$(printf '%s\n' "$ct" | grep -c 'crypt ')
    ok=$(printf '%s\n' "$ct" | grep -c 'no_read_workqueue')
    note "dm-crypt targets with workqueue bypass: $ok/$tot"
    [ "$ok" -eq "$tot" ] || flag "$((tot - ok)) dm-crypt target(s) still using the internal workqueues (pending reboot, or crypttab not updated)"
  fi
fi

sec boot-order
# The tuning oneshots must land before dockerd starts the container fleet. This regressed
# silently once already (After=multi-user.target fired at 42.8s while docker started at
# 19.5s), and nothing else in the system reports it, so it is checked explicitly.
# The assertion is on the DECLARED ordering, not on this boot's timestamps. Timestamps are
# reported too, but they cannot be the test: the updater restarts these oneshots on every run
# (RemainAfterExit means a changed unit file would otherwise never re-apply), and any manual
# `systemctl restart` also moves them, so a timestamp-based check reports "started after
# docker" every time the units are legitimately re-run mid-uptime. The declared ordering is
# the thing that actually determines behaviour at the next boot, and it is what regressed
# last time.
dstart=$(systemctl show -p InactiveExitTimestampMonotonic --value docker.service 2>/dev/null)
for u in nuc16pro-servermax-cpupower.service nuc16pro-servermax-power.service nuc16pro-servermax-mm.service scx_loader.service; do
  systemctl cat "$u" >/dev/null 2>&1 || continue
  before=$(systemctl show -p Before --value "$u" 2>/dev/null)
  case "$before" in
    *docker.service*) ordering="declares Before=docker.service" ;;
    *) ordering="" ;;
  esac
  if [ -z "$ordering" ]; then
    flag "$u does not declare Before=docker.service - at the next boot the container fleet will start untuned"
    continue
  fi
  us=$(systemctl show -p InactiveExitTimestampMonotonic --value "$u" 2>/dev/null)
  if [ -n "$us" ] && [ "$us" -gt 0 ] 2>/dev/null && [ -n "$dstart" ] && [ "$dstart" -gt 0 ] 2>/dev/null && [ "$us" -lt "$dstart" ]; then
    note "$u: $ordering, applied $(( (dstart - us) / 1000000 ))s before docker this boot"
  else
    note "$u: $ordering (re-run since boot, so this boot's timestamp is not the boot-order signal)"
  fi
done
# bluetooth is REPORTED ONLY, never flagged in either direction. It is used by Home Assistant
# for BLE (the container runs privileged with net=host and /run/dbus bind-mounted, reaching
# hci0 through BlueZ), so it should normally be on - but whether it is on is an operator
# decision, not a health defect, and this script is a report rather than a policy gate.
# History worth keeping: bluetoothd produces most of this box's journal error lines (9436 of
# 10182 in one boot) because it discovers unpairable neighbours. That noise is cosmetic. It was
# once disabled for that reason, which broke the HA use case, so neither state is warned about
# here now.
if systemctl cat bluetooth.service >/dev/null 2>&1; then
  note "bluetooth: $(systemctl is-enabled bluetooth.service 2>/dev/null) / $(systemctl is-active bluetooth.service 2>/dev/null) (used by Home Assistant BLE)"
fi

sec saturation
# Added after a 2026-09-26 audit had to hand-query all of this. These are the numbers that
# say whether the box is actually under stress, as opposed to merely looking busy.
#
# PSI is the honest signal and it is deliberately preferred over MemFree here. MemFree on this
# box reads ~300MB and looks alarming, but that is the page cache doing its job; MemAvailable
# is ~14GB and PSI memory pressure is ~0. Reporting MemFree as a health number would
# manufacture a problem that does not exist, which is exactly the failure mode section 12 of
# docs/TUNING-FINDINGS.md exists to prevent.
if [ -r /proc/pressure/cpu ]; then
  for res in cpu memory io; do
    line=$(head -1 "/proc/pressure/$res" 2>/dev/null)
    a10=$(printf '%s' "$line"  | sed -n 's/.*avg10=\([0-9.]*\).*/\1/p')
    a60=$(printf '%s' "$line"  | sed -n 's/.*avg60=\([0-9.]*\).*/\1/p')
    note "PSI $res: some avg10=${a10:-?} avg60=${a60:-?}"
    # Flag only sustained stall. A spike in avg10 is normal on a box running ~90 containers;
    # avg60 above 20% means real work is waiting on that resource for a full minute.
    case "$res" in
      memory|io)
        if [ -n "$a60" ] && awk -v v="$a60" 'BEGIN{exit !(v>20)}' 2>/dev/null; then
          flag "PSI $res stall avg60=${a60}% - sustained pressure, not a transient spike"
        fi ;;
    esac
  done
fi
mem_avail=$(awk '/^MemAvailable:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
mem_total=$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
[ -n "$mem_avail" ] && note "memory available: ${mem_avail}MB of ${mem_total}MB (MemFree alone is misleading here: most of RAM is page cache)"
# conntrack: ~90 containers plus a torrent client is the workload most likely to exhaust this
# table, and a full table silently drops new connections. Audited at 4426/262144 (2%), so this
# is headroom reporting, not a known problem.
ctmax=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
ctcnt=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
if [ -n "$ctmax" ] && [ -n "$ctcnt" ] && [ "$ctmax" -gt 0 ] 2>/dev/null; then
  ctpct=$(( 100 * ctcnt / ctmax ))
  note "conntrack: ${ctcnt}/${ctmax} (${ctpct}%)"
  [ "$ctpct" -ge 80 ] && flag "conntrack table ${ctpct}% full - new connections will start dropping"
fi
fdused=$(awk '{print $1}' /proc/sys/fs/file-nr 2>/dev/null)
fdmax=$(cat /proc/sys/fs/file-max 2>/dev/null)
[ -n "$fdused" ] && [ -n "$fdmax" ] && note "open file descriptors: ${fdused}/${fdmax}"

sec device-health
# NVMe wear and integrity. media_errors and critical_warning are genuine defects and are
# flagged; percentage_used is lifetime consumed and is only worth a warning near end of life.
# unsafe_shutdowns is deliberately NOT flagged: the Micron 2200 in this box reports a
# spuriously high count (a known firmware quirk), so warning on it would be crying wolf.
if command -v nvme >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
  for dev in /dev/nvme[0-9]n[0-9]; do
    [ -e "$dev" ] || continue
    log=$(nvme smart-log "$dev" 2>/dev/null) || continue
    model=$(cat "/sys/block/$(basename "$dev")/device/model" 2>/dev/null | tr -s ' ')
    cw=$(printf '%s' "$log"  | awk -F: '/critical_warning/{gsub(/ /,"",$2); print $2; exit}')
    pu=$(printf '%s' "$log"  | awk -F: '/percentage_used/{gsub(/[ %]/,"",$2); print $2; exit}')
    me=$(printf '%s' "$log"  | awk -F: '/media_errors/{gsub(/ /,"",$2); print $2; exit}')
    # smart-log prints "temperature : 52 C (325 K, 125 F)"; take the FIRST number only,
    # otherwise every digit on the line concatenates into nonsense like 42315107.
    tp=$(printf '%s' "$log"  | awk -F: '/^temperature/{print $2; exit}' | grep -oE '[0-9]+' | head -1)
    note "$(basename "$dev") ${model}: wear=${pu:-?}% temp=${tp:-?}C media_errors=${me:-?}"
    [ "${cw:-0}" != "0" ] && flag "$(basename "$dev") SMART critical_warning=$cw"
    [ -n "$me" ] && [ "$me" != "0" ] && flag "$(basename "$dev") has $me media errors"
    [ -n "$pu" ] && [ "$pu" -ge 90 ] 2>/dev/null && flag "$(basename "$dev") is ${pu}% through its rated write life"
  done
fi
# Thermal throttling is REPORTED, never flagged. BIOS owns PL1/PL2 and the fan curve on this
# box, and the 356H is silicon-capped at 80W MTP, so brief TjMax excursions under burst are
# the designed behaviour rather than a fault the OS should complain about.
thr=$(cat /sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_count 2>/dev/null)
[ -n "$thr" ] && note "package throttle events since boot: $thr (BIOS owns the power/thermal envelope)"

sec net-steering
# Receive-side steering state. RPS/RFS are currently UNSET and that is not asserted either
# way: spreading softirq work across the P/E/LP-E cores is a plausible win but was never
# measured on this box, and section 12 forbids shipping a tuning change on mechanism alone.
# This section exists so the state is visible the next time someone proposes it.
for nic in /sys/class/net/en*; do
  [ -e "$nic" ] || continue
  i="${nic##*/}"
  rq=$(find "$nic/queues" -maxdepth 1 -name 'rx-*' 2>/dev/null | wc -l)
  rps=$(cat /sys/class/net/"$i"/queues/rx-0/rps_cpus 2>/dev/null | tr -d ',0')
  if [ -z "$rps" ]; then rps_state="off"; else rps_state="on"; fi
  note "$i: rx queues=${rq} rps=${rps_state}"
  rxd=$(cat /sys/class/net/"$i"/statistics/rx_dropped 2>/dev/null)
  rxe=$(cat /sys/class/net/"$i"/statistics/rx_errors 2>/dev/null)
  [ -n "$rxe" ] && [ "$rxe" -gt 0 ] 2>/dev/null && flag "$i has $rxe rx errors"
  [ -n "$rxd" ] && [ "$rxd" -gt 1000 ] 2>/dev/null && flag "$i has $rxd rx drops"
done

# Which interface actually carries egress. A 2026-09-26 audit found the 2x2.5GbE bond holding
# an address, both slaves linked at 2500 Mbps, and carrying literally zero outbound bytes:
# every packet was leaving over WiFi because bond0 had no route in any table. Nothing in this
# report would have shown that, and the repo meanwhile described the bond as the primary path.
#
# Reported, not flagged. Which link the operator wants as primary is their decision, and on
# this deployment WiFi 7 MLO measures as the bond's equal. The only thing warned about is
# having no default route at all, which is unambiguously broken.
egress_dev="$(ip route show default 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
if [ -n "$egress_dev" ]; then
  note "egress interface: $egress_dev (carries the default route)"
else
  flag "no default route on this box - it cannot reach anything off-subnet"
fi
for i in bond0 wlo1; do
  [ -e "/sys/class/net/$i" ] || continue
  tx=$(cat "/sys/class/net/$i/statistics/tx_bytes" 2>/dev/null || echo 0)
  rx=$(cat "/sys/class/net/$i/statistics/rx_bytes" 2>/dev/null || echo 0)
  nroute=$(ip route show dev "$i" 2>/dev/null | grep -c . || true)
  note "$i: tx=$((tx / 1073741824))GB rx=$((rx / 1073741824))GB routes=$nroute"
  # An interface that is UP with an address but has no route is inert for outbound traffic.
  # Worth surfacing precisely because it looks healthy in every other view.
  if [ "$nroute" -eq 0 ] && ip -br addr show "$i" 2>/dev/null | grep -q '[0-9]\{1,3\}\.[0-9]\{1,3\}'; then
    note "$i holds an address but has no route: it cannot originate outbound traffic"
  fi
done

sec update-pipeline
# The repo's whole promise is "always latest, never pinned", and that promise rests entirely
# on the updater timer actually firing. Nothing surfaced when it stopped: a 2026-09-26 audit
# found the box still running the updater script from e8df4f1 (three commits behind master)
# with no signal anywhere. The kernel itself was current, so the pipeline was working, but a
# silently dead timer would have looked exactly the same from outside.
#
# This section answers the question that actually matters: is the update path still running?
# It deliberately does NOT fetch anything from the network. A health report should not depend
# on GitHub being reachable, and it must never execute remote code to decide it is healthy.
if systemctl cat nuc16pro-kernel-updater.timer >/dev/null 2>&1; then
  tstate="$(systemctl is-enabled nuc16pro-kernel-updater.timer 2>/dev/null)/$(systemctl is-active nuc16pro-kernel-updater.timer 2>/dev/null)"
  note "updater timer: $tstate"
  case "$tstate" in
    enabled/active) ;;
    *) flag "updater timer is $tstate - the box will silently stop tracking upstream" ;;
  esac
  res="$(systemctl show -p Result --value nuc16pro-kernel-updater.service 2>/dev/null)"
  [ -n "$res" ] && note "last updater run result: $res"
  [ -n "$res" ] && [ "$res" != "success" ] && flag "last updater run result was '$res'"
fi
# Age of the last successful install. A pipeline that has not installed anything for weeks is
# either genuinely up to date or quietly broken; the tag plus its age lets a human tell which.
for f in /var/lib/nuc16pro-kernel-updater/last-installed-tag /var/lib/nuc16pro-kernel-updater/last-installed-scx-tag; do
  [ -r "$f" ] || continue
  tag="$(cat "$f" 2>/dev/null)"
  mt="$(stat -c %Y "$f" 2>/dev/null)"
  if [ -n "$mt" ]; then
    age=$(( ( $(date +%s) - mt ) / 86400 ))
    note "$(basename "$f"): $tag (${age}d ago)"
    # Age is REPORTED, never flagged. A first draft of this check warned at 30 days and
    # immediately cried wolf: the scx tag was 36 days old because sched-ext/scx had not cut
    # a release in 36 days, not because anything was broken. Staleness relative to upstream
    # is a question only the drift check can answer, and version-drift-check.yml already
    # answers it against the real upstream every 4 hours. Duplicating that here with a
    # calendar heuristic would produce exactly the kind of warning people learn to ignore.
    :
  else
    note "$(basename "$f"): $tag"
  fi
done
# Deployed updater identity. Reported, not asserted: the healthcheck has no trustworthy local
# copy of what master currently holds, so comparing here would either need the network or a
# stamp that can itself go stale. Printing the checksum lets a human or CI compare it against
# `md5sum scripts/nuc16pro-kernel-updater.sh` in the repo in one step.
if [ -r /usr/local/sbin/nuc16pro-kernel-updater.sh ]; then
  note "deployed updater: md5=$(md5sum /usr/local/sbin/nuc16pro-kernel-updater.sh 2>/dev/null | cut -d' ' -f1) mtime=$(date -d "@$(stat -c %Y /usr/local/sbin/nuc16pro-kernel-updater.sh)" +%Y-%m-%d 2>/dev/null)"
fi

echo "==== summary: warnings=$warn ===="
exit 0
HEALTHCHECK

install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-healthcheck.service <<'HC_SVC'
[Unit]
Description=NUC 16 Pro ServerMax post-boot health report (read-only; logs to journal)
After=multi-user.target docker.service scx_loader.service nuc16pro-scx-server.service
ConditionPathExists=/usr/local/sbin/nuc16pro-healthcheck

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nuc16pro-healthcheck
Nice=10
IOSchedulingClass=idle
HC_SVC

install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-healthcheck.timer <<'HC_TIMER'
[Unit]
Description=Run the NUC 16 Pro ServerMax health report post-boot and daily

[Timer]
OnBootSec=5min
OnCalendar=daily
Persistent=true
RandomizedDelaySec=45

[Install]
WantedBy=timers.target
HC_TIMER

systemctl daemon-reload
systemctl enable nuc16pro-healthcheck.timer || true
systemctl start nuc16pro-healthcheck.timer || true

msg "installing boot confirmation"
# A new kernel is booted once (grub-reboot, set at the end of this script) and becomes the GRUB
# default only after this timer, 3 minutes into that boot, sees it running with sshd up. If it
# never comes up, GRUB boots the old default and the tag lands in failed-tag. See the script.
install -Dm755 /dev/stdin /usr/local/sbin/nuc16pro-boot-confirm <<'BOOT_CONFIRM'
#!/usr/bin/env bash
# nuc16pro-boot-confirm: makes a newly installed kernel the GRUB default only after it has booted.
#
# The updater no longer points the GRUB default at a new kernel. It leaves the default on a
# kernel that is known to boot (the running one, or the distro kernel when the new package
# replaced the running one in place) and arms a one-shot boot of the new kernel with grub-reboot,
# recording "<tag> <kernel>" in boot-pending. This runs from a timer a few minutes into every
# boot:
#
#   - running the pending kernel and sshd is up: the kernel works, so it becomes the default.
#   - running anything else: the one-shot boot did not come up (a panic reboots after panic=10,
#     or someone power-cycled a hang) and GRUB fell back to the default. The tag is recorded in
#     failed-tag so the updater does not try it again; a newer release clears that.
#   - running the pending kernel but sshd never comes up: nothing is promoted, so the next
#     reboot returns to the old default. At the latest that is the daily 04:30
#     maintenance-reboot check (dockerapps), which reboots whenever boot-pending is older
#     than 20 minutes.
#
# Only local state is checked. An internet outage must not mark a working kernel as failed.
set -euo pipefail

STATE_DIR=/var/lib/nuc16pro-kernel-updater
PENDING="$STATE_DIR/boot-pending"
FAILED="$STATE_DIR/failed-tag"

[ -s "$PENDING" ] || exit 0
read -r tag kernel < "$PENDING" || true
if [ -z "${tag:-}" ] || [ -z "${kernel:-}" ]; then
  echo "boot-pending is malformed; removing it"
  rm -f "$PENDING"
  exit 0
fi

running="$(uname -r)"
if [ "$running" != "$kernel" ]; then
  echo "$tag ($kernel) was booted once and did not come up; this boot runs $running, which stays the default"
  echo "$tag" > "$FAILED"
  rm -f "$PENDING"
  exit 0
fi

# Ubuntu starts sshd from ssh.socket, so ssh.service is often inactive on a healthy box.
ok=0
for _ in $(seq 1 60); do
  if systemctl is-active --quiet ssh.socket || systemctl is-active --quiet ssh.service; then
    ok=1
    break
  fi
  sleep 10
done
if [ "$ok" != 1 ]; then
  echo "sshd is not running on $kernel after 10 minutes; leaving it unpromoted, the next reboot returns to the previous default"
  exit 1
fi

submenu="$(awk -F"'" '/submenu / {print $2; exit}' /boot/grub/grub.cfg || true)"
entry="$(awk -F"'" -v k="$kernel" '/menuentry / && index($0, k) {print $2; exit}' /boot/grub/grub.cfg || true)"
if [ -z "$entry" ]; then
  echo "no GRUB entry for $kernel; leaving the default alone"
  exit 1
fi
[ -n "$submenu" ] && entry="$submenu>$entry"

grub-set-default "$entry"
rm -f "$PENDING"
echo "$kernel ($tag) booted and sshd is up; it is now the GRUB default"
BOOT_CONFIRM

install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-boot-confirm.service <<'BC_SVC'
[Unit]
Description=Make a kernel booted once by the updater the GRUB default once it is up
After=multi-user.target ssh.socket ssh.service
ConditionPathExists=/var/lib/nuc16pro-kernel-updater/boot-pending

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nuc16pro-boot-confirm
BC_SVC

install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-boot-confirm.timer <<'BC_TIMER'
[Unit]
Description=Check a kernel booted once by the updater, 3 minutes into each boot

[Timer]
OnBootSec=3min
AccuracySec=10s

[Install]
WantedBy=timers.target
BC_TIMER

systemctl daemon-reload
systemctl enable nuc16pro-boot-confirm.timer || true

msg "installing RDP software-Vulkan workaround (Panther Lake Xe3)"
# gnome-remote-desktop's RDP --handover daemon SIGSEGVs inside the Intel Mesa Vulkan
# driver (libvulkan_intel.so) on Xe3 while setting up the PipeWire capture pipeline:
# auth succeeds, the session daemon dies, the client sees a black screen and drops.
# GRD 50 has no gsettings/env switch to disable its Vulkan stage, so force its Vulkan
# onto the software rasteriser (lavapipe). Applied only where g-r-d is installed.
if systemctl cat gnome-remote-desktop.service >/dev/null 2>&1; then
  install -Dm644 /dev/stdin /etc/systemd/system/gnome-remote-desktop.service.d/10-software-vulkan.conf <<'GRD_VK'
# Panther Lake (Xe3) workaround for GNOME Remote Desktop RDP.
#
# gnome-remote-desktop's per-session RDP daemon (gnome-remote-desktop-daemon
# --handover) SIGSEGVs inside the Intel Mesa Vulkan driver (libvulkan_intel.so)
# while building the PipeWire screen-capture pipeline on this Xe3 iGPU. The RDP
# client authenticates, the session daemon dies mid-startup, the client sees a
# black screen and is dropped. GRD 50 exposes no gsettings/env switch to disable
# its Vulkan colour-convert stage, so pin its Vulkan loader to the software
# rasteriser (lavapipe): the crashing Intel ICD is then never loaded by GRD.
#
# VA-API hardware transcode is unaffected - it uses the iHD driver via libva, a
# different stack from the Vulkan loader. Cost is CPU-side colour conversion; the
# H.264 encode stays on the GPU. Remove this drop-in (and the matching lines in
# /etc/environment) once Mesa ANV / kernel xe stabilise for Xe3, to regain
# GPU-accelerated conversion.
[Service]
Environment=VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json
Environment=VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json
GRD_VK
  # /etc/environment (pam_env) also carries it into the GDM-spawned handover session,
  # which runs under a GDM dynamic user rather than the system service's environment.
  for kv in \
    "VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json" \
    "VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json"; do
    grep -q "^${kv%%=*}=" /etc/environment 2>/dev/null || echo "$kv" >> /etc/environment
  done
  systemctl daemon-reload
  systemctl try-restart gnome-remote-desktop.service || true
else
  echo "gnome-remote-desktop not present; skipping RDP Vulkan workaround"
fi

msg "applying sysctl and udev"
sysctl --system       || true
udevadm control --reload-rules || true
udevadm trigger       || true
udevadm settle --timeout=30 || true

msg "configuring grub"

if grep -q '^GRUB_DEFAULT=' /etc/default/grub; then
  sed -i 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT=saved|' /etc/default/grub
else
  echo 'GRUB_DEFAULT=saved' >> /etc/default/grub
fi

if grep -q '^GRUB_SAVEDEFAULT=' /etc/default/grub; then
  sed -i 's|^GRUB_SAVEDEFAULT=.*|GRUB_SAVEDEFAULT=false|' /etc/default/grub
else
  echo 'GRUB_SAVEDEFAULT=false' >> /etc/default/grub
fi

# direct boot, no menu (hold Shift at power-on to show GRUB when needed)
for kv in "GRUB_TIMEOUT=0" "GRUB_TIMEOUT_STYLE=hidden"; do
  key="${kv%%=*}"
  if grep -q "^${key}=" /etc/default/grub; then
    sed -i "s|^${key}=.*|${kv}|" /etc/default/grub
  else
    echo "$kv" >> /etc/default/grub
  fi
done

# threadirqs: spread interrupts across P/E/LP-E cores for better I/O latency
# nvme_core.default_ps_max_latency_us=0: disable NVMe power states (Gen4/Gen5 max throughput)
# preempt=lazy: this PREEMPT_DYNAMIC build (CONFIG_PREEMPT base) exposes 'full' and
#   'lazy' as preempt modes; 'none'/'voluntary' are NOT built, so an earlier preempt=none
#   was rejected and the kernel ran 'full'. preempt=lazy IS honored (verified at cold
#   boot) and is the throughput-lean server pick: fair-class tasks run fuller slices
#   while RT-class threaded IRQs still preempt immediately (low latency). The sched_ext
#   scheduler (scx_bpfland) makes the real placement decisions regardless. Runtime-switchable
#   via /sys/kernel/debug/sched/preempt.
# mitigations=auto: keep CPU vulnerability mitigations on (box is internet-exposed).
# No i915.enable_guc=3: Panther Lake iGPU uses xe driver, not i915
# zswap.zpool dropped 2026-06-25: z3fold was removed from the kernel (gone by 7.x), so
# zswap.zpool=z3fold was inert - zswap silently fell back (live check showed zpool empty,
# z3fold module absent). Omitting it uses the compiled default zsmalloc, which has the best
# density anyway. zswap.zpool stays in the dedup list below so the stale z3fold token is
# stripped from any existing /etc/default/grub on the next update.
# tsc=reliable: skip the clocksource watchdog - TSC here is constant/nonstop/known-freq.
# nmi_watchdog=0: free the per-core perf counter the hard-lockup detector holds; a headless
#   server does not need NMI lockup detection. mitigations stays =auto (internet-exposed).
# splash is stripped below (not re-added): the plymouth splash starves multi-user.target on
#   this headless box, delaying the tuning oneshots.
# zswap.max_pool_percent raised 20 -> 30 (2026-08-23). Measured on this box: 12.77M zswap
# writeouts against 7.88M readins, i.e. pages are being pushed out and pulled straight back,
# which is what a pool that is too small to hold the working set looks like. At 20% of 30GB
# the compressed cache tops out around 6GB and overflow goes to disk swap on the LUKS root;
# 30% gives it ~9GB before it has to touch the encrypted device. The pool is a ceiling, not a
# reservation, so it costs nothing when the box is not under memory pressure. Kept at 30 and
# not higher because page cache on this media server is worth real money too.
# zswap.shrinker_enabled flipped 1 -> 0 (2026-11-13). The shrinker writes compressed pages
# back to disk under memory pressure, and this box is under permanent page-cache pressure, so
# it never stopped: in 11.6h of uptime zswpwb == pswpout == 5.37M pages (20GB onto the LUKS
# NVMe) with pool_limit_hit=0 and the pool at 484MB, 1.5% of RAM against a 30% ceiling, and
# 4.03M of those pages (15GB) were then faulted back in from disk. Every disk swap-out on the
# box was the shrinker evicting pages zswap had room to keep. With it off, writeback over a
# 240s window went from +5257 pages per 120s to exactly 0; zswap still writes back by LRU if
# the pool ever reaches max_pool_percent. The mm unit asserts the same value at runtime so it
# applies without waiting for a reboot.
# panic=10 (2026-12-04): reboot 10 s after a panic instead of hanging. kernel.panic was 0, so a
#   panic early in boot, before kdump-tools loads the crash kernel, stopped the box until someone
#   power-cycled it; now it reboots, and after a one-shot boot of a new kernel that means GRUB
#   falls back to the previous default (nuc16pro-boot-confirm). kdump still runs first when it
#   is loaded. panic_on_oops is already 1, so an oops now reboots too. A hang that never panics
#   is covered by the hardware watchdog (wdat_wdt, armed by systemd; see nuc16pro-watchdog.service).
GRUB_CMDLINE_ADD="threadirqs usbcore.autosuspend=-1 nvme_core.default_ps_max_latency_us=0 zswap.enabled=1 zswap.shrinker_enabled=0 zswap.compressor=zstd zswap.max_pool_percent=30 mitigations=auto intel_pstate=active preempt=lazy tsc=reliable nmi_watchdog=0 panic=10"

if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
  CURRENT="$(grep '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub | \
    sed -E 's/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"/\1/')"

  # Remove stale Lenovo/Tiger Lake params and any we're about to re-add. 'splash' is in the
  # list but NOT in GRUB_CMDLINE_ADD, so it is stripped and stays gone (headless plymouth fix).
  for param in i915.enable_guc threadirqs usbcore.autosuspend nvme_core.default_ps_max_latency_us \
               zswap.enabled zswap.shrinker_enabled zswap.compressor \
               zswap.max_pool_percent zswap.zpool rcutree.enable_rcu_lazy \
               mitigations intel_pstate preempt tsc nmi_watchdog panic splash; do
    CURRENT="$(echo "$CURRENT" | sed -E "s/(^| )${param}=[^ ]+//g; s/(^| )${param}( |$)/ /g")"
  done

  NEW="$(echo "$CURRENT $GRUB_CMDLINE_ADD" | xargs)"
  sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW\"|" \
    /etc/default/grub
else
  echo "GRUB_CMDLINE_LINUX_DEFAULT=\"$GRUB_CMDLINE_ADD\"" >> /etc/default/grub
fi

if [ -f /etc/initramfs-tools/modules ]; then
  grep -qxF "lz4" /etc/initramfs-tools/modules || echo "lz4" >> /etc/initramfs-tools/modules
  grep -qxF "asus_wmi" /etc/initramfs-tools/modules || echo "asus_wmi" >> /etc/initramfs-tools/modules
fi

purge_old_custom_kernels "$TAG_KVER"

msg "updating initramfs and grub"
# Rebuild only when something they are built from has changed since the last rebuild. This
# used to run unconditionally, so every daily no-op run regenerated the initramfs for every
# installed kernel and rewrote grub.cfg: about a minute of CPU and a 1.0-1.4GB memory peak
# (the unit's own accounting) on a box where RAM is the tightest resource, and a needless
# rewrite of the two files the next boot depends on. Package upgrades that affect the
# initramfs (cryptsetup, firmware, microcode) trigger their own rebuild through dpkg, so the
# inputs to watch here are the files this script edits and the set of installed kernels.
# The fingerprint is stored only after a successful rebuild, so a run that dies half way
# rebuilds on the next one. NUC16PRO_FORCE_REGEN=1 forces it.
BOOT_INPUTS_FILE="$STATE_DIR/boot-inputs.sha256"
BOOT_INPUTS_NOW="$(boot_inputs_fingerprint)"
TARGET_INITRD=""
for f in /boot/initrd.img-*"${TAG_KVER}"*cachyos*nuc16pro*; do
  if [ -s "$f" ]; then TARGET_INITRD="$f"; break; fi
done
if [ "$NEED_REBOOT_ONLY" -lt 2 ] || [ "${NUC16PRO_FORCE_REGEN:-0}" = 1 ] \
   || [ -z "$TARGET_INITRD" ] || [ ! -s /boot/grub/grub.cfg ] \
   || [ "$(cat "$BOOT_INPUTS_FILE" 2>/dev/null || true)" != "$BOOT_INPUTS_NOW" ]; then
  update-initramfs -u -k all
  update-grub
  echo "$BOOT_INPUTS_NOW" > "$BOOT_INPUTS_FILE"
else
  echo "boot inputs unchanged since the last rebuild, leaving the initramfs and grub.cfg alone"
fi

msg "setting grub default"

grub_entry_for() {
  local kernel="$1" submenu entry
  submenu="$(awk -F"'" '/submenu / {print $2; exit}' /boot/grub/grub.cfg || true)"
  # index() for fixed-string match - version dots are regex wildcards
  entry="$(awk -F"'" -v k="$kernel" '/menuentry / && index($0, k) {print $2; exit}' /boot/grub/grub.cfg || true)"
  [ -n "$entry" ] || return 1
  if [ -n "$submenu" ]; then printf '%s>%s\n' "$submenu" "$entry"; else printf '%s\n' "$entry"; fi
}

if [ "$NEED_REBOOT_ONLY" -eq 3 ]; then
  echo "${SKIP_REASON}; GRUB left as it is"
  grub-editenv list || true
else

ALL_TARGET_KERNELS="$(
  for k in /boot/vmlinuz-*cachyos*nuc16pro*servermax*; do
    if [ -e "$k" ]; then printf '%s\n' "${k#/boot/vmlinuz-}"; fi
  done | sort -V
)"

# Pick the kernel matching this release's version (TAG_KVER), not the highest
# sort order. An older RC left in /boot (e.g. 7.1.0-rc2) sorts ABOVE the newer
# stable target (7.1.0) under sort -V, so tail -n1 would wrongly select the RC
# and set GRUB to boot it. The first ascending-sorted entry containing TAG_KVER
# is the stable target (it sorts below its own -rc), matching the keep logic in
# purge_old_custom_kernels.
TARGET_KERNEL="$(printf '%s\n' "$ALL_TARGET_KERNELS" | grep -F "$TAG_KVER" | head -n1 || true)"

# Fallback: tag version not found verbatim in any vmlinuz name -> highest sort.
[ -z "${TARGET_KERNEL:-}" ] && TARGET_KERNEL="$(printf '%s\n' "$ALL_TARGET_KERNELS" | tail -n1)"

if [ -z "${TARGET_KERNEL:-}" ]; then
  echo "error: CachyOS kernel not found in /boot"
  ls -lh /boot/vmlinuz-* || true
  exit 1
fi

echo "target: $TARGET_KERNEL"

if ! GRUB_ENTRY="$(grub_entry_for "$TARGET_KERNEL")"; then
  echo "error: GRUB entry not found for $TARGET_KERNEL"
  awk -F"'" '/menuentry / {print $2}' /boot/grub/grub.cfg || true
  exit 1
fi

if [ "$NEED_REBOOT_ONLY" -eq 2 ]; then
  # Already running the target. While a one-shot boot of it awaits confirmation, the confirm
  # timer owns the default; otherwise (re)assert it.
  if [ -s "$BOOT_PENDING_FILE" ]; then
    echo "running $TARGET_KERNEL, confirmation pending; GRUB default left to nuc16pro-boot-confirm"
  else
    grub-set-default "$GRUB_ENTRY"
    echo "grub default: $GRUB_ENTRY"
  fi
else
  # About to reboot into the target. Boot it once, and keep the default on a kernel that is
  # known to boot: the running one, unless the new package just replaced it in place (same
  # version rebuild), in which case the newest other kernel, normally the distro's generic one.
  FALLBACK_KERNEL=""
  if [ "$CURRENT_KERNEL" != "$TARGET_KERNEL" ] && [ -e "/boot/vmlinuz-$CURRENT_KERNEL" ]; then
    FALLBACK_KERNEL="$CURRENT_KERNEL"
  else
    FALLBACK_KERNEL="$(
      for k in /boot/vmlinuz-*; do
        [ -e "$k" ] || continue
        v="${k#/boot/vmlinuz-}"
        [ "$v" = "$TARGET_KERNEL" ] || printf '%s\n' "$v"
      done | sort -V | tail -n1
    )"
  fi
  if [ -n "$FALLBACK_KERNEL" ] && FALLBACK_ENTRY="$(grub_entry_for "$FALLBACK_KERNEL")"; then
    grub-set-default "$FALLBACK_ENTRY"
    grub-reboot "$GRUB_ENTRY"
    echo "$TAG $TARGET_KERNEL" > "$BOOT_PENDING_FILE"
    echo "grub: booting $TARGET_KERNEL once; default stays $FALLBACK_KERNEL until it is confirmed"
  else
    grub-set-default "$GRUB_ENTRY"
    echo "warn: no other kernel to fall back to; $TARGET_KERNEL is the default with no fallback"
  fi
fi
grub-editenv list || true
fi

# A release that failed the provenance check is not installed, so it is not recorded: a
# same-version rebuild would otherwise read as installed next run and never be checked again.
[ "$PROVENANCE_FAILED" -eq 1 ] || echo "$TAG" > "$LAST_TAG_FILE"

msg "status"
dpkg -l | grep -iE 'cachyos|linux-image|linux-headers' || true
find /boot -maxdepth 1 \( -name '*cachyos*' -o -name 'vmlinuz*' -o -name 'initrd*' \) -exec ls -lh {} + 2>/dev/null || true

systemctl status nuc16pro-scx-server.service --no-pager -l | head -60 || true
systemctl status scx_loader.service --no-pager -l | head -30 2>/dev/null || true
[ -r /sys/kernel/sched_ext/state ] && echo "sched_ext: $(cat /sys/kernel/sched_ext/state)"

# RAPL power limits, read only. Nothing here writes them (BIOS owns PL1/PL2/Tau); they are
# printed so the limits in force are on record in every run's log.
if [ -d /sys/class/powercap/intel-rapl/intel-rapl:0 ]; then
  p=/sys/class/powercap/intel-rapl/intel-rapl:0
  echo "rapl pl1:   $(cat "$p/constraint_0_power_limit_uw")uW"
  echo "rapl pl2:   $(cat "$p/constraint_1_power_limit_uw")uW"
  echo "rapl tau1:  $(cat "$p/constraint_0_time_window_us")us"
  echo "rapl tau2:  $(cat "$p/constraint_1_time_window_us")us"
else
  echo "rapl:       sysfs not available (CONFIG_POWERCAP/INTEL_RAPL_CORE not loaded?)"
fi
[ -r /sys/firmware/acpi/platform_profile ] && echo "platform:   $(cat /sys/firmware/acpi/platform_profile)" || true

# Mode 3 skips the GRUB block, so TARGET_KERNEL is never set there; under set -u the status
# line used to end those runs with an unbound-variable error.
if [ "$NEED_REBOOT_ONLY" -eq 3 ]; then
  echo "release:    $TAG (not installed: ${SKIP_REASON})"
  echo "kernel:     $CURRENT_KERNEL (running)"
else
  echo "installed:  $TAG"
  echo "kernel:     $TARGET_KERNEL"
fi
echo "backup:     $BACKUP_DIR"
echo "log:        $LOG"

if [ "$NEED_REBOOT_ONLY" -eq 2 ]; then
  echo "already on target kernel, tuning applied, no reboot"
elif [ "$NEED_REBOOT_ONLY" -eq 3 ]; then
  echo "staying on $CURRENT_KERNEL (${SKIP_REASON}), tuning applied, no reboot"
else
  sync
  systemctl reboot
fi
