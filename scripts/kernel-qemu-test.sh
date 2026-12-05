#!/bin/sh
# kernel-qemu-test.sh - boot-test a kernel image in QEMU (KVM when available)
# with a generated minimal BusyBox initramfs, and report whether it reached
# userspace. Designed for development loops, git bisect and CI.
#
# The generated init prints a marker, the kernel release and a few facts,
# runs an optional user script, then powers the VM off. The script exits 0
# only if the marker was seen on the serial console before the timeout.
#
# Usage:
#   kernel-qemu-test.sh --kernel PATH [options]
#
# Options:
#   -k, --kernel PATH      kernel image (bzImage, arm64 Image, ...) [required]
#   -a, --arch ARCH        x86_64 (default) or arm64
#   -i, --initramfs FILE   use this initramfs instead of generating one
#   -b, --busybox PATH     statically linked busybox for the target arch
#                          (default: busybox from PATH, if static and native)
#   -M, --modules DIR      add a modules tree to the initramfs (the directory
#                          given as INSTALL_MOD_PATH to "make modules_install")
#   -r, --run FILE         shell script executed by init before power-off
#   -A, --append ARGS      extra kernel command-line arguments
#   -m, --memory MB        guest memory (default 1024)
#   -c, --cpus N           guest CPUs (default 2)
#   -t, --timeout SEC      give up after SEC seconds (default 120)
#       --no-kvm           force TCG emulation
#   -I, --interactive      drop to a BusyBox shell instead of powering off
#   -l, --log FILE         keep the serial console log (default: temporary)
#   -h, --help             show this help
#
# Exit codes: 0 userspace reached (and --run script succeeded),
#             1 boot failure/panic/timeout or --run script failure, 2 usage error.
#
# Examples:
#   kernel-qemu-test.sh -k build/arch/x86/boot/bzImage
#   kernel-qemu-test.sh -k build/arch/x86/boot/bzImage -A "loglevel=7" -t 60
#   git bisect run scripts/kernel-qemu-test.sh -k ../build/arch/x86/boot/bzImage

set -eu

PROG=kernel-qemu-test.sh
MARKER="KERNEL-QEMU-TEST: userspace reached"

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }

KERNEL="" ARCH=x86_64 INITRAMFS="" BUSYBOX="" MODULES="" RUNSCRIPT="" APPEND=""
MEMORY=1024 CPUS=2 TIMEOUT=120 KVM=auto INTERACTIVE=0 LOG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -k|--kernel)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; KERNEL=$2; shift ;;
    -a|--arch)        [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; ARCH=$2; shift ;;
    -i|--initramfs)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; INITRAMFS=$2; shift ;;
    -b|--busybox)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BUSYBOX=$2; shift ;;
    -M|--modules)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; MODULES=$2; shift ;;
    -r|--run)         [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; RUNSCRIPT=$2; shift ;;
    -A|--append)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; APPEND=$2; shift ;;
    -m|--memory)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; MEMORY=$2; shift ;;
    -c|--cpus)        [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CPUS=$2; shift ;;
    -t|--timeout)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; TIMEOUT=$2; shift ;;
    --no-kvm)         KVM=no ;;
    -I|--interactive) INTERACTIVE=1 ;;
    -l|--log)         [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; LOG=$2; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die_usage "unknown argument '$1'" ;;
  esac
  shift
done

[ -n "$KERNEL" ] || die_usage "--kernel is required"
[ -r "$KERNEL" ] || die "kernel image not readable: $KERNEL"
for n in "$MEMORY" "$CPUS" "$TIMEOUT"; do
  case "$n" in ''|*[!0-9]*) die_usage "memory, cpus and timeout must be numbers" ;; esac
done
[ -z "$RUNSCRIPT" ] || [ -r "$RUNSCRIPT" ] || die "run script not readable: $RUNSCRIPT"
[ -z "$MODULES" ] || [ -d "$MODULES/lib/modules" ] || die "--modules: $MODULES/lib/modules not found"

host_arch=$(uname -m)
case "$ARCH" in
  x86_64)
    QEMU=qemu-system-x86_64; CONSOLE=ttyS0
    MACHINE="-machine q35"; CPU_TCG="-cpu max" ;;
  arm64|aarch64)
    ARCH=arm64; QEMU=qemu-system-aarch64; CONSOLE=ttyAMA0
    MACHINE="-machine virt"; CPU_TCG="-cpu max" ;;
  *) die_usage "unsupported --arch '$ARCH' (x86_64, arm64)" ;;
esac
have "$QEMU" || die "$QEMU not found (install qemu-system)"

# KVM only for a native guest with an accessible /dev/kvm
ACCEL="-accel tcg $CPU_TCG"
if [ "$KVM" = auto ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  case "$ARCH:$host_arch" in
    x86_64:x86_64|arm64:aarch64) ACCEL="-accel kvm -cpu host" ;;
  esac
fi

WORK=$(mktemp -d)
QPID=""
# shellcheck disable=SC2329  # invoked through trap
cleanup() {
  [ -n "$QPID" ] && kill "$QPID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM
[ -n "$LOG" ] || LOG=$WORK/console.log

# --- initramfs ---------------------------------------------------------------------
if [ -z "$INITRAMFS" ]; then
  have cpio || die "cpio is required to build the initramfs"
  [ -n "$BUSYBOX" ] || BUSYBOX=$(command -v busybox 2>/dev/null || true)
  [ -n "$BUSYBOX" ] && [ -x "$BUSYBOX" ] || die "busybox not found: install busybox-static or pass --busybox"
  if have file; then
    file -L "$BUSYBOX" | grep -q 'statically linked' ||
      die "$BUSYBOX is dynamically linked: use a static busybox (--busybox)"
  fi
  root=$WORK/root
  mkdir -p "$root/bin" "$root/dev" "$root/proc" "$root/sys" "$root/tmp" "$root/etc"
  cp "$BUSYBOX" "$root/bin/busybox"
  for applet in sh mount umount uname cat echo ls poweroff reboot sleep dmesg mkdir \
                modprobe insmod lsmod grep head sync; do
    ln -s busybox "$root/bin/$applet"
  done
  [ -z "$RUNSCRIPT" ] || cp "$RUNSCRIPT" "$root/test.sh"
  [ -z "$MODULES" ] || cp -a "$MODULES/lib" "$root/"
  cat > "$root/init" <<EOF
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
dmesg -n 1 2>/dev/null || true   # keep kernel messages off the report lines
echo
echo "$MARKER"
echo "KERNEL-QEMU-TEST: release \$(uname -r)"
echo "KERNEL-QEMU-TEST: cpus \$(grep -c ^processor /proc/cpuinfo) mem \$(grep MemTotal /proc/meminfo)"
echo "KERNEL-QEMU-TEST: cmdline \$(cat /proc/cmdline)"
if [ -f /test.sh ]; then
  echo "KERNEL-QEMU-TEST: running /test.sh"
  sh /test.sh > /tmp/test.out 2>&1; rc=\$?
  while IFS= read -r line; do echo "KERNEL-QEMU-TEST: | \$line"; done < /tmp/test.out
  echo "KERNEL-QEMU-TEST: /test.sh exit \$rc"
fi
if [ "$INTERACTIVE" = 1 ]; then
  echo "KERNEL-QEMU-TEST: interactive shell, 'poweroff -f' to quit"
  setsid sh -c 'exec sh </dev/$CONSOLE >/dev/$CONSOLE 2>&1' || sh
fi
sync
poweroff -f
EOF
  chmod +x "$root/init"
  INITRAMFS=$WORK/initramfs.cpio.gz
  (cd "$root" && find . -print0 | cpio --null -o -H newc --quiet | gzip -9) > "$INITRAMFS"
fi

# --- boot ---------------------------------------------------------------------------------
cmdline="console=$CONSOLE panic=-1 oops=panic $APPEND"
printf '==> booting %s (%s, %s)\n' "$KERNEL" "$ARCH" "$(echo "$ACCEL" | cut -d' ' -f2)"
# shellcheck disable=SC2086
set -- $MACHINE $ACCEL -m "$MEMORY" -smp "$CPUS" -nographic -no-reboot \
       -kernel "$KERNEL" -initrd "$INITRAMFS" -append "$cmdline"

if [ "$INTERACTIVE" = 1 ]; then
  exec "$QEMU" "$@"
fi

: > "$LOG"
"$QEMU" "$@" -serial "file:$LOG" -monitor none -display none </dev/null >/dev/null 2>&1 &
QPID=$!

elapsed=0
result=timeout
while [ "$elapsed" -lt "$TIMEOUT" ]; do
  if ! kill -0 "$QPID" 2>/dev/null; then
    result=exited; break
  fi
  if grep -q 'Kernel panic - not syncing' "$LOG" 2>/dev/null; then
    result=panic; break
  fi
  sleep 1
  elapsed=$((elapsed + 1))
done
# give a clean power-off a moment to flush the log
if [ "$result" = timeout ] || [ "$result" = panic ]; then
  kill "$QPID" 2>/dev/null || true
fi
wait "$QPID" 2>/dev/null || true
QPID=""

grep -a 'KERNEL-QEMU-TEST:' "$LOG" | sed 's/^/    /' || true
if grep -aq "$MARKER" "$LOG"; then
  trc=$(sed -n 's/.*KERNEL-QEMU-TEST: \/test.sh exit \([0-9]*\).*/\1/p' "$LOG" | tail -n 1)
  if [ -n "$trc" ] && [ "$trc" != 0 ]; then
    printf '==> FAIL: userspace reached, but the --run script exited with %s\n' "$trc" >&2
    exit 1
  fi
  printf '==> PASS: userspace reached in %ss\n' "$elapsed"
  [ "$LOG" = "$WORK/console.log" ] || printf '    console log: %s\n' "$LOG"
  exit 0
fi
printf '==> FAIL (%s) after %ss; last console lines:\n' "$result" "$elapsed" >&2
tail -n 25 "$LOG" | sed 's/^/    /' >&2
exit 1
