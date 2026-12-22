# ASUS NUC 16 Pro, CachyOS ServerMax Kernel

[![kernel build](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/build-cachyos-server.yml/badge.svg)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/build-cachyos-server.yml)
[![scx build](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/build-scx-schedulers.yml/badge.svg)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/build-scx-schedulers.yml)
[![firmware build](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/build-firmware.yml/badge.svg)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/build-firmware.yml)
[![version drift](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/version-drift-check.yml/badge.svg)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/version-drift-check.yml)
[![updater in sync](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/check-kernel-updater-sync.yml/badge.svg)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/actions/workflows/check-kernel-updater-sync.yml)

[![latest release](https://img.shields.io/github/v/release/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel?sort=date&label=latest%20build&color=blue)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/releases/latest)
[![upstream cachyos](https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fraw.githubusercontent.com%2FCachyOS%2Flinux-cachyos%2Fmaster%2Flinux-cachyos-server%2FPKGBUILD&search=_major%3D%28%5B0-9.%5D%2B%29%5B%5Cs%5CS%5D*%3F_minor%3D%28%5B0-9%5D%2B%29&replace=%241.%242&label=upstream%20cachyos&color=green)](https://github.com/CachyOS/linux-cachyos/blob/master/linux-cachyos-server/PKGBUILD)
[![upstream scx](https://img.shields.io/github/v/release/sched-ext/scx?label=upstream%20scx&color=orange)](https://github.com/sched-ext/scx/releases/latest)
[![kernel.org stable](https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fwww.kernel.org%2Ffinger_banner&search=latest%20stable%20version%20of%20the%20Linux%20kernel%20is%3A%5Cs*%28%5B0-9.%5D%2B%29&replace=%241&label=kernel.org%20stable&color=lightgrey)](https://www.kernel.org/)
[![release date](https://img.shields.io/github/release-date/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel?label=built&color=informational)](https://github.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/releases)

A [CachyOS](https://github.com/CachyOS/linux-cachyos) `linux-cachyos-server` kernel, its
sched_ext schedulers and its firmware, built and installed for one machine: an ASUS NUC 16 Pro
(Intel Core Ultra 7 356H, Panther Lake) running as an always-on home server on Ubuntu 26.04.

This file describes what the box runs and how to operate it. Why each setting is what it is,
with the measurements behind it, is in [`docs/TUNING-FINDINGS.md`](docs/TUNING-FINDINGS.md).

**Reading the badges.** *latest build* should equal *upstream cachyos*, the version in the
`linux-cachyos-server` PKGBUILD, which is the only one this pipeline builds. *version drift*
turns red when a release is still missing after a build ran, or when the newest kernel shipped
without some of its patches; on finding drift it starts the build that clears it ([findings 14 and 15](docs/TUNING-FINDINGS.md#15-drift-check-now-clears-the-drift-and-the-ci-got-its-own-ci-2026-09-17)).
*kernel.org stable* is context: CachyOS usually trails it by a patch release.

## Target system

| Field          | Value |
| -------------- | ----- |
| Machine        | ASUS NUC 16 Pro |
| CPU            | Intel Core Ultra 7 356H, Panther Lake (4P + 8E + 4LP-E, 16C/16T, no HT) |
| Process        | Intel 18A (CPU die), Intel 3 (GPU die) |
| iGPU           | Intel Xe3 LP (`xe`, device 0xB0A0, 4 Xe3 cores, 2.45 GHz) |
| NPU            | Intel NPU, 50 TOPS (`intel_vpu`, `vpu_50xx` firmware) |
| Ethernet       | 2x Intel I226-V 2.5GbE (`igc`) |
| WiFi           | Intel Wi-Fi 7 BE211 (`iwlwifi` with the `iwlmld` op mode, 320 MHz, MLO, BT 6.0) |
| Storage        | 2x NVMe: Crucial P310 (Gen4 x4), Micron 2200 (Gen3 x4) |
| Memory         | 2x 16 GB DDR5-4800 SO-DIMM |
| Connectivity   | 2x Thunderbolt 4 / USB4, USB 3.2 Gen 2x2 |
| OS             | Ubuntu 26.04 LTS (amd64) |
| Power          | 120 W adapter (19 V, 6.32 A) |

## What the box runs

Rows with a link are backed by a measurement in the findings.

### Kernel build

| Setting | Value |
| ------- | ----- |
| Base | CachyOS `linux-cachyos-server`, EEVDF as the fair class, the fallback when no sched_ext scheduler is attached |
| Extra patches | 33 from zen, XanMod, Clear Linux/Tachyon, sirlucjan, firelzrd, mauri870, pf-kernel and mainline, listed in [patches/README.md](patches/README.md). Each one applies at fuzz 0 or is skipped and turns the drift check red; a patched build that fails to compile falls back to CachyOS's own tree ([finding 21](docs/TUNING-FINDINGS.md#21-best-of-the-kernel-forks-2026-12-02)) |
| Compiler | Clang + LLD, `-O3`, ThinLTO, LLVM Polly when the CI clang has it ([finding 18](docs/TUNING-FINDINGS.md#18-deep-audit-zswap-was-leaking-to-disk-and-the-kernel-was-built--o2-2026-11-13)) |
| CPU target | `-march=pantherlake -mno-enqcmd -mno-pconfig -mno-prefetchi -mno-sgx -mwbnoinvd`, the same feature set as `-march=native` on this CPU; Kconfig floor x86-64-v3 ([finding 19](docs/TUNING-FINDINGS.md#19-panther-lake-code-generation-and-a-driver-patch-triage-2026-11-30)) |
| Timer | 100 Hz |
| Preemption | `preempt=lazy` |
| sched_ext | Compiled in, with BTF. `scx_loader` runs `scx_bpfland -s 20000`, attached before Docker starts |
| Built in | NVMe, ADIOS, device-mapper, AES-NI, FAT/VFAT (the root and ESP path); `CONFIG_NUMA` off (one memory node); expedited RCU from a kthread |
| Other | Full cgroup v2, CRIU, io_uring, TLS offload, XDP sockets, NVMe multipath |

### Memory

| Setting | Value |
| ------- | ----- |
| THP | `always`, defrag `defer+madvise`, plus mTHP orders 16k/32k/64k ([measured](docs/TUNING-FINDINGS.md#multi-size-thp-mthp-the-biggest-single-win)); `shrink_underused=1` |
| MGLRU | Fully enabled (`0x0007`), with frequency-guided promotion (MGLRU-FG, part of CachyOS's tree since 7.4) |
| Working set | le9uo protection on for anon only: once anon pages are under 15% of RAM, none are swapped out (`vm.anon_min_ratio=15`). Its clean-file floor is off (`vm.clean_min_ratio=0`, `vm.clean_low_ratio=0`): at 15% it caused boot-time OOMs with free swap ([finding 23](docs/TUNING-FINDINGS.md#23-le9uos-clean-file-floor-caused-boot-time-ooms-with-free-swap-2026-12-04)) |
| zswap | zstd, zsmalloc, 30% pool ceiling, shrinker off ([measured](docs/TUNING-FINDINGS.md#18-deep-audit-zswap-was-leaking-to-disk-and-the-kernel-was-built--o2-2026-11-13)) |
| KSM, DAMON reclaim | Off ([measured](docs/TUNING-FINDINGS.md#tested-and-rejected)) |
| sysctl | `vm.swappiness=10`, `vm.vfs_cache_pressure=50`, `vm.dirty_background_ratio=5`, `vm.dirty_ratio=20` |

### Storage

| Setting | Value |
| ------- | ----- |
| I/O scheduler | ADIOS (built in) for SSD and NVMe, BFQ for HDD, set by a udev rule |
| NVMe | Power states off (`nvme_core.default_ps_max_latency_us=0`), `nr_requests=1023` |
| dm-crypt | `no-read-workqueue,no-write-workqueue` on every LUKS device ([measured](docs/TUNING-FINDINGS.md#dm-crypt-workqueue-bypass)) |
| Block layer | Kernel-default wbt; `rq_affinity=2` on SSD and NVMe, completion on the submitting CPU. It measured below the noise floor ([earlier test](docs/TUNING-FINDINGS.md#block-layer-tried-wbt-off-plus-rq_affinity2-measured-nothing-reverted)) and is kept as a sound small gain |
| Limits | inotify `max_user_watches=1048576`, `max_user_instances=1024` |

### Network

| Setting | Value |
| ------- | ----- |
| TCP | BBRv3 with `fq`, both compiled in as the kernel defaults (the old kernel defaulted to cubic and fq_codel), `tcp_fastopen=3`, buffers up to 128 MB, `netdev_max_backlog=16384` |
| Wired | Both 2.5GbE ports bonded `balance-xor` (static LAG), `layer3+4` hash; carries the default route |
| WiFi | Fallback path at a higher route metric. Device power save off (`iwlwifi power_save=0`, `power_scheme=1`); 802.11 power save left to NetworkManager, which has it on |
| Other | `rp_filter=2`, igc rings 4096/4096 |

### Graphics and media

| Setting | Value |
| ------- | ----- |
| GPU | `xe` with GuC, HuC and GSC from upstream firmware; PXP available |
| VA-API | Intel iHD driver; hardware decode and encode |
| Vulkan | Software (lavapipe) for the RDP session daemon, which crashes in the Intel Vulkan driver on Xe3 ([why](docs/TUNING-FINDINGS.md#13-routine-checkup-2026-09-01)) |

### Power, thermal and security

| Setting | Value |
| ------- | ----- |
| CPU frequency | `intel_pstate` active with HWP, `powersave` governor, EPP `performance`, HWP dynamic boost, `platform_profile=performance`, EPB 0 |
| Power limits and fans | Owned by the BIOS. Sustained all-core is cooler-limited at about 57 W ([measured](docs/TUNING-FINDINGS.md#18-deep-audit-zswap-was-leaking-to-disk-and-the-kernel-was-built--o2-2026-11-13)) |
| Thermal trip | Package passive trip at TjMax, 100 C |
| Interrupts | `threadirqs`; irqbalance not installed ([rejected](docs/TUNING-FINDINGS.md#tested-and-rejected)) |
| Other | `usbcore.autosuspend=-1`, PCIe ASPM performance with PTM, `tsc=reliable`, RCU lazy off, ASLR at 32 bits (`vm.mmap_rnd_bits`) |
| Mitigations | `mitigations=auto`, permanently: the box is internet-exposed |
| Watchdogs | `nmi_watchdog=0` turns off the perf-based hard lockup detector and frees its counter; soft lockup detection stays on |
| Not used | `nohz_full`, `rcu_nocbs`, `split_lock_mitigate=0` ([rejected](docs/TUNING-FINDINGS.md#tested-and-rejected)) |

The reasons behind these choices are in [finding 20](docs/TUNING-FINDINGS.md#20-why-the-box-is-set-up-the-way-it-is-moved-from-the-readme-2026-11-30).

## Releases

The repo publishes three release streams, plus a fourth for the CachyOS port on the
`beta/cachyos` branch. Each updater picks its streams by tag prefix.

| Stream | Tag | Built by | Contents |
| ------ | --- | -------- | -------- |
| Kernel | `v{KERNEL}-cachyos-servermax-nuc16pro-pantherlake-{YYYYMMDD}.{RUN}` | `build-cachyos-server.yml` | `linux-image`, `linux-headers` and `linux-libc-dev` `.deb`s, `SHA256SUMS`, `BUILD_MANIFEST`, and the updater with its sha256 |
| Schedulers | `scx-main-{SHA}-{YYYYMMDD}.{RUN}` | `build-scx-schedulers.yml` | `scx_cosmos`, `scx_bpfland`, `scx_p2dq`, `scx_rusty`, `scx_lavd`, `scx_cake`, `scx_pandemonium`, `scx_loader`, `scxctl` and their unit, DBus and polkit files |
| Firmware | `fw-{YYYYMMDD}.{RUN}` | `build-firmware.yml` | `nuc16pro-firmware.tar.zst`, file list, upstream versions, `MANIFEST` of source commits and tags, `SHA256SUMS` |
| CachyOS (beta) | `arch-v{KERNEL}-cachyos-servermax-nuc16pro-pantherlake-{YYYYMMDD}.{RUN}` | `build-cachyos-pacman.yml` | `linux-cachyos-nuc16pro` pacman packages, `SHA256SUMS`, `BUILD_MANIFEST`; see [docs/CACHYOS-BETA.md](docs/CACHYOS-BETA.md) |

`BUILD_MANIFEST` records what was really built: the optimisation level is read back from the
final `.config`, and `CPU_TARGET` from a compiled object's command line. Check the CPU target
there, not in `/proc/config.gz`, which shows the x86-64-v3 Kconfig floor. Release candidates are
published as pre-releases.

Every `.deb`, scheduler binary and unit, scx_loader DBus and polkit file, updater and firmware
bundle carries a signed build-provenance attestation from the workflow's own identity. Only runs
on `master` publish, and the updater on the box installs nothing until that attestation checks out
(see below). To check one by hand:

```bash
gh attestation verify linux-image-*.deb --repo AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel   --signer-workflow AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/.github/workflows/build-cachyos-server.yml   --source-ref refs/heads/master
```

## Pipeline

| Workflow | Runs | Does |
| -------- | ---- | ---- |
| `build-cachyos-server.yml` | 09:00 UTC daily, on drift, manual | Builds the kernel in Docker on a GitHub runner, boots it in QEMU/KVM, publishes the release |
| `build-scx-schedulers.yml` | 03:00 UTC daily, on drift, manual | Builds the sched_ext schedulers and `scx_loader` |
| `build-firmware.yml` | 13:00 UTC daily, manual | Bundles the newest upstream firmware and microcode this box uses; publishes only when upstream changed |
| `version-drift-check.yml` | Every 4 h and after each build | Compares releases with upstream and starts the build that clears any drift |
| `check-kernel-updater-sync.yml` | On changes to the updater's sources | Fails if the generated updater differs from its sources |
| `lint-ci.yml` | Every push to master and every PR | actionlint, zizmor, shellcheck, the generated-file check, `scripts/repo-audit.sh` |
| `build-cachyos-server-oracle.yml` | Disabled | Cross-build fallback for a self-hosted Oracle A1 runner, currently offline |

The kernel build verifies the source tarball against the checksum in the CachyOS PKGBUILD before
unpacking it, keeps a 12 GB ccache and lld's ThinLTO cache between runs on the Oracle A1 build
helper, which also takes compile jobs over distcc ([oracle/kbuild-helper](oracle/kbuild-helper/README.md);
GitHub's cache when the helper is unreachable), and skips a version that already has a
release unless run with `force`. A commit that changes only the extra patches, the config
fragment or the build scripts still rebuilds on the next nightly run: their hash
(`scripts/kernel-inputs-hash.sh`) is recorded as `INPUTS_SHA256` in `BUILD_MANIFEST` and
compared with the newest release. A kernel that does not print `BOOT_TEST_SUCCESS` in QEMU is
not released. Every third-party action is pinned to a commit SHA, and Dependabot bumps them
weekly.

To run a build by hand: Actions, pick the workflow, **Run workflow**. The kernel workflow's
`force` input rebuilds a version that is already released; the firmware workflow's `publish`
input set to off builds a bundle without releasing it.

## Install

Run on the NUC as root. This installs the updater and its daily timer:

```bash
sudo bash -c '
  BASE=https://raw.githubusercontent.com/AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel/refs/heads/master
  curl -fsSLo /usr/local/sbin/nuc16pro-kernel-updater.sh         "$BASE/scripts/nuc16pro-kernel-updater.sh"
  curl -fsSLo /etc/systemd/system/nuc16pro-kernel-updater.service "$BASE/systemd/nuc16pro-kernel-updater.service"
  curl -fsSLo /etc/systemd/system/nuc16pro-kernel-updater.timer   "$BASE/systemd/nuc16pro-kernel-updater.timer"
  chmod 700 /usr/local/sbin/nuc16pro-kernel-updater.sh
  systemctl daemon-reload
  systemctl enable --now nuc16pro-kernel-updater.timer
  echo "Done. Timer status: $(systemctl is-active nuc16pro-kernel-updater.timer)"
'
sudo /usr/local/sbin/nuc16pro-kernel-updater.sh   # first run now instead of at 04:00
```

For a fork, set `OWNER_REPO` in `scripts/nuc16pro-kernel-updater.sh.in` (line 4) and in the
`Environment=` line of `systemd/nuc16pro-kernel-updater.service`.

`scripts/nuc16pro-kernel-updater.sh` is generated. The config files and units it installs live
in `modprobe.d/`, `sysctl.d/`, `udev/`, `systemd/` and `scripts/nuc16pro-healthcheck.sh`, and
`scripts/assemble-kernel-updater.sh` splices them into `scripts/nuc16pro-kernel-updater.sh.in`.
Edit a source, re-run the assembler, and commit both; CI fails if they differ.

### What the updater does

The timer runs it daily at 04:00 NZ, while the household sleeps. Each run:

- Checks build provenance before installing anything it downloads: the file's attestation must
  name this repository's build workflow for that stream, run from `master` (`gh attestation
  verify` against a bundle from the public attestations API; gh comes from GitHub's apt
  repository because Ubuntu's is too old to have the command). A file that fails, or whose
  attestation is not published yet, is not installed, and the next run retries.
  `NUC16PRO_VERIFY_PROVENANCE=0` skips the check for one manual run.
- Updates itself from the newest kernel release it has not seen, after checking the sha256,
  provenance and that the new copy parses. `NUC16PRO_SELF_UPDATE=0` turns this off.
- Installs a new kernel release: checksums, provenance, architecture check, `dpkg -i`, with
  `linux-image-generic` installed as a fallback.
- Installs the newest scheduler release and runs `scx_bpfland -s 20000` through `scx_loader`
  in Server mode, ordered before `docker.service`; falls back to a direct unit with the chain
  `scx_bpfland -s 20000`, `scx_cosmos`, `scx_bpfland`, `scx_lavd`. Copies of the retired
  `scx_flash` and `scx_beerland` are moved to `/usr/local/lib/nuc16pro/retired-scx/`.
- Installs the newest firmware release into `/lib/firmware/updates/` and CPU microcode into
  `/lib/firmware/intel-ucode/` when newer (see [Firmware](#firmware)). `NUC16PRO_FIRMWARE=0`
  turns this off.
- Writes the tuning: `modprobe.d` files for `xe` and Wi-Fi, `sysctl.d/99-nuc16pro-servermax.conf`,
  the I/O scheduler udev rule and ADIOS module load, and three oneshot units
  (`nuc16pro-servermax-cpupower`, `-power` and `-mm`) for frequency policy, device settings and
  memory policy. `power-profiles-daemon` is masked.
- Adds `no-read-workqueue,no-write-workqueue` to every `/etc/crypttab` entry (one-time backup).
- Merges log rotation and `live-restore` into `/etc/docker/daemon.json` without restarting Docker.
- Installs the VA-API userspace (`intel-media-va-driver-non-free`, `libigdgmm12`,
  `libmfx-gen1.2`, `libvpl-tools`, `vainfo`), `smartmontools`, `nvme-cli` and
  `mesa-vulkan-drivers`, and pins the RDP session daemon's Vulkan to lavapipe where
  `gnome-remote-desktop` is installed.
- Replaces `plymouth-quit-wait` with a no-op on this headless box.
- Sets the kernel command line to
  `threadirqs usbcore.autosuspend=-1 nvme_core.default_ps_max_latency_us=0 zswap.enabled=1 zswap.shrinker_enabled=0 zswap.compressor=zstd zswap.max_pool_percent=30 mitigations=auto intel_pstate=active preempt=lazy tsc=reliable nmi_watchdog=0 panic=10`
  and removes `splash`. `panic=10` reboots 10 s after a kernel panic instead of hanging.
- Adds `lz4` and `asus_wmi` to the initramfs modules and removes a stale `i915.enable_guc=3`.
- Purges older custom kernels, keeping the release's kernel and the running one.
- Rebuilds the initramfs and GRUB config only when a kernel, the command line, `crypttab`, the
  initramfs module list, the modprobe files or the microcode changed
  (`NUC16PRO_FORCE_REGEN=1` forces it).
- Boots a new kernel once instead of making it the default. `grub-reboot` arms a one-shot boot,
  the GRUB default stays on a kernel known to boot (the running one, or the distro's generic
  kernel when a same-version rebuild replaced the running one in place), and
  `nuc16pro-boot-confirm.timer`, 3 minutes into the next boot, makes the new kernel the default
  once it is running with sshd up. A kernel that panics reboots (`panic=10`) into the old
  default; its release goes into `failed-tag` and is not tried again until a newer one appears.
  A hang after systemd starts resets the board through the hardware watchdog (`wdat_wdt` from
  the ACPI WDAT table, fed by systemd, 2 minute timeout) and also comes up on the old default.
  A hang earlier in boot still needs a power cycle.
- Installs the health check (`nuc16pro-healthcheck.timer`, 5 minutes after boot and daily).
- Keeps 60 run logs and 30 GRUB backups, and reboots only when it installed a new kernel.

Downloads go to `/var/cache/nuc16pro-kernel-updater` (root only), and every download has a
timeout and retries.

## Operating the box

### Health check and logs

```bash
journalctl -u nuc16pro-healthcheck.service     # last report: kernel, scheduler, firmware, microcode, BIOS, bond, memory, NVMe, containers
journalctl -u nuc16pro-kernel-updater.service
ls /var/log/nuc16pro-kernel-updater/
journalctl -u scx_loader.service               # or nuc16pro-scx-server.service on the fallback path
```

The report is read-only; anything off is a `[WARN]` line.

### Schedulers

A few `cgroup_init` `-ENOMEM` lines in the first seconds of boot are expected:
`scx_loader` retries until the scheduler attaches, before Docker starts
([why](docs/TUNING-FINDINGS.md#sched_ext-boot-ordering-and-the-early-enomem)). To change
scheduler:

```bash
scxctl get                                           # what scx_loader runs now
scxctl start --sched cosmos --mode server            # switch until scx_loader restarts (next boot)
systemctl stop scx_loader.service                    # or nuc16pro-scx-server.service, then run one by hand:
sudo scx_cosmos
sudo scx_lavd                                        # topology-aware, last resort
```

### Network bond

The bond is `balance-xor` with the `layer3+4` hash. `scripts/nuc16pro-bond-apply.sh` writes it to
`/etc/netplan/99-nuc16pro-bond.yaml` from what it detects, cloning the MAC of the port that holds
the default route so the address and port forwards stay; `netplan/99-nuc16pro-bond.yaml` is a
generic reference copy. It needs a static LAG on the two switch ports, and is applied once, by
hand, from the console, because the cutover drops SSH:

```bash
sudo bash scripts/nuc16pro-bond-apply.sh   # reverts by itself if the gateway is unreachable afterwards
cat /proc/net/bonding/bond0                # both slaves MII up, Link Failure Count 0
```

For a switch that speaks LACP, use `mode: 802.3ad` with `lacp-rate: fast` instead
([why](docs/TUNING-FINDINGS.md#the-bond)).

### Power and thermal

```bash
cat /sys/firmware/acpi/platform_profile                                       # performance at boot
cat /sys/class/powercap/intel-rapl/intel-rapl:0/constraint_0_power_limit_uw   # BIOS PL1
cat /sys/class/powercap/intel-rapl/intel-rapl:0/constraint_1_power_limit_uw   # BIOS PL2
sensors
echo balanced | sudo tee /sys/firmware/acpi/platform_profile                  # quieter, until the next boot
```

Power limits and fan curves are set in the BIOS, not here.

### GPU and media

`vainfo` lists the hardware profiles. Use `nvtop` for GPU load; `intel_gpu_top` cannot read
engine load under `xe`.

### Firmware

`build-firmware.yml` resolves four upstream sources daily (linux-firmware and wireless-regdb on
git.kernel.org, Intel's microcode repository, SOF's `sof-bin` releases) and builds the files
listed in [`firmware/nuc16pro-firmware.list`](firmware/nuc16pro-firmware.list): GuC, HuC and
GSC, the display DMC, NPU, Wi-Fi and Bluetooth, SOF audio, the regulatory database and CPU
microcode `06-cc-*`. It publishes an `fw-` release when any of them changed.

The updater installs the newest one into `/lib/firmware/updates/`, which the kernel searches
before `/lib/firmware/` and no package writes to, and installs microcode into
`/lib/firmware/intel-ucode/` only when it is newer than what is there. It verifies checksums,
rejects any path or link outside those two places, removes files a later bundle dropped, and
rebuilds the initramfs when microcode changed. New firmware loads at the next boot. Why this
exists, and what Ubuntu's packages were missing, is in
[finding 19](docs/TUNING-FINDINGS.md#firmware-all-of-it).

```bash
journalctl -k -b | grep -E 'loaded firmware version|Using (GuC|HuC|GSC) firmware|DMC firmware|microcode: Current|PXP'
```

To go back to Ubuntu's firmware: set `NUC16PRO_FIRMWARE=0` in the updater unit, delete
`/lib/firmware/updates/` and any `/lib/firmware/intel-ucode/06-cc-*` that `dpkg -S` says no
package owns, run `update-initramfs -u` and reboot.

The BIOS and Intel ME are not covered: ASUS ships them for its own flash tools, and the health
check flags a newer BIOS. Flash it at the console (F7 during boot). NVMe and other device
firmware comes through LVFS: `fwupdmgr get-updates`.

### Messages that are expected

These come from the BIOS or firmware and do not affect operation:

- `ACPI BIOS Error ... Could not resolve symbol [\_SB.PC00.LPCB.HEC.RCFS]` (or `RFCS`), and the DPTF methods that abort after it
- `ucsi_acpi USBC000:00: error -ETIMEDOUT: PPM init failed`
- `ACPI: thermal: [Firmware Bug]: Invalid critical threshold (-274000)`
- `intel-hid ...: failed to enable HID power button`
- `i801_smbus 0000:00:1f.4: SMBus is busy, can't use it!`
- `Bluetooth: hci0: Failed to get mac access -62` at probe

A single `WARNING: mm/page_alloc.c` from `kswapd0` through `ext4_evict_inode` can appear under
severe memory pressure. It is a known upstream issue with no accepted fix
([finding 19](docs/TUNING-FINDINGS.md#every-kernel-warning-on-the-running-736-and-why-none-gets-a-patch)).

### If a kernel does not boot

`linux-image-generic` stays installed. After a version change GRUB also keeps the previous
custom kernel; a rebuild of the running version replaces it in place, leaving only the generic
one. The menu is hidden with a zero timeout, so picking another kernel needs someone at the
console pressing Esc (UEFI) or holding Shift (BIOS) during boot. Each install backs up the GRUB
config to `/var/lib/nuc16pro-kernel-updater/backups/`.

## Changing the tuning

A setting stays only if it has a measurement behind it
([finding 12](docs/TUNING-FINDINGS.md#12-verification-discipline)).
`scripts/nuc16pro-bench.sh` is the A/B harness for runtime tuning on the live box; run
`nuc16pro-bench.sh selftest` first, which must report NOISE for its verdicts to mean anything.
To compare two kernels, run `record` before and after the reboot and `compare` the two files.
`scripts/repo-audit.sh` runs the repository's mechanical checks (shell and YAML syntax, the
generated updater, host data, em dashes, the command line quoted above, action pinning,
workflow references, markdown links) and runs in CI.

The findings, newest last:

| Finding | Subject |
| ------- | ------- |
| [10](docs/TUNING-FINDINGS.md#10-tuning-round-2-2026-08-23) | mTHP, dm-crypt bypass, zswap, boot ordering; KSM, DAMON, wbt, irqbalance, `nohz_full` tested and rejected |
| [11](docs/TUNING-FINDINGS.md#11-hardware-ceiling-audit) | Hardware ceiling audit |
| [12](docs/TUNING-FINDINGS.md#12-verification-discipline) | Why a change needs a number, and how to measure this box |
| [13](docs/TUNING-FINDINGS.md#13-routine-checkup-2026-09-01) | Vulkan on lavapipe; `scxctl` reporting its own defaults |
| [14](docs/TUNING-FINDINGS.md#14-drift-check-corrected-2026-09-13) | Drift check compared against the wrong upstream |
| [15](docs/TUNING-FINDINGS.md#15-drift-check-now-clears-the-drift-and-the-ci-got-its-own-ci-2026-09-17) | Drift check starts the build that clears drift; CI for the workflows |
| [16](docs/TUNING-FINDINGS.md#16-three-way-benchmark-stock-vs-servermax-vs-ultimate-2026-09-26) | Three-way benchmark: the remaining candidates measured as noise |
| [17](docs/TUNING-FINDINGS.md#17-the-25gbe-bond-carries-no-outbound-traffic-wifi-7-mlo-is-the-real-path-2026-09-26) | The bond had no route; Wi-Fi 7 carried the traffic |
| [18](docs/TUNING-FINDINGS.md#18-deep-audit-zswap-was-leaking-to-disk-and-the-kernel-was-built--o2-2026-11-13) | zswap writeback, `-O2` builds, the cooling limit, a self-updating updater |
| [19](docs/TUNING-FINDINGS.md#19-panther-lake-code-generation-and-a-driver-patch-triage-2026-11-30) | Panther Lake code generation, the driver patch triage, firmware from upstream |
| [20](docs/TUNING-FINDINGS.md#20-why-the-box-is-set-up-the-way-it-is-moved-from-the-readme-2026-11-30) | The reasoning behind the settings listed above |
| [21](docs/TUNING-FINDINGS.md#21-best-of-the-kernel-forks-2026-12-02) | The patches taken from other kernel forks |
| [22](docs/TUNING-FINDINGS.md#22-the-scheduler-moves-from-scx_flash-to-scx_cosmos-2026-12-04) | scx_flash to scx_cosmos, every scheduler benched, BORE dropped |
| [23](docs/TUNING-FINDINGS.md#23-le9uos-clean-file-floor-caused-boot-time-ooms-with-free-swap-2026-12-04) | le9uo's clean-file floor caused boot-time OOMs; floor turned off |
| [24](docs/TUNING-FINDINGS.md#24-is-scx_cosmos-the-best-scheduler-here-a-latency-check-and-a-head-to-head-2026-12-08) | Request latency across every scheduler, paired round-by-round verdicts |
| [25](docs/TUNING-FINDINGS.md#25-cosmos-and-bpfland-flags-measured-bpfland-becomes-the-scheduler-2026-12-09) | cosmos and bpfland flags measured; scx_bpfland -s 20000 ships |
| [26](docs/TUNING-FINDINGS.md#26-wifi-firmware-asserts-at-320-mhz-and-the-recovery-takes-the-box-down-2026-12-17) | WiFi firmware asserts at 320 MHz and the recovery resets the box; fixed in 7.4 |
| [27](docs/TUNING-FINDINGS.md#27-the-move-to-74-eleven-patches-skipped-and-four-silent-bugs-2026-12-22) | The move to 7.4: 11 patches skipped quietly, a release list in the wrong order, `grep -q` under `pipefail`, a disk benchmark that read RAM |

## Archive

The earlier Lenovo V15 G2 ITL configuration is on the `archive/lenovo-v15g2-itl` branch.
