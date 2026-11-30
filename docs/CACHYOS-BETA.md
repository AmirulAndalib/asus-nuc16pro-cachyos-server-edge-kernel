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
`ananicy-cpp` is left running: nothing here has measured it against scx_flash.

## What has been tested, and what has not

VM test results are recorded below once run. A VM cannot exercise the hardware drivers (xe,
iwlwifi/iwlmld, igc, the NPU), the power and thermal units against real sysfs, the bond, or the
BIOS. Those need the real box after the move.

### VM test

Not run yet.
