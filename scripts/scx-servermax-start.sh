#!/bin/sh
set -u

OPS=/sys/kernel/sched_ext/root/ops

# sched_ext attaches exactly one scheduler at a time, and root/ops exists only
# while one is attached (the whole root/ dir is absent when none is - verified on
# this kernel). We launch exactly one scheduler, so a non-empty root/ops means it
# attached. Deliberately NOT matching the reported name: schedulers name themselves
# differently (bpfland_1.1.1_..., flash_..., etc.) and a wrong needle would kill a
# working scheduler every boot and silently fall back - the exact failure this guard
# exists to prevent.
attached() { [ -n "$(cat "$OPS" 2>/dev/null)" ]; }

try() {
  s="$1"; a="$2"
  command -v "$s" >/dev/null 2>&1 || return 1
  echo "starting $s $a"
  # word-splitting $a into args is intentional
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

# The primary (scx_flash) can transiently fail ops.cgroup_init() with -ENOMEM during
# the boot container storm: ~20 docker-compose services mass-launch and extract images
# in parallel and the kernel briefly cannot satisfy the scheduler's cgroup BPF
# allocation (measured on this box: the scheduler unit starts ~68s into boot while
# image work runs past ~2.5min). flash attaches cleanly once the storm eases, so retry
# the primary on a backed-off window before demoting to the proven fallback. try()
# exits the script on attach, so this loop only returns on failure; while it retries
# the kernel's own EEVDF scheduler runs (the box stays scheduled, just not yet on the
# custom scheduler). Tradeoff: if flash never attaches, the bpfland floor lands one
# full retry window later (~135s) than the old single-attempt chain, so a boot where
# every retry fails is mildly worse than before (longer EEVDF), not neutral; a boot
# where a retry catches runs flash for the whole session.
try_primary() {
  command -v scx_flash >/dev/null 2>&1 || return 1
  i=1
  while [ "$i" -le 8 ]; do
    try scx_flash ""
    [ "$i" -eq 8 ] && break
    d=$((i * 5)); [ "$d" -gt 30 ] && d=30
    echo "scx_flash attempt $i did not attach; retrying in ${d}s (boot memory pressure?)"
    sleep "$d"
    i=$((i + 1))
  done
  echo "scx_flash did not attach after 8 attempts, falling back to proven chain"
  return 1
}

try_primary                       || \
try scx_bpfland  "-s 20000 -S"    || \
try scx_p2dq     "--keep-running" || \
try scx_bpfland  ""               || \
try scx_rusty    ""               || \
try scx_beerland ""               || \
try scx_lavd     ""               || \
{ echo "no scx scheduler attached, kernel EEVDF remains active"; exit 0; }
