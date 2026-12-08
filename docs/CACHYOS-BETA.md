# CachyOS port (beta)

The box runs Ubuntu now and moves to CachyOS next year. This branch, `beta/cachyos`, keeps that
move ready: the same ServerMax kernel and the same tuning, packaged and installed the CachyOS
way. Nothing here touches the Ubuntu box. It stays off `master` until the move.

## What is different from the Ubuntu pipeline

| | Ubuntu (master) | CachyOS (this branch) |
|---|---|---|
| Kernel build | `scripts/build-cachyos-server.sh`, CachyOS PKGBUILD turned into .debs with `bindeb-pkg` | `scripts/build-cachyos-pacman.sh`, the PKGBUILD run by `makepkg` in the `cachyos/cachyos-v3` container |
| Package | `linux-image-*-cachyos-edge-nuc16pro-servermax` | `linux-cachyos-nuc16pro` (own pkgbase, installs beside the repo's `linux-cachyos`) |
| Release tags | `v*` | `arch-v*`, published as pre-releases |
| Updater | `scripts/nuc16pro-kernel-updater.sh` | `scripts/nuc16pro-cachyos-updater.sh` |
| Firmware, microcode | `fw-*` overlay built by `build-firmware.yml` | `linux-firmware`, `intel-ucode`, `wireless-regdb` from the repos |
| sched_ext | `scx-*` releases built in this repo | `scx-scheds` and `scx-tools` from the repos |
| Initramfs | dracut | mkinitcpio, run by the kernel package's pacman hook |
| Boot loader | GRUB | limine, systemd-boot or GRUB, whichever is installed |

The kernel itself is configured the same way: `config/servermax.config` merged at the end of the
PKGBUILD's `prepare()`, `-march=pantherlake` code generation through KCFLAGS, `-O3`, ThinLTO,
100 Hz, lazy preemption, THP always. The build fails unless the finished config is `-O3` and the
scheduler objects were compiled for `pantherlake`.

Two things the PKGBUILD does on its own had to be handled:

- `_is_ci_build` switches the kernel to `-Os` with reduced debug info whenever `CI` or
  `GITHUB_RUN_ID` is set. Both are cleared for `makepkg`.
- Its `b2sums` list only matches the default options. ThinLTO adds `dkms-clang.patch` with no sum,
  so the list is padded with `SKIP` for that one source; every other source is still checked, and
  the kernel tarball's detached signature is checked against the PKGBUILD's `validpgpkeys`.

The tuning files are shared, not copied. `scripts/assemble-kernel-updater.sh` builds both
updaters from the same `modprobe.d/`, `sysctl.d/`, `udev/` and `systemd/` sources, and the scx start
wrapper lives in `scripts/scx-servermax-start.sh` for both. `scripts/repo-audit.sh` fails if the two
updaters' kernel command lines differ.

## Building

The workflow `build-cachyos-pacman.yml` runs on every push to `beta/cachyos` that touches the
build, and boot-tests the result in QEMU. A push never publishes. GitHub only allows a manual run
of a workflow that exists on the default branch, so publishing a pre-release has to wait until the
workflow is on `master`:

```bash
gh workflow run build-cachyos-pacman.yml --ref beta/cachyos -f publish=true
```

Until then, the packages are a workflow artifact (`nuc16pro-cachyos-packages`, kept 14 days).

## Installing on CachyOS

```bash
sudo bash nuc16pro-cachyos-updater.sh                                  # latest arch-v* release
sudo NUC16PRO_LOCAL_PKGS=/path/to/artifact bash nuc16pro-cachyos-updater.sh   # local packages
sudo NUC16PRO_SYSUPGRADE=1 bash nuc16pro-cachyos-updater.sh            # pacman -Syu first
```

The updater never runs a partial upgrade: packages go in with `pacman -S --needed` and no `-y`.
It masks `power-profiles-daemon` (as on Ubuntu, so EPP has one owner) and overrides CachyOS's
`60-ioschedulers.rules` with a `/dev/null` link so the repo's ADIOS/BFQ rule is the only one.
`ananicy-cpp` is left running: nothing here has measured it against the sched_ext scheduler
(`scx_bpfland -s 20000` since 2026-12-09, TUNING-FINDINGS section 25).

### Boot fallback, provenance and the watchdog (added 2026-12-09, not yet run in a VM)

The same safety net as the Ubuntu updater, adapted to a box that reboots on its own schedule:

- **Provenance.** Before `pacman -U`, every package's attestation must name
  `build-cachyos-pacman.yml` run from `master` or `beta/cachyos` (gh from `github-cli`). A
  failure skips only the kernel: the tag is not recorded, `provenance-failed` is written for the
  health check, and the next run checks again. Local packages (`NUC16PRO_LOCAL_PKGS`) are not
  checked. The publish job verifies its own pre-release the same way and deletes it if it fails.
- **One-shot boot.** A newly installed build is not made the default. On GRUB the default goes to
  the repository's `linux-cachyos` and `grub-reboot` arms ours; on systemd-boot the same with
  `bootctl set-default` and `bootctl set-oneshot`. `boot-pending` records the release, the kernel
  release and the boot id. `nuc16pro-boot-confirm.timer` (3 minutes into each boot) promotes our
  kernel once it is up with sshd running, or writes `failed-tag` if the machine rebooted onto
  anything else. The boot id keeps a build armed before a reboot from counting as failed.
- **Limine has no fallback yet.** Our entry is first in `BOOT_ORDER`, so it is the default as
  soon as it is installed. Limine honours a Boot Loader Interface one-shot, but that path has not
  been tried on a CachyOS limine install, so the updater only warns.
- **Hardware watchdog.** `nuc16pro-watchdog.service` loads `wdat_wdt` and systemd feeds it with a 2
  minute timeout, as on the box today (tested there 2026-12-09).

Tested so far: the GRUB entry lookup against an Arch-style `grub.cfg` (exact image match, fallback
entries skipped) and the confirm script's outcomes in a sandbox. Not yet: a full run in a CachyOS
VM with GRUB and with systemd-boot.

## What has been tested, and what has not

VM test results are recorded below once run. A VM cannot exercise the hardware drivers (xe,
iwlwifi/iwlmld, igc, the NPU), the power and thermal units against real sysfs, the bond, or the
BIOS. Those need the real box after the move.

### VM test (2026-11-30)

KVM guest on the NUC itself (`-cpu host`, 4 vCPU, 4 GB): the Arch cloud image switched to the
CachyOS v3 repositories with `cachyos-repo.sh`, then `linux-cachyos` and `cachyos-settings`
installed, GRUB as the boot loader. Packages from workflow run 46369501149, installed with
`NUC16PRO_LOCAL_PKGS`.

Passed:

- The build's own checks: `opt=O3 cpu=pantherlake hz=100`, ThinLTO, clang 23.1.5, QEMU boot test.
- `pacman -U` of the kernel and headers; GRUB rebuilt with our command line and
  `vmlinuz-linux-cachyos-nuc16pro` as the saved default; `linux-cachyos` kept as a fallback entry.
- After reboot: running `7.3.6-1-cachyos-nuc16pro`, `/proc/cmdline` carries the full command line,
  `/proc/config.gz` shows `-O3`, ThinLTO, `HZ=100`, THP always, lazy preemption, sched_ext.
- `scx_flash` attached through the packaged `scx_loader` in Server mode.
- The cpupower, power, mm and health-check units active, no failed units, system `running`.
- THP always with the 16k/32k/64k orders, `fq` and `bbr`, ADIOS module loaded.
- zswap on with zstd, the shrinker off and a 30% pool, once the fix below was in.
- A second run changes nothing and asks for no reboot.

Found and fixed during the test:

- `cachyos-settings` swaps to zram, and its `30-zram.rules` turns zswap off when zram0 appears.
  The box's memory tuning is measured on zswap, never on zram, so the updater now keeps zswap:
  an empty `/etc/systemd/zram-generator.conf` and a masked `30-zram.rules`. Delete both to go back
  to CachyOS's default.
- The health check only recognised the Ubuntu kernel name; it now accepts `*-cachyos-nuc16pro`.
- A rerun from the same local packages asked for a reboot it did not need.

Expected in a VM and not a fault: no xe driver, render node or VA-API (no Intel GPU), virtio disks
left on `none` (the I/O rule covers `sd*`, `mmcblk*` and `nvme*`), `kernel.nmi_watchdog` refused,
and "Model not found in latest microcode list".

### Boot loaders and hardware (2026-12-01)

UEFI guests (OVMF, q35) on overlays of the same disk, set up the way the CachyOS installer leaves
them.

- **limine** (limine 12.11, limine-entry-tool 1.40): the FAT32 ESP mounted from fstab at `/efi`,
  `KERNEL_CMDLINE[default]` split over two `+=` lines with `root=` on one. The updater rebuilds the
  whole value, merges ours in and writes one line, so `root=` stays; the firmware booted Limine
  (`BootCurrent: 0008`), which booted our kernel with the full command line. Two runs leave the
  file identical.
- **systemd-boot** (systemd 262, systemd-boot-manager 21): the ESP at `/boot`. `sdboot-manage gen`
  wrote the entry with our options after its own `root=`, and `bootctl status` reported
  `Current Entry: linux-cachyos-nuc16pro.conf` after reboot.
- **Wi-Fi**: the host's BE211 (unused on the box, its own IOMMU group) passed through to the guest
  with VFIO. Our kernel detects it, loads `sc-a0-wh-b0-c107` from the repo's linux-firmware under
  `iwlmld`, `power_scheme=1` applies and power save is off, and a scan found 28 networks on 2.4
  and 5 GHz.
- **Ethernet**: one I226-V taken out of the bond and passed through. `igc` binds (NVM `2036:88b6`),
  2500 Mb/s full duplex, and the power unit's 4096-entry rings are applied. Traffic through it
  was not tested: the bond carries that NIC's MAC, so the guest appeared on the LAN as the host
  and the test was stopped and the NIC returned to the bond at once.

Found and fixed:

- CachyOS ships `/etc/default/limine` with no trailing newline, so a plain `>>` glued the new line
  onto the last comment. Every append now goes through `append_line`, which adds the newline first.
- The updater read only the last `KERNEL_CMDLINE[default]` line and overwrote all of them, which
  would have dropped `root=` from a split command line.
- Our kernel was limine's default only because it sorted first, and systemd-boot picked its
  default by name. The updater now puts `linux-cachyos-nuc16pro` at the front of limine's
  `BOOT_ORDER` and runs `bootctl set-default`.

- **NPU**: passed through. `intel_vpu` loads `vpu_50xx_v1.bin` (Aug 20 2026) from the repo's
  linux-firmware, HW scheduler, `accel0` present, 2050 MHz max.
- **GPU**: the iGPU passed through with `x-igd-opregion=on` (gdm, gnome-remote-desktop, Plex and
  the beszel agent stopped on the host for the test). `xe` initialises with DMC v2.36, HuC 10.3.3
  and GSC 105.0.2 (build 1397); GuC is 70.72.1 from the repo, older than the 70.83.0 the Ubuntu
  overlay ships. iHD 26.3.5 VA-API: 4K60 encode at 87.9 fps H.264, 97.1 fps HEVC, 98.5 fps AV1, and
  a HEVC to H.264 720p transcode (decode, scale, encode) at 434.5 fps. The only error, "GSC proxy
  component not bound", comes from the MEI device staying on the host; it affects PXP and HDCP.

Handing the iGPU back leaves the host's GSC at `LOAD FAIL` until the next cold boot: its firmware
loads once per power cycle and the guest had loaded it. HuC stays running and host encoding works,
so only PXP and HDCP are affected, and a reboot clears it.

Left for the box after the move: the power and thermal units against the real platform sysfs, and
the bond. The repo's linux-firmware trailing the fw-* overlay (GuC, NPU) is worth a look then too.
