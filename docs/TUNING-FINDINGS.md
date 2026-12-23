# Tuning findings

Measurement log for the ASUS NUC 16 Pro ServerMax box. Every entry here was taken from the
live machine, not inferred from documentation. Rejected candidates are kept alongside the
accepted ones, because the rejections are the more useful half of the record: they stop a
future pass from re-proposing something that has already been measured and found worthless.

The governing rule for this repo is in [section 12](#12-verification-discipline): a tuning
change stays only if it has a number behind it.

Back to the [README](../README.md).

| section | subject |
| ------- | ------- |
| [10](#10-tuning-round-2-2026-08-23) | Tuning round 2: memory, dm-crypt, boot order |
| [11](#11-hardware-ceiling-audit) | Hardware ceiling audit: what is maxed and what cannot be |
| [12](#12-verification-discipline) | Verification discipline |
| [13](#13-routine-checkup-2026-09-01) | Routine checkup: Vulkan status and the scx mode question |
| [14](#14-drift-check-corrected-2026-09-13) | Drift check corrected: CachyOS PKGBUILD, not kernel.org |
| [15](#15-drift-check-now-clears-the-drift-and-the-ci-got-its-own-ci-2026-09-17) | Drift check dispatches the build; the CI got its own CI |
| [16](#16-three-way-benchmark-stock-vs-servermax-vs-ultimate-2026-09-26) | Three-way benchmark: the candidates measured as noise |
| [17](#17-the-25gbe-bond-carries-no-outbound-traffic-wifi-7-mlo-is-the-real-path-2026-09-26) | The bond carried no outbound traffic (since re-routed, see 18) |
| [18](#18-deep-audit-zswap-was-leaking-to-disk-and-the-kernel-was-built--o2-2026-11-13) | Deep audit: zswap shrinker, `-O3`, the thermal ceiling, self-update |
| [19](#19-panther-lake-code-generation-and-a-driver-patch-triage-2026-11-30) | `-march=pantherlake` trimmed to this SKU; every kernel warning triaged, no source patch justified; firmware and microcode brought to upstream and automated; the 17 h OOM |
| [20](#20-why-the-box-is-set-up-the-way-it-is-moved-from-the-readme-2026-11-30) | The reasoning behind the scheduler ordering, CPU frequency policy, power limits, bond mode, boot workarounds and media packages, moved here from the README |
| [21](#21-best-of-the-kernel-forks-2026-12-02) | Best of the kernel forks: what was taken from each and what was left out |
| [22](#22-the-scheduler-moves-from-scx_flash-to-scx_cosmos-2026-12-04) | The scheduler moves from scx_flash to scx_cosmos; every maintained scheduler measured against it |
| [23](#23-le9uos-clean-file-floor-caused-boot-time-ooms-with-free-swap-2026-12-04) | le9uo's clean-file floor caused boot-time OOMs with free swap |

---

## 10. Tuning round 2 (2026-08-23)

Memory, dm-crypt, and boot ordering. Everything here was measured on the live box before it
was committed.

### Multi-size THP (mTHP), the biggest single win

The kernel defaults every anonymous THP order except PMD (2MB) to `never`
([`transhuge.rst`](https://docs.kernel.org/admin-guide/mm/transhuge.html): *"By default,
PMD-sized hugepages have enabled=inherit and all other hugepage sizes have
enabled=never"*). On a 30GB box running ~70 containers with a ~17GB page cache, 2MB
contiguous allocations mostly cannot be served, and there was no smaller huge-page order to
fall back to. Measured before the change:

```
thp_fault_alloc     172801
thp_fault_fallback 1573192      -> 81% of THP faults degraded to 4k pages
```

`nuc16pro-servermax-mm.service` enables orders 16k/32k/64k. Re-measured ~10 minutes after:

| order | alloc | fallback | success |
| ----- | ----- | -------- | ------- |
| 64kB | 363443 | 51554 | **87.6%** |
| 16kB | 215758 | 85548 | 71.6% |
| 32kB | 123649 | 70767 | 63.6% |
| 2048kB (PMD, unchanged) | 36299 | 152647 | 19.2% |

~700k huge-page allocations succeeded that would otherwise have been 4k pages. Orders
128k-1024k are left off on purpose: each additional order adds internal fragmentation and
another rung for the allocator to try and fail on, and they rarely match real allocation
sizes. PMD keeps `inherit` so it still follows the global `enabled=always`.

Verify: `for d in /sys/kernel/mm/transparent_hugepage/hugepages-*kB; do echo "$(basename $d) $(cat $d/enabled)"; done`

Revert: `systemctl disable --now nuc16pro-servermax-mm.service` and write `never` back.

### THP defrag: `madvise`, not `defer+madvise`

`defer+madvise` ran from 2026-12-02 to 2026-12-23. Under it `kswapd` reclaimed about 2.3 TB in
21 hours while 7 to 8 GB stayed free: each fault that misses a huge page wakes `kswapd`, which
drops page cache to build one. Six 11-second windows under the normal load of ~100 containers, in
the order A B B A A B (A = `defer+madvise`, B = `madvise`), mean per window:

| counter | `defer+madvise` | `madvise` |
| ------- | --------------- | --------- |
| memory PSI, some | 205 ms | 4.8 ms |
| pages reclaimed by kswapd | 191759 | 0 |
| file refaults | 43149 | 10758 |
| major faults | 20305 | 23253 |
| huge-page faults served | 212 | 155 |

One `defer+madvise` window held most of the pressure (585 ms), but the other two were also above
the `madvise` mean (17 and 12 ms). The cost is fewer huge pages at fault time; `khugepaged` still
collapses memory later. The major-fault difference is inside the spread between windows.

Revert: `echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag`.

### dm-crypt workqueue bypass

The root LV and both media disks are LUKS, so every container read and write pays the
dm-crypt path. dm-crypt defaults to handing crypto to an unbound workqueue and offloading
writes again to a second thread. With hardware AES (this box exposes `vaes`, cipher is
`aes-xts-plain64`, `xts(aes)` resolves to a VAES/AVX2 driver) the encryption is cheaper than
that scheduling round-trip. `no-read-workqueue` / `no-write-workqueue`
([`crypttab(5)`](https://man7.org/linux/man-pages/man5/crypttab.5.html), kernel 5.9+) make
dm-crypt process requests synchronously instead.

The updater rewrites whatever `crypttab` entries the box has (auto-detected, no UUIDs in this
repo), applies them live with `cryptsetup refresh` wherever a keyfile exists, and regenerates
the initramfs for the root entry. Devices unlocked by TPM or passphrase pick the flags up on
the next boot.

Verify: `sudo dmsetup table --target crypt` should show `no_read_workqueue no_write_workqueue`.

### Block layer: tried wbt off plus rq_affinity=2, measured nothing, reverted

The mechanism argument was sound. ADIOS already does latency-targeted arbitration with its
own per-op latency models, so blk-wbt is a second and blinder throttle on top of a smarter
one (upstream reached the same conclusion for BFQ), and `rq_affinity=2` completes on the
submitting CPU rather than its cache group, which should matter on a hybrid part where a
group spans dissimilar cores.

Then it was actually benchmarked, with `fio` on the NVMe behind the LUKS data disk, five
interleaved A/B pairs so drift could not favour one side:

| config | READ KB/s mean / median | WRITE KB/s mean / median |
| ------ | ----------------------- | ------------------------ |
| wbt=0, rq_affinity=2 | 161358 / 163783 | 133294 / 135919 |
| kernel defaults | **164477 / 164417** | 131533 / **136501** |

The spread *within* each config was wider than the difference *between* them, and the kernel
defaults came out marginally ahead on both medians. The change bought nothing measurable on
this workload, so the udev rule was withdrawn. The defaults are also the better-tested path.
`nr_requests=1023` and the ADIOS elevator itself are unaffected and stay.

Worth stating plainly: this is what the rest of this section would look like if it had been
wrong. mTHP has counters behind it, the crypt flags have a dm table behind them, and this one
had only a story, so it went.

### Boot ordering: tuning now lands before dockerd

Measured: `multi-user.target` only went active at **42.8s**, while `docker.service` started at
**19.5s**. Every unit ordered `After=multi-user.target`, which was both tuning oneshots, was
therefore applying CPU, NVMe, NIC and thermal policy *23 seconds after* ~70 containers had
already started, under the firmware's cold-boot power policy. All three tuning units are now
`After=basic.target` + `Before=docker.service`, the same fix already proven for the sched_ext
attach. The healthcheck asserts the ordering every boot so this cannot regress silently again.

### Smaller items

- **zswap pool 20% to 30%.** 12.77M writeouts against 7.88M readins is a pool too small to
  hold the working set, so pages were being pushed out and pulled straight back off the
  encrypted root. The pool is a ceiling, not a reservation.
- **DAMON proactive reclaim: tried, measured, removed.** It was enabled with a 128MiB/s
  quota, a 10ms/s CPU quota and 60s `min_age`, with watermarks deliberately set to
  high=1000/mid=1000/low=0 because this box runs at ~1.5% free memory with most of RAM as page
  cache, so the documented example `wmarks_low=200` would have parked it below its own low
  watermark and it would never have run at all. After ~19 hours:
  `bytes_reclaimed_regions=0`, `nr_reclaimed_regions=0`, while `nr_quota_exceeds=2` proved the
  kdamond was alive and actually hitting its quota, and the box was still holding 6.6GB of
  swap. It ran, it cost CPU, and it reclaimed nothing measurable. The reason is that MGLRU
  (fully enabled at `0x0007`) plus the zswap shrinker already drain cold anon continuously, so
  nothing survives to 60s idle. DAMON is aimed at bursty latency-sensitive reclaim; a media
  server that swaps steadily is not that shape. Asserted `N` so a stale module parameter
  cannot restart it.
- **Docker log rotation** (50m x 3, compressed) merged into the existing `daemon.json`. The
  default json-file driver has no size cap, which on ~70 containers is a real disk-fill risk
  on the encrypted root. dockerd is deliberately *not* restarted by the updater.
- **`noatime`** on the two media data disks (box-local `fstab`, not repo-tracked: the mount
  points and UUIDs are host-specific).
- **Bluetooth stays enabled.** It produces the large majority of the journal error lines on
  this box (9436 of 10182 in one boot) because it keeps finding nearby devices it cannot pair
  with, and disabling it was briefly attempted for that reason. That was wrong: Home Assistant
  uses the adapter for its BLE integrations (the container is privileged, `net=host`, with
  `/run/dbus` bind-mounted, talking to `hci0` via BlueZ). Log noise is cosmetic, a broken smart
  home is not. The healthcheck reports bluetooth state and flags neither direction, because
  whether it is on is an operator decision and not a health defect. A plain `systemctl disable`
  does not survive a reboot here anyway, since systemd presets and the bluez postinst re-enable
  it.

### Tested and rejected

| candidate | verdict |
| --------- | ------- |
| **KSM** (kernel samepage merging) | **Rejected on measurement.** Enabled with `advisor_mode=scan-time`; after 436 full scans and 1.6M pages scanned it had merged **15 pages** with `general_profit = -1884032`, a net *loss* of ~1.8MB. KSM only examines memory a process opted in via `MADV_MERGEABLE`/`PR_SET_MEMORY_MERGE`, and Docker sets neither; container image layers are already shared through the overlayfs page cache. Asserted off so a default flip cannot re-enable it. |
| **irqbalance** | Not installed. It has no awareness of P/E/LP-E asymmetry, so on this part it can migrate a NIC queue's IRQ onto a low-power core. The kernel's default spread plus `threadirqs` is left in place. |
| **`nohz_full` / `rcu_nocbs`** | Available in the config (`CONFIG_NO_HZ_FULL=y`, `CONFIG_RCU_NOCB_CPU=y`) and deliberately unused. Both are for pinned, isolated, single-tenant-per-core workloads; on a box with ~70 containers freely scheduled across all 16 cores they cost housekeeping-CPU capacity and gain nothing. |
| **`mitigations=off`** and per-mitigation opt-outs | Permanently off the table. The box is internet-exposed with published ports. |
| **`split_lock_mitigate=0`**, `kernel.watchdog=0` | Rejected: the first lets a misbehaving container stall the memory bus for everyone, the second removes hang detection from a machine that is administered remotely. |
| **RAPL / PL1 / PL2 writes, C-state forcing, `performance` governor pinning** | Unchanged. The 356H is silicon-capped at 80W MTP and light cores releasing power budget is what lets loaded cores turbo. See [section 20](#cpu-frequency-power-limits-and-fans). |
| **scx_flash explicit `server_mode` flags** | Left alone. `config.toml` sets `default_mode = "Server"`, but per the scx_loader schema a mode only means something if a `[scheds.'flash'] server_mode = [...]` array defines flags, so flash currently runs with its own upstream defaults, confirmed by `ps` showing zero arguments. That is a healthy, supported state (attached, `NRestarts=0`), so the mode line is cosmetic rather than broken and the scheduler was not touched. |
| **Jumbo frames, `busy_poll`, coalescing changes** | Not pursued: WAN-capped upload workload on a 1500-MTU LAN with mixed clients, and `rx-usecs=3` is already the aggressive end. |

---

## 11. Hardware ceiling audit

What is actually maxed, and what cannot be. Read from hardware registers rather than
inferred, so this is a factual ledger rather than an aspiration. It exists so that a future
"max everything out" pass starts from what is already at its limit instead of re-litigating
it.

| component | measured state | verdict |
| --------- | -------------- | ------- |
| CPU | `cpuinfo_max_freq` 4.7GHz == `scaling_max_freq`, `no_turbo=0`, `max_perf_pct=100`, no core capped | **at ceiling** |
| Instruction set | `avx2` + `avx_vnni`, **no AVX-512 of any kind** | **x86-64-v3 is a hard ceiling**; v4 is impossible on this silicon, never propose it |
| PCIe | every device negotiates at its full `LnkCap`: Crucial P310 16GT/s x4 (Gen4), Micron 2200 8GT/s x4 (Gen3, the drive's own limit), both I226-V 5GT/s x1 | **at ceiling**, nothing under-negotiating |
| iGPU (Xe3) | `max_freq` == `rp0_freq` == 2450MHz | **unrestricted** |
| Memory | 2x16GB DDR5-4800 running at 4800 MT/s on **both** controllers | at these modules' rated max |
| Ethernet | both ports 2500Mb/s full duplex | I226-V silicon max |
| USB | root hubs at 20000M/x2 | USB 3.2 Gen2x2 max |
| Thunderbolt | `domain0` present, nothing attached | n/a |
| Display | all four DP/HDMI connectors disconnected | headless, nothing to tune |
| WiFi (BE211) | associated 5GHz ch161 at **80MHz HE (WiFi 6)**, MCS11 NSS2, 1200Mbit tx | **not** at ceiling, but the limit is the AP (WiFi 6, no 6GHz/320MHz) and `wlo1` is failover-only behind bond0 |

Idle cores sitting at 400MHz is the intended power-budget sharing on an 80W-capped part, not a
fault. One PCIe root port reporting width `x0` is an empty slot, not a defect.

**What is left is physical, not configuration:**

1. **Memory is the real bottleneck.** 30% of zswap writeouts get read back and the box holds
   several GB of swap. No kernel setting fixes a capacity shortage; larger or faster SODIMMs
   would outweigh every software change in sections 10 and 11 combined.
2. **WiFi** needs a WiFi 7 AP to reach 320MHz. It is a failover path, so this is low value.
3. **The Micron 2200 is a Gen3 drive.** x4 Gen3 is its ceiling; only a newer drive changes it.
4. **Sustained CPU power** is bounded by the 80W MTP silicon cap and the cooler, both
   BIOS-owned ([section 20](#cpu-frequency-power-limits-and-fans)).
5. **`mitigations=auto`** stays. Internet-exposed box; this is a security decision, not a
   missing optimisation.

---

## 12. Verification discipline

Why part of section 10 was withdrawn. Round two originally shipped four changes on mechanism
alone. They were then measured, and two did not survive. The rule this establishes for this
repo:

**A tuning change stays only if it has a number behind it.** mTHP has per-order allocation
counters. The dm-crypt flags have a `dmsetup table` line. KSM had `general_profit`, DAMON had
`bytes_reclaimed_regions`, and the block-layer knobs had an fio A/B; all three of those numbers
came back negative, zero, or noise, so all three are gone.

Practical notes for benchmarking this specific box:

- There was **no benchmark capability at all** until `fio` was installed. Mechanism-only
  reasoning is what let two unverifiable changes ship, so measure before claiming.
- The box idles around load 5 with ~70 containers. **fio deltas under roughly 5% are noise
  here.** Interleave A/B/A/B so drift cannot favour one side, run at least five pairs, and
  compare medians as well as means. A single before/after pair is worthless.
- Hardware ceilings (section 11) come from registers and are deterministic; those do not need
  repeated sampling, unlike throughput.

This rule also covers documentation. A claim in these files is only allowed to outlive the
measurement that produced it if someone re-checks it, which is what section 13 is.

---

## 13. Routine checkup (2026-09-01)

Two specific doubts were raised and both were chased to a definite answer.

### "Vulkan is not hardware" is correct, and it must stay that way for now

The box forces software Vulkan (lavapipe) via `/etc/environment` and a
`gnome-remote-desktop.service` drop-in, so anything that opens a Vulkan device gets llvmpipe:

```
driverName = llvmpipe   deviceName = llvmpipe (LLVM 21.1.8, 256 bits)
```

Forcing the hardware ICD (`/usr/share/vulkan/icd.d/intel_icd.json`) does now enumerate the real
GPU cleanly, which is a genuine change since the workaround was written:

```
deviceName = Intel(R) Graphics (PTL)   deviceType = INTEGRATED_GPU
driverName = Intel open-source Mesa driver   Mesa 26.0.8   ERRORS: 0
```

**That is not sufficient evidence to remove the workaround, and it was nearly mistaken for it.**
`vulkaninfo` only enumerates: it creates an instance and queries properties. The July SIGSEGV was
in `GrdHwAccelVulkan`, on the PipeWire **dmabuf import plus compute colour-convert** path, which
`vulkaninfo` never touches. Enumeration working proves nothing about the path that crashed.

The decisive fact is the Mesa version. The relevant upstream fix, *"ANV: dEQP ASTC tests crash w/
FPE_INTDIV on Xe3"*, shipped in **Mesa 26.1.2**. This box runs **26.0.8**, and 26.0.8 is the newest
build Ubuntu resolute offers (`apt-cache policy` shows candidate == installed). So the box does not
have the Xe3 ANV fixes, and the crash conditions are still present.

Corroborating, and easy to misread: there have been **zero** GRD crashes and zero ANV segfaults this
boot. That is the workaround doing its job, not evidence the bug is gone. The Intel ICD is never
loaded, so it cannot crash.

**Verdict: keep the lavapipe pin.** Revisit when Mesa >= 26.1.2 reaches this release. The cost is
narrow: the RDP colour-convert runs on CPU, H.264 encode stays hardware VAAPI, and VA-API is a
completely separate stack that is unaffected (45 profiles, iHD 26.3.2 live). Plex, HA, metube and
convertx transcode through `/dev/dri` on VA-API and never touch Vulkan.

### `scxctl get` says "with its own defaults", which is expected

The recollection that it used to say Server mode is half right. The loader *is* applying Server
mode; the string just reports the argument state. The evidence:

```
scx_loader[..]: switching Flash with mode Server..
scx_loader[..]: WARN: switching Flash to Server mode, but no mode-specific
                arguments are configured; the scheduler will run with its own defaults
SchedulerMode (DBus property) = 4        # 4 = Server
/proc/<pid>/cmdline            = "scx_flash"   # no args
```

Mode selection is working and `config.toml`'s `default_mode = "Server"` is honoured. What is
absent is a `[scheds.'flash'] server_mode = [...]` array defining *which flags* Server mode should
pass, so the loader falls through to flash's upstream defaults and says so. Flash is attached with
`NRestarts=0`; this is a healthy state, and the wording changed because newer scx-loader added that
explicit warning.

Deliberately not "fixed" by inventing flags. Flash's defaults (`--slice-us 700`,
`--slice-us-lag 20000`) are upstream's tuned values, and picking different numbers without an A/B
on this workload would be exactly the mechanism-only change that section 12 exists to prevent.

### Version mismatch explained

`scxctl`/`scx_loader` report **1.1.2** while `scx_flash` reports **1.1.3**. Not a packaging fault:
`sched-ext/scx` latest release is v1.1.3, but `sched-ext/scx-loader` is a **separate repository**
whose newest tag is **v1.1.2**. The build script tries the matching tag and falls back to the
default branch, so 1.1.2 is the newest loader that exists. Both are current.

### Everything else

Kernel auto-tracked to **7.2.2**, which kernel.org confirmed was the latest stable at the time
(7.3 was still `-rc1`), and scx is at the latest v1.1.3. The no-pinning pipeline working
unattended again. Healthcheck `warnings=0`, 0 failed units, 80 containers 0 unhealthy, 0 throttle
events at 73C, bond 2/2, dm-crypt 3/3, all four tuning units confirmed applying **before** docker.

mTHP at scale, the headline win, keeps holding: **74.3M** huge-page allocations at 98-99% success
(16k 22.5M, 32k 13.4M, 64k 38.4M) against PMD's 10%.

One number worth watching: the zswap refault ratio has risen from 30% to **56%**, and swap sits at
10GB. That is the RAM-capacity ceiling from section 11 asserting itself as the container count grew
to 80, not a tuning regression. No software setting fixes it.

---

## 14. Drift check corrected (2026-09-13)

The version drift check was failing with a kernel mismatch that was not real. It compared the
repo's newest kernel release against **kernel.org** latest stable, but this pipeline does not
build from a kernel.org tarball. `scripts/build-cachyos-server.sh` clones
`CachyOS/linux-cachyos` and sources the `linux-cachyos-server` PKGBUILD for `pkgver`, so the
CachyOS PKGBUILD version is the only upstream the pipeline can act on.

The three versions at the time of the alarm:

| source | version | meaning |
| ------ | ------- | ------- |
| kernel.org latest stable | 7.2.5 | what the check was comparing against |
| CachyOS `linux-cachyos-server` PKGBUILD | 7.2.4 | what the build actually consumes |
| newest release in this repo | 7.2.4 | what the pipeline produced |

The repo was correct and the check was wrong. Failing on kernel.org also made it an alarm with
no fix available: nothing here can make CachyOS rebase onto a newer stable.

What changed in `version-drift-check.yml`:

- The **failure condition** now compares the newest repo release against the CachyOS PKGBUILD
  version, read straight from the raw PKGBUILD with `grep`/`sed` rather than by sourcing
  third-party shell in CI. An unparseable `_major` fails the job loudly, so a CachyOS layout
  change surfaces as a red check instead of a silent comparison against an empty string.
- **kernel.org is still reported**, as a non-failing context line showing how far CachyOS
  trails mainline. Losing that visibility was the one real thing the old check provided.
- **Release selection is by version, not list order.** The old code took the first `^v[0-9]`
  row from `gh release list`. Releases published in the same batch can share a `createdAt`
  timestamp, and ordering between ties is not guaranteed, so it could pick an older tag and
  invent drift. It now extracts all matching tags and takes the maximum via `sort -V`, which
  also fixes plain lexical sort ranking `7.2.4` above `7.2.10`.
- **Schedule is every 4 hours** (`0 3-23/4 * * *`) instead of once daily at 06:15 UTC. The old
  time sat before the 09:00 build, so the check always graded the previous day's output.
- **The check is coupled to the builds properly.** Cron alone only bounds staleness; it cannot
  guarantee the check runs after a build finishes. A `workflow_run` trigger on all three build
  workflows fires the check the moment one completes. Those workflow names must match the
  build workflows' `name:` fields exactly, because GitHub silently never fires a `workflow_run`
  trigger naming a workflow it cannot resolve.

`CACHY_VARIANT` is pinned to `linux-cachyos-server` in the check's `env:` block to match what
both build workflows pass to the build script. Verified at the time of the fix: both
`build-cachyos-server.yml` and `build-cachyos-server-oracle.yml` pass
`CACHY_VARIANT="linux-cachyos-server"`, and CachyOS's `linux-cachyos-rc` variant sits at 7.3.0,
which confirms 7.2.4 on the server variant is deliberate rather than a stalled repo.

## 15. Drift check now clears the drift, and the CI got its own CI (2026-09-17)

Finding 14 made the drift check correct. It was still only a smoke alarm: it compared, it went
red, and then it waited for the relevant build workflow's next daily cron. Between an upstream
release and that cron the box was knowingly behind for up to 24 hours, with a red badge nobody
could act on. Three consecutive scheduled runs failed on exactly that, all reporting the same
real gap (CachyOS 7.2.6, newest release here 7.2.5) and none of them doing anything about it.

The check now dispatches the build that closes the gap: kernel drift starts
`build-cachyos-server.yml`, scx drift starts `build-scx-schedulers.yml`. Neither is forced,
because each build's own pre-flight skips a version that already has a release, and that
idempotency is exactly what makes a redundant dispatch harmless.

### Three constraints shaped the design

**Recursion is a real failure mode, not a theoretical one.** `workflow_dispatch` is one of the
two events GitHub explicitly exempts from "events triggered by `GITHUB_TOKEN` do not create a
new workflow run". So a dispatch from this check really does start a build, and that build's
completion really does re-trigger the check through `workflow_run`. On the happy path that
terminates, because the build publishes a release and the drift clears. On the failure path it
does not: a build that fails, or one whose pre-flight skips a version that never produced a
release, leaves the drift in place and gets dispatched again, forever.

The guard is structural rather than clever. The dispatch step is gated off the `workflow_run`
trigger entirely, which makes the 4-hourly cron the only dispatch clock. A build completion can
report, but it can never re-arm the build.

**The Oracle A1 cross-build is never dispatched.** It is the fallback for when the
GitHub-hosted build fails, it runs on a self-hosted machine that may be powered down (a
dispatch would queue indefinitely rather than fail), and racing the two can publish two
releases for one kernel version. Its own 21:00 UTC cron already covers the case it exists for.

**A GitHub expression trap almost made the whole thing inert.** The dispatch gate was first
written as `inputs.auto_build != false`. On a `schedule` event there is no `inputs` context, so
that operand is null, and GitHub compares mixed types by casting both sides to numbers: null
becomes 0 and `false` becomes 0. `null != false` is therefore **false**, and the step would
have been silently skipped on the one trigger allowed to dispatch. No error, no annotation, the
step simply shows as skipped. It is written as an event guard now:

```yaml
if: >-
  github.event_name != 'workflow_run' &&
  (github.event_name != 'workflow_dispatch' || inputs.auto_build) &&
  (steps.resolve.outputs.kernel_state == 'DRIFT' || steps.resolve.outputs.scx_state == 'DRIFT')
```

Neither `actionlint` nor `zizmor` flags the broken form. Both spellings are valid syntax.

### Badge semantics changed

| state | job |
| ----- | --- |
| no drift | green |
| drift, build dispatched by this run | green |
| drift, build already queued or running | green |
| drift still present after a build completed | **red** |
| dispatch itself failed | **red** |

Red now means the pipeline is genuinely broken rather than merely behind. The old red window
between an upstream release and the next daily build was noise, and noise on a badge trains
people to ignore it.

### Silent-failure surfaces that got closed

A `workflow_run` trigger naming a workflow it cannot resolve **fails open**: GitHub neither
errors nor fires it. A rename of any build workflow therefore used to degrade this check to
cron-only with no signal anywhere. A step now reads each build workflow's own `name:`, asserts
it appears in the `on.workflow_run.workflows` list, and cross-checks that the dispatch targets
are registered with GitHub Actions, so that degradation is a red job.

### Nothing was auditing the CI

The workflows build a kernel and publish it to a machine on the open internet, and nothing
reviewed them. `lint-ci.yml` now runs actionlint (checksum-pinned), zizmor for Actions-specific
security, shellcheck over `scripts/` at error severity, and a regeneration check on the
updater. Its first run failed on its own file, catching markdown backticks inside a
single-quoted `printf` (`SC2016`), and then a comment beginning with the linter's own name,
which is parsed as an inline directive rather than prose (`SC1073`). Both were reachable only
through actionlint's shellcheck integration, which spawns a process per `run:` block: fast on
the Linux runner, unusably slow under Windows, so local checking had skipped it.

zizmor's findings across the existing workflows were real and are fixed: workflow inputs and
third-party API strings (the sched-ext tag, the `force` input) reached the shell by string
interpolation into `run:` bodies and now arrive through `env`, quoted on use; every checkout
sets `persist-credentials: false`; each file starts at `permissions: {}` with jobs widening to
exactly what they need. The one suppression is the `workflow_run` trigger itself, annotated in
place with the reason it is safe here: it triggers only on this repo's own workflows, checks
out the default branch rather than any PR head, and runs nothing from the triggering run.

### Release assets carry provenance

Every published `.deb` and scx binary now gets a signed SLSA build-provenance attestation from
the workflow's own OIDC identity. `SHA256SUMS` proves a file was not altered in transit; the
attestation proves which workflow run, from which commit, produced it, which is the stronger
claim on a box that installs these packages unattended. Verify with:

```bash
gh attestation verify linux-image-*.deb \
  --repo AmirulAndalib/asus-nuc16pro-cachyos-server-edge-kernel
```

The attest step runs **after** the release, not before. Attestation is additive, and a Sigstore
outage must not discard a kernel that already built for six hours and published successfully.

### Verified in production, not just reasoned about

The dispatch path was exercised end to end on 2026-09-17 rather than left as static analysis:

- a manual run found the real 7.2.6 drift and dispatched `build-cachyos-server.yml`
  (`event=workflow_dispatch`); the job reported `DRIFT - build dispatched` and went **green**,
  where the three preceding scheduled runs on the same drift had gone red and done nothing
- the dispatched build's pre-flight did **not** skip, confirming it resolved a version with no
  existing release
- the next 4-hourly cron, firing while that build was still running, hit the in-flight guard:
  `skipping dispatch of build-cachyos-server.yml, a run is queued or in progress`, reported
  `DRIFT - build already running`, and stayed green. `gh run list` confirmed exactly one kernel
  build existed, so the guard prevented a duplicate rather than merely claiming to

Separately, `build-scx-schedulers.yml` ran on its own cron with the modernised file and
succeeded, which validated the boolean-input-through-`env` pattern on the schedule path where
`inputs` does not exist: `FORCE_BUILD` arrived empty and correctly did not force.

### Deliberately not done

The two kernel build workflows are roughly 95% identical and an obvious candidate for a
`workflow_call` reusable workflow. It was left alone. They diverge on runner (hosted versus
self-hosted label set, which forces `runs-on` through `fromJSON` on an input), timeout, swap
size, Docker build path (Buildx with GHA cache versus plain `docker build`), ccache key,
validation strategy (QEMU/KVM boot test versus package content inspection), and the
cross-compile environment. Collapsing that into one parameterised workflow means roughly eight
inputs and several conditional steps, which is not obviously simpler than two readable files,
and it is a refactor with a six-hour feedback loop on a pipeline that currently works. Doing it
in the same change as the drift plumbing would also have given any breakage two candidate
causes.

---

## 16. Three-way benchmark: stock vs servermax vs ultimate (2026-09-26)

Section 12 set the rule that a tuning change needs a number behind it, but the box had no way
to produce one. `scripts/nuc16pro-bench.sh` is that missing capability, and this is its first
real result: an interleaved, order-rotated comparison of three runtime profiles on the live
box while it served its normal ~91 containers.

**Scope, stated plainly.** All three profiles run on the SAME kernel. This measures the
runtime tuning layer only. It cannot A/B the kernel build itself (ThinLTO, x86-64-v3, HZ=100,
preempt=lazy, ADIOS compiled in), because that needs a reboot into a different kernel image,
and only the CachyOS kernel is installed. "stock" below means this kernel with the tuning
removed, not the stock Ubuntu kernel.

| profile | what it is |
| ------- | ---------- |
| stock | EEVDF (scx detached), PMD-only THP, mq-deadline + nr_requests 64, distro sysctls (swappiness 60, cubic, pfifo_fast) |
| servermax | what this repo ships: scx_flash, mTHP 16k/32k/64k, ADIOS + nr_requests 1023, bbr + fq, swappiness 10 |
| ultimate | servermax plus the candidates under test: `scx_flash --slice-us 3000`, `tcp_slow_start_after_idle=0`, `tcp_notsent_lowat=128k` |

### Results

5 rounds per benchmark, 12s per run, profile order rotated every round. Medians shown;
"noise floor" is the larger of the two within-profile spreads, expressed as a percentage.

| benchmark | stock vs servermax | ultimate vs servermax | noise floor | verdict on ultimate |
| --------- | ------------------ | --------------------- | ----------- | ------------------- |
| cpu throughput | -0.7% | -0.4% | 28.3% | NOISE |
| context switch | -16.8% | -9.4% | 33.0% | NOISE |
| fork/exec churn | -14.0% | +3.2% | 18.3% | NOISE |
| disk 4k randread | +14.7% | +1.4% | 14.2% | NOISE |
| loopback TCP | +48.7% | -0.5% | 9.1% | NOISE |

Correction (2026-12-22): the disk rows in this section read RAM, not a disk (finding 27, bug 4).

### What this settles

**The ultimate profile does not ship.** Not one of its three candidates cleared the noise
floor on any benchmark. The `scx_flash` server slice was the single biggest unexploited lever
in this repo: `config.toml` sets `default_mode = "Server"` but defines no `server_mode` flag
array, so flash has always run upstream defaults, and section 10 explicitly left it alone for
want of a measurement. It now has one, and the answer is that a 3000us slice buys nothing
here. The `[scheds.flash] server_mode` array stays absent, and that is now a measured
decision rather than an open question.

Correction (2026-12-04): that slice result does not stand. scx_loader looks up per-scheduler
flags by the full binary name (`[scheds.scx_flash]`), so the `[scheds.flash]` table the bench
wrote was ignored and the "ultimate" arm ran flash with its default flags, the same as
servermax. The scheduler half of this comparison was A against A. Section 22 replaces flash
altogether, so the question is closed rather than reopened.

**The binding constraint is no longer any kernel knob: it is measurement noise.** The
within-profile spread on this box ranges from 9% (loopback) to 33% (context switch) while it
serves live traffic. Any tuning change worth less than roughly a third of a context-switch
benchmark is unprovable here without quiescing the machine, and quiescing it means taking down
DNS, Plex and Home Assistant. That is the real ceiling, and it retroactively justifies the
section 10 decision to withdraw the wbt/rq_affinity change on a sub-5% fio delta.

**scx_flash earns its place on scheduler-shaped work.** servermax beats stock by 16.8% on
context switching and 14.0% on fork/exec churn. Both sit under the noise floor so neither is
proof, but the direction is consistent and it is the workload shape this box actually has:
~91 containers, not one hot loop. Nothing here argues for going back to EEVDF.

### Two results that look like wins and are not

**Loopback TCP, stock +48.7%.** This one clears its noise floor, and it is still not a reason
to change anything. stock uses cubic with pfifo_fast; servermax uses BBR with fq. On loopback
there is no bottleneck link and no real RTT, so fq's pacing is pure overhead and BBR's
bandwidth probing has nothing to discover. That is a known property of measuring BBR on a
zero-latency path, not a defect in the setting. BBR plus fq is chosen for the real 2.5GbE
bond and the WAN upload path, neither of which this benchmark touches. The honest conclusion
is that the loopback benchmark cannot answer the BBR question; a proper answer needs iperf3
against a second host. That test was then run and is recorded in section 17, which also
corrects this sentence: the traffic did not cross the bond, because the bond carries no
outbound traffic at all.

**Disk 4k randread, stock +14.7%.** It clears its floor by 0.5 points, which is not a margin
worth acting on, and the shape of the data argues against it: stock's spread is 300714 IOPS
(31% of its own median) while servermax's is 32905 (3.4%). ADIOS is dramatically more
consistent; mq-deadline occasionally spikes higher. A single 4k randread pattern is also a
poor proxy for ~91 containers doing mixed IO through LUKS. Not actionable as it stands.

### Method notes worth keeping

The first run of this harness used a fixed profile order and produced a clean-looking and
completely false result: stock flat near 39000 while servermax climbed 36139 to 38747 across
rounds, which read as "stock wins CPU by 8%". It was position bias. Whichever profile ran
first each round benchmarked on a machine that had just finished settling, and the later ones
paid for a scheduler restart. Rotating the order per round removed the effect entirely and the
same comparison came back as -0.7%, which is to say nothing at all.

The harness proves itself before it is trusted: `nuc16pro-bench.sh selftest` runs two
identical profiles against each other and must report NOISE. It does.

Every profile switch is reverted on exit, including on interrupt, and the restore is verified
against scx attachment, mTHP orders, the IO scheduler, swappiness, congestion control and the
zswap compressor. After this run the box was confirmed back on servermax on every one.

---

## 17. The 2.5GbE bond carries no outbound traffic; WiFi 7 MLO is the real path (2026-09-26)

Chasing the BBR question from section 16 onto a real network turned up something much larger
than the congestion-control answer.

### What was found

`ip route get <lan-peer>` resolves to `dev wlo1`. There is no bond0 route in the table at
all: `ip route show dev bond0` returns nothing, and the only LAN route is
`<lan-subnet> dev wlo1 ... metric 600`. bond0 holds an address but has nowhere to send.

Interface counters since boot make it unambiguous:

| interface | rx | tx |
| --------- | -- | -- |
| wlo1 | 21 GB | **467 GB** |
| bond0 | 7 GB | **0 GB** (see note) |
| enp86s0 | 3 GB | 0 GB |
| enp87s0 | 3 GB | 0 GB |

Measured directly: an iperf3 transfer of 3053 MB moved 3053 MB on wlo1 and exactly 0 on
bond0 and both of its slaves.

Note on that zero: it was zero at the moment of discovery, before anything in this audit ran.
bond0's counter is no longer zero today, because the `--bind-dev` comparison further down this
section deliberately forced about 4 GB through it. Nothing else has ever used it.

Inbound still arrives over ethernet (bond0 rx is 7 GB) because the switch ARPs for the bond's
address and the link answers. Outbound leaves over WiFi. That asymmetry is precisely why
`rp_filter=2` (loose) is required in `sysctl.d/99-nuc16pro-servermax.conf`; strict reverse-path
filtering would drop these packets.

### The link the traffic actually uses

The AP is a WiFi 7 unit sitting immediately beside the box, and the association is nothing
like the 80MHz WiFi 6 link recorded in section 11:

```
Link 0  2462 MHz      Link 1  5805 MHz      Link 2  7055 MHz     (Multi-Link Operation)
tx bitrate: 5187.1 MBit/s   320MHz   EHT-MCS 12   EHT-NSS 2
signal: -12 dBm
```

Three simultaneous bands at 5187 Mbit/s of PHY rate, at a signal level that means the radio is
effectively touching the AP. Section 11's entry saying WiFi is "not at ceiling, but the limit
is the AP (WiFi 6, no 6GHz/320MHz)" is obsolete: the AP was replaced and that limit is gone.

### Which path is faster: measured three ways, and the answer is "the client decides"

The obvious next question is whether WiFi is beating the bond. The first attempt to answer it
was wrong, and the corrected answer is more interesting than either.

The test client reaches the network through a 2.5GbE switch, so any measurement between these
two machines is capped by that segment rather than by the link under test. Three paths were
measured with 4 streams for 8 seconds each:

| path | throughput | retransmits |
| ---- | ---------- | ----------- |
| NUC wlo1 (WiFi 7 MLO) to client on ethernet | 2.32 Gbit/s | 0 |
| NUC bond0 forced with `--bind-dev`, client on ethernet | 2.36 Gbit/s | 24925 |
| NUC wlo1 to the same client on its own WiFi 7 radio | 0.658 Gbit/s | 1 |

Three things fall out of this.

**Wired and wireless are indistinguishable to this client.** 2.32 against 2.36 Gbit/s is a 2%
gap with both sitting at roughly 92% of a 2.5GbE segment. Neither link is the bottleneck. An
earlier draft of this section claimed WiFi was "the faster path" on the strength of a single
2.29 Gbit/s figure; that number was the ceiling of the client's switch hop, not of the radio,
and the bond matches it when asked. Separating them needs a client that is not behind a 2.5GbE
hop, which this deployment does not have.

**Wireless to wireless is the configuration to avoid.** Moving the client onto its own WiFi 7
radio collapsed throughput to 658 Mbit/s, roughly 28% of the wired-client result, because both
stations then contend for the same airtime and the AP has to receive every frame before
re-transmitting it. This matters for how the box is measured in future: benchmarking the NUC's
WiFi against a wireless peer understates it by more than 3x. Test against a wired peer.

**The bond's retransmit count is the real signal in that table.** 24925 retransmits against
zero on WiFi, for a 2% throughput gain. That is not evidence the bond is unhealthy on its own
merits: forcing traffic out bond0 with `SO_BINDTODEVICE` while the return path still arrives
over WiFi creates exactly the asymmetry that provokes it. It does say that bond0 cannot simply
be forced into service one socket at a time, and that any future move back to wired has to fix
the routing properly rather than pin individual applications to the interface.

What this does establish is that **bond0 is fully functional hardware**: bound explicitly it
moves 2.36 Gbit/s, both slaves link at 2500 Mbps full duplex, and it is not a dead link. It
simply has no route.

### Status: accepted, not fixed

This is recorded as the operator's deliberate position rather than a defect to repair. WiFi 7
MLO is at least the equal of the wired bond on every measurement available here, the AP is
adjacent to the box, and the traffic is not being slowed by using it.

Nothing was changed on the box. Re-pointing the default route at bond0 is exactly the
operation that has dropped SSH on this machine before and needs console access to recover, so
it is not something to attempt remotely for a path that is currently slower anyway.

What this does change is the documentation. The repo described a 2x2.5GbE bond as the primary
path with WiFi as failover. The truth is the reverse, and several things tuned for the bond
are inert while that remains true:

- the igc ring buffer sizing (rx=4096 tx=4096) applies to interfaces carrying zero outbound bytes
- the balance-xor / layer3+4 hash policy is not distributing anything
- `bond0` rx drops and errors are still worth watching, because inbound does use it

### Honest correction to section 16

Section 16 proposed testing BBR "against a second host across the bond". That test was run and
BBR held up, but it crossed WiFi, not the bond, because the bond cannot send. The result
stands as a real-network measurement, but it crossed WiFi: the word "bond" in that sentence
was wrong.

---

## 18. Deep audit: zswap was leaking to disk, and the kernel was built -O2 (2026-11-13)

A full read of every tracked file plus a live audit of the box. Most of what it found was
documentation that had stopped being true and small robustness gaps. Two findings were not
small, and both had been sitting in plain sight behind a number that looked healthy.

### The zswap shrinker was evicting to disk with the pool nearly empty

Earlier sections tracked a "zswap refault ratio" (`zswpin / zswpout`) and read a high value as
an under-sized pool, which is why the pool ceiling went from 20% to 30% in section 10. That
ratio measures something harmless: compressed pages being reused from RAM, which is zswap
working. The counters that cost something were never looked at. After 11.6 hours of uptime:

| counter | value | meaning |
| ------- | ----- | ------- |
| `zswpout` | 25,170,953 | pages compressed into the pool |
| `zswpwb` | 5,372,462 | compressed pages written back to the swap device |
| `pswpout` | 5,372,462 | all pages written to the swap device |
| `pswpin` | 4,032,292 | pages read back from the swap device |
| `pool_limit_hit` | 0 | times the pool reached its ceiling |
| pool size | 484 MB | 1.5% of RAM, against a 30% ceiling |

`zswpwb` equals `pswpout` to the page. Every disk swap-out on the box was the zswap shrinker
evicting a page the pool had room to keep, and three quarters of those pages were then
faulted back in from the encrypted NVMe. That is 20GB written and 15GB read in half a day,
for data that compresses about 4:1 and would have fitted in roughly 3GB of RAM.

The shrinker (`zswap.shrinker_enabled=1`, set by this repo through both the kernel command
line and the Kconfig fragment) writes back under memory pressure. It suits a machine whose
pressure comes and goes. This one is under permanent page-cache pressure from a torrent client
reading hundreds of GB a day, so the shrinker never stops. Raising the pool ceiling could not
help, because the ceiling was never the limit.

A/B on the live box, same workload, consecutive windows:

| window | `zswpwb` delta | `pswpin` delta |
| ------ | -------------- | -------------- |
| shrinker on, 120s | +5,257 pages | +2,630 pages |
| shrinker off, 240s | **0 pages** | +5,409 pages (older pages still on disk coming home) |

This is a counter going to zero, not a throughput delta inside the noise floor, so it does not
need the interleaved-pairs treatment from section 12. The shrinker is now off in three places:
the kernel command line, the Kconfig default, and `nuc16pro-servermax-mm.service`, which
asserts it at runtime so the change does not wait for a reboot. zswap still evicts by LRU if
the pool ever reaches `max_pool_percent`, so the limit is intact; only the early eviction is
gone. The healthcheck reports `zswpwb` and `pswpin` and flags the shrinker if it comes back.

What to watch afterwards: the pool should grow to a few GB and `pswpin` should decay toward
zero as pages that are still on disk migrate back. If `pool_limit_hit` starts counting, the
30% ceiling has become the real limit and that is the moment to revisit it.

### The kernel was -O2; CachyOS ships -O3

`scripts/build-cachyos-server.sh` copies the base `config` from the PKGBUILD directory and
merges the servermax fragment over it. It never runs the PKGBUILD `prepare()` function, and
`prepare()` is where CachyOS applies its own defaults with `scripts/config`. The base file says
`CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y`; `prepare()` flips that to `-O3` because `_cc_harder`
defaults to `yes`. So every kernel this pipeline has published was built `-O2` while every
stock CachyOS kernel is `-O3`, and nothing reported it.

The fragment now sets `CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3=y` and also
`CONFIG_X86_64_VERSION=3`, so the v3 baseline is expressed in Kconfig as well as in `KCFLAGS`.
The build reads both back from the final `.config`, writes the real optimisation level into
`BUILD_MANIFEST`, and warns if either failed to apply.

This one is stated honestly as **parity, not a measured win**. It cannot be A/B tested with
`nuc16pro-bench.sh`, which compares runtime profiles on one kernel image, and section 16 put
the noise floor at 28-33%. It ships because the deviation from upstream was an accident of how
the config is assembled, not a decision, and `-O3` is the configuration CachyOS tests and
releases. The rest of `prepare()` was compared option by option: timer frequency, preemption,
THP mode and LTO differ from upstream here on purpose and are unchanged.

### Sustained CPU power is limited by the cooler, at about 57W

A 75 second all-core run, sampled every 5 seconds:

| state | package power | package temp | PL1 (MSR / MMIO) | limit reason |
| ----- | ------------- | ------------ | ---------------- | ------------ |
| idle, live load | 12-15 W | 66-83 C | 200 W / 95 W | none |
| all-core, 5s to 75s | 56-58 W | 95-96 C | 200 W / 95 W | thermal |

Power limits are nowhere near binding. The package reaches 95C inside five seconds and stays
there at 57W with the thermal bit set in `MSR_CORE_PERF_LIMIT_REASONS`. The thermal target is
95C because `MSR_TEMPERATURE_TARGET` carries a TCC activation offset of 5C below the 100C
TjMax, and that field is locked by firmware: writing `tcc_offset_degree_celsius` returns
`EPERM`. The 80W in the specification is a burst figure on this chassis.

So nothing in this repository can raise sustained all-core throughput. The remaining headroom
is physical and in firmware: the BIOS fan curve, the BIOS TCC activation offset if it is
exposed, thermal interface material, and airflow around the case. Fan control stays with the
BIOS, as before. This also retires the claim in section 11 that sustained CPU power is bounded
by the 80W MTP cap: the cap that binds is thermal, about 23W below it.

### Corrections to earlier sections

- **Section 17, the bond.** The routing was put back as designed at some point after
  2026-09-26. The bond holds the default route at the lower metric and carried several hundred
  GB of egress in one boot; WiFi is the higher-metric fallback and carried none. The igc ring
  sizing and the hash policy are therefore live again, not inert.
- **Section 13, the scx-loader version.** The build fell back to the *default branch* of
  scx-loader when no tag matched scx, so the v1.1.4 release shipped a loader built from v1.1.3
  plus two unreleased commits. It now falls back to the newest release tag.
- **Section 10 and the README's scheduler notes, the boot ENOMEM.** `try_primary` belongs to the direct
  unit, which is disabled once `scx_loader` owns the scheduler. Under the loader the three
  early failures (10.6s to 11.5s) are absorbed by the loader relaunching the scheduler, which
  attaches at 11.8s, before docker starts at 17.4s.
- **Section 11, memory.** "30% of zswap writeouts get read back" described healthy reuse from
  RAM. The real cost was the disk writeback above.
- **The Oracle A1 fallback build** is disabled and its runner is offline. One builder runs.

### What the audit fixed in the updater

| defect | effect | fix |
| ------ | ------ | --- |
| A new scx release restarted the wrong unit | The disabled direct unit was started, the restart "succeeded", and `scx_loader` kept the old binary loaded | Restart whichever unit owns sched_ext |
| Work directory under `/tmp` with fixed file names | A local user could pre-create it and swap a package between checksum and `dpkg -i`, as root | Root-only directory under `/var/cache` |
| Bare `curl`, default 30-release page | A stalled connection held the lock forever; the slower release stream could fall off page one | Timeouts, retries, `per_page=100` |
| Initramfs and grub rebuilt on every run | About a minute of CPU and a 1.0-1.4GB memory peak nightly with nothing changed | Rebuild only when an input changed |
| No retention | 164 logs and 158 backup directories after five months | Keep the newest 60 and 30 |
| `daemon.json` rewritten in place every run | A crash mid-write could leave dockerd an invalid config | Write through a rename, only on change |
| The installed updater never updated | Fixes pushed here did not reach the box without a manual copy | Self-update from the release asset |

In CI: the build pre-flight no longer sources the third-party PKGBUILD in a step that holds a
release-publishing token, the kernel tarball is verified against the PKGBUILD checksum before
it is unpacked, the lint workflow lost the path filter that let `systemd/` and `sysctl.d/`
changes skip the host-data audit, and the repo audit gained a check that the README quotes the
real kernel command line from the updater (it had said `zswap.max_pool_percent=20` for three
months).

### Considered and not shipped

| candidate | why not |
| --------- | ------- |
| `-march=pantherlake` or `-mtune=pantherlake` | Not shipped on 2026-11-13; shipped on 2026-11-30 at the operator's request, see [finding 19](#19-panther-lake-code-generation-and-a-driver-patch-triage-2026-11-30). The boot-test concern in the original row was wrong: the extra extensions are only emitted through intrinsics, so the kernel still boots on the EPYC build runner. |
| AutoFDO / Propeller kernel | Supported by this tree (`CONFIG_AUTOFDO_CLANG`) and the largest remaining compiler lever, but it needs an LBR profile collected on this box, a profile conversion step and a rebuild loop. A project of its own, not an audit fix. |
| Raising `vm.swappiness` now that zswap keeps pages in RAM | Plausible, since compressed RAM is cheaper than re-reading page cache from disk. Change one thing at a time: let the shrinker change settle and read `pswpin` and PSI first. |
| zswap `lz4` instead of `zstd` | The harness has a mode for it. Not run in this pass; with the shrinker off the decompress path matters more, so it is the next measurement to take. |
| Releasing the 512MB kdump reservation | Real RAM on a memory-bound box, but it buys crash dumps on a remotely administered machine. Operator decision; the healthcheck now reports it. |

## 19. Panther Lake code generation, and a driver patch triage (2026-11-30)

### The CPU target

Shipped at the operator's request. No benchmark stands behind it, and none is likely to: the
kernel is compiled with SSE and AVX code generation off, so what changes is instruction
scheduling and cost tuning plus a handful of integer extensions. By the measurement rule in
[section 12](#12-verification-discipline) this is a build choice, not a measured win.

How the flags were chosen, on the box with its own compiler (clang 21.1.8):

- `clang -march=native` resolves to `-target-cpu pantherlake`.
- `-march=pantherlake` alone enables four extensions this SKU lacks (ENQCMD, PCONFIG,
  PREFETCHI, SGX) and leaves out one it has (WBNOINVD).
- `-march=pantherlake -mno-enqcmd -mno-pconfig -mno-prefetchi -mno-sgx -mwbnoinvd` produces
  a predefined-macro set identical to `-march=native` (`comm` of the two sorted lists is
  empty in both directions).

Why `KCFLAGS` and not a Kconfig patch: CachyOS's `Kconfig.cpu` offers only `GENERIC_CPU`,
`MZEN4` and `X86_NATIVE_CPU`. `X86_NATIVE_CPU` is unusable because the build runs on GitHub's
AMD runners, and a custom `MPANTHERLAKE` patch is applied fail-hard at fuzz 0, so the first
CachyOS edit to that file would stop a security release from building. `KCFLAGS` lands after
the arch Makefile's `-march=x86-64-v3`, so it decides code generation for every C object, and
Kconfig stays at `GENERIC_CPU` / `X86_64_VERSION=3` as the floor for the boot-time
required-feature check. The build reads the last `-march` back out of
`kernel/sched/.core.o.cmd` and writes it to `CPU_TARGET` in `BUILD_MANIFEST`. Release tags now
carry `pantherlake` in place of `x86_64v3`.

What it gains over v3 in kernel code: ADX, CLFLUSHOPT, CLWB, CMPCCXADD, FSGSBASE, HRESET,
INVPCID, MOVDIRI, MOVDIR64B, PKU, PREFETCHW, PTWRITE, RDPID, RDRND, RDSEED, SERIALIZE, SHSTK,
UINTR, WAITPKG, WBNOINVD and the XSAVE variants, plus Panther Lake tuning. All except
PREFETCHW are reached only through intrinsics or the kernel's alternatives, which check CPUID
first. That is why the QEMU/KVM boot test on the AMD EPYC runner stays meaningful; the old
rejection in section 18 that said it would crash was wrong.

First build after the change: expect 0% ccache hits, since the flags are part of every hash.

### Every kernel warning on the running 7.3.6, and why none gets a patch

| message | verdict |
| ------- | ------- |
| `WARNING: mm/page_alloc.c:4839` in `__alloc_pages_slowpath`, kswapd0, through `ext4_evict_inode` / `ovl_destroy_inode` / `prune_dcache_sb` | Known upstream: a `__GFP_NOFAIL` allocation from reclaim context, where kswapd carries `PF_MEMALLOC`. Reported on LKML in 2025 and 2026 with no merged fix; the ext4 patch that skips NOFAIL under `PF_MEMALLOC` was rejected because it turns a warning into a filesystem error. Fired once, under the memory pressure below. Carrying that patch would hide a real failure, so no. |
| `xe ... GSC header readout indicates error: 3`, `HuC: invalid GSC reply for version query` | No functional loss: `huc_info` on GT1 reads `status: RUNNING`, `ptl_huc.bin` 10.3.3, so HuC is authenticated through GuC. The box ran GuC 70.58.0 and GSC 105.0.2 (build 1301) from Ubuntu's linux-firmware 20260319, and both blobs differ from upstream linux-firmware (45a6ea8, 2026-11-29). With upstream GuC 70.83.0 and GSC build 1397 in `/lib/firmware/updates/`, the boot of 2026-11-30 logged neither error. |
| `iwlwifi ... iwlwifi-sc-a0-wh-b0-c107.ucode failed with error -2` (c104 to c107) | Not a driver bug: the driver asks for the newest API it supports first. The box loaded `c103` because the Ubuntu package stops there, while upstream ships `c106` and `c107`. With both in `/lib/firmware/updates/`, the boot of 2026-11-30 logged `loaded firmware version 107.1b444747.0 sc-a0-wh-b0-c107.ucode`. |
| `i801_smbus ... SMBus is busy, can't use it!` | The BIOS owns the SMBus. Expected on this board. |
| `ucsi_acpi ... PPM init failed`, `intel-hid ... failed to enable HID power button`, ACPI `AE_NOT_FOUND` in `\_SB.DPTF` | BIOS / ACPI table defects (BIOS GDPTL579.0041). Fixed by a BIOS update, not by the kernel. |
| `Bluetooth: hci0: Failed to get mac access -62` | Recovered at probe; hci0 works and Home Assistant BLE uses it. |
| `sched_ext: flash ... watchdog timeout`, `runnable task stall ... on CPU 8` | A symptom of the OOM below, not a scheduler bug. scx_loader relaunched scx_flash within the same second. |

### Two settings that were not doing what the README said

- **Wi-Fi power scheme.** The BE211 binds the `iwlmld` op mode on 7.x kernels (`lsmod`: `iwlmld`
  loaded, `iwlmvm` absent), but the modprobe file only carried `options iwlmvm power_scheme=1`,
  so the "active" scheme never applied. `iwlmld` takes the same option (`modinfo -p iwlmld`:
  `power_scheme: 1-active, 2-balanced`), and it now has its own line. Separately, 802.11 power
  save is on (`iw dev wlo1 get power_save`); that is NetworkManager's setting, it was never set
  here, and the README now says so instead of claiming Wi-Fi power save is off.
- **PXP.** The kernel logs `PXP requires PTL GSC build 1396 or newer`; Ubuntu's package carries
  build 1301 and upstream carries 1397 (upstream `WHENCE`: release 105.0.2, build 1397). The
  boot of 2026-11-30 with the upstream GSC logged no PXP refusal. The README used to say not to
  hand-replace the GSC firmware; that advice predated an upstream build new enough.

### Firmware, all of it

The four files above were the first pass. A full comparison the same day, every firmware file
the loaded drivers use against upstream by git object hash, found that only one matched:

| component | Ubuntu (on the box) | upstream |
| --------- | ------------------- | -------- |
| Wi-Fi BE211 | API up to `c103`, and `c101`-`c103` themselves differ | `c101`-`c109` |
| Bluetooth `ibt-00a0-01a1` | differs | newer |
| Display DMC `xe3lpd_dmc.bin` | v2.33, differs; `xe3lpd_3002_dmc.bin` absent | both present |
| NPU `vpu_50xx_v1.bin` | differs | newer |
| GuC / GSC | 70.58.0 / build 1301 | 70.83.0 / build 1397 |
| SOF audio | `firmware-sof-signed` 2025.12.2 | `sof-bin` v2026.09.2 |
| wireless-regdb | 2026.05.30 | 2026-11-24 |
| CPU microcode `06-cc-02` | none in `intel-microcode` 3.20260210; CPU runs the BIOS copy `0x119` | `0x11d` (microcode-20261110) |

`fwupdmgr get-updates` reported nothing newer for the 19 devices LVFS knows (NVMe, ME, USB
hub, disk). ASUS publishes BIOS `0043` (2026-10-28) against the box's `0041`; that one needs a
flash at the console.

A hand-placed overlay goes stale the day upstream moves, so this is now a pipeline:
`build-firmware.yml` builds the selection in `firmware/nuc16pro-firmware.list` from upstream
daily and publishes `fw-` releases when anything changed, and the updater installs the newest.
The README's firmware section has the details. One rollout constraint shaped it: updaters from before this
change select their kernel release as "newest release not starting with `scx-`", so an `fw-`
release would have broken every box still running one. The updater now selects by the `v`
prefix, and the firmware workflow refuses to publish until the newest kernel release carries
that updater.

### The 17 h OOM

At about 17 h of uptime the box ran out of memory: free swap 216 kB of 32 GB, anonymous memory
about 22 GB, zswap pool about 6.2 GB. The OOM killer took `wget-at-nss` (the ArchiveTeam
warrior container), which held 13.8 GB of anonymous RSS. The kswapd warning and the sched_ext
stall above both came from that event. The operator removed the container on 2026-11-30. It also bears on the open zswap question in section 18, though it does
not settle it: a single process outgrowing RAM plus swap would have caused this with the
shrinker on or off. Re-judge zswap on an uptime window without a runaway container.

## 20. Why the box is set up the way it is (moved from the README, 2026-11-30)

The README now says what the box runs and how to operate it. The reasoning and the measurements
behind those settings, which used to sit inline there, are collected here so they are kept
rather than lost.

### sched_ext: boot ordering and the early ENOMEM

`scx_cosmos` is the primary scheduler, run by `scx_loader` in Server mode; section 22 has the
measurements that moved it there from `scx_flash`, which upstream has since retired. `scx_lavd`
is topology-aware for P/E/LP-E but stays last in the direct unit's fallback chain.

sched_ext runs `ops.cgroup_init()` once for every existing cgroup at attach time. Attaching in
the middle of the container start storm meant about 175 cgroups in one batch under boot slab
pressure, which failed `-ENOMEM` and demoted the box to a fallback scheduler. So the scheduler
unit is ordered `After=basic.target` and `Before=docker.service`: it attaches while only a
handful of cgroups exist, and each container's cgroup is initialised as it starts. A residual
early failure still happens and is harmless. Measured on 2026-11-13: three `-ENOMEM` failures
between 10.6 s and 11.5 s, the scheduler attached at 11.8 s, and `docker.service` started at
17.4 s, so every container was scheduled by the sched_ext scheduler (then `scx_flash`) from
the start. `scx_loader` relaunches
the scheduler until it attaches and shows `NRestarts=0`, because the daemon itself never dies.
Where it is absent, the direct unit's start script uses a bounded `try_primary` retry, then the
fallback chain, and confirms each candidate really attached (`/sys/kernel/sched_ext/root/ops`)
before keeping it.

### CPU frequency, power limits and fans

The cpufreq governor stays `powersave` on purpose. Under `intel_pstate` active mode with HWP the
name is misleading: the hardware scales each core from about 400 MHz idle to about 4.7 GHz on
demand, biased toward performance by `EPP=performance` and `hwp_dynamic_boost=1`. Pinning the
`performance` governor would hold idle cores at their highest P-state too, spending power budget
that, under the package's 80 W limit, is better given to the loaded cores.
`power-profiles-daemon` is masked so one unit owns these settings. `platform_profile` (the
firmware's DPTF power slider) boots as `balanced` and is set to `performance`.

The OS does not write power limits. The Core Ultra 7 356H is capped at its 80 W Maximum Turbo
Power, and on this box the package stayed at about 80 W under stress even with RAPL raised to
104 W, so a higher write does nothing and a lower one only throttles. Sustained all-core load is
limited by the cooler at about 57 W and 95 C (section 18). PL1, PL2, Tau and the fan curves are
the BIOS's, and fan RPM is not exposed through hwmon on this board, so temperatures are the
signal to watch. The power unit only touches settings inside the BIOS envelope: EPB 0, NVMe
`nr_requests=1023`, igc rings at 4096, and the package passive trip raised to TjMax (100 C) so
the kernel does not throttle before hardware PROCHOT. That trip is a CPU throttle threshold,
not a fan setting.

### I/O scheduler autoload

ADIOS is built into the kernel (`CONFIG_MQ_IOSCHED_ADIOS=y`; `modinfo adios` reports
`(builtin)`), and a udev rule selects it for SSDs and NVMe. When it was a module it had no
`<name>-iosched` autoload alias, so the rule silently did nothing unless `modules-load.d` loaded
it first; that entry stays as a safety net for a kernel that builds it as a module again.

### Boot on a headless machine

The stock `plymouth-quit-wait.service` runs `plymouth --wait` with no timeout. With no graphical
handoff on this box it blocked `multi-user.target` indefinitely, which starved every unit
ordered after it, the tuning oneshots included. A drop-in replaces it with a no-op, and
`splash` is removed from the kernel command line for the same reason. On the same command line,
`tsc=reliable` skips the clocksource watchdog on a TSC that is constant, nonstop and of known
frequency, and `nmi_watchdog=0` frees the per-core performance counter by turning off the
perf-based hard-lockup detector, the only one this kernel builds (`CONFIG_HARDLOCKUP_DETECTOR_PERF`);
soft-lockup detection stays on. `panic=10` (2026-12-04) reboots 10 s after a panic, which with
the updater's one-shot boot of a new kernel is what lets a kernel that panics fall back to the
previous one. `zswap.zpool=z3fold`
was dropped when z3fold was removed upstream; zswap uses zsmalloc by default.

### The bond

The two I226-V ports are bonded `balance-xor`, because the upstream switch (a Grandstream
GWN7721) supports static link aggregation only, not LACP. The bond mode has to match the switch
(static trunk with `balance-xor`, LACP with `802.3ad`) or the link flaps. With `802.3ad`, a
`Partner Mac` of all zeros in `/proc/net/bonding/bond0` means the switch is not speaking LACP on
those ports; `tcpdump -i <slave> -nne ether proto 0x8809` then shows only the NUC's own MACs.

The transmit hash is `layer3+4` rather than the commonly suggested `layer2`. The hash is a local
choice of which port each outgoing flow uses, and internet-bound traffic all goes to the
router's single MAC, so `layer2` would put all of it on one port. Receive distribution is the
switch's own hash. A single TCP stream still tops out at one port's 2.5 Gbps: a bond spreads
concurrent flows, it does not speed up one transfer, and internet traffic is capped by the WAN
anyway. Wi-Fi cannot be bonded with Ethernet for throughput and is the failover path.

Routing lives in the box's network configuration, not this repo. On 2026-09-26 the bond held an
address but no route and all egress went over Wi-Fi (section 17); by 2026-11-13 the bond held the
default route again. The health check prints which interface holds the default route. The
`netplan apply` line "systemd-networkd ... Falling back to a hard restart" is harmless on this
NetworkManager-rendered box. The bond is applied by hand once, never by the updater, because an
unattended bond change could leave the box unreachable if the switch side changed.

### Media userspace

`intel-gsc` must stay out of the updater's apt line. It is not in the Ubuntu 26.04 archive, and
apt checks the whole package list before installing anything, so one missing name aborted the
whole transaction and left VA-API without its driver. The kernel's GSC firmware is unrelated to
that package. Plex ships its own iHD driver and VA libraries inside its container, so it
transcodes without the host stack; the host packages matter for anything else that uses
`/dev/dri` with the host's `iHD_drv_video.so`. `intel_gpu_top` lists the GPU but cannot read
engine load under `xe` (`Failed to detect engines... i915 PMU`), because it expects i915's PMU;
`nvtop` reads `xe` telemetry correctly.

### Build pipeline details

The QEMU boot test runs on AMD EPYC runners, not Panther Lake, and still means something: the
kernel is compiled with SSE and AVX code generation off, and the extensions Panther Lake adds
over x86-64-v3 are only used through intrinsics or CPUID-checked alternatives (section 19). An
`invalid opcode` failure in that test would mean the assumption broke. Release tags carried
`x86_64v3` until 2026-11-30 and lacked the `nuc16pro-` segment before 2026-09-13; the updater
and the drift check read only the version. The Oracle A1 fallback workflow has been disabled,
with its runner offline, since at least 2026-11-13. Until 2026-11-13 the updater rebuilt every
initramfs nightly, about a minute of CPU and a 1.0 to 1.4 GB memory peak, whether or not
anything had changed.

## 21. Best of the kernel forks (2026-12-02)

The goal was one kernel that takes everything from the other performance forks that fits a
headless, internet-facing Panther Lake server: patches, config options, settings and ideas. Every
fork was read at its 7.3 state, every candidate patch was tested at fuzz 0 on CachyOS 7.3.7-2
with the rest of the stack applied, and the whole set was compiled on the box with clang and
`-march=pantherlake` before it was committed. The patches and why each one is here are in
[patches/README.md](../patches/README.md). Measurement against the baseline taken before the
change (2026-12-02 04:27: TCP retransmits 0.65% of segments, 0 OOM kills, THP faults falling back
13 times as often as they succeed) waits for the first boot of the new kernel.

### What changed

- 38 extra patches (37 since BORE was dropped, section 22), applied by a new loop: fuzz 0 or
  skip, never fail. If the patched kernel then
  fails to compile, the build reverses them, drops Polly and builds CachyOS's own tree, so a
  security update always ships. `BUILD_MANIFEST` and the release notes list what was applied,
  skipped, and whether the build fell back.
- The kernel default congestion control and qdisc are now BBRv3 and fq. The box had been booting
  with cubic and fq_codel as compiled defaults (the sysctl set BBR v1 later): the config named
  the default without setting the Kconfig choice behind it, so `olddefconfig` dropped it.
  BBR v1 is now a module: built in beside v3 it broke every 7.3.7-2 build. CachyOS's
  `tcp_bbr3.c` reuses v1's kfunc set name `tcp_bbr_check_kfunc_ids`, `resolve_btfids` refuses a
  second set of the same name with no message and exits 255, and the log only says "Failed to
  generate BTF for vmlinux". Found by tracing `scripts/gen-btf.sh` and by bisecting the config
  against master (master's config plus only `NUMA` off built; ours did not).
- Config: ADIOS, NVMe, device-mapper, AES-NI and FAT built in; `CONFIG_NUMA` off on this
  one-node box; expedited RCU grace periods from a kthread. dm-crypt stays a module because it
  can only be built in when `TRUSTED_KEYS` and `ENCRYPTED_KEYS` are, and CachyOS has those as
  modules.
- LLVM Polly flags (XanMod's set) when the CI clang has Polly, probed with a real loop.
- Runtime: THP defrag `defer+madvise` (replaced by `madvise` on 2026-12-23), `vm.mmap_rnd_bits=32`, `rq_affinity=2` on SSD and NVMe.
- The CachyOS pacman build on `beta/cachyos` applies the same patches inside the PKGBUILD's
  `prepare()` with the same skip and fallback rules.

### Sources and what was taken

| Source | Taken | Not taken, and why |
|---|---|---|
| CachyOS (linux tree, kernel-patches) | Nothing extra: base tree already; BBRv3 and ADIOS were already in it | BORE: carried until 2026-12-04, but compiled out the whole time and then dropped (section 22) |
| XanMod | le9uo (rebased for 7.3.7), Polly flags, RCU expedited kthread | SMS pipeliner (no MachinePipeliner on x86); TCP collapse patch (7.3.7 has mainline rate limiting); HZ 250, ftrace off, kernel diet, PSI off, MEMCG v1 |
| zen / Liquorix | mm and swap fixes, zswap contention series, dm-crypt default, MGLRU-FG v4, NVMe built in | Project C (replaces the scheduler and breaks sched_ext), desktop zen-sauce, HZ 1000, full preempt, kyber |
| linux-tkg | Clear Linux PME, TCP wshare and ATA-order picks, THP defrag, ASLR bits, NUMA off | PDS/BMQ, desktop defaults |
| sirlucjan kernel-patches | block dev tree, teo cpuidle, futex WAIT_MULTIPLE, zstd 1.6.0, POC selector, Cambyses | reflex governor (unused, changes PELT), lru-marie (competes with MGLRU-FG), xswap (does not apply), zstd BMI2 dispatch (no-op with `-march`) |
| mauri870 | Clear idle balance, sched_yield rate limit, lazy per-CPU RSS counters (rebased; the new `copy_huge_pud` caller converted like the PMD path) | |
| Linux-Tachyon (Clear Linux fork) | kerneltoast kernfs, prctl, mbcache, NUMA compile-out and capacity patches; Clear smpboot, page batch, ACPI slab, socket memory and memcg batch patches | libsgrowdown (puts libraries right under the executable, weakening ASLR on an exposed box); EPP retune (lower performance); ext4 commit age (longer data-loss window); systemd-defaults patch (changes bonding defaults, and the box runs on a bond); ttwu barrier removal (memory-ordering risk); kerneltoast mm set (Tachyon disables it itself); AMD, GPU and debug patches |
| pf-kernel v7.3-pf6 (full diff against 7.3) | TDX "not supported" error silenced | zstd and BBRv3 (already taken from elsewhere), ISA-level Kconfig (the `-march` flags cover it), unprivileged userns sysctl (a security knob, not performance) |
| Hyperion, OpenGamingCollective (Bazzite's kernel) | root-path built-ins (dm, AES-NI, FAT) | handheld, controller and GPU drivers |
| Cloudflare TCP collapse work | nothing to add | mainline 7.3.7 rate-limits receive queue collapsing |
| graysky kernel_compiler_patch | nothing to add | `-march=pantherlake` in KCFLAGS does the same without a Kconfig patch |
| Gaming, handheld, laptop, VM and research kernels (Nobara, ChimeraOS, linux-surface, T2, neptune, brunch, EAC, Linux Lite, mklinux, Firecracker, Kata, pve, antiX, Batocera, Puppy, linux-next, UML, LKL) | nothing | hardware this box does not have, or a different kind of kernel |
| RT kernels (PREEMPT_RT, Ubuntu RT) | nothing | RT trades throughput for bounded latency; this box wants throughput |
| Cloud kernels (Bottlerocket, Flatcar, Talos, Azure Linux) | nothing new | their hardening is already in the CachyOS base or already set here |

### Kept off on purpose

- `mitigations=off`: the box is internet-facing.
- AppArmor stays out of the LSM list: it was never on, and the owner chose to leave it.
- Project C and other scheduler replacements: a sched_ext scheduler runs the box
  (`scx_cosmos` since section 22), and the fair class (EEVDF) is only the fallback.

### Re-checking

These sources are re-checked monthly or on a deep audit, for both `master` and `beta/cachyos`.
The list, where each one lives, and the test method are kept in the maintainer's notes; the
method is in [patches/README.md](../patches/README.md#updating-a-patch).

## 22. The scheduler moves from scx_flash to scx_cosmos (2026-12-04)

`scx_flash` ran this box until now. Upstream removed it as unmaintained on 2026-11-26
(sched-ext/scx, "scx_flash: Remove unmaintained scheduler"), and the scx releases here are
built from `main`, so a coming release ships without it. The replacement had to load here,
and had to be no worse than flash.

### Method

`scripts/nuc16pro-bench.sh` on kernel 7.3.7, servermax tuning on every arm, only the
scheduler changing. Each scheduler ran through `scx_loader` in Server mode, so it got the
flags its upstream loader profile gives servers. Rounds rotate the profile order; verdicts
use the median against the within-profile spread. The box served its 92 containers
throughout.

1. `scheds` (2026-12-03): flash, cosmos, lavd, bpfland, p2dq, rusty, cake, pandemonium,
   5 rounds of 12 s for cpu, ctxswitch, fork, net and disk.
2. `schedfinal` (2026-12-04): flash, p2dq, p2dq with `--sched-mode performance
   --cpu-priority true`, rusty, 7 rounds.

### Two schedulers never ran

`scx_p2dq` and `scx_rusty` from the current scx build (scx-main-99c1c903, binaries 1.1.5) do
not load on this kernel:

- p2dq: `prog 'p2dq_stopping': failed to load: -EACCES`; the verifier reports
  `invalid dereference of R9 (an integer scalar)` at `if (!taskc->pelt_last_update_time)`.
- rusty: `prog 'rusty_set_cpumask': failed to load: -EINVAL`, `<invalid CO-RE relocation>`.

`scx_loader` tried each five times, gave up, and stayed active with nothing attached. The
journal shows it: 475 starts of p2dq and 300 of rusty, every one failed, against exactly 25
starts (one per arm) for cosmos, lavd, bpfland, cake and pandemonium. The harness checked the
attach, but `run_bench` sent profile output to `/dev/null`, so the warning was discarded.
Every arm labelled p2dq or rusty therefore measured the kernel's fair class (EEVDF; BORE
was compiled out, see the end of this section). This was found only when switching the box
to p2dq left it on EEVDF; flash was put back within about two minutes.

Causes, checked the same day:

- rusty reads `task_struct.mempolicy`, which exists only with `CONFIG_NUMA`, and this kernel
  is built without NUMA. Upstream rusty has no `bpf_core_field_exists()` guard there, so it
  cannot load on any non-NUMA kernel; this kernel's BTF is complete. Reported as
  sched-ext/scx#4035.
- p2dq was miscompiled by clang 21: a store in `update_task_pelt()` goes through the raw
  arena pointer instead of its `addr_space_cast` copy. Upstream builds with clang 22 and
  documents that older clang mishandles arena memory, but its build-time check covers only
  cid-form schedulers. The scx build here now uses clang 22 (`BPF_CLANG`), and p2dq from it
  loads and verifies on this kernel. Reported as sched-ext/scx#4036.

### p2dq, measured for real (2026-12-04)

`schedp2dq`, 7 rounds, cosmos against the clang 22 p2dq and the fair class. The loader
journal shows 35 p2dq starts, one per arm, none failed. Medians against cosmos:

| Test | p2dq | fair class |
|---|---|---|
| cpu (stress-ng) | +1.9% noise | +1.7% noise |
| context switch | -47.9% regression | +54.8% win |
| fork/exec | -13.9% regression | -21.2% regression |
| loopback network | +4.5% noise | +88.5% win |
| disk (fio) | -37.2% (noise floor 38%) | +20.6% (noise floor 27%) |

Correction (2026-12-22): the disk rows in this section read RAM, not a disk (finding 27, bug 4).

p2dq is worse than cosmos on this box and does not join the fallback chain. The fair-class
result holds for a third run.

### What the numbers do say

Among schedulers that loaded, nothing differed from flash past the noise floor: cosmos, lavd,
bpfland and cake got a NOISE verdict on every test, and pandemonium lost 23% on network.

The mislabelled arms are a fair-class measurement with servermax tuning. Against flash,
schedfinal medians:

| Test | fair class vs flash | Verdict |
|---|---|---|
| cpu (stress-ng) | -1 to -6% | noise |
| context switch | about +140% | win |
| fork/exec | about -15.5% | regression (floor 3%) |
| loopback network | about +60% | win |
| disk (fio) | +24 to +31% | win |

That contradicts section 16, where flash led EEVDF on context switching, and those arms ran
with no proof of which scheduler was live, so a clean three-way run followed.

### Clean run (2026-12-04, fixed harness)

`schedfinal`, 7 rounds, servermax (cosmos), flash and fair class. `assert_arm` passed on
every arm; the loader journal shows 106 cosmos and 37 flash starts with two
`cgroup_init() -12` retries. Medians against cosmos:

| Test | flash | fair class |
|---|---|---|
| cpu (stress-ng) | +5.4% noise | +5.9% noise |
| context switch | -35.3% regression | +80.6% win |
| fork/exec | -4.2% noise | -20.3% regression |
| loopback network | +14.7% win | +85.2% win |
| disk (fio) | -9.2% noise | +27.0% win |

cosmos against flash is a trade, not a loss: it switches contexts 55% faster and gives up
13% of loopback throughput, with cpu, fork and disk level. The fair class beats both by a
wide margin on context switching, network and disk, and costs a fifth of fork throughput.
The first runs' mislabelled arms said the same, so the fair-class result is reproduced.

### Decision

**scx_cosmos with upstream Server flags (none).** It loads, it is maintained, and on this
box it measured the same as the flash it replaces. That follows the rule set for this choice:
when nothing beats the noise floor, pick cosmos. Dropping sched_ext for the fair class would
gain more on this bench, at a 20% fork cost and against the boot-ordering and ENOMEM work
built around a sched_ext scheduler. The request-latency run below settles it for cosmos.

### What changed

- Updater: `scx_loader` `default_sched = "scx_cosmos"`. The direct-unit chain is cosmos (with
  the 8-attempt boot retry), then bpfland `-s 20000 -S`, flash while an older release still
  installs it, bpfland, lavd. p2dq and rusty leave the chain until they load here.
- Updater: a changed loader config now restarts the loader (`enable --now` left a running
  loader on its old scheduler), and after the loader starts it must show
  `/sys/kernel/sched_ext/state` = `enabled` within 20 s, or sched_ext is handed to the direct
  unit.
- Bench: `servermax` means cosmos; new `flash` and `fair` arms; `assert_arm` stops the run if
  an arm is not running the scheduler it is named for; stderr is merged into stdout.

### Bench defect found on the way

The section 16 "ultimate" profile wrote `[scheds.flash]`. scx_loader keys that table by the
full binary name (`get_scx_flags_for_mode` in scx-loader `crates/scx_loader/src/config.rs`),
so the override never applied; see the correction in section 16.

### Request latency: cosmos against the fair class (2026-12-04)

The fair-class wins above are throughput microbenchmarks. The box's job is serving its
containers, so the question was whether they show up as lower request latency. Production
load at the time was 78,000 context switches/s and 163 forks/s, so the fair class's 20% fork
cost touches about 0.1% of fork capacity and does not matter here.

Six rounds, the arm order alternating each round, the containers running throughout. Each arm:
15 s of stress-ng `cyclic` (SCHED_OTHER wakeup latency), 400 loopback HTTP requests to the
reverse proxy on port 80 (it answers 403, so this measures the network stack and the proxy,
not an application), and 400 `dig` runs against the local resolver. Medians of the six rounds,
with the range across rounds:

| Metric | cosmos | fair class |
|---|---|---|
| HTTP p50 | 847 us (828-887) | 919 us (912-1059) |
| HTTP p99 | 1367 us (1302-1509) | 1478 us (1391-1835) |
| wakeup p99 | 76 us (75-118) | 82 us (79-88) |
| wakeup p99.9 | 141 us (120-330) | 160 us (136-289) |
| `dig` run p50 | 9.3 ms (9.2-10.0) | 10.8 ms (10.6-11.1) |

HTTP p50 is the clean result: the ranges do not overlap, and cosmos is 8% faster. The tails
lean the same way but overlap. The `dig` row is not resolver latency (`dig` reports a 0 ms
query time); it is dominated by starting the `dig` process, so it is a second fork and exec
measurement, again in cosmos's favour.

The fair class does not win on the work this box does, so sched_ext stays and cosmos stays the
default. The loopback throughput gain is real but this box is not limited by it.

### BORE was never on, and is dropped (2026-12-04)

`patches/1100-cachyos-sched-bore.patch` was added on 2026-12-02 as the fair-class fallback.
It never ran: the CachyOS `linux-cachyos-server` base config carries
`# CONFIG_SCHED_BORE is not set`, because that variant builds with `_cpusched=eevdf`, and
`olddefconfig` keeps an explicit "is not set" over the option's `default y`. Every code hunk of
the patch is under `#ifdef CONFIG_SCHED_BORE`, so it compiled to nothing.

Turning it on was considered and rejected:

- BORE gives more time slice and preemption to tasks that run in short bursts. Its README and
  Kconfig help describe a desktop goal (responsiveness under background load); CachyOS does not
  use it in its own server kernel.
- With BORE built in, the fair class's base slice becomes a whole number of ticks
  (`nsecs_per_tick * max(1, ceil(min_base_slice / tick))`), even with the `kernel.sched_bore`
  sysctl at 0. At `HZ=100` that is 10 ms, against the 2.8 ms this kernel uses now
  (`/sys/kernel/debug/sched/base_slice_ns` = 2800000).
- The fair class only runs while no sched_ext scheduler is attached, so BORE would act for a
  few seconds per boot.

A BORE kernel was not benchmarked: that needs a kernel swap and reboots of the live box to
test a path that runs only at boot. That BORE would hurt latency here is an inference from the
10 ms slice, not a measurement.

The patch was the largest `kernel/sched/fair.c` change in the series and a rebase risk on every
kernel bump, so it is removed. The rest of the series still applies at fuzz 0 without it
(tested against cachyos-7.3.7-2: no patch skipped, including 1303 and 1304, which touch the
same files). With it gone, CachyOS's own `CONFIG_CACHY` slice and migration-cost values return
to `fair.c`; `CONFIG_CACHY` is off in this config, so nothing changes at run time.
`CONFIG_CACHY` is CachyOS's desktop tuning switch: its desktop `linux-cachyos` PKGBUILD sets
`_cachy_config=yes` and `linux-cachyos-server` sets `no`, so it stays off here.

### Every scheduler against cosmos, then cake confirmed (2026-12-04)

To settle which scheduler is best overall, every sched_ext scheduler that loads on this kernel
ran against cosmos on seven metrics, five rounds each, arm order rotated, the containers
running throughout (`nuc16pro-bench.sh schedall`). Two of the metrics are latencies, lower is
better: `httplat` (p50 of 400 loopback requests to the reverse proxy) and `wakelat` (stress-ng
`cyclic` p99 SCHED_OTHER wakeup). Every arm was checked to have attached: the loader journal
shows exactly 35 starts for each of the eight schedulers (7 metrics x 5 rounds). Medians
against cosmos; a verdict counts only past the noise floor the harness computes from the
within-arm spread:

| Scheduler | httplat | wakelat | ctxswitch | net | fork | disk | cpu |
|---|---|---|---|---|---|---|---|
| flash (retired) | noise | noise | -33.6% | +20.1% | noise | -7.3% | noise |
| lavd | noise | noise | noise | noise | noise | -36.3% | -20.1% |
| bpfland | noise | noise | -23.7% | +49.9% | noise | noise | noise |
| cake | noise | noise | noise | noise | noise | +7.4% | noise |
| beerland (retired) | noise | noise | noise | +23.2% | noise | noise | noise |
| pandemonium | noise | noise | -38.3% | -18.7% | -12.4% | -21.5% | noise |
| p2dq | noise | noise | -49.9% | noise | -14.9% | noise | noise |
| fair class (EEVDF) | noise | noise | +86.6% | +91.3% | -20.2% | +22.5% | noise |

Correction (2026-12-22): the disk rows in this section read RAM, not a disk (finding 27, bug 4).

Positive is better than cosmos on every column (the latency columns are inverted). The
`httplat` noise floor was about 19%, so this run cannot rank request latency; the dedicated
latency A/B above remains the evidence there, and it favours cosmos over the fair class.

- Flash and bpfland buy loopback network with context-switch losses. Lavd, pandemonium and
  p2dq lose outright. The fair class's pattern repeats the earlier runs.
- Beerland won network with no loss anywhere, the cleanest result of the run. It is excluded
  on maintenance, not on data: upstream removed it as unmaintained on 2026-11-26
  (sched-ext/scx 488d8758118a), and the copy on the box is a 2026-11-26 1.1.5 build that no
  release carries and nothing can rebuild. Flash went the same way the same day.
- Cake was the only maintained scheduler that won one metric and lost none, and its disk win
  was marginal (+7.4% against a 6.9% floor). With 56 comparisons in the run, one marginal win
  is what chance alone produces, so it had to repeat.

The confirmation (`schedcake`, 9 rounds, cosmos and cake only) had its rule printed into the
log before it started: cake replaces cosmos only if it beats cosmos on disk past the noise
floor again and loses on none of the seven metrics. All 63 cake arms attached. Result:

- Disk +7.8%, but inside a 44% noise floor: one cake round fell to 692k against cosmos's
  996k-1074k. The rule failed, so cosmos stays.
- Fork +26.1%, past its floor, in 8 of 9 rounds.
- Context switching: cosmos stayed within 1.68M-1.87M; cake swung from 0.85M to 2.70M.
- Wakeup p99: every cake round (121-145 us) was above the cosmos median (110 us), though
  the median gap stays under the floor.

Cake is faster at fork and erratic elsewhere; on a box running 92 containers, a scheduler that
occasionally halves context-switch or disk throughput is the worse bet.

Conclusion: no maintained sched_ext scheduler beats cosmos on any metric without a loss or an
instability elsewhere, and cosmos beats the fair class on request latency. Cosmos is not the
best on every single metric (the fair class, bpfland and flash move more loopback traffic), so
the claim is "best overall here", not "best at everything".

Two side findings:

- Cosmos sometimes fails its first attach with `ops.init_task() failed (-12)` or
  `ops.cgroup_init() failed (-12)` (ENOMEM): 3 of 319 restarts in the `schedall` run, none
  of 127 in `schedcake`, and at boot today during the container storm. The loader's retry
  attached it each time. The direct unit already
  retries cosmos for this case.
- Flash and beerland are dropped from the scx build, the updater's install and fallback lists
  and the release notes. The updater moves leftover copies to
  `/usr/local/lib/nuc16pro/retired-scx/` instead of deleting them.

Logs: `.claude/max-2026-12-04/bench-logs/schedall-20261204-0949.log` and
`schedcake-20261204-1147.log` (local, not tracked).

## 23. le9uo's clean-file floor caused boot-time OOMs with free swap (2026-12-04)

The 2026-12-02 decision to ship le9uo (patch 0600) with its own defaults came with a tripwire:
watch the OOM killer after deploy and back the sysctls off if it fires. It fired.

**What happened.** Two boots on le9uo kernels went global OOM within three minutes of boot,
while the container fleet was starting, with almost all of swap free:

| Boot | Kernel | Seconds after boot | Free swap | Inactive anon | `all_unreclaimable` |
| ---- | ------ | ------------------ | --------- | ------------- | ------------------- |
| 2026-12-04 05:06 | run 46979981439 | 89 | 29.1 GB | 17.4 GB | no, then yes |
| 2026-12-04 17:43 | `.251` | 178 | 26.7 GB | 15.8 GB | yes |

The OOM killer took 30 processes of the GNOME session in 0.2 s on the second boot. Across the
11 boots before le9uo the only OOM was a real exhaustion (a 13.8 GB container, 216 kB of swap
left). 2 of the 4 le9uo boots hit this one.

**Why.** le9uo's `vm.clean_min_ratio` is a hard floor on clean file pages, 15% of RAM by
default. Both times the clean file pages sat exactly on it:

- 17:43 boot: 1,186,850 clean file pages against a floor of 15% x 7,914,196 = 1,187,129.
- 05:06 boot: 1,186,356 pages, also under the floor.

Below the floor le9uo refuses to reclaim file pages and, under MGLRU, makes anon the only type
reclaim may scan. Why anon reclaim then made no progress was not traced; the likely reason is
that anon the containers had just faulted in still sat in MGLRU's youngest generations, which
cannot be evicted before aging. Either way the node was declared unreclaimable while file pages
the floor protected could have been dropped. The patch's own documentation names this risk: a high `clean_min_ratio` "may
result in a early out-of-memory condition due to the inability to reclaim the protected amount
of clean file pages when other types of pages cannot be reclaimed".

`vm.clean_low_ratio` is no safe substitute here. Its "unless we threaten to OOM" escape exists
only in the classic LRU path. Under MGLRU le9uo forces anon for it the same way, and
`isolate_folios()` in 7.3 only switches type when the first one scanned nothing
(`mm/vmscan.c`: "If scanned > 0 and isolated == 0, avoid falling back to the other type").

**Change.** `vm.clean_min_ratio=0` and `vm.clean_low_ratio=0` in `sysctl.d`, and
`CONFIG_CLEAN_MIN_RATIO=0` in the fragment so the kernel default matches before that file is
applied. le9uo stays, with its anon floor (`vm.anon_min_ratio=15`), which only acts when anon
falls under 4.6 GB; the box runs around 20 GB. The health check now flags either clean knob above
0. If the anon floor ever misbehaves the same way, `vm.workingset_protection=0` turns le9uo off
and restores exactly the reclaim of the 11 clean boots.

**Status.** Fixed by mechanism, not yet by observation: two OOMs in four boots cannot be cleared
by one clean boot. The proof is the global-OOM count over the next daily reboots.

2026-12-08: no global OOM in the 5 boots since the change.

## 24. Is scx_cosmos the best scheduler here? A latency check and a head-to-head (2026-12-08)

Section 22 picked cosmos on throughput and one HTTP-latency comparison against the fair class.
Request latency had never been compared against the other sched_ext schedulers, so it was
measured, on 7.3.8 under the box's normal load (92 containers), with the rule written into the
log before the first round.

**Method.** `nuc16pro-bench.sh schedlat`, then `schedh2h`. Each round runs every arm back to
back in a rotated order, and every arm is checked to have attached before it is measured. HTTP
latency is 1000 sequential requests to a local endpoint per sample: p50, p99, and p99 while
`stress-ng` holds every CPU at 70% (the "busy" metric, a synthetic load, not a recorded busy hour).
`wakelat` is wakeup latency p99. 9 rounds each.

**First run (all seven arms, spread-based floor).** No arm beat cosmos by more than the gap
between its own best and worst round, so the rule as first written confirmed cosmos. cosmos had
the best HTTP p50 (822 µs) and p99. The fair class lost p50 by 11.6%, p2dq lost the busy tail
3x, and cake lost wakeup p99 by 29%.

**What the floor hid.** Read round by round, bpfland and cake beat cosmos on the busy tail in
9 of 9 rounds (sign test p=0.002). The floor compares extremes across rounds, and on this box
the rounds drift more than the effect, so a difference that holds inside every round still reads
as noise. The harness now prints a paired win count and a one-sided sign-test p beside every
verdict.

**Head-to-head (cosmos, bpfland, cake, all nine metrics).** Rule fixed before the run: an arm
wins or loses a metric at 8 of 9 paired rounds (p<=0.02).

| Metric | bpfland vs cosmos | cake vs cosmos |
| --- | --- | --- |
| HTTP p50 | loses 9/9 (879 vs 827 µs) | loses 9/9 (848 vs 827 µs) |
| HTTP p99 | 5/9, no call | 7/9, no call |
| HTTP p99 under load | wins 9/9 (2362 vs 5000 µs) | 7/9, no call |
| Wakeup p99 | 7/9, no call | cosmos better 7/9, no call |
| Context switches/s | loses 9/9 (-20.5%) | 5/9 |
| Loopback network throughput | wins 9/9 (+40%) | 5/9 |
| Fork, CPU | no call | no call |
| Disk | no call | wins 8/9 (+9%) |

Correction (2026-12-22): the disk row read RAM, not a disk (finding 27, bug 4).

**Decision.** cosmos stays. No scheduler wins without a loss. bpfland is a real trade-off:
about half the HTTP tail and 40% more loopback throughput when every CPU is busy, against 6%
slower typical requests and 20% fewer context switches. Most of the box's time is at normal
load, where cosmos is fastest. cake does not win the busy tail at 8 of 9, so it is out. Switching
to bpfland is the owner's call, worth revisiting if the box starts spending real time CPU-bound.

Logs: `.claude/max-2026-12-08/bench-logs/` (local, not in git).

## 25. cosmos and bpfland flags measured; bpfland becomes the scheduler (2026-12-09)

The goal after section 24 was one scheduler that wins every metric. The cheapest try was cosmos
with flags that target what bpfland does better, before any patching. `nuc16pro-bench.sh
cosmostune`: bare cosmos against five flag sets, with bpfland as a reference, all nine metrics,
9 rotated rounds. Every flagged arm was checked to be running with exactly its flags. Rule logged
before the first round: a variant ships only if it beats bare cosmos on HTTP p99 under load in at
least 8 of 9 rounds and bare cosmos beats it in at least 8 of 9 on no metric.

| Arm (cosmos 1.1.8) | Busy-hour p99 (median, µs) | Paired result vs bare cosmos |
| --- | --- | --- |
| no flags | 4594 | baseline |
| `--time-preemption` | 5205 | busy p99 3/9, nothing else called |
| `-s 500 --time-preemption` | 4501 | busy p99 3/9, nothing else called |
| `-c 75` | 10834 | loses busy p99 9/9 (2.4x worse) |
| `-w` | 5918 | wins context switches 9/9 (+9.9%), loses network 9/9 (-9.3%) |
| `-w --time-preemption` | 6367 | wins HTTP p99 8/9 and context switches 9/9, loses busy p99 7/9, network 9/9 |
| bpfland (reference) | 2316 | wins busy p99 8/9, network 9/9 (+50.8%), fork 8/9 (+3.3%); loses context switches 9/9 (-19.5%), HTTP p50 7/9 |

**Decision.** No variant qualifies. Bare cosmos stays.

- The working theory was that HZ=100 lets a CPU-bound task overrun cosmos's 1 ms slice to the
  next 10 ms tick, and that `--time-preemption` would fix the busy tail. It did not: the median
  got slightly worse. That theory is dropped.
- `-c 75` (the help text suggests a higher busy threshold for servers) more than doubles the busy
  tail here. Do not use it.
- `-w` (no wake-sync) moves cosmos toward bpfland in the opposite direction to what was wanted:
  more context switches, less network. Context switches and loopback network pull against each
  other through where a woken task is placed. A ping-pong benchmark rewards keeping the woken task
  on the waker's CPU, network throughput rewards spreading it. One scheduler winning both may not
  be possible.
- bpfland's result from section 24 reproduced: busy tail and network clearly better, context
  switches clearly worse. Its p50 loss is weaker this time (7 of 9, not 9 of 9).

scx_loader runs bpfland in Server mode as `scx_bpfland -s 20000` (a 20 ms slice), checked on the
box. A `[scheds.scx_bpfland] server_mode` array replaces those flags entirely.

**Then bpfland's own flags (`bpfltune`).** Could a bpfland flag win back context switches and
p50 while keeping the tail and the network? Bare bpfland (the loader's `-s 20000`) and four
variants against cosmos, on the four metrics that separate them, every arm's command line
checked. Rule logged first: an arm is better only if it beats cosmos on busy p99 and network in at
least 8 of 9 rounds each and cosmos beats it in at least 8 of 9 on no metric.

| Arm (bpfland 1.1.5) | HTTP p50 | Busy p99 | Context switches | Network |
| --- | --- | --- | --- | --- |
| cosmos (baseline) | 825 µs | 5031 µs | 1.70 M/s | 45.4 k |
| `-s 20000` (loader default) | 877, loses 8/9 | 1642, wins 9/9 | -19.5%, loses 9/9 | +53.5%, wins 9/9 |
| `-s 1600` | 886, loses 7/9 | 2196, wins 8/9 | -18.8%, loses 9/9 | +44.9%, wins 9/9 |
| `-s 5000` | 911, loses 9/9 | 1637, wins 9/9 | -18.6%, loses 9/9 | +43.2%, wins 9/9 |
| `-s 20000 --no-preempt` | 896, loses 9/9 | 10016, loses 8/9 | -23.8%, loses 9/9 | +57.1%, wins 9/9 |
| `-s 20000 -g 500` | 914, loses 9/9 | 4676, 5/9 | -22.1%, loses 9/9 | +49.8%, wins 9/9 |

**Decision.** No arm qualifies. Every bpfland setting loses context switches by about 19-24% in
9 of 9 rounds and HTTP p50 by 50-90 µs. Slice length and the preemption knobs do not move either
loss, so it is how bpfland places woken tasks, not a tuning value. Wake-time preemption is what
buys the tail: without it the busy p99 doubles. The loader's own flags are the best bpfland here.

This is the third run to reproduce the same trade-off. Measured on this box:

- **bpfland (`-s 20000`):**
  - HTTP p99 under full CPU load about 3x lower (1.6 vs 5.0 ms);
  - loopback network about 50% higher.
- **cosmos:**
  - HTTP p50 about 6% lower (52 µs);
  - about 20% more context switches per second, measured with `stress-ng --switch`, a synthetic
    ping-pong.

A single scheduler that wins all of these needs a change to how one of them places woken tasks:
a patch with its own test, not a flag.

**Decision, 2026-12-09: bpfland `-s 20000` becomes the shipped scheduler.** The owner handed the
call over, so it was made on the box's real workload. That workload:

- about 90 containers behind a reverse proxy: media, arr, Home Assistant, paperless, n8n, speech;
- mostly idle, load 2 to 3 on 16 CPUs;
- with CPU-bound bursts from speech-to-text, OCR, Tika, Kometa and the boot container storm.
  `/proc/pressure/cpu` showed about 2200 s of "some" stall in 73,000 s of uptime: something waited
  for CPU about 3% of the time.

The choice:

- **Why bpfland.** During those bursts, bpfland's 3x lower HTTP tail is what anyone using the
  services would notice. Its 50% higher loopback throughput is the path every proxied request
  takes between containers.
- **What it costs.** The p50 cost (about 52 µs) sits far under the LAN and WAN round trip, so no
  user sees it. The context-switch loss is a synthetic ping-pong.

The rule logged for each run is left as it was. This is the owner's decision, made on these
numbers.

Changes:

- **Flags pinned in the loader config.** The updater writes
  `[scheds.scx_bpfland] server_mode = ["-s", "20000"]`, so a nightly scx build cannot move the
  box onto flags that were never measured.
- **Fallback chain.** The direct unit now tries `scx_bpfland -s 20000` (with the boot-storm
  retries), then cosmos, then bpfland with its own defaults, then lavd.
- **A rung that never worked.** The old `scx_bpfland -s 20000 -S` rung had been failing at
  argument parsing since bpfland 1.1.5 dropped `-S` (checked on the box).

Live since 2026-12-09 on the 20261208.261 release. On the first boot after the switch,
`scx_loader` attached `scx_bpfland -s 20000` on its first try during the container start rush:
no loader restarts, no `cgroup_init` ENOMEM, no OOM kills.

Rollback:

- **For a quick test:** `scxctl start --sched cosmos --mode server`. This lasts until
  `scx_loader` restarts.
- **On one box:** set `default_sched = "scx_cosmos"` in `/etc/scx_loader/config.toml`, drop the
  `[scheds.scx_bpfland]` table and restart `scx_loader`. The updater rewrites the file on its
  next run.
- **Lasting:** change `SCX_CFG` and the direct chain back to cosmos and publish a build. On
  master both are in `nuc16pro-kernel-updater.sh.in`. On beta they are in
  `nuc16pro-cachyos-updater.sh.in` and `scx-servermax-start.sh`. Each box picks it up
  over two updater runs: one installs the new updater, the next writes the config.

Logs: `.claude/max-2026-12-08/bench-logs/cosmostune-20261208.log`, `bpfltune-20261208.log`.

## 26. WiFi firmware asserts at 320 MHz and the recovery takes the box down (2026-12-17)

Between 2026-12-16 18:10 and 2026-12-17 09:31 the box reset itself four times. Every one of those
boots ends the same way: the AP changed its bandwidth in a beacon (`ieee80211_config_bw`),
mac80211 rebuilt the 320 MHz channel context, the driver sent `PHY_CONTEXT_CMD`, and the BE211
firmware (`sc-a0-wh-b0-c107`) asserted with `0x2010090C | ADVANCED_SYSASSERT`. The restart sent
the same command and failed again (`WARNING net/mac80211/util.c:2039`), the driver reprobed the
PCI function and reassociated, and the box died 10 to 30 seconds later with nothing more in the
journal. One boot logged a 112 s soft lockup in `iwl_mld_low_latency_update_counters` first. Two
other asserts (2026-12-16 19:29 and 2026-12-17 09:33) recovered and the box stayed up. A fifth
reset, 2026-12-16 18:09, left no WiFi trace and is not explained by this.

Collateral: Redis append-only files torn on each reset. `n8n-redis`, `tracearr-redis` and
`snapotter-redis` refused to start (`Bad file format reading the append only file`) and took
their stacks down until `redis-check-aof --fix` dropped the partial tail (14 to 742 bytes).

The link ran at 320 MHz (`iw dev wlo1 info`: `width: 320 MHz` on 6 GHz). Mainline commit
01d682fdd6e3 ("wifi: iwlwifi: honor the per-channel 320 MHz regulatory flag", 7.4) fixes a
driver bug on exactly this path: the firmware's per-channel 320 MHz bit (BIT(12) of the MCC v8
channel flags) was read as an unused `NVM_CHANNEL_DC_HIGH`, so cfg80211 allowed 320 MHz where
the firmware forbids it, and the firmware asserted on `PHY_CONTEXT_CMD`. Kernel bugzilla 221675
reproduced it on an ASUS NUC whose BIOS tables disable 320 MHz; with the fix the link stays at
160 MHz and the asserts stop. 7.3.y does not have it, so it ships as `patches/1400`.

Not yet proven here: 221675 reports assert `0x200014FC`, this box `0x2010090C`. After the patched
kernel boots, `iw dev wlo1 info` showing `width: 160 MHz` on the same AP means the firmware
forbids 320 MHz on this channel and the patch is doing its job. If it still says 320 MHz, the
patch changed nothing here, and the assert plus the failed recovery go upstream as a new report
(bugzilla 221675 and 222210 are the related ones, not duplicates).

Update 2026-12-22: the owner turned WiFi off on 2026-12-17, so the box runs on the wired bond
alone and there has been no assert since. 7.4 contains the fix and the backport is deleted. The
question above stays open until WiFi is switched on again.

## 27. The move to 7.4: eleven patches skipped, and four silent bugs (2026-12-22)

CachyOS moved `linux-cachyos-server` to 7.4.0 and release .280 shipped it on 2026-12-21. It
built, booted in QEMU and was published, without 11 of the 38 patches: le9uo, the POC selector
and the lazy RSS counters among them. The only trace was a warning in the build log and a line
in the release notes. The box had not installed it yet.

**The patches.** Each of the 11 was checked against the `cachyos-7.4.0-1` tree, forwards and in
reverse, and by reading the code where neither applied:

| Patch | Result |
|---|---|
| 0100, 1400 | In mainline 7.4, deleted |
| 0101, 0105, 0106, 0107 | In CachyOS's 7.4 tree, deleted |
| 0700 | CachyOS carries a newer version of the MGLRU frequency guidance, deleted |
| 0102 | Rebased: the call site moved under `swap_entry_synchronous()` |
| 0600 | Rebased: Kconfig and `vm_swappiness` context, `isolate_folios()` after its retry rework |
| 0805 | Replaced by the author's v3.0.2 for 7.4 |
| 1002 | Rebased: `folio_mark_accessed_vma()` context, `zap_huge_pmd_folio()` taking the mmu_gather |

For the three rebases the added and removed lines are identical to the originals; only context
moved. 0806 went from 0.6.0 to its author's 0.7.2. Two mainline fixes merged after 7.4 were
added for sched_ext (1400, 1401), because this box hands every task to a BPF scheduler at each
boot. The result, 33 patches, applies at fuzz 0 with none skipped. Every hunk was checked to land
in the function it was written for, and the touched directories were compiled with the box's
config and clang 23.1.8 (without ThinLTO, Polly and `-march=pantherlake`, which only the CI build
covers).

Read and left out, from the 2303 commits mainline took in the week after 7.4:

- Three `mm/oom_kill` fixes for a `vfork()` child being chosen as the victim (69c0f273a7a5,
  2f7ca3c5c132, bed09e74230a). They apply, but they add accounting to fork, exec and exit for a
  rare race, and they are tagged for stable, so 7.4.y brings them.
- `softirq` idle detection under sched_ext (b251360cb2e6): matters with an unstable clock; the
  box runs `tsc=reliable`.
- int340x trip restore on resume, HFI and package thermal interrupts on kexec, the `quiet`
  platform profile, SCHED_DEADLINE accounting, AMD and LBR perf fixes: nothing here suspends,
  kexecs into a running system, or uses them.

CachyOS 7.4 also builds in `nap`, an experimental cpuidle governor. It registers with rating 18,
below teo's 20 (patch 0801), so teo stays the default; `nap` can be tried at runtime through
`/sys/devices/system/cpu/cpuidle/current_governor`.

It was tried, twice, 9 rounds a side in mirrored blocks. The first run favoured nap: wake-up
latency 17.9% lower (p 0.008), context switches +4.6% (0.005), page faults +2.5% (0.001), equal
power. The rule for switching was then fixed before the second run: the wake-up gain had to repeat
at p < 0.01, with nothing worse and load power within 2%. It did not: wake-up latency +3.0%
(p 0.72), no metric past the bar, and 30.3 W under load against 29.2 W. teo stays. The first run
is also a reminder that one run at p < 0.01 over eleven metrics is not proof on this box.

**Bug 1: skipped patches were quiet.** The version drift check now reads `SKIPPED_PATCHES` from
the newest release after each build and turns red. The build also separates a patch that is
already in the tree (it reverses cleanly, `MERGED_PATCHES`) from one that needs a rebase.

**Bug 2: "newest release" was not the newest.** The updater took the first release with the right
tag prefix. GitHub orders the list by the date of the tagged commit, and releases built from the
same commit are then ordered by tag name. The scheduler tags contain a commit hash, so
`scx-main-db16...` from 2026-12-17 stayed in front of eight newer builds and the box ran old
schedulers for four days, reporting each night that they were current. Kernels were exposed too:
two built from one commit would put 7.3.9 ahead of 7.3.10. The updater and the workflows now
sort by publish time.

**Bug 3: a match read as a miss.** The updater sets `pipefail` and tested `dpkg -l | grep -q
...`. `grep -q` exits at the first match, `dpkg -l` (445 KB on this box) dies of SIGPIPE, and the
pipe reports failure. Measured on the box: wrong 200 times out of 200, against 0 with
`grep ... >/dev/null`. The branch that boots an installed kernel the box is not running had
therefore never run, and the firmware step's check for paths outside its two directories could
have passed a large bad archive (the provenance check runs before it, so nothing did).

**Bug 4: the disk benchmark never touched a disk.** `nuc16pro-bench.sh` put fio's file under
`/tmp`, which is tmpfs on this box. Every "disk" number it produced (sections 16, 22 and 24)
is 4k random reads from RAM through io_uring, which is why they came out near 1M IOPS; the
encrypted NVMe gives about 207k at the same queue depth. They measure CPU cost per I/O. One
decision did rest on them: in section 22, cake had to win on disk to replace cosmos, and did
not. Section 25 has since replaced cosmos with bpfland on latency and network, so nothing in use
depends on it, but cake was never tested on a real disk. Nor can they support the claim in
section 16 that ADIOS is steadier than mq-deadline. The file is
under `/var/tmp` now, and the test refuses to run on tmpfs. The dm-crypt measurement in section 10
was run separately on the real device and stands.

`scripts/repo-audit.sh` now fails on bugs 2 and 3, and on a patch without a row in
`patches/README.md`; run against the tree before this change, all three checks fail.

**Config.** Four lines of `servermax.config` did nothing: `NFT_CHAIN_NAT` and
`SND_SOC_SOF_INTEL_SOUNDWIRE_LINK` do not exist, `THUNDERBOLT` has been `USB4` for years, and
`IWLMEI` depends on `BROKEN`. They are gone (`NFT_NAT` is asked for by its real name), and the
build now names any fragment line the kernel ignored. `fs.file-max = 2097152` is gone from the
sysctl file: systemd raises that limit to the maximum at boot, so the line lowered it.

**The build helper** had been left on clang 23.1.7 when 23.1.8 came out, so distcc switched
itself off for .280. It now follows LLVM releases on its own (`oracle/kbuild-helper/update.sh`,
every three hours).

**On the box.** Release .281 carries all 33 patches (none skipped, no fallback, distcc on). It
booted once, was confirmed and became the default, with the same containers running as before.
`record` and `compare`, 9 rounds per kernel, same scheduler build (bpfland `-s 20000`), medians:

| Metric | 7.3.10 | 7.4.0 | Change | p |
|---|---|---|---|---|
| Page faults/s | 194028 | 218746 | +12.7% | 0.0004 |
| 4k random read IOPS, encrypted NVMe | 200274 | 203081 | +1.4% | 0.006 |
| Context switches/s | 1315056 | 1390127 | +5.7% | 0.008 |
| Wake-up latency (lower is better) | 107148 | 117210 | +9.4% | 0.022 |

The bar set beforehand is p < 0.01, so the first three count and the wake-up latency does not,
though it leans the wrong way and is worth measuring again. HTTP latency (median, p99 and p99
under load), fork, memory, network and CPU showed no clear difference. The kernels were not in
the same state: 7.3.10 had been up for 34 hours with 16.8 GB in swap, 7.4 for 32 minutes with
14.2 GB, and a fresh boot has less fragmented memory, which may be part of the page fault gain.

A second run on what ships (release .283, bpfland build .208, 32 minutes up) gave the same three
gains against the same 7.3.10 run: page faults +12.1% (p 0.0004), context switches +4.8% (0.005),
disk +1.0% (0.006). Wake-up latency came out at +5.8% with p 0.16, so a slowdown is not
established. The newer bpfland build alone changed nothing measurable. It repeats the 7.4 side
only: the baseline and the difference in uptime are the same as in the first comparison.

**The build caches** had two faults of their own, found because the cache download took 25 minutes:

- The helper's ccache was 34 GB against a 24 GB cap. CI uploads its own size counters, already
  trimmed to the cap, so the single `ccache --cleanup` recounted and deleted nothing. It runs
  twice now, and the cap is 12 GB, about two builds.
- lld's ThinLTO cache was empty in every build: the flags were on `LDFLAGS_MODULE`, which only
  reaches the final `.ko` link, after the code exists. They are on `KBUILD_LDFLAGS` now. On
  btrfs a relink dropped from 12 s to 2 s with a byte-identical object.
  In CI a rebuild with the same inputs compiles in 33 minutes instead of 44. lld prunes only the
  runner's copy, so the helper caps its own at 8 GiB, newest first.
