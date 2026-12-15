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
#     reboot returns to the old default. At the latest that is the daily 14:30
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
