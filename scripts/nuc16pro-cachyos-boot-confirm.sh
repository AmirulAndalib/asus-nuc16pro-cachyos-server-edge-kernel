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
