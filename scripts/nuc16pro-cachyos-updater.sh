#!/usr/bin/env bash
# nuc16pro-cachyos-updater.sh - install the NUC 16 Pro ServerMax kernel and tuning on CachyOS.
#
# Beta, for the planned move of the box from Ubuntu to CachyOS. It is the CachyOS counterpart of
# nuc16pro-kernel-updater.sh: the same tuning files (spliced in from modprobe.d/, sysctl.d/,
# udev/ and systemd/ by scripts/assemble-kernel-updater.sh), but the kernel comes as a pacman
# package from the arch-v* releases, and firmware, microcode and the sched_ext schedulers come
# from the CachyOS repositories, which already track upstream.
#
# What it does not do on its own: a full system upgrade (pacman -Syu). That stays the owner's
# call; set NUC16PRO_SYSUPGRADE=1 to run one first. Packages are installed with -S --needed and
# no -y, so it never does the partial upgrade Arch warns against.
#
# Tested in a KVM guest only (see docs/CACHYOS-BETA.md). Run as root.
set -euo pipefail

OWNER_REPO="${OWNER_REPO:-AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel}"
PKGBASE="linux-cachyos-nuc16pro"
STATE_DIR="/var/lib/nuc16pro-kernel-updater"
LOG_DIR="/var/log/nuc16pro-kernel-updater"
WORK_DIR="/var/cache/nuc16pro-kernel-updater"
LOCK_FILE="/run/nuc16pro-kernel-updater.lock"

# Kept identical to the Ubuntu updater's GRUB_CMDLINE_ADD; scripts/repo-audit.sh fails the build
# if the two drift apart.
CMDLINE_ADD="threadirqs usbcore.autosuspend=-1 nvme_core.default_ps_max_latency_us=0 zswap.enabled=1 zswap.shrinker_enabled=0 zswap.compressor=zstd zswap.max_pool_percent=30 mitigations=auto intel_pstate=active preempt=lazy tsc=reliable nmi_watchdog=0 panic=10"

[ "$(id -u)" -eq 0 ] || { echo "run as root"; exit 1; }
# shellcheck source=/dev/null  # the target system's file, not part of this repo
. /etc/os-release
case " ${ID:-} ${ID_LIKE:-} " in
  *" cachyos "*|*" arch "*) ;;
  *) echo "this is the CachyOS/Arch updater; this system is ${PRETTY_NAME:-unknown}"; exit 1 ;;
esac

mkdir -p "$STATE_DIR" "$LOG_DIR"
install -d -m 0700 -o root -g root "$WORK_DIR"
export LVM_SUPPRESS_FD_WARNINGS=1
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "another instance is already running"
  exit 0
fi
LOG="$LOG_DIR/install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

msg() { echo ":: $*"; }
fetch() { curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 20 --max-time 1800 "$@"; }
prune_keep_newest() {
  local dir="$1" keep="$2"
  [ -d "$dir" ] || return 0
  find "$dir" -mindepth 1 -maxdepth 1 -printf '%T@ %p\0' | sort -zrn | tail -zn +"$((keep + 1))" |
    cut -zd' ' -f2- | xargs -0r rm -rf --
}
# Install whichever of the named packages the configured repositories offer. One missing name
# must not abort the rest, the way a single unknown package fails a whole pacman transaction.
pkg_install() {
  local want=() p
  for p in "$@"; do
    if pacman -Si "$p" >/dev/null 2>&1; then want+=("$p"); else echo "  not in the repos: $p"; fi
  done
  [ "${#want[@]}" -eq 0 ] || pacman -S --needed --noconfirm "${want[@]}"
}
# Append a line to a config file, adding the newline the file may lack first (CachyOS ships
# /etc/default/limine without one, and a bare >> would glue the new line onto its last comment).
append_line() {
  if [ -s "$1" ] && [ -n "$(tail -c1 "$1")" ]; then echo >> "$1"; fi
  printf '%s
' "$2" >> "$1"
}
# Drop every key the new command line sets from an existing one, then append ours, so a rerun
# never stacks duplicates and an old value is replaced rather than shadowed.
merge_cmdline() {
  local cur="$1" p
  for p in $CMDLINE_ADD; do
    p="${p%%=*}"
    cur="$(printf ' %s ' "$cur" | sed -E "s/ ${p//./\\.}(=[^ ]*)? / /g")"
  done
  echo "$cur $CMDLINE_ADD" | xargs
}
# GRUB menu entry id (with its submenu id in front where it has one) of the first normal entry
# that boots /vmlinuz-<name> exactly, so linux-cachyos does not match linux-cachyos-nuc16pro.
# Fallback and recovery entries reset the id, so their linux lines never match.
grub_entry_id() {
  awk -v re="/vmlinuz-$1([ \t]|\$)" '
    /^submenu /  { match($0, /\$menuentry_id_option '"'"'[^'"'"']+/); sub_id = substr($0, RSTART + 22, RLENGTH - 22) }
    /^[ \t]*menuentry / {
      id = ""
      if (index($0, "fallback") == 0 && index($0, "recovery") == 0) {
        match($0, /\$menuentry_id_option '"'"'[^'"'"']+/); id = substr($0, RSTART + 22, RLENGTH - 22); top = ($0 ~ /^menuentry/)
      }
    }
    $0 ~ re && id != "" { print (top || sub_id == "" ? id : sub_id ">" id); exit }
  ' /boot/grub/grub.cfg
}
# Record a build armed for a one-shot boot for nuc16pro-boot-confirm: the release, the kernel
# release it boots as (its modules directory, which is what uname -r reports), and this boot's id.
arm_pending() {
  local krel
  krel="$(pacman -Qlq "$PKGBASE" | sed -n 's|^/usr/lib/modules/\([^/]*\)/vmlinuz$|\1|p' | head -1)"
  if [ -z "$krel" ]; then
    echo "warn: could not read the kernel release of $PKGBASE; it boots once but will not be promoted"
    return 0
  fi
  echo "$TAG $krel $BOOT_ID" > "$BOOT_PENDING_FILE"
}

# Provenance, as in the Ubuntu updater: SHA256SUMS ships beside the files it lists, so it proves a
# download was not damaged, not who built it. The packages are also attested by the workflow that
# built them (build-cachyos-pacman.yml); this checks that attestation against Sigstore's trust
# root, with the bundle from the public attestations API (no login). The pre-releases are
# published from beta/cachyos until the move and from master after it, so either ref passes.
# Anything that fails returns non-zero and the caller keeps what is installed; the next run tries
# again. NUC16PRO_VERIFY_PROVENANCE=0 skips the check for one manual run.
ATTEST_DIR="$STATE_DIR/attest"
verify_provenance() {
  local file="$1" workflow=build-cachyos-pacman.yml digest bundle ref
  if [ "${NUC16PRO_VERIFY_PROVENANCE:-1}" != 1 ]; then
    echo "provenance: check skipped for $(basename "$file") (NUC16PRO_VERIFY_PROVENANCE=0)"
    return 0
  fi
  if ! gh attestation verify --help >/dev/null 2>&1; then
    echo "warn: provenance: gh with 'attestation verify' is not installed (pacman -S github-cli)"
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
  for ref in refs/heads/master refs/heads/beta/cachyos; do
    if env -u GH_TOKEN -u GITHUB_TOKEN HOME="$ATTEST_DIR" GH_CONFIG_DIR="$ATTEST_DIR/gh" \
         gh attestation verify "$file" --bundle "$bundle" --repo "$OWNER_REPO" \
         --signer-workflow "$OWNER_REPO/.github/workflows/$workflow" \
         --source-ref "$ref" >/dev/null 2>&1; then
      rm -f "$bundle"
      echo "provenance: $(basename "$file") built by $workflow on ${ref#refs/heads/}"
      return 0
    fi
  done
  echo "warn: provenance: $(basename "$file") is not attested by $workflow on master or beta/cachyos"
  rm -f "$bundle"
  return 1
}

msg "nuc16pro CachyOS updater"
echo "system: ${PRETTY_NAME:-unknown}, running $(uname -r)"

if [ "${NUC16PRO_SYSUPGRADE:-0}" = 1 ]; then
  msg "full system upgrade (NUC16PRO_SYSUPGRADE=1)"
  pacman -Syu --noconfirm
fi

msg "ensuring tools, firmware, microcode and schedulers"
# linux-firmware, intel-ucode and wireless-regdb from the repos replace the Ubuntu build's
# firmware overlay: Arch packages them from the upstream tags within days. scx-scheds carries the
# schedulers; scx_loader and scxctl ship either in it or in scx-tools, depending on the snapshot.
pkg_install curl jq zstd ethtool lm_sensors smartmontools nvme-cli github-cli \
  linux-firmware intel-ucode wireless-regdb scx-scheds scx-tools
# Hardware transcode userspace (iHD VA-API, oneVPL) and lavapipe for the RDP workaround below.
pkg_install intel-media-driver vpl-gpu-rt libva-utils vulkan-swrast \
  || echo "warn: media packages not installed, continuing"

LAST_TAG_FILE="$STATE_DIR/last-installed-tag"
LAST_TAG="$(cat "$LAST_TAG_FILE" 2>/dev/null || true)"
if [ -n "${NUC16PRO_LOCAL_PKGS:-}" ]; then
  # Install from a directory holding the packages and SHA256SUMS (a downloaded workflow artifact,
  # or a machine without GitHub access) instead of the latest release.
  msg "using local packages from $NUC16PRO_LOCAL_PKGS"
  [ -f "$NUC16PRO_LOCAL_PKGS/SHA256SUMS" ] || { echo "no SHA256SUMS in $NUC16PRO_LOCAL_PKGS"; exit 1; }
  rm -rf "$WORK_DIR/pkg" && cp -R "$NUC16PRO_LOCAL_PKGS" "$WORK_DIR/pkg"
  TAG="local-$(sha256sum "$WORK_DIR/pkg/SHA256SUMS" | cut -c1-12)"
  LAST_TAG=""
else
  msg "fetching the latest CachyOS kernel release"
  fetch "https://api.github.com/repos/${OWNER_REPO}/releases?per_page=100" > "$WORK_DIR/releases.json"
  # arch-v* only: the v*, scx-* and fw-* streams in the same repository are the Ubuntu packages.
  # Newest by published_at, never .[0]: GitHub orders this list by the tagged commit's date, and
  # releases built from one commit tie and are then listed by tag name (TUNING-FINDINGS 27).
  jq '[.[] | select(.tag_name | startswith("arch-v"))] | max_by(.published_at)' "$WORK_DIR/releases.json" > "$WORK_DIR/release.json"
  TAG="$(jq -r '.tag_name // empty' "$WORK_DIR/release.json")"
  [ -n "$TAG" ] || { echo "no arch-v* release in ${OWNER_REPO} yet"; exit 1; }
  [[ "$TAG" =~ ^arch-v[0-9A-Za-z.+_-]+$ ]] || { echo "unexpected tag '$TAG'"; exit 1; }
fi
echo "latest: $TAG (installed: ${LAST_TAG:-none})"

# Boot fallback state, shared with nuc16pro-boot-confirm. boot-pending is
# "<tag> <kernel release> <boot id>" for a build armed for a one-shot boot; failed-tag names a
# release whose kernel did not come up; provenance-failed names one that failed verify_provenance.
# The boot id matters here: this updater does not reboot, so a pending build only counts as failed
# once the machine has rebooted without coming up on it. The confirm timer normally settles this
# at boot; it is repeated here in case it did not run.
BOOT_PENDING_FILE="$STATE_DIR/boot-pending"
FAILED_TAG_FILE="$STATE_DIR/failed-tag"
PROVENANCE_FAILED_FILE="$STATE_DIR/provenance-failed"
BOOT_ID="$(cat /proc/sys/kernel/random/boot_id)"
ARM_ONESHOT=0
SKIP_KERNEL=0
if [ -s "$BOOT_PENDING_FILE" ]; then
  read -r PENDING_TAG PENDING_KERNEL PENDING_BOOT < "$BOOT_PENDING_FILE" || true
  if [ -n "${PENDING_KERNEL:-}" ] && [ "${PENDING_BOOT:-}" != "$BOOT_ID" ] && [ "$(uname -r)" != "$PENDING_KERNEL" ]; then
    echo "warn: $PENDING_TAG ($PENDING_KERNEL) was booted once and did not come up"
    echo "$PENDING_TAG" > "$FAILED_TAG_FILE"
    rm -f "$BOOT_PENDING_FILE"
  fi
fi
# A failed release is not installed again; a newer one clears the mark (rm failed-tag retries).
if [ -s "$FAILED_TAG_FILE" ] && [ "$(cat "$FAILED_TAG_FILE")" = "$TAG" ]; then
  echo "warn: $TAG did not boot here before; staying on $(uname -r) (rm $FAILED_TAG_FILE to retry it)"
  SKIP_KERNEL=1
elif [ -s "$FAILED_TAG_FILE" ]; then
  echo "a newer release than $(cat "$FAILED_TAG_FILE") (which failed to boot) is out; trying $TAG"
  rm -f "$FAILED_TAG_FILE"
fi
if [ -s "$PROVENANCE_FAILED_FILE" ] && [ "$(cat "$PROVENANCE_FAILED_FILE")" != "$TAG" ]; then
  rm -f "$PROVENANCE_FAILED_FILE"
fi

INSTALLED_VER="$(pacman -Q "$PKGBASE" 2>/dev/null | awk '{print $2}' || true)"
NEED_REBOOT=0
if [ "$SKIP_KERNEL" = 1 ]; then
  :
elif [ "$TAG" != "$LAST_TAG" ] || [ -z "$INSTALLED_VER" ]; then
  if [ -z "${NUC16PRO_LOCAL_PKGS:-}" ]; then
    rm -rf "$WORK_DIR/pkg" && mkdir -p "$WORK_DIR/pkg"
    ( cd "$WORK_DIR/pkg"
      jq -r '.assets[] | select(.name | test("\\.pkg\\.tar\\.zst$|^SHA256SUMS$|^BUILD_MANIFEST$")) | .browser_download_url' \
        "$WORK_DIR/release.json" | while read -r url; do fetch -O "$url"; done
    )
  fi
  ( cd "$WORK_DIR/pkg" && sha256sum --strict -c SHA256SUMS )
  mapfile -t PKGS < <(find "$WORK_DIR/pkg" -maxdepth 1 -name "${PKGBASE}-*.pkg.tar.zst" ! -name '*-dbg-*' | sort)
  [ "${#PKGS[@]}" -gt 0 ] || { echo "release $TAG has no ${PKGBASE} packages"; exit 1; }
  # Fail closed, but only for the kernel: the tuning, schedulers and health check below still
  # run, the tag is not recorded as installed, and the next run checks it again. Local packages
  # (a workflow artifact) are not published, so they carry no attestation to check.
  PROV_OK=1
  if [ -n "${NUC16PRO_LOCAL_PKGS:-}" ]; then
    echo "provenance: not checked for local packages from $NUC16PRO_LOCAL_PKGS"
  else
    for p in "${PKGS[@]}"; do
      verify_provenance "$p" || { PROV_OK=0; break; }
    done
  fi
  if [ "$PROV_OK" = 0 ]; then
    echo "error: $TAG failed the provenance check; kernel not installed, the next run retries"
    echo "$TAG" > "$PROVENANCE_FAILED_FILE"
  else
    rm -f "$PROVENANCE_FAILED_FILE"
    # -U on a package with the same name replaces the previous build; the repository's own
    # linux-cachyos stays installed beside it as the fallback boot entry.
    # The package version is CachyOS's pkgver-pkgrel, which a rebuild of the same CachyOS version
    # (new extra patches, a config fix) keeps, so neither --needed nor a version compare can tell
    # two builds apart. The kernel package's build date can: install, without --needed, unless
    # the release's package is the very build already installed (a rerun from the same directory).
    KPKG="$(printf '%s\n' "${PKGS[@]}" | grep -v -- "/${PKGBASE}-headers-" | head -1)"
    WANT_BUILD="$(LC_ALL=C pacman -Qip "$KPKG" | sed -n 's/^Build Date *: //p')"
    HAVE_BUILD="$(LC_ALL=C pacman -Qi "$PKGBASE" 2>/dev/null | sed -n 's/^Build Date *: //p' || true)"
    if [ -n "$WANT_BUILD" ] && [ "$WANT_BUILD" = "$HAVE_BUILD" ]; then
      echo "the kernel from $TAG is already installed (built $HAVE_BUILD)"
    else
      pacman -U --noconfirm "${PKGS[@]}"
      NEED_REBOOT=1
      ARM_ONESHOT=1
    fi
    echo "$TAG" > "$LAST_TAG_FILE"
  fi
else
  echo "kernel already at $TAG ($INSTALLED_VER)"
  NEED_REBOOT=0
fi

msg "system tuning"
BACKUP_DIR="$STATE_DIR/backups/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
for f in /etc/default/grub /etc/default/limine /etc/sdboot-manage.conf /etc/kernel/cmdline; do
  [ -f "$f" ] && cp -a "$f" "$BACKUP_DIR/" || true
done
prune_keep_newest "$STATE_DIR/backups" 30
prune_keep_newest "$LOG_DIR" 60

install -Dm644 /dev/stdin /etc/modprobe.d/xe-nuc16pro.conf <<'MODPROBE'
# Intel Xe3 LP (Panther Lake, device 0xB0A0): xe driver
# GuC firmware submission is enabled by default in xe; no options needed.
# i915 is kept as fallback module but Panther Lake iGPU will bind to xe at boot.
MODPROBE

install -Dm644 /dev/stdin /etc/modprobe.d/nuc16pro-wifi.conf <<'MODPROBE_WIFI'
options iwlwifi power_save=0
# The BE211 runs under the iwlmld op mode on 7.x kernels; iwlmvm is not loaded for it, so its
# power_scheme option alone never applied. Both are kept for older kernels that bind iwlmvm.
options iwlmld power_scheme=1
options iwlmvm power_scheme=1
MODPROBE_WIFI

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

install -Dm644 /dev/stdin /etc/udev/rules.d/60-nuc16pro-ioschedulers.rules <<'UDEV'
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
ACTION=="add|change", KERNEL=="sd[a-z]|mmcblk[0-9]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="adios", ATTR{queue/rq_affinity}="2"
ACTION=="add|change", KERNEL=="nvme[0-9]n[0-9]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="adios", ATTR{queue/rq_affinity}="2"
UDEV

install -Dm644 /dev/stdin /etc/modules-load.d/nuc16pro-adios.conf <<'MODLOAD'
# adios I/O scheduler. Built in since config/servermax.config set CONFIG_MQ_IOSCHED_ADIOS=y, so
# this line is a safety net for a kernel that builds it as a module: that module lacks the
# "<name>-iosched" autoload alias bfq has, so the udev rule's queue/scheduler write
# (60-nuc16pro-ioschedulers.rules) would no-op until adios is loaded, leaving SSD/NVMe on
# mq-deadline/none.
adios
MODLOAD

# CachyOS ships its own udev I/O scheduler rules and, on desktop installs, power-profiles-daemon.
# Ours must be the single owner of EPP and of the I/O schedulers, as on Ubuntu, so the daemon is
# masked (systemctl unmask reverses it) and CachyOS's rule is overridden by name. ananicy-cpp is
# left alone: nothing here has measured it against the sched_ext scheduler.
systemctl mask --now power-profiles-daemon.service 2>/dev/null || true
if [ -f /usr/lib/udev/rules.d/60-ioschedulers.rules ]; then
  ln -sf /dev/null /etc/udev/rules.d/60-ioschedulers.rules
fi

# cachyos-settings swaps to zram and its 30-zram.rules writes N to zswap's enabled flag as soon
# as zram0 comes up (seen in the VM test: the kernel loaded zswap from the command line, then it
# read N). The box's memory tuning is measured on zswap in front of disk swap, never on zram, so
# keep zswap: an empty /etc/systemd/zram-generator.conf overrides the packaged one and creates no
# zram device, and the rule is masked by name. Both apply from the next boot; deleting the two
# files restores CachyOS's default.
if [ -f /usr/lib/systemd/zram-generator.conf ] && [ ! -s /etc/systemd/zram-generator.conf ]; then
  install -Dm644 /dev/null /etc/systemd/zram-generator.conf
fi
if [ -f /usr/lib/udev/rules.d/30-zram.rules ]; then
  ln -sf /dev/null /etc/udev/rules.d/30-zram.rules
fi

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
for u in nuc16pro-servermax-cpupower nuc16pro-servermax-power nuc16pro-servermax-mm; do
  systemctl enable "$u.service" || true
  # restart, not just enable: an active RemainAfterExit oneshot does not re-run on its own
  systemctl restart "$u.service" || true
done

# dm-crypt workqueue bypass, auto-detected from whatever crypttab holds (see the Ubuntu updater
# for the reasoning). mkinitcpio reads crypttab at boot through the sd-encrypt hook, so the
# initramfs is rebuilt when an entry changes.
if [ -f /etc/crypttab ] && command -v cryptsetup >/dev/null 2>&1; then
  CRYPTTAB_CHANGED=0
  cp -n /etc/crypttab /etc/crypttab.nuc16pro-servermax.bak 2>/dev/null || true
  # Loop over a snapshot: the sed below rewrites the file the loop would otherwise be reading.
  CRYPTTAB_SNAPSHOT="$(cat /etc/crypttab)"
  while read -r CT_NAME _ _ CT_OPTS; do
    case "$CT_NAME" in ''|\#*) continue ;; esac
    [ -n "$CT_OPTS" ] || continue
    case "$CT_OPTS" in *no-read-workqueue*) continue ;; esac
    sed -i "s|^\([[:space:]]*${CT_NAME}[[:space:]].*\)\$|\1,no-read-workqueue,no-write-workqueue|" /etc/crypttab
    CRYPTTAB_CHANGED=1
    echo "dm-crypt: $CT_NAME picks up no_read/no_write_workqueue on next boot"
  done <<< "$CRYPTTAB_SNAPSHOT"
  [ "$CRYPTTAB_CHANGED" = 1 ] && mkinitcpio -P >/dev/null 2>&1 || true
fi

# Docker log rotation and live-restore, merged into any existing daemon.json, dockerd not restarted.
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

msg "configuring sched_ext server mode"
# Same order as on Ubuntu: scx_loader with scx_bpfland -s 20000 in Server mode first, and the
# direct unit with the ENOMEM-retrying wrapper (scx_bpfland -s 20000, then the cosmos,
# bpfland and lavd fallbacks) when scx_loader is missing, does not start, or starts without
# attaching a scheduler (TUNING-FINDINGS section 25).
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

# scx_loader stays active when its scheduler fails to load, so check sched_ext itself and
# hand over to the direct unit when nothing attached.
scx_attached_within() {  # scx_attached_within <seconds>
  n=0
  while [ "$n" -lt "$1" ]; do
    [ "$(cat /sys/kernel/sched_ext/state 2>/dev/null)" = enabled ] && return 0
    sleep 1
    n=$((n + 1))
  done
  return 1
}

systemctl daemon-reload
if systemctl cat scx_loader.service >/dev/null 2>&1; then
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
  mkdir -p /etc/scx_loader
  # Flags pinned here so a nightly scx build cannot change them unmeasured.
  SCX_CFG='default_sched = "scx_bpfland"
default_mode  = "Server"

[scheds.scx_bpfland]
server_mode = ["-s", "20000"]'
  SCX_CFG_CHANGED=0
  if [ "$(cat /etc/scx_loader/config.toml 2>/dev/null)" != "$SCX_CFG" ]; then
    printf '%s\n' "$SCX_CFG" > /etc/scx_loader/config.toml
    SCX_CFG_CHANGED=1
  fi
  systemctl daemon-reload
  systemctl stop nuc16pro-scx-server.service 2>/dev/null || true
  if systemctl enable --now scx_loader.service && systemctl is-active --quiet scx_loader.service; then
    systemctl disable nuc16pro-scx-server.service 2>/dev/null || true
    # enable --now leaves a running loader on its old scheduler; a changed default needs a restart.
    [ "$SCX_CFG_CHANGED" -eq 1 ] && { systemctl restart scx_loader.service || true; }
    if scx_attached_within 20; then
      echo "scx_loader active, sched_ext: $(cat /sys/kernel/sched_ext/root/ops 2>/dev/null)"
    else
      echo "warn: scx_loader is up but no scheduler attached within 20s; using the direct scx service"
      systemctl disable --now scx_loader.service 2>/dev/null || true
      systemctl enable --now nuc16pro-scx-server.service || true
    fi
  else
    echo "warn: scx_loader.service failed to start; using the direct scx service"
    systemctl enable --now nuc16pro-scx-server.service || true
  fi
else
  systemctl enable --now nuc16pro-scx-server.service || true
fi

msg "installing post-boot health-check"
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
systemctl enable --now nuc16pro-healthcheck.timer || true

msg "installing boot confirmation"
# Promotes a build booted once to the boot default after it comes up (see the script).
install -Dm755 /dev/stdin /usr/local/sbin/nuc16pro-boot-confirm <<'BOOT_CONFIRM'
#!/usr/bin/env bash
# nuc16pro-boot-confirm (CachyOS): makes a newly installed linux-cachyos-nuc16pro the boot default
# only after it has booted. The CachyOS counterpart of scripts/nuc16pro-boot-confirm.sh.
#
# When nuc16pro-cachyos-updater.sh installs a new build it leaves the default on the CachyOS
# repository kernel (linux-cachyos, always installed beside ours) and arms a one-shot boot of ours:
# grub-reboot for GRUB, bootctl set-oneshot for systemd-boot. It records
# "<tag> <kernel release> <boot id>" in boot-pending. Unlike the Ubuntu updater it does not reboot
# by itself, so the boot id says whether a reboot has happened since the one-shot was armed. This
# runs from a timer a few minutes into every boot:
#
#   - same boot as the arming: nothing to judge yet.
#   - running the pending kernel and sshd is up: it works, so it becomes the default.
#   - running anything else: the one-shot boot did not come up (a panic reboots after panic=10,
#     the hardware watchdog resets a hang) and the loader fell back to the default. The tag goes
#     into failed-tag, so the updater does not install it again; a newer release clears that.
#   - running the pending kernel but sshd never comes up: nothing is promoted, so the next
#     reboot returns to the repository kernel.
#
# Only local state is checked. An internet outage must not mark a working kernel as failed.
set -euo pipefail

PKGBASE=linux-cachyos-nuc16pro
STATE_DIR=/var/lib/nuc16pro-kernel-updater
PENDING="$STATE_DIR/boot-pending"
FAILED="$STATE_DIR/failed-tag"

[ -s "$PENDING" ] || exit 0
read -r tag kernel armed_boot < "$PENDING" || true
if [ -z "${tag:-}" ] || [ -z "${kernel:-}" ]; then
  echo "boot-pending is malformed; removing it"
  rm -f "$PENDING"
  exit 0
fi

if [ -n "${armed_boot:-}" ] && [ "$armed_boot" = "$(cat /proc/sys/kernel/random/boot_id)" ]; then
  echo "$tag ($kernel) is armed for the next boot; no reboot yet"
  exit 0
fi

running="$(uname -r)"
if [ "$running" != "$kernel" ]; then
  echo "$tag ($kernel) was booted once and did not come up; this boot runs $running, which stays the default"
  echo "$tag" > "$FAILED"
  rm -f "$PENDING"
  exit 0
fi

# Arch names the unit sshd; it can be socket-activated too.
ok=0
for _ in $(seq 1 60); do
  for u in sshd.service sshd.socket ssh.service ssh.socket; do
    if systemctl is-active --quiet "$u"; then ok=1; break 2; fi
  done
  sleep 10
done
if [ "$ok" != 1 ]; then
  echo "sshd is not running on $kernel after 10 minutes; leaving it unpromoted, the next reboot returns to the previous default"
  exit 1
fi

if [ -f /etc/default/grub ] && command -v grub-set-default >/dev/null 2>&1 && [ -s /boot/grub/grub.cfg ]; then
  # Same entry-id lookup as the updater: the first non-fallback, non-recovery menuentry whose
  # linux line names our kernel image, with its submenu id in front where it has one.
  entry="$(awk -v k="vmlinuz-$PKGBASE" '
    /^submenu /  { match($0, /\$menuentry_id_option '"'"'[^'"'"']+/); sub_id = substr($0, RSTART + 22, RLENGTH - 22) }
    /^[ \t]*menuentry / && index($0, "fallback") == 0 && index($0, "recovery") == 0 { match($0, /\$menuentry_id_option '"'"'[^'"'"']+/); id = substr($0, RSTART + 22, RLENGTH - 22); top = ($0 ~ /^menuentry/) }
    index($0, k) && id != "" { print (top || sub_id == "" ? id : sub_id ">" id); exit }
  ' /boot/grub/grub.cfg)"
  [ -n "$entry" ] || { echo "no GRUB entry for $PKGBASE; leaving the default alone"; exit 1; }
  grub-set-default "$entry"
elif command -v bootctl >/dev/null 2>&1 && [ -f "$(bootctl --print-boot-path 2>/dev/null)/loader/entries/$PKGBASE.conf" ]; then
  bootctl set-default "$PKGBASE.conf"
else
  echo "no GRUB or systemd-boot entry for $PKGBASE; leaving the default alone"
  exit 1
fi
rm -f "$PENDING"
echo "$kernel ($tag) booted and sshd is up; it is now the boot default"
BOOT_CONFIRM
install -Dm644 /dev/stdin /etc/systemd/system/nuc16pro-boot-confirm.service <<'BC_SVC'
[Unit]
Description=Make a kernel booted once by the updater the boot default once it is up
After=multi-user.target sshd.socket sshd.service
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

msg "hardware watchdog"
# Same as the Ubuntu updater: wdat_wdt from the board's ACPI WDAT table, loaded by name early in
# boot and fed by systemd (2 min timeout), so a hang that never panics resets the board and, after
# a one-shot boot, comes up on the repository kernel.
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
systemctl enable nuc16pro-boot-confirm.timer nuc16pro-watchdog.service || true
systemctl start nuc16pro-boot-confirm.timer || true
systemctl start nuc16pro-watchdog.service || echo "warn: wdat_wdt did not load; no hardware watchdog"

msg "RDP software-Vulkan workaround (Panther Lake Xe3)"
if systemctl cat gnome-remote-desktop.service >/dev/null 2>&1; then
  # Arch names the lavapipe ICD by architecture (lvp_icd.x86_64.json), Ubuntu does not.
  LVP_ICD="$(find /usr/share/vulkan/icd.d -maxdepth 1 -name 'lvp_icd*.json' 2>/dev/null | head -1)"
  if [ -n "$LVP_ICD" ]; then
    install -Dm644 /dev/stdin /etc/systemd/system/gnome-remote-desktop.service.d/10-software-vulkan.conf <<GRD_VK
[Service]
Environment=VK_DRIVER_FILES=$LVP_ICD
Environment=VK_ICD_FILENAMES=$LVP_ICD
GRD_VK
    for kv in "VK_DRIVER_FILES=$LVP_ICD" "VK_ICD_FILENAMES=$LVP_ICD"; do
      grep -q "^${kv%%=*}=" /etc/environment 2>/dev/null || append_line /etc/environment "$kv"
    done
    systemctl daemon-reload
    systemctl try-restart gnome-remote-desktop.service || true
  else
    echo "warn: no lavapipe ICD found (install vulkan-swrast); RDP workaround skipped"
  fi
else
  echo "gnome-remote-desktop not present; skipping"
fi

msg "applying sysctl and udev"
sysctl --system >/dev/null || true
udevadm control --reload-rules || true
udevadm trigger || true
udevadm settle --timeout=30 || true

msg "kernel command line and boot entry"
# CachyOS installs one of three bootloaders. Each keeps the command line in its own file; the
# kernel's mkinitcpio hook has already written /boot/vmlinuz-$PKGBASE and its initramfs.
if [ -f /etc/default/limine ] && command -v limine-update >/dev/null 2>&1; then
  # limine-entry-tool: KERNEL_CMDLINE[default] applies to every kernel it generates entries for.
  # A CachyOS install can split it over several lines, "=" setting and "+=" appending, quoted or
  # not, with root= on one of them. Rebuild the whole value in that order, merge ours into it, and
  # write it back as one "=" line so nothing (root= least of all) is lost.
  CUR="$(awk '
    /^KERNEL_CMDLINE\[default\][+]?=/ {
      v = $0; add = (v ~ /^KERNEL_CMDLINE\[default\][+]=/)
      sub(/^KERNEL_CMDLINE\[default\][+]?=/, "", v); gsub(/^"|"$/, "", v)
      cur = add ? cur " " v : v
    }
    END { print cur }' /etc/default/limine)"
  # Nothing configured yet: start from the running kernel's own root= and options.
  [ -n "${CUR// /}" ] || CUR="$(tr ' ' '\n' < /proc/cmdline | grep -vE '^(BOOT_IMAGE|initrd)=' | tr '\n' ' ')"
  NEW="$(merge_cmdline "$CUR")"
  sed -i '/^KERNEL_CMDLINE\[default\]/d' /etc/default/limine
  append_line /etc/default/limine "KERNEL_CMDLINE[default]=\"$NEW\""
  # limine boots the OS's first kernel entry by default, and BOOT_ORDER sets the kernel order
  # (CachyOS ships "*, *fallback, Snapshots", so ours was first only by luck). Put ours in front.
  BO="$(sed -n 's/^BOOT_ORDER="\(.*\)"$/\1/p' /etc/default/limine | tail -1)"
  case "$BO" in
    "$PKGBASE,"*) ;;
    "") append_line /etc/default/limine "BOOT_ORDER=\"$PKGBASE, *, *fallback, Snapshots\"" ;;
    *) sed -i "s|^BOOT_ORDER=\".*\"$|BOOT_ORDER=\"$PKGBASE, $BO\"|" /etc/default/limine ;;
  esac
  limine-update
  echo "limine: entries regenerated"
  # No boot fallback here yet: our entry is first in BOOT_ORDER, so it is the default as soon as
  # it is installed. Limine does honour a Boot Loader Interface one-shot (LoaderEntryOneShot), but
  # that path has not been tried on a CachyOS limine install, so it is not armed blind.
  [ "$ARM_ONESHOT" = 1 ] && echo "warn: limine: no boot fallback; $PKGBASE boots by default from the next boot on"
elif [ -f /etc/sdboot-manage.conf ] && command -v sdboot-manage >/dev/null 2>&1; then
  CUR="$(sed -n 's/^LINUX_OPTIONS="\(.*\)"$/\1/p' /etc/sdboot-manage.conf | tail -1)"
  NEW="$(merge_cmdline "$CUR")"
  if grep -q '^LINUX_OPTIONS=' /etc/sdboot-manage.conf; then
    sed -i "s|^LINUX_OPTIONS=.*|LINUX_OPTIONS=\"$NEW\"|" /etc/sdboot-manage.conf
  else
    append_line /etc/sdboot-manage.conf "LINUX_OPTIONS=\"$NEW\""
  fi
  sdboot-manage gen
  echo "systemd-boot: entries regenerated"
  # systemd-boot otherwise picks the default by its own sort of the entry names. A newly installed
  # build boots once (set-oneshot) with the repository kernel as the default; the confirm timer
  # makes ours the default once it is up.
  ENTRIES="$(bootctl --print-boot-path 2>/dev/null)/loader/entries"
  if [ ! -f "$ENTRIES/$PKGBASE.conf" ]; then
    echo "warn: no systemd-boot entry $PKGBASE.conf found; default left as it was"
  elif [ "$ARM_ONESHOT" = 1 ] && [ -f "$ENTRIES/linux-cachyos.conf" ]; then
    bootctl set-default linux-cachyos.conf
    bootctl set-oneshot "$PKGBASE.conf"
    arm_pending
    echo "systemd-boot: booting $PKGBASE once; default stays linux-cachyos.conf until it is confirmed"
  elif [ "$ARM_ONESHOT" = 1 ]; then
    bootctl set-default "$PKGBASE.conf"
    echo "warn: no linux-cachyos.conf to fall back to; $PKGBASE.conf is the default with no fallback"
  elif [ -s "$BOOT_PENDING_FILE" ] || [ -s "$FAILED_TAG_FILE" ]; then
    echo "systemd-boot: default left as it is (a build awaits confirmation, or the last one failed)"
  else
    bootctl set-default "$PKGBASE.conf" && echo "systemd-boot default: $PKGBASE.conf"
  fi
elif [ -f /etc/default/grub ] && command -v grub-mkconfig >/dev/null 2>&1; then
  CUR="$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"$/\1/p' /etc/default/grub | tail -1)"
  NEW="$(merge_cmdline "$CUR")"
  if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
    sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW\"|" /etc/default/grub
  else
    append_line /etc/default/grub "GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW\""
  fi
  # Boot our kernel by default: GRUB_DEFAULT=saved plus grub-set-default on its menu entry id.
  if grep -q '^GRUB_DEFAULT=' /etc/default/grub; then
    sed -i 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT=saved|' /etc/default/grub
  else
    append_line /etc/default/grub 'GRUB_DEFAULT=saved'
  fi
  grub-mkconfig -o /boot/grub/grub.cfg
  ENTRY="$(grub_entry_id "$PKGBASE")"
  REPO_ENTRY="$(grub_entry_id linux-cachyos)"
  # A newly installed build boots once (grub-reboot) with the repository kernel as the default;
  # the confirm timer makes ours the default once it is up.
  if [ -z "$ENTRY" ]; then
    echo "warn: no grub entry for vmlinuz-$PKGBASE found; default left as it was"
  elif [ "$ARM_ONESHOT" = 1 ] && [ -n "$REPO_ENTRY" ]; then
    grub-set-default "$REPO_ENTRY"
    grub-reboot "$ENTRY"
    arm_pending
    echo "grub: booting $PKGBASE once; default stays the repository kernel until it is confirmed"
  elif [ "$ARM_ONESHOT" = 1 ]; then
    grub-set-default "$ENTRY"
    echo "warn: no repository kernel entry to fall back to; $PKGBASE is the default with no fallback"
  elif [ -s "$BOOT_PENDING_FILE" ] || [ -s "$FAILED_TAG_FILE" ]; then
    echo "grub: default left as it is (a build awaits confirmation, or the last one failed)"
  else
    grub-set-default "$ENTRY" && echo "grub default: $ENTRY"
  fi
else
  echo "warn: no limine, systemd-boot (sdboot-manage) or grub config found; add to the kernel"
  echo "      command line by hand: $CMDLINE_ADD"
fi

msg "status"
echo "kernel package: $(pacman -Q "$PKGBASE" 2>/dev/null || echo 'not installed')"
echo "running:        $(uname -r)"
echo "release:        $TAG"
if [ "$SKIP_KERNEL" = 1 ]; then
  echo "kernel from $TAG not installed: it failed to boot here before"
elif [ -s "$PROVENANCE_FAILED_FILE" ]; then
  echo "kernel from $TAG not installed: it failed the provenance check (the next run retries)"
elif [ "$NEED_REBOOT" = 1 ]; then
  echo "reboot into $PKGBASE to finish"
fi
