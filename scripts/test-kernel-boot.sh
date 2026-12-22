#!/usr/bin/env bash
# Boot-smoke-test: boot the built kernel in QEMU/KVM with a minimal busybox initramfs.
# Exit 0 when the kernel boots to init, runs a short burst of forks, page faults and pipes on 4
# CPUs without logging a BUG or an oops, and prints BOOT_TEST_SUCCESS; exit 1 otherwise. A
# WARNING is reported but does not fail the test: one can come from QEMU's virtual hardware, and
# it must not hold back a security kernel.
#
# Usage: test-kernel-boot.sh [dist-dir]
# Requires: qemu-system-x86_64 (with KVM), busybox-static (for the initrd), and dpkg for a
# .deb or tar with zstd for a pacman package.
set -euo pipefail

DIST="${1:-/work/dist}"
TIMEOUT_SECS=180

# Either a Debian linux-image package or an Arch/CachyOS kernel package (not -headers, not -dbg).
DEB="$(find "$DIST" -maxdepth 1 -name 'linux-image-*.deb' ! -name '*-dbg_*' | head -1)"
PKG="$(find "$DIST" -maxdepth 1 -name 'linux-*.pkg.tar.zst' ! -name '*-headers-*' ! -name '*-dbg-*' | head -1)"
EXTRACT_DIR="$(mktemp -d /tmp/boot-extract-XXXXXX)"
if [ -n "$DEB" ]; then
  echo "boot-test: deb = $(basename "$DEB")"
  dpkg -x "$DEB" "$EXTRACT_DIR"
  VMLINUZ="$(find "$EXTRACT_DIR/boot" -name 'vmlinuz-*' | head -1)"
elif [ -n "$PKG" ]; then
  echo "boot-test: pkg = $(basename "$PKG")"
  tar --zstd -xf "$PKG" -C "$EXTRACT_DIR" usr/lib/modules
  VMLINUZ="$(find "$EXTRACT_DIR/usr/lib/modules" -maxdepth 2 -name vmlinuz | head -1)"
else
  echo "boot-test: error: no linux-image .deb or kernel .pkg.tar.zst in $DIST" >&2
  rm -rf "$EXTRACT_DIR"
  exit 1
fi
if [ -z "$VMLINUZ" ]; then
  echo "boot-test: error: vmlinuz not found in the package" >&2
  rm -rf "$EXTRACT_DIR"
  exit 1
fi
echo "boot-test: vmlinuz = $(basename "$VMLINUZ")"

# Build a minimal CPIO initramfs: busybox static + a small init.
# The burst exists because a bad patch often boots fine and complains on the first process exit
# ("BUG: Bad rss-counter state", from check_mm()). init prints what the kernel log holds, then
# BOOT_TEST_SUCCESS (our success signal), then powers off.
# poweroff calls reboot(LINUX_REBOOT_CMD_POWER_OFF); QEMU exits with -no-reboot.
INITRD_DIR="$(mktemp -d /tmp/boot-initrd-XXXXXX)"
mkdir -p "$INITRD_DIR/bin" "$INITRD_DIR/proc" "$INITRD_DIR/dev"
cp /bin/busybox "$INITRD_DIR/bin/busybox"
"$INITRD_DIR/bin/busybox" --install "$INITRD_DIR/bin/"

cat > "$INITRD_DIR/init" <<'INIT'
#!/bin/sh
export PATH=/bin
mount -t proc proc /proc
mount -t devtmpfs dev /dev
i=0
while [ "$i" -lt 400 ]; do busybox true; i=$((i + 1)); done
for n in 1 2 3 4 5 6 7 8; do
  (dd if=/dev/zero bs=1M count=48 2>/dev/null | md5sum >/dev/null; sort /proc/kallsyms | tail -n 1 >/dev/null) &
done
wait
echo "BOOT_TEST_CPUS $(grep -c ^processor /proc/cpuinfo)"
dmesg | grep -E 'BUG:|Oops|general protection fault|kernel NULL pointer|UBSAN|KASAN|WARNING:' | grep -v hw-vuln |
  while read -r line; do echo "BOOT_TEST_SPLAT $line"; done
echo "BOOT_TEST_SUCCESS"
poweroff -f
INIT
chmod +x "$INITRD_DIR/init"

INITRD_IMG="$(mktemp /tmp/initrd-XXXXXX.cpio.gz)"
(cd "$INITRD_DIR" && find . | cpio -o -H newc 2>/dev/null | gzip -1 > "$INITRD_IMG")
rm -rf "$INITRD_DIR"
echo "boot-test: initrd = $(wc -c < "$INITRD_IMG") bytes"

# Boot kernel in QEMU/KVM.
# -cpu host      pass through host CPU features (the x86-64-v3 Kconfig floor needs AVX2/BMI2)
# -no-reboot     QEMU exits when guest poweroffs (clean) or panics+reboots (via panic=1)
# -display none  no graphics
# panic=1        kernel reboots 1 s after any panic so QEMU exits rather than hanging
BOOT_OUT="$(mktemp /tmp/boot-out-XXXXXX.txt)"

echo "boot-test: booting with QEMU/KVM (timeout ${TIMEOUT_SECS}s)..."
set +e
timeout "$TIMEOUT_SECS" \
  qemu-system-x86_64 \
    -enable-kvm \
    -cpu host \
    -smp 4 \
    -m 2G \
    -kernel "$VMLINUZ" \
    -initrd "$INITRD_IMG" \
    -append "console=ttyS0,115200 earlyprintk=serial panic=1 quiet" \
    -serial stdio \
    -display none \
    -no-reboot \
  < /dev/null > "$BOOT_OUT" 2>&1
BOOT_RC=$?
set -e

echo "--- boot output (last 80 lines) ---"
tail -80 "$BOOT_OUT"
echo "--- end boot output ---"

rm -rf "$EXTRACT_DIR"
rm -f "$INITRD_IMG"

# -a: a stray NUL on the serial line would make grep treat the whole log as binary.
if grep -a "BOOT_TEST_SPLAT" "$BOOT_OUT" | grep -av 'WARNING:' >&2; then
  echo "boot-test: FAILED - the kernel logged the errors above while running a simple load" >&2
  rm -f "$BOOT_OUT"
  exit 1
fi
if grep -a "BOOT_TEST_SPLAT" "$BOOT_OUT"; then
  # The text goes into the annotation, so it can be read without the log.
  echo "::warning title=Kernel warning in the boot test::$(grep -a '^BOOT_TEST_SPLAT' "$BOOT_OUT" | sed 's/^BOOT_TEST_SPLAT //' | tr -d '\r' | head -3 | paste -sd '|' -)"
fi

if grep -q "BOOT_TEST_SUCCESS" "$BOOT_OUT"; then
  echo "boot-test: PASSED"
  rm -f "$BOOT_OUT"
  exit 0
fi

if grep -q "Kernel panic" "$BOOT_OUT"; then
  echo "boot-test: FAILED - kernel panic" >&2
  rm -f "$BOOT_OUT"
  exit 1
fi

if [ "$BOOT_RC" -eq 124 ]; then
  echo "boot-test: FAILED - timeout after ${TIMEOUT_SECS}s (BOOT_TEST_SUCCESS not seen)" >&2
  rm -f "$BOOT_OUT"
  exit 1
fi

echo "boot-test: FAILED - BOOT_TEST_SUCCESS not seen (QEMU exit=$BOOT_RC)" >&2
rm -f "$BOOT_OUT"
exit 1
