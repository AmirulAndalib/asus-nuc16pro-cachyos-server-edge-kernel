#!/usr/bin/env bash
# nuc16pro-bench.sh - interleaved N-way benchmark harness for the ServerMax box.
#
# WHY THIS EXISTS
# ---------------
# docs/TUNING-FINDINGS.md section 12 set the rule for this repo: a tuning change
# stays only if it has a number behind it. That rule exists because two changes
# once shipped on mechanism alone and had to be withdrawn. They shipped unmeasured
# because the box had no benchmark capability, so every proposal was a story.
# This is that missing capability.
#
# WHAT IT COMPARES
#   stock      kernel-default tuning: EEVDF, PMD-only THP, mq-deadline, distro sysctls
#   servermax  what this repo ships today: scx_bpfland -s 20000, mTHP 16/32/64, ADIOS, tuned sysctls
#   ultimate   servermax plus the candidates under test this round
#
# SCOPE LIMIT, STATED HONESTLY
#   All three profiles run on the SAME running kernel. This harness measures the
#   RUNTIME TUNING layer only. It cannot A/B the kernel build itself (ThinLTO,
#   the Panther Lake code generation, -O3, HZ=100, the ADIOS module), because that needs
#   a reboot into a different kernel image. Do not read "stock" here as "stock
#   Ubuntu kernel"; read it as "this kernel with the tuning removed".
#   For the build itself, `record` the shipped setup before and after a reboot into the other
#   kernel and `compare` the two files. Those runs are not paired and the machine's state
#   differs between them (uptime, page cache, what is swapped out), so only a clear result
#   means anything.
#
# METHODOLOGY (from section 12, calibrated for this box)
#   - Round-robin A,B,C / A,B,C so background drift cannot favour one profile.
#   - Medians reported next to means; one hiccup moves a mean, not a median.
#   - The within-profile spread is treated as the real noise floor. A delta
#     smaller than that spread is reported as NOISE, never as a win.
#   - Default noise threshold 5%: this box idles around load 5 with ~90 containers.
#
# SAFETY
#   - The harness ALWAYS restores the servermax profile on exit, including on
#     interrupt or error. An aborted run cannot strand the box in stock or ultimate.
#   - Every apply is idempotent and every value it writes is captured first.
#
# HOW THIS REACHES THE BOX
#   It does not, and that is deliberate. Every other operational script here is spliced
#   into the kernel updater through an @@FILE:...@@ marker and installed under
#   /usr/local/sbin. This one is an operator tool, not part of the runtime: it is run from
#   a checkout (copy it over, or run it from a clone on the box) and it is intentionally
#   NOT deployed, because nothing on the box should be able to start flipping the machine
#   between tuning profiles on a timer. There is no marker for it and none should be added.
#
# USAGE
#   sudo -A ./nuc16pro-bench.sh all
#   PAIRS=7 DUR=20 ./nuc16pro-bench.sh all
#   ./nuc16pro-bench.sh selftest     # proves the harness calls A-vs-A NOISE
#   DRY=1 ./nuc16pro-bench.sh all    # print plan, change nothing
#   ./nuc16pro-bench.sh record 7.3.tsv           # this kernel as it runs now, nothing switched
#   ./nuc16pro-bench.sh compare 7.3.tsv 7.4.tsv  # second file against the first

# shellcheck disable=SC2016  # apply_root takes code in single quotes; root's shell expands it
set -uo pipefail

ROUNDS="${ROUNDS:-${PAIRS:-5}}"
NOISE_PCT="${NOISE_PCT:-5}"
DUR="${DUR:-12}"
LAT_URL="${LAT_URL:-http://127.0.0.1/}"   # bench_httplat target: any local HTTP endpoint
LAT_N="${LAT_N:-400}"                      # requests per bench_httplat sample
DRY="${DRY:-0}"
SHIPPED_OPS=bpfland  # root/ops prefix of the scheduler profile_servermax configures
WORKDIR="$(mktemp -d /tmp/nuc16pro-bench.XXXXXX)"
RESULTS="$WORKDIR/results"; mkdir -p "$RESULTS"
# The disk test's file goes under /var/tmp, on the encrypted root. /tmp is tmpfs on this box,
# and until 2026-12-22 the "disk" numbers were random reads from RAM.
DISKFILE="$(mktemp -p /var/tmp --suffix=.nuc16pro-bench-fio)"

SUDO() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -A "$@"; fi; }
have()  { command -v "$1" >/dev/null 2>&1; }

drop_tmp() { rm -rf "$WORKDIR" "$DISKFILE" 2>/dev/null || true; }
cleanup() {
  echo
  echo ">> restoring servermax profile (guaranteed on exit)"
  profile_servermax >/dev/null 2>&1 || true
  printf zstd | SUDO tee /sys/module/zswap/parameters/compressor >/dev/null 2>&1 || true
  verify_servermax || echo "   !! VERIFY FAILED - inspect the box manually"
  drop_tmp
}
# cleanup runs once, from EXIT. INT and TERM only turn the signal into an exit: with cleanup
# trapped on them directly, Ctrl-C restored the profile and then the benchmark loop carried
# on, switching profiles again against a work directory that had just been deleted.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------------ stats
median() { sort -n | awk '{v[NR]=$1} END{if(NR==0){print 0;exit} m=int((NR+1)/2); if(NR%2) print v[m]; else print (v[m]+v[m+1])/2}'; }
mean()   { awk '{s+=$1;n++} END{if(n==0){print 0;exit} printf "%.1f", s/n}'; }
spread() { sort -n | awk '{v[NR]=$1} END{if(NR<2){print 0;exit} printf "%.1f", v[NR]-v[1]}'; }

# ------------------------------------------------------------------ profiles
# Each profile applies in ONE privileged call. An earlier version issued ~20 separate
# `sudo -A` invocations per profile; each one re-spawned the askpass helper and the switch
# cost ~70s against a 12s benchmark, so overhead dominated the measurement. Batching cuts
# the switch to a few seconds and makes the harness practical to run at real round counts.
apply_root() { if [ "$(id -u)" -eq 0 ]; then bash -c "$1"; else sudo -A bash -c "$1"; fi; }

profile_stock() {
  apply_root '
    for o in 16 32 64 128 256 512 1024; do
      f=/sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/enabled
      [ -e "$f" ] && echo never > "$f" 2>/dev/null
    done
    echo 0 > /sys/kernel/mm/transparent_hugepage/shrink_underused 2>/dev/null
    for d in /sys/block/nvme*n1; do
      echo mq-deadline > "$d/queue/scheduler" 2>/dev/null
      echo 64          > "$d/queue/nr_requests" 2>/dev/null
    done
    sysctl -qw vm.swappiness=60 vm.vfs_cache_pressure=100 \
               vm.dirty_background_ratio=10 vm.dirty_ratio=20 \
               net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=pfifo_fast \
               net.core.netdev_max_backlog=1000 \
               net.ipv4.tcp_slow_start_after_idle=1 \
               net.ipv4.tcp_notsent_lowat=4294967295 2>/dev/null
    systemctl stop scx_loader 2>/dev/null
  '
  sleep 3   # let sched_ext detach and the kernel settle back onto EEVDF
}

profile_servermax() {
  apply_root '
    printf "default_sched = \"scx_bpfland\"\ndefault_mode  = \"Server\"\n\n[scheds.scx_bpfland]\nserver_mode = [\"-s\", \"20000\"]\n" > /etc/scx_loader/config.toml
    for o in 16 32 64; do echo always > /sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/enabled 2>/dev/null; done
    for o in 128 256 512 1024; do echo never > /sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/enabled 2>/dev/null; done
    echo inherit > /sys/kernel/mm/transparent_hugepage/hugepages-2048kB/enabled 2>/dev/null
    echo 1 > /sys/kernel/mm/transparent_hugepage/shrink_underused 2>/dev/null
    for d in /sys/block/nvme*n1; do
      echo adios > "$d/queue/scheduler" 2>/dev/null
      echo 1023  > "$d/queue/nr_requests" 2>/dev/null
    done
    sysctl -qw vm.swappiness=10 vm.vfs_cache_pressure=50 \
               vm.dirty_background_ratio=5 vm.dirty_ratio=20 \
               net.core.default_qdisc=fq \
               net.core.netdev_max_backlog=16384 \
               net.ipv4.tcp_slow_start_after_idle=1 \
               net.ipv4.tcp_notsent_lowat=4294967295 2>/dev/null
    # bbr3 on kernels that have it (the shipped default), bbr (v1) on older ones.
    sysctl -qw net.ipv4.tcp_congestion_control=bbr3 2>/dev/null ||
      sysctl -qw net.ipv4.tcp_congestion_control=bbr 2>/dev/null
    systemctl reset-failed scx_loader 2>/dev/null   # many arms in a row hit StartLimitBurst=5/10s
    systemctl restart scx_loader 2>/dev/null
  '
  sleep 4   # scx_loader needs a moment to attach the scheduler before benchmarking
}

# Whole-scheduler comparison: servermax tuning with scx_loader running another sched_ext
# scheduler in the same Server mode, so each gets the flags its upstream loader profile
# gives it for servers. profile_servermax rewrites the config back to the shipped scheduler, so the exit
# trap always lands back on the shipped scheduler.
profile_scx() {  # profile_scx <scheduler binary>
  profile_servermax
  apply_root "
    printf 'default_sched = \"$1\"\ndefault_mode  = \"Server\"\n' > /etc/scx_loader/config.toml
    systemctl reset-failed scx_loader 2>/dev/null   # many arms in a row hit StartLimitBurst=5/10s
    systemctl restart scx_loader 2>/dev/null
  "
  sleep 5
  local ops; ops="$(cat /sys/kernel/sched_ext/root/ops 2>/dev/null)"
  case "$ops" in "${1#scx_}"*) ;; *) echo "   $1 did not attach (ops='$ops')" >&2 ;; esac
}
# The kernel's own fair class (EEVDF) with the servermax tuning: no
# sched_ext scheduler at all.
profile_fair() {
  profile_servermax
  apply_root 'systemctl stop scx_loader 2>/dev/null'
  sleep 3
}
# cosmos with extra flags, passed the way the shipped loader would pass them: a server_mode
# array under [scheds.scx_cosmos] (the key is the full binary name; a short one is ignored).
# The running process is checked for the flags, because a wrong key fails silently.
profile_sched_args() {  # profile_sched_args <scheduler binary> <flag>...
  local sched="$1" arr="" a
  shift
  for a in "$@"; do arr="${arr:+$arr, }\"$a\""; done
  profile_servermax
  apply_root "
    printf 'default_sched = \"$sched\"\ndefault_mode  = \"Server\"\n\n[scheds.$sched]\nserver_mode = [%s]\n' '$arr' > /etc/scx_loader/config.toml
    systemctl reset-failed scx_loader 2>/dev/null
    systemctl restart scx_loader 2>/dev/null
  "
  sleep 5
  WANT_SCHED="$sched"; WANT_ARGS="$*"   # checked by assert_arm, whose output reaches the log
}
profile_cosmos_args() { profile_sched_args scx_cosmos "$@"; }
# bpfland: scx_loader's Server mode runs it as "scx_bpfland -s 20000" (checked on the box
# 2026-12-08), and a server_mode array replaces that, so each variant below is the loader's
# flags plus one change, except bpf_s1600, which is bpfland's own default slice.
profile_bpf_s1600() { profile_sched_args scx_bpfland -s 1600; }
profile_bpf_s5000() { profile_sched_args scx_bpfland -s 5000; }
profile_bpf_nopre() { profile_sched_args scx_bpfland -s 20000 --no-preempt; }
profile_bpf_g500()  { profile_sched_args scx_bpfland -s 20000 -g 500; }
profile_cosmos_tp()    { profile_cosmos_args --time-preemption; }
profile_cosmos_tp500() { profile_cosmos_args -s 500 --time-preemption; }
profile_cosmos_c75()   { profile_cosmos_args -c 75; }
profile_cosmos_w()     { profile_cosmos_args -w; }
profile_cosmos_tpw()   { profile_cosmos_args -w --time-preemption; }
profile_lavd()     { profile_scx scx_lavd; }
profile_bpfland()  { profile_scx scx_bpfland; }
profile_p2dq()     { profile_scx scx_p2dq; }
profile_cosmos()   { profile_scx scx_cosmos; }
profile_rusty()    { profile_scx scx_rusty; }
profile_cake()     { profile_scx scx_cake; }
profile_pandemonium() { profile_scx scx_pandemonium; }

profile_ultimate() {
  apply_root '
    printf "default_sched = \"scx_bpfland\"\ndefault_mode  = \"Server\"\n\n[scheds.scx_bpfland]\nserver_mode = [\"-s\", \"20000\"]\n" > /etc/scx_loader/config.toml
    for o in 16 32 64; do echo always > /sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/enabled 2>/dev/null; done
    for o in 128 256 512 1024; do echo never > /sys/kernel/mm/transparent_hugepage/hugepages-${o}kB/enabled 2>/dev/null; done
    echo inherit > /sys/kernel/mm/transparent_hugepage/hugepages-2048kB/enabled 2>/dev/null
    echo 1 > /sys/kernel/mm/transparent_hugepage/shrink_underused 2>/dev/null
    for d in /sys/block/nvme*n1; do
      echo adios > "$d/queue/scheduler" 2>/dev/null
      echo 1023  > "$d/queue/nr_requests" 2>/dev/null
    done
    sysctl -qw vm.swappiness=10 vm.vfs_cache_pressure=50 \
               vm.dirty_background_ratio=5 vm.dirty_ratio=20 \
               net.core.default_qdisc=fq \
               net.core.netdev_max_backlog=16384 \
               net.ipv4.tcp_slow_start_after_idle=0 \
               net.ipv4.tcp_notsent_lowat=131072 2>/dev/null
    systemctl reset-failed scx_loader 2>/dev/null   # many arms in a row hit StartLimitBurst=5/10s
    systemctl restart scx_loader 2>/dev/null
  '
  sleep 4
}

# The sched_ext scheduler each arm must be running, by its root/ops prefix; "none" means the
# fair class. A scheduler that fails to load leaves the box on the fair class with
# scx_loader still active, so without this check an arm silently measures EEVDF under
# another scheduler's name (2026-12-04: every p2dq and rusty arm did exactly that).
arm_sched() {
  case "$1" in
    stock|fair) echo none ;;
    servermax|ultimate|zstd|lz4) echo "$SHIPPED_OPS" ;;
    cosmos_*) echo cosmos ;;
    bpf_*) echo bpfland ;;
    *) echo "$1" ;;
  esac
}
assert_arm() {  # assert_arm <profile>; exits the run (the trap restores servermax) on mismatch
  local want state ops i
  want="$(arm_sched "$1")"
  case "$1" in
    cosmos_*|bpf_*)
      local args; args="$(ps -o args= -C "${WANT_SCHED:-unset}" 2>/dev/null)"
      case "$args" in
        "$WANT_SCHED $WANT_ARGS") ;;
        *) echo; echo "FATAL: arm '$1' wants '$WANT_SCHED $WANT_ARGS' but it runs as '$args'." >&2; exit 3 ;;
      esac ;;
  esac
  for i in $(seq 1 20); do
    state="$(cat /sys/kernel/sched_ext/state 2>/dev/null)"
    ops="$(cat /sys/kernel/sched_ext/root/ops 2>/dev/null)"
    if [ "$want" = none ]; then
      [ "$state" = disabled ] && return 0
    else
      case "$state:$ops" in "enabled:$want"*) return 0 ;; esac
    fi
    sleep 1
  done
  echo
  echo "FATAL: arm '$1' needs scheduler '$want' but sched_ext state='$state' ops='$ops'." >&2
  echo "       Aborting so no result is filed under the wrong scheduler." >&2
  exit 3
}

verify_servermax() {
  local ok=0
  local ops; ops=$(cat /sys/kernel/sched_ext/root/ops 2>/dev/null)
  case "$ops" in "$SHIPPED_OPS"*) ;; *) echo "   scx NOT attached (ops='$ops')"; ok=1 ;; esac
  local t16; t16=$(sed -n 's/.*\[\([a-z]*\)\].*/\1/p' /sys/kernel/mm/transparent_hugepage/hugepages-16kB/enabled 2>/dev/null)
  [ "$t16" = always ] || { echo "   mTHP 16k is '$t16' not always"; ok=1; }
  local sch; sch=$(sed -n 's/.*\[\([a-z-]*\)\].*/\1/p' /sys/block/nvme0n1/queue/scheduler 2>/dev/null)
  [ "$sch" = adios ] || { echo "   nvme0n1 sched is '$sch' not adios"; ok=1; }
  [ "$(sysctl -n vm.swappiness 2>/dev/null)" = 10 ] || { echo "   swappiness not 10"; ok=1; }
  case "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" in bbr|bbr3) ;; *) echo "   cc not bbr/bbr3"; ok=1 ;; esac
  # /sys/module/zswap/parameters/compressor holds a bare value with NO brackets, unlike
  # the sysfs files above it. A bracket-extracting sed returns empty here and made this
  # verify report a false failure while the box was in fact correctly restored.
  zc=$(tr -d "[:space:]" < /sys/module/zswap/parameters/compressor 2>/dev/null)
  case "$zc" in *zstd*) ;; *) echo "   zswap compressor is '$zc' not zstd"; ok=1 ;; esac
  [ $ok -eq 0 ] && echo "   verified: servermax profile restored"
  return $ok
}


# ---- zswap compressor A/B ------------------------------------------------
# The box runs a 67% zswap refault ratio: two thirds of everything compressed out gets
# pulled straight back in. At that refault rate DECOMPRESSION speed is on the hot path far
# more often than compression ratio is, which makes zstd-vs-lz4 a real question rather than
# a matter of taste. zstd stores more per byte of pool; lz4 decompresses several times
# faster. Neither answer is obvious, so it gets measured.
zswap_set() { printf '%s' "$1" | SUDO tee /sys/module/zswap/parameters/compressor >/dev/null 2>&1; }
profile_zstd() { profile_servermax; zswap_set zstd; }
profile_lz4()  { profile_servermax; zswap_set lz4;  }

# ------------------------------------------------------------------ benchmarks
# each prints ONE number; HB=1 means higher is better
bench_cpu() {   # CPU throughput across all cores. stress-ng warns that the governor
                # is "powersave": that is intentional here (intel_pstate active +
                # EPP=performance), not a misconfiguration. See README Kernel Profile.
  stress-ng --cpu "$(nproc)" --cpu-method matrixprod --metrics-brief --timeout "${DUR}s" 2>&1 \
    | awk '/metrc:/ && $4=="cpu" {print $9; exit}'
}
bench_switch() { # context-switch rate: where slice length actually shows
  stress-ng --switch 4 --metrics-brief --timeout "${DUR}s" 2>&1 \
    | awk '/metrc:/ && $4=="switch" {print $9; exit}'
}
bench_fork() {   # process churn, the container-fleet shape
  stress-ng --fork 8 --metrics-brief --timeout "${DUR}s" 2>&1 \
    | awk '/metrc:/ && $4=="fork" {print $9; exit}'
}
bench_disk() {   # 4k random read behind LUKS via io_uring
  case "$(findmnt -no FSTYPE -T "$DISKFILE")" in tmpfs|ramfs|'') return 0 ;; esac   # not a disk
  fio --name=ab --filename="$DISKFILE" --size=2G --rw=randread --bs=4k \
      --iodepth=32 --ioengine=io_uring --direct=1 --runtime="$DUR" --time_based \
      --group_reporting --output-format=json 2>/dev/null \
    | awk -F'[:,]' '/"iops"/{gsub(/[ "]/,"",$2); printf "%d", $2; exit}'
}
bench_mem() {   # anonymous-memory churn: drives the zswap compress/decompress path,
                # which is where the compressor choice actually shows up.
  stress-ng --vm 4 --vm-bytes 1G --vm-method flip --metrics-brief --timeout "${DUR}s" 2>&1     | awk '/metrc:/ && $4=="vm" {print $9; exit}'
}
bench_fault() { # page faults per second: RSS counters, memcg charging, zone locks
  stress-ng --fault 8 --metrics-brief --timeout "${DUR}s" 2>&1 \
    | awk '/metrc:/ && $4=="fault" {print $9; exit}'
}
bench_net() {    # loopback TCP: exercises the stack, NOT the NIC or the bond
  (iperf3 -s -1 -p 5399 >/dev/null 2>&1 &) ; sleep 1
  iperf3 -c 127.0.0.1 -p 5399 -t "$DUR" -J 2>/dev/null \
    | awk -F'[:,]' '/"bits_per_second"/{gsub(/[ "]/,"",$2); v=$2} END{printf "%d", v/1000000}'
  pkill -f 'iperf3 -s -1 -p 5399' 2>/dev/null || true
}

bench_httplat() { # request latency, p50 in us: LAT_N loopback requests to the box's reverse
                  # proxy. Lower is better. Measures the stack plus proxy, not an application.
  httplat_q 50
}
bench_httplat99() { httplat_q 99; }   # the same, p99
bench_httplat_busy() { # p99 while every core runs a 70% CPU load: the busy-hour tail, where
                       # schedulers differ most. The load stops before the number is printed.
  stress-ng --cpu "$(nproc)" --cpu-load 70 --timeout 300s >/dev/null 2>&1 &
  local load=$!
  sleep 2
  httplat_q 99
  kill "$load" 2>/dev/null; wait "$load" 2>/dev/null || true
}
httplat_q() { # httplat_q <percentile>: that percentile of LAT_N request times, in us
  local i
  for i in $(seq 1 "$LAT_N"); do curl -s -o /dev/null -m 2 -w '%{time_total}\n' "$LAT_URL"; done \
    | sort -n | awk -v q="$1" '{v[NR]=$1} END{if(!NR) exit; i=int(NR*q/100+0.5); if(i<1) i=1; if(i>NR) i=NR; printf "%d", v[i]*1000000}'
}
bench_wakelat() { # SCHED_OTHER wakeup latency, p99 in ns, from a 1 ms timer sleep. Lower is better.
  timeout $((DUR + 20)) stress-ng --cyclic 1 --cyclic-policy other --cyclic-sleep 1000000 \
      -t "$DUR" 2>&1 | awk '/cyclic: +99.00%:/{print $6; exit}'
}

# ------------------------------------------------------------------ runner
PROFILES="stock servermax ultimate"
BASE_PROFILE="servermax"   # verdict denominator
CAND_PROFILE="ultimate"    # verdict numerator

# rotate_profiles <n> <p1> <p2> ...  -> prints the list rotated left by n
rotate_profiles() {
  local n="$1"; shift
  local -a a=("$@"); local len=${#a[@]} i
  [ "$len" -eq 0 ] && return 0
  for ((i = 0; i < len; i++)); do printf '%s ' "${a[$(( (i + n) % len ))]}"; done
  printf '\n'
}

run_bench() { # run_bench <name> <fn> <higher_better>
  local name="$1" fn="$2" hb="$3"
  echo "-------------------------------------------------------------------"
  echo "BENCHMARK: $name   (${DUR}s x ${ROUNDS} rounds; profiles: $PROFILES)"
  for p in $PROFILES; do : > "$RESULTS/$name.$p"; done

  # ROTATE the profile order every round. Running a fixed order (always stock, then
  # servermax, then ultimate) gives the first profile a systematic advantage: it always
  # benchmarks immediately after the previous round's teardown, while later profiles
  # benchmark on a machine still settling from a scheduler restart. A first run of this
  # harness showed exactly that artefact - stock flat near 39000 while servermax climbed
  # 36139 -> 38747 across rounds. Rotation cancels position bias instead of hiding it.
  for r in $(seq 1 "$ROUNDS"); do
    printf '  round %d/%d: ' "$r" "$ROUNDS"
    # shellcheck disable=SC2086  # PROFILES is a space-separated list, split on purpose
    for p in $(rotate_profiles "$((r - 1))" $PROFILES); do
      "profile_$p" >/dev/null 2>&1
      assert_arm "$p"
      sleep 1
      local v; v="$($fn)"; [ -n "$v" ] || v=0
      printf '%s=%s ' "$p" "$v"
      echo "$v" >> "$RESULTS/$name.$p"
    done
    echo
  done

  echo
  local base_med; base_med=$(median < "$RESULTS/$name.$BASE_PROFILE")
  for p in $PROFILES; do
    local m mn sp
    m=$(median < "$RESULTS/$name.$p"); mn=$(mean < "$RESULTS/$name.$p"); sp=$(spread < "$RESULTS/$name.$p")
    printf '  %-10s median=%-12s mean=%-12s spread=%-10s' "$p" "$m" "$mn" "$sp"
    awk -v m="$m" -v b="$base_med" -v hb="$hb" -v bp="$BASE_PROFILE" 'BEGIN{
      if(b==0||m==0){print "  (n/a)"; exit}
      d=(m-b)/b*100; if(hb==0) d=-d;
      printf "  vs %s: %+.1f%%\n", bp, d }'
  done

  # verdict for the candidate profile against the base one, the only decision a round makes.
  # Medians/spreads computed in shell, not awk: mawk (Ubuntu default) has no asort().
  # CAND_PROFILE may name several candidates; each gets its own verdict against the base.
  local sm um ssp usp cand
  for cand in ${CAND_PROFILE}; do
  sm=$(median  < "$RESULTS/$name.$BASE_PROFILE"); um=$(median  < "$RESULTS/$name.$cand")
  ssp=$(spread < "$RESULTS/$name.$BASE_PROFILE"); usp=$(spread < "$RESULTS/$name.$cand")
  awk -v sm="$sm" -v um="$um" -v ssp="$ssp" -v usp="$usp" -v np="$NOISE_PCT" -v hb="$hb" -v bp="$BASE_PROFILE" -v cp="$cand" 'BEGIN{
      if(sm==0||um==0){print "  VERDICT: INVALID (a run returned 0)"; exit}
      fs=ssp/sm*100; fu=usp/um*100; floor=(fs>fu?fs:fu);
      d=(um-sm)/sm*100; if(hb==0) d=-d; ad=(d<0?-d:d);
      printf "  VERDICT %s vs %s: %+.1f%% (noise floor %.1f%%) -> ", cp, bp, d, floor;
      if(ad<np)         printf "NOISE, do not ship\n";
      else if(ad<floor) printf "NOISE (under within-profile spread), do not ship\n";
      else if(d>0)      printf "%s WINS, ship if reproducible\n", toupper(cp);
      else              printf "REGRESSION, keep %s\n", bp;
  }'
  # Paired view. Line i of every results file is round i, and each round runs every arm
  # back to back, so comparing the two arms round by round removes the drift between
  # rounds that inflates the spread-based floor above. The one-sided sign test asks how
  # likely that many wins would be if the two arms were the same (2026-12-08: bpfland beat
  # cosmos on the busy-hour tail in 9 of 9 rounds while the floor above called it NOISE).
  paste "$RESULTS/$name.$BASE_PROFILE" "$RESULTS/$name.$cand" | awk -v hb="$hb" -v bp="$BASE_PROFILE" -v cp="$cand" '
    { n++; if ((hb == 1 && $2 > $1) || (hb == 0 && $2 < $1)) w++ }
    END {
      if (!n) exit
      p = 0; c = 1
      for (k = 0; k <= n; k++) { if (k >= w) p += c; c = c * (n - k) / (k + 1) }
      p /= 2 ^ n
      printf "  PAIRED  %s better than %s in %d/%d rounds (sign test p=%.3f)\n", cp, bp, w, n, p }'
  done
  echo
}

# record <file>: every metric once per round, for ROUNDS rounds, on the machine exactly as it
# runs. Rows are "metric<TAB>higher_is_better<TAB>value". Metrics are interleaved, so a busy
# minute costs each of them one sample instead of one of them all its samples.
record_run() {
  local out="$1" r m fn hb v
  { echo "# kernel=$(uname -r) scheduler=$(cat /sys/kernel/sched_ext/root/ops 2>/dev/null)"
    echo "# date=$(date -u +%FT%TZ) uptime_s=$(cut -d. -f1 /proc/uptime) rounds=$ROUNDS dur=${DUR}s"
    echo "# swap_used_kb=$(awk '/^SwapTotal/{t=$2} /^SwapFree/{f=$2} END{print t-f}' /proc/meminfo)"
  } > "$out"
  for r in $(seq 1 "$ROUNDS"); do
    printf 'round %d/%d load=%s:' "$r" "$ROUNDS" "$(cut -d' ' -f1 /proc/loadavg)"
    while read -r m fn hb; do
      v="$($fn < /dev/null)"
      printf ' %s=%s' "$m" "${v:-failed}"
      [ -n "$v" ] && printf '%s\t%s\t%s\n' "$m" "$hb" "$v" >> "$out"
      sleep 1
    done <<'METRICS'
httplat bench_httplat 0
httplat-p99 bench_httplat99 0
httplat-busy-p99 bench_httplat_busy 0
wakelat bench_wakelat 0
ctxswitch bench_switch 1
fork bench_fork 1
fault bench_fault 1
mem bench_mem 1
net bench_net 1
disk bench_disk 1
cpu bench_cpu 1
METRICS
    echo
  done
}

# compare <a> <b>: medians, and a two-sided Mann-Whitney U test (normal approximation with a
# continuity correction). The two files come from different boots, so there are no pairs.
# With 5 samples a side p cannot get below 0.01 even when the runs do not overlap, hence 6.
compare_runs() {
  grep -h '^#' "$1" "$2"
  awk -F'\t' '
    function med(a, n,   i, j, t) {
      for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j > 0 && a[j] > t; j--) a[j+1] = a[j]; a[j+1] = t }
      return n % 2 ? a[(n+1)/2] : (a[n/2] + a[n/2+1]) / 2 }
    function erfc(x,   t) { t = 1 / (1 + 0.47047 * x)
      return (0.3480242 * t - 0.0958798 * t^2 + 0.7478556 * t^3) * exp(-x * x) }
    /^#/ { next }
    { if (!($1 in hb)) { order[++m] = $1; hb[$1] = $2 }
      f = (FILENAME == ARGV[1]) ? 1 : 2; v[$1, f, ++n[$1, f]] = $3 + 0 }
    END {
      printf "%-18s %12s %12s %9s %7s  %s\n", "metric", "first", "second", "change", "p", "verdict"
      for (k = 1; k <= m; k++) { x = order[k]; na = n[x, 1]; nb = n[x, 2]
        if (na < 6 || nb < 6) { printf "%-18s too few samples (%d, %d)\n", x, na, nb; continue }
        u = 0
        for (i = 1; i <= na; i++) for (j = 1; j <= nb; j++)
          u += (v[x, 2, j] > v[x, 1, i]) ? 1 : (v[x, 2, j] == v[x, 1, i]) ? 0.5 : 0
        z = u - na * nb / 2; z = (z < 0 ? -z : z) - 0.5; if (z < 0) z = 0
        z /= sqrt(na * nb * (na + nb + 1) / 12); pv = erfc(z / sqrt(2)); if (pv > 1) pv = 1
        delete a; for (i = 1; i <= na; i++) a[i] = v[x, 1, i]; ma = med(a, na)
        delete b; for (i = 1; i <= nb; i++) b[i] = v[x, 2, i]; mb = med(b, nb)
        d = ma ? (mb - ma) / ma * 100 : 0; better = (hb[x] == 1) ? d > 0 : d < 0
        verdict = (pv >= 0.01) ? "no clear difference" : better ? "second is BETTER" : "second is WORSE"
        printf "%-18s %12.0f %12.0f %+8.1f%% %7.4f  %s\n", x, ma, mb, d, pv, verdict }
    }' "$1" "$2"
}

main() {
  exec 2>&1   # one stream, so a warning can never be lost to a separately redirected stderr
  # Nothing is switched in these two modes, so there is nothing to restore on exit.
  case "${1:-}" in
    record|compare) trap drop_tmp EXIT ;;
  esac
  if [ "${1:-}" = compare ]; then
    [ -r "${2:-}" ] && [ -r "${3:-}" ] || { echo "usage: $0 compare <first.tsv> <second.tsv>"; exit 2; }
    compare_runs "$2" "$3"; return
  fi
  # Set before the header so it reports the rounds that actually run.
  case "${1:-}" in
    record) [ -n "${2:-}" ] || { echo "usage: $0 record <out.tsv>"; exit 2; }
            ROUNDS="${RECORD_ROUNDS:-9}"; LAT_N="${RECORD_LAT_N:-1000}" ;;
    schedp2dq) ROUNDS="${SCHEDFINAL_ROUNDS:-7}" ;;
    schedlat|schedh2h|cosmostune|bpfltune) ROUNDS="${SCHEDLAT_ROUNDS:-9}"; LAT_N="${SCHEDLAT_N:-1000}" ;;
  esac
  echo "==================================================================="
  echo "nuc16pro-bench   host=$(hostname)   kernel=$(uname -r)"
  echo "date=$(date -u +%FT%TZ)   load=$(cut -d' ' -f1-3 /proc/loadavg)"
  echo "containers=$(docker ps -q 2>/dev/null | wc -l)   rounds=$ROUNDS   dur=${DUR}s   noise=${NOISE_PCT}%"
  echo "SCOPE: runtime tuning only, all profiles on this one kernel."
  echo "==================================================================="
  echo
  # The profile list is set per mode further down, so a dry run reports only the mode.
  if [ "$DRY" = 1 ]; then echo "(DRY=1) mode=${1:-all}: header only, nothing switched"; trap drop_tmp EXIT; exit 0; fi
  for t in stress-ng fio iperf3 curl; do have "$t" || { echo "missing tool: $t"; exit 1; }; done

  case "${1:-all}" in
    record)   record_run "$2" ;;
    selftest) # A-vs-A control: alias ultimate to servermax so both arms are identical.
              # If this does not report NOISE, no verdict from this harness is trustworthy.
              # (Runs the same ROUNDS as every mode; a ROUNDS:-4 default here never applied,
              # because ROUNDS is always set at the top.)
              eval 'profile_ultimate() { profile_servermax; }'
              PROFILES="servermax ultimate"
              run_bench selftest-AvsA bench_cpu 1 ;;
    sched)    run_bench cpu bench_cpu 1; run_bench ctxswitch bench_switch 1 ;;
    net)      run_bench net bench_net 1 ;;
    zswap)    # compare zstd (current) against lz4 on the memory-churn benchmark
              PROFILES="zstd lz4"; BASE_PROFILE="zstd"; CAND_PROFILE="lz4"
              run_bench zswap-compressor bench_mem 1 ;;
    mem)      run_bench mem bench_mem 1 ;;
    scheds)   # the shipped scheduler (servermax = scx_cosmos) against the others that load here
              # (rusty does not load on this !NUMA kernel; assert_arm would stop the run)
              PROFILES="servermax fair lavd bpfland cake pandemonium"; BASE_PROFILE="servermax"
              CAND_PROFILE="fair lavd bpfland cake pandemonium"
              run_bench cpu bench_cpu 1
              run_bench ctxswitch bench_switch 1
              run_bench fork bench_fork 1
              run_bench net bench_net 1
              run_bench disk bench_disk 1 ;;
    schedp2dq) # p2dq built with clang 22 (loads since 2026-12-04) against cosmos and the fair class
              PROFILES="servermax p2dq fair"; BASE_PROFILE="servermax"; CAND_PROFILE="p2dq fair"
              run_bench cpu bench_cpu 1
              run_bench ctxswitch bench_switch 1
              run_bench fork bench_fork 1
              run_bench net bench_net 1
              run_bench disk bench_disk 1 ;;
    schedall) # every maintained scheduler that loads here, throughput and request latency, against
              # cosmos (the 2026-12-04 run also had the retired flash and beerland)
              PROFILES="servermax lavd bpfland cake pandemonium p2dq fair"
              BASE_PROFILE="servermax"
              CAND_PROFILE="lavd bpfland cake pandemonium p2dq fair"
              run_bench httplat bench_httplat 0
              run_bench wakelat bench_wakelat 0
              run_bench ctxswitch bench_switch 1
              run_bench net bench_net 1
              run_bench fork bench_fork 1
              run_bench disk bench_disk 1
              run_bench cpu bench_cpu 1 ;;
    schedcake) # confirmation of the one schedall result that met the rule: cake's disk win.
              # The rule is fixed before the run and printed into the log.
              echo "PRE-REGISTERED RULE: cake replaces cosmos only if it beats cosmos on disk past"
              echo "the noise floor again AND regresses on none of the 7 metrics. Otherwise cosmos stays."
              echo
              PROFILES="servermax cake"; BASE_PROFILE="servermax"; CAND_PROFILE="cake"
              run_bench httplat bench_httplat 0
              run_bench wakelat bench_wakelat 0
              run_bench ctxswitch bench_switch 1
              run_bench net bench_net 1
              run_bench fork bench_fork 1
              run_bench disk bench_disk 1
              run_bench cpu bench_cpu 1 ;;
    schedlat) # latency confirmation (2026-12-08). schedall's 5 rounds of 400 requests were too
              # noisy to rank the sched_ext schedulers on request latency; this gives every one
              # that loads here 9 rotated rounds of 1000 requests, a busy-hour tail and timer
              # wakeups. The rule is fixed before the run and printed into the log.
              echo "PRE-REGISTERED RULE: cosmos is confirmed best on latency only if no arm beats it"
              echo "on any of the 4 metrics past the noise floor. An arm that does gets a head-to-head"
              echo "rerun with the throughput metrics before anything changes."
              echo
              PROFILES="servermax lavd bpfland cake pandemonium p2dq fair"
              BASE_PROFILE="servermax"
              CAND_PROFILE="lavd bpfland cake pandemonium p2dq fair"
              run_bench httplat bench_httplat 0
              run_bench httplat-p99 bench_httplat99 0
              run_bench httplat-busy-p99 bench_httplat_busy 0
              run_bench wakelat bench_wakelat 0 ;;
    cosmostune) # can cosmos's own flags get bpfland's busy-load tail without its losses?
              # The box runs HZ=100, so a 1 ms slice is only enforced at the next 10 ms tick
              # unless --time-preemption arms a high-resolution timer.
              echo "PRE-REGISTERED RULE (paired against cosmos with no flags): a cosmos variant ships"
              echo "only if it beats the default on HTTP p99 under load in at least 8 of 9 rounds and"
              echo "the default beats it in at least 8 of 9 on no metric. If more than one qualifies,"
              echo "the one with fewer flags ships. bpfland runs as the reference, not as a candidate."
              echo
              PROFILES="servermax cosmos_tp cosmos_tp500 cosmos_c75 cosmos_w cosmos_tpw bpfland"
              BASE_PROFILE="servermax"
              CAND_PROFILE="cosmos_tp cosmos_tp500 cosmos_c75 cosmos_w cosmos_tpw bpfland"
              run_bench httplat bench_httplat 0
              run_bench httplat-p99 bench_httplat99 0
              run_bench httplat-busy-p99 bench_httplat_busy 0
              run_bench wakelat bench_wakelat 0
              run_bench ctxswitch bench_switch 1
              run_bench net bench_net 1
              run_bench fork bench_fork 1
              run_bench disk bench_disk 1
              run_bench cpu bench_cpu 1 ;;
    bpfltune) # after cosmostune (2026-12-08): no cosmos flag closed bpfland's busy-hour tail, and
              # cosmos -w traded network for context switches, the same trade bpfland makes the
              # other way. Can a bpfland flag win back context switches and p50 without giving up
              # the tail and the network? Only the four metrics that separate the two run, so the
              # whole run ends well before the 04:00 update.
              echo "PRE-REGISTERED RULE (paired against cosmos, round by round): a bpfland arm is the"
              echo "better scheduler here only if it beats cosmos on HTTP p99 under load AND on network"
              echo "in at least 8 of 9 rounds each, and cosmos beats it in at least 8 of 9 on no metric."
              echo "If more than one qualifies, the one closest to the loader's flags wins. If none does,"
              echo "cosmos stays and bpfland remains a trade-off for the owner. The default does not"
              echo "change without the owner either way."
              echo
              PROFILES="servermax bpfland bpf_s1600 bpf_s5000 bpf_nopre bpf_g500"
              BASE_PROFILE="servermax"
              CAND_PROFILE="bpfland bpf_s1600 bpf_s5000 bpf_nopre bpf_g500"
              run_bench httplat bench_httplat 0
              run_bench httplat-busy-p99 bench_httplat_busy 0
              run_bench ctxswitch bench_switch 1
              run_bench net bench_net 1 ;;
    schedh2h) # head-to-head after schedlat (2026-12-08): bpfland and cake beat cosmos on the
              # busy-hour tail in 9 of 9 paired rounds, cosmos beat both on p50 in 9 of 9.
              echo "PRE-REGISTERED RULE (paired, round by round): an arm WINS a metric when it beats"
              echo "cosmos in at least 8 of 9 rounds (sign test p<=0.02) and LOSES it when cosmos"
              echo "beats it in at least 8 of 9. An arm that wins the busy-hour tail again and loses"
              echo "nothing is the better scheduler here. One that wins and also loses is a trade-off"
              echo "for the owner to decide with these numbers. No win on the tail: cosmos stays."
              echo
              PROFILES="servermax bpfland cake"; BASE_PROFILE="servermax"; CAND_PROFILE="bpfland cake"
              run_bench httplat bench_httplat 0
              run_bench httplat-p99 bench_httplat99 0
              run_bench httplat-busy-p99 bench_httplat_busy 0
              run_bench wakelat bench_wakelat 0
              run_bench ctxswitch bench_switch 1
              run_bench net bench_net 1
              run_bench fork bench_fork 1
              run_bench disk bench_disk 1
              run_bench cpu bench_cpu 1 ;;
    disk)     run_bench disk bench_disk 1 ;;
    all)      run_bench cpu bench_cpu 1
              run_bench ctxswitch bench_switch 1
              run_bench fork bench_fork 1
              run_bench disk bench_disk 1
              run_bench net bench_net 1 ;;
    *) echo "usage: $0 {all|sched|scheds|schedp2dq|schedall|schedcake|schedlat|schedh2h|cosmostune|bpfltune|net|disk|mem|zswap|selftest|record <file>|compare <a> <b>}"; trap drop_tmp EXIT; exit 2 ;;
  esac
}
main "$@"
