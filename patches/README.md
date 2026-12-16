# Extra kernel patches

Patches applied on top of the CachyOS `linux-cachyos-server` tree, after CachyOS's own patches
and before `config/servermax.config` is merged, so the fragment sees any Kconfig option a patch
adds. Both builds use this one directory: `scripts/build-cachyos-server.sh` (Ubuntu .deb) and,
on `beta/cachyos`, `scripts/build-cachyos-pacman.sh` through `scripts/nuc16pro-apply-patches.sh`
inside the PKGBUILD's `prepare()`.

They were collected on 2026-12-02 from the kernel forks listed in
[finding 21](../docs/TUNING-FINDINGS.md#21-best-of-the-kernel-forks-2026-12-02), each tested on
CachyOS 7.3.7-2 and compile-checked on the box before it was committed. 0805 and 1002 were
rebased onto 7.3.8 on 2026-12-08 and compile-checked with clang 23.

## Apply semantics

- Applied in `sort -V` order. Each patch is dry-run at `--fuzz=0` first and applied only if it
  fits exactly. Fuzz is never accepted: a fuzzy hunk can land in the wrong place and still build
  (the first le9uo rebase did exactly that).
- A patch that no longer fits is **skipped**, with a `Patch skipped` warning in the build log
  and its name in `SKIPPED_PATCHES=` in `BUILD_MANIFEST` and the release notes. A CachyOS point
  release that moves code under a patch costs that patch, not the release.
- If the patched kernel then fails to compile, the build reverses every applied patch, drops
  Polly, and builds CachyOS's own tree (`BUILD_FALLBACK=unpatched`). A security update always
  ships; the warning says which build to fix.

## Numbering

| Range | Source |
|---|---|
| 01xx | zen-kernel fixes and zswap contention series |
| 03xx, 09xx, 1000-1001 | Clear Linux (via linux-tkg and mauri870) |
| 05xx | zen dm-crypt |
| 06xx | XanMod le9uo |
| 07xx | zen MGLRU-FG |
| 08xx | sirlucjan kernel-patches |
| 1002 | mauri870 |
| 12xx | pf-kernel |
| 13xx | Linux-Tachyon (the maintained Clear Linux fork) and its kerneltoast picks |
| 14xx | Mainline fixes for this hardware that are not in the stable branch the build uses yet |

## Current patches

| Patch | What it does | Why it is here |
|---|---|---|
| 0100 | MGLRU: update NR_ISOLATED when isolating folios | Fix from zen 7.3/fixes; wrong counter skews reclaim throttling |
| 0101 | zswap: drop a stale entry when a zero folio is stored | Fix; avoids a leaked compressed copy |
| 0102 | swap: large swap-in across swap file extents | Fix for mTHP swap-in on swap files |
| 0103 | swap: count synchronous swap reads as memory stall | PSI reports real swap stalls |
| 0104 | swap: keep the swap-in pressure window open | Fix for the readahead window under pressure |
| 0105-0107 | zswap: separate (de)compression contexts, stack requests | Less lock contention on the zswap path |
| 0300 | accept() wakes waiters in LIFO order | Hot listener thread stays cache-warm |
| 0301 | rwsem: owner spinning drops the PAUSE (`cpu_relax`) for its first 1000 iterations | Hands over faster on short holds; it spins tighter, not longer |
| 0500 | dm-crypt: no workqueues for crypto ops by default | Redundant on this box: `crypttab` already sets `no-read-workqueue,no-write-workqueue` on all three LUKS devices (finding 10). Kept as the default for a device added without them |
| 0600 | le9uo working-set protection | Keeps anon pages from being swapped once they are under 15% of RAM (`vm.anon_min_ratio`); its clean-file floor is off, because at 15% it caused boot-time OOMs ([finding 23](../docs/TUNING-FINDINGS.md#23-le9uos-clean-file-floor-caused-boot-time-ooms-with-free-swap-2026-12-04)) |
| 0700 | MGLRU frequency-guided promotion v4 | Better hot/cold aging on refault-heavy load |
| 0800 | block dev tree (bfq/mq-deadline lock work) | Less block-layer lock contention |
| 0801 | cpuidle: teo governor by default | Better idle-state picks for timer-driven server load |
| 0802 | futex WAIT_MULTIPLE | Used by Wine/Proton; unused code costs nothing |
| 0803 | zstd 1.6.0 in the kernel | Faster in-kernel zstd: zswap's compressor here, plus compressed modules and firmware |
| 0805 | POC idle-CPU selector | Faster idle CPU search in the fair class; switches itself off while a sched_ext scheduler is attached |
| 0806 | Cambyses context-aware migration balancer | Fewer cache-cold migrations in the fair class |
| 0900 | PCI PME poll interval 4 s | Fewer wakeups |
| 0901 | TCP wmem share up to 16 MB | Inert on this box: it raises only the boot default of `tcp_wmem`'s maximum, and `sysctl.d` sets `net.ipv4.tcp_wmem = 4096 65536 134217728` |
| 0902 | probe ATA before graphics | Shorter boot |
| 1000 | cheaper newidle balance cutoff | Less idle-balance overhead in the fair class |
| 1001 | sched_yield rate limit: one real yield per CPU per jiffy (10 ms at HZ=100), applies under sched_ext too | Stops yield-spinning tasks hammering the runqueue |
| 1002 | lazy per-CPU RSS counters | Removes a shared cache line from every page fault |
| 1200 | quiet the TDX "not supported" error | Panther Lake client has no TDX host; removes a boot error line |
| 1300-1302 | kernfs, prctl and mbcache allocation cuts | Fewer allocations on cgroup/sysfs writes and ext4 xattrs (Docker) |
| 1303 | compile out fair-class NUMA code | The box is built without NUMA |
| 1304 | always refresh CPU capacity in load balance | Accurate capacity on the hybrid P/E/LPE cores |
| 1305 | reuse timer calibration for secondary CPUs | Shorter boot |
| 1306 | per-CPU page list batch up to 1 MB | Fewer zone lock round trips in the page allocator |
| 1307 | cache-align ACPI slab caches | No false sharing on ACPI objects |
| 1308 | `_SK_MEM_PACKETS` 1024 | Fewer socket memory accounting calls |
| 1309 | `MEMCG_CHARGE_BATCH` 127 | Fewer memcg charge round trips for containers |
| 1310 | socket memory reclaim threshold | Stops reclaim/re-charge churn on busy sockets |
| 1400 | iwlwifi: honor the firmware's per-channel 320 MHz bit (mainline 01d682fdd6e3, 7.4) | The BE211 runs 320 MHz on 6 GHz, and its firmware asserted on `PHY_CONTEXT_CMD` when the AP changed bandwidth; the reprobe after the assert took the box down ([finding 26](../docs/TUNING-FINDINGS.md#26-wifi-firmware-asserts-at-320-mhz-and-the-recovery-takes-the-box-down-2026-12-17)). Not in 7.3.y. Delete it when the build moves to 7.4 |

The fair-class patches (0805, 0806, 1000, 1303, 1304) only act while no sched_ext scheduler is
attached: early boot before `scx_loader` starts, and if every scheduler fails to load. With
a sched_ext scheduler running they are idle code.

## Updating a patch

Test against the exact tarball the build will use (the CachyOS/linux release the drift check
reports):

```sh
tag=cachyos-7.3.8-1   # the CachyOS/linux release the build uses (drift check, BUILD_MANIFEST)
gh release download "$tag" --repo CachyOS/linux -p '*.tar.gz'
tar xzf "$tag.tar.gz" && cd "$tag"
for p in $(ls ../patches/*.patch | sort -V); do patch -p1 --forward --fuzz=0 -s < "$p" || echo "FAIL $p"; done
```

A patch that fails: check whether the fix landed upstream (then delete it), otherwise rebase it
by applying with fuzz in a git tree, reading every hunk that moved, and committing the result as
a fresh diff. Then compile at least the touched directories with clang and
`-march=pantherlake` before pushing. Keep upstream text byte for byte; the repo audit skips the
em-dash check for `patches/*.patch` so vendored patches stay unedited.

A push that adds, removes or edits a patch needs no forced build: the next nightly kernel build
sees the changed `INPUTS_SHA256` (`scripts/kernel-inputs-hash.sh`) and builds. Run the workflow
by hand to get it sooner.
