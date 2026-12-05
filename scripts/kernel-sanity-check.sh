#!/bin/sh
# kernel-sanity-check.sh - validation checks for a custom kernel: artifact
# sanity of a build directory before installation, post-boot sanity of the
# running system, and a guest-side sanity script for kernel-qemu-test.sh.
#
# Usage:
#   kernel-sanity-check.sh build --build DIR [options]
#   kernel-sanity-check.sh system [options]
#   kernel-sanity-check.sh qemu-script [options] > guest-check.sh
#
# Commands:
#   build        checks on an O= build directory, before installing: release
#                string, image, .config requirements of the target userspace,
#                module vermagic, unresolved symbols (depmod), module
#                signatures, private signing key, free space in /boot
#   system       checks on the running kernel, after booting: taint flags,
#                kernel errors and splats, failed systemd units, CPU
#                vulnerabilities, lockdown/Secure Boot state, loaded modules
#                compared with a baseline. Read-only; root is not required
#                (unreadable sources are reported as INFO)
#   qemu-script  print a POSIX guest-side script for "kernel-qemu-test.sh -r":
#                taint, kernel errors, command line, optional module load;
#                the script exits non-zero when a check fails
#
# Options (build):
#   -b, --build DIR          kernel build directory (O= of the build)
#   -M, --modules DIR        staging directory of "make modules_install
#                            INSTALL_MOD_PATH=DIR" (enables the depmod and
#                            signature checks on installed modules)
#       --require-signed     fail unless every module is signed (implied by
#                            CONFIG_MODULE_SIG_FORCE=y)
#   -u, --userspace PROFILE  .config requirements to check: base, systemd
#                            (default), container, all
#       --samples N          modules sampled for vermagic (default 25)
# Options (system):
#       --baseline FILE      compare loaded modules with FILE
#       --save-baseline FILE save the loaded modules to FILE
# Options (system and qemu-script):
#   -i, --ignore REGEX       ignore kernel log lines matching REGEX (ERE)
# Options (qemu-script):
#   -m, --module NAME        load and unload module NAME in the guest
#   -c, --cmdline STRING     the guest kernel command line must contain STRING
# Common options:
#       --strict             count WARN as FAIL
#   -q, --quiet              print only WARN and FAIL lines (and the summary)
#   -h, --help               show this help
#
# Each check prints one line: PASS, WARN, FAIL or INFO, then a summary.
# Exit code: 0 no FAIL, 1 at least one FAIL (or WARN with --strict, or an
# error), 2 usage error.
#
# Examples:
#   kernel-sanity-check.sh build -b ~/kbuild/build -M /tmp/stage --userspace all
#   kernel-sanity-check.sh system --save-baseline ~/modules-$(uname -r).txt
#   kernel-sanity-check.sh system --baseline ~/modules-7.3.6.txt --strict
#   kernel-sanity-check.sh qemu-script -m xt_mark > /tmp/guest.sh &&
#     kernel-qemu-test.sh -k build/arch/x86/boot/bzImage -M /tmp/stage -r /tmp/guest.sh

set -eu

PROG=kernel-sanity-check.sh

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { [ "$QUIET" = 1 ] || printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

[ "$#" -ge 1 ] || { usage; exit 2; }
CMD=$1; shift
case "$CMD" in
  build|system|qemu-script) ;;
  -h|--help) usage; exit 0 ;;
  *) die_usage "unknown command '$CMD'" ;;
esac

BUILD="" MODULES="" REQUIRE_SIGNED=0 PROFILE=systemd SAMPLES=25 BASELINE="" SAVE_BASELINE=""
IGNORE="" MODULE="" CMDLINE="" STRICT=0 QUIET=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -b|--build)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BUILD=$2; shift ;;
    -M|--modules)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; MODULES=$2; shift ;;
    --require-signed) REQUIRE_SIGNED=1 ;;
    -u|--userspace)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; PROFILE=$2; shift ;;
    --samples)        [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; SAMPLES=$2; shift ;;
    --baseline)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BASELINE=$2; shift ;;
    --save-baseline)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; SAVE_BASELINE=$2; shift ;;
    -i|--ignore)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; IGNORE=$2; shift ;;
    -m|--module)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; MODULE=$2; shift ;;
    -c|--cmdline)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CMDLINE=$2; shift ;;
    --strict)         STRICT=1 ;;
    -q|--quiet)       QUIET=1 ;;
    -h|--help)        usage; exit 0 ;;
    *)                die_usage "unknown argument '$1'" ;;
  esac
  shift
done

# options that belong to another command are usage errors
case "$CMD" in
  build)
    [ -n "$BUILD" ] || die_usage "build: --build DIR is required"
    [ -z "$BASELINE$SAVE_BASELINE$IGNORE$MODULE$CMDLINE" ] ||
      die_usage "build: --baseline, --save-baseline, --ignore, --module and --cmdline do not apply" ;;
  system)
    [ -z "$BUILD$MODULES$MODULE$CMDLINE" ] && [ "$REQUIRE_SIGNED" = 0 ] ||
      die_usage "system: --build, --modules, --require-signed, --module and --cmdline do not apply" ;;
  qemu-script)
    [ -z "$BUILD$MODULES$BASELINE$SAVE_BASELINE" ] && [ "$REQUIRE_SIGNED" = 0 ] ||
      die_usage "qemu-script: only --module, --cmdline, --ignore and --strict apply" ;;
esac
case "$PROFILE" in base|systemd|container|all) ;; *) die_usage "--userspace: base, systemd, container or all" ;; esac
case "$SAMPLES" in ''|*[!0-9]*|0) die_usage "--samples must be a positive number" ;; esac
if [ -n "$IGNORE" ]; then
  # grep exits 2 on an invalid expression
  rc=0; printf '' | grep -E -- "$IGNORE" >/dev/null 2>&1 || rc=$?
  [ "$rc" -lt 2 ] || die_usage "--ignore: invalid regular expression"
fi

# --- reporting --------------------------------------------------------------------------
NPASS=0 NWARN=0 NFAIL=0 NINFO=0
# report STATUS CHECK MESSAGE
report() {
  case "$1" in
    PASS) NPASS=$((NPASS + 1)) ;;
    WARN) NWARN=$((NWARN + 1)) ;;
    FAIL) NFAIL=$((NFAIL + 1)) ;;
    INFO) NINFO=$((NINFO + 1)) ;;
  esac
  if [ "$QUIET" = 0 ] || [ "$1" = WARN ] || [ "$1" = FAIL ]; then
    printf '%-4s  %-18s %s\n' "$1" "$2" "$3"
  fi
}
# detail LINE: indented detail under the previous check (hidden with -q
# unless the check was a WARN or FAIL, which the caller decides)
detail() { printf '      %-18s   %s\n' "" "$1"; }

summary() {
  printf '%s: %d PASS, %d WARN, %d FAIL, %d INFO' "$CMD" "$NPASS" "$NWARN" "$NFAIL" "$NINFO"
  if [ "$NFAIL" -gt 0 ] || { [ "$STRICT" = 1 ] && [ "$NWARN" -gt 0 ]; }; then
    printf ' -> NOT OK%s\n' "$( [ "$STRICT" = 1 ] && echo ' (strict)')"
    exit 1
  fi
  printf ' -> OK\n'
  exit 0
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

# --- taint flags (Documentation/admin-guide/tainted-kernels.rst, Linux 7.3) -----------
# bit:letter:severity:meaning
TAINT_TABLE='0:P:WARN:proprietary module loaded
1:F:FAIL:module force loaded
2:S:WARN:out-of-specification system
3:R:FAIL:module force unloaded
4:M:FAIL:machine check exception
5:B:FAIL:bad page referenced
6:U:WARN:taint requested by userspace
7:D:FAIL:kernel died recently (oops or BUG)
8:A:WARN:ACPI table overridden
9:W:FAIL:kernel issued a warning
10:C:WARN:staging driver loaded
11:I:WARN:firmware bug workaround applied
12:O:WARN:out-of-tree module loaded
13:E:WARN:unsigned module loaded
14:L:FAIL:soft lockup occurred
15:K:INFO:kernel live patched
16:X:WARN:auxiliary (distribution) taint
17:T:INFO:built with the struct randomization plugin
18:N:INFO:in-kernel test run
19:J:WARN:mutating fwctl debug operation'

check_taint() {
  t=$(cat /proc/sys/kernel/tainted 2>/dev/null) || { report INFO taint "/proc/sys/kernel/tainted not readable"; return 0; }
  if [ "$t" = 0 ]; then report PASS taint "not tainted (0)"; return 0; fi
  letters="" worst=INFO reasons=""
  while IFS=: read -r bit letter sev text; do
    if [ $(( (t >> bit) & 1 )) = 1 ]; then
      letters="$letters$letter"
      reasons="$reasons${reasons:+, }$letter=$text"
      case "$sev:$worst" in FAIL:*) worst=FAIL ;; WARN:INFO) worst=WARN ;; esac
    fi
  done <<EOF
$TAINT_TABLE
EOF
  report "$worst" taint "tainted=$t flags $letters: $reasons"
}

# read_klog ALL ERR: the kernel log of this boot into ALL and its
# emerg/alert/crit/err lines into ERR, from dmesg (raw, with <priority>
# prefixes) or from the journal. Prints the source used; returns 1 if none.
read_klog() {
  if dmesg -r > "$TMP/raw" 2>/dev/null && [ -s "$TMP/raw" ]; then
    sed 's/^<[0-9]*>//' "$TMP/raw" > "$1"
    sed -n 's/^<\([0-9]*\)>/\1 /p' "$TMP/raw" | while read -r pri msg; do
      [ $((pri % 8)) -le 3 ] && printf '%s\n' "$msg"
    done > "$2" || true
    echo dmesg; return 0
  fi
  if have journalctl && journalctl -k -b -o cat --no-pager -q > "$1" 2>/dev/null && [ -s "$1" ]; then
    journalctl -k -b -p err -o cat --no-pager -q > "$2" 2>/dev/null || true
    echo journal; return 0
  fi
  return 1
}

# Patterns of kernel splats that block a release whatever their log level.
SPLATS='(BUG: |Oops|WARNING: CPU:|WARNING: .* at |general protection fault|Kernel panic|UBSAN:|KASAN:|KFENCE:|KCSAN:|kmemleak:.*new suspected|possible circular locking|possible recursive locking|inconsistent lock state|soft lockup|hard LOCKUP|blocked for more than [0-9]+ seconds|rcu_.*detected stalls|Call Trace:)'

check_klog() {
  if ! src=$(read_klog "$TMP/all" "$TMP/err"); then
    report INFO kernel-log "dmesg restricted and journal not readable (try sudo, or the adm group)"
    return 0
  fi
  grep -E -- "$SPLATS" "$TMP/all" > "$TMP/splat" || true
  if [ -n "$IGNORE" ]; then
    grep -E -v -- "$IGNORE" "$TMP/err" > "$TMP/err2" || true; mv "$TMP/err2" "$TMP/err"
    grep -E -v -- "$IGNORE" "$TMP/splat" > "$TMP/splat2" || true; mv "$TMP/splat2" "$TMP/splat"
  fi
  n=$(grep -c . "$TMP/err" || true)
  if [ "$n" = 0 ]; then
    report PASS kernel-errors "no err/crit/alert/emerg messages ($src)"
  else
    report WARN kernel-errors "$n err-or-higher message(s) ($src), first ones:"
    head -n 5 "$TMP/err" | cut -c1-100 | while IFS= read -r l; do detail "$l"; done
  fi
  n=$(grep -c . "$TMP/splat" || true)
  if [ "$n" = 0 ]; then
    report PASS kernel-splats "no oops, BUG, WARNING, sanitizer, lockdep or lockup report"
  else
    report FAIL kernel-splats "$n line(s) look like a kernel splat:"
    head -n 5 "$TMP/splat" | cut -c1-100 | while IFS= read -r l; do detail "$l"; done
  fi
}

# --- build -----------------------------------------------------------------------------------
# kconf SYMBOL: prints y, m, n or the string value from $CONFIG
kconf() {
  v=$(sed -n "s/^CONFIG_$1=//p" "$CONFIG" | head -n 1)
  case "$v" in '') echo n ;; \"*\") v=${v#\"}; echo "${v%\"}" ;; *) echo "$v" ;; esac
}

# check_syms LABEL SEVERITY SYMBOL...: every SYMBOL must be y or m
check_syms() {
  label=$1 sev=$2; shift 2
  total=$# missing=""
  for s in "$@"; do
    case "$(kconf "$s")" in y|m) ;; *) missing="$missing $s" ;; esac
  done
  if [ -z "$missing" ]; then
    report PASS "$label" "all $total options set"
  else
    report "$sev" "$label" "$(echo "$missing" | wc -w | tr -d ' ')/$total not set:$missing"
  fi
}

# Requirements, checked against the 7.3.7 Kconfig tree. systemd: from its
# README ("Kernel Config Options"); container: the "Generally Necessary" list
# of moby's contrib/check-config.sh, trimmed. Keep the lists short.
BASE_REQ="BINFMT_ELF BINFMT_SCRIPT DEVTMPFS PROC_FS SYSFS TMPFS BLK_DEV_INITRD"
SYSTEMD_REQ="DEVTMPFS CGROUPS INOTIFY_USER SIGNALFD TIMERFD EPOLL UNIX NET SYSFS PROC_FS FHANDLE SHMEM TMPFS NET_NS"
SYSTEMD_REC="TMPFS_POSIX_ACL TMPFS_XATTR SECCOMP SECCOMP_FILTER AUTOFS_FS IPV6 USER_NS DMIID BLK_DEV_BSG FANOTIFY BPF_SYSCALL CGROUP_BPF MEMCG PSI"
CONTAINER_REQ="NAMESPACES NET_NS PID_NS IPC_NS UTS_NS CGROUPS CGROUP_CPUACCT CGROUP_DEVICE CGROUP_FREEZER CGROUP_SCHED CPUSETS MEMCG KEYS VETH BRIDGE BRIDGE_NETFILTER NETFILTER_XT_MATCH_ADDRTYPE NETFILTER_XT_MATCH_CONNTRACK NF_NAT POSIX_MQUEUE CGROUP_BPF OVERLAY_FS"
CONTAINER_REC="USER_NS SECCOMP_FILTER CGROUP_PIDS CFS_BANDWIDTH"

# unpack MODULE OUT: decompress a module ourselves (kmod may lack zlib/xz/zstd)
unpack() {
  case "$1" in
    *.ko.xz)  xz -dc "$1" > "$2" ;;
    *.ko.zst) zstd -qdc "$1" > "$2" ;;
    *.ko.gz)  gzip -dc "$1" > "$2" ;;
    *)        cp "$1" "$2" ;;
  esac 2>/dev/null
}

cmd_build() {
  [ -d "$BUILD" ] || die "not a directory: $BUILD"
  BUILD=$(cd "$BUILD" && pwd)
  CONFIG=$BUILD/.config
  [ -f "$CONFIG" ] && [ -f "$BUILD/Makefile" ] || die "$BUILD is not a configured kernel build directory"
  have make || die "make not found"
  if [ -n "$MODULES" ]; then
    [ -d "$MODULES/lib/modules" ] || die "--modules: $MODULES/lib/modules not found"
    MODULES=$(cd "$MODULES" && pwd)
  fi
  info "build directory: $BUILD"

  # 1. release string
  rel=$(make -s -C "$BUILD" kernelrelease 2>/dev/null) || rel=""
  [ -n "$rel" ] || die "make kernelrelease failed in $BUILD"
  krf=$BUILD/include/config/kernel.release
  if [ -r "$krf" ] && [ "$(cat "$krf")" = "$rel" ]; then
    report PASS kernelrelease "$rel (matches include/config/kernel.release)"
  elif [ -r "$krf" ]; then
    report FAIL kernelrelease "make says '$rel', include/config/kernel.release says '$(cat "$krf")': rebuild"
  else
    report FAIL kernelrelease "$rel, but include/config/kernel.release is missing: not built?"
  fi
  if [ -n "$MODULES" ]; then
    if [ -d "$MODULES/lib/modules/$rel" ]; then
      report PASS modules-dir "lib/modules/$rel present in the staging directory"
    else
      report FAIL modules-dir "no lib/modules/$rel in $MODULES (found: $(cd "$MODULES/lib/modules" && echo *))"
    fi
  fi

  # 2. image
  img=$(make -s -C "$BUILD" image_name 2>/dev/null) || img=""
  isize=0
  if [ -n "$img" ] && [ -f "$BUILD/$img" ]; then
    isize=$(wc -c < "$BUILD/$img" | tr -d ' ')
    if [ "$BUILD/$img" -ot "$CONFIG" ]; then
      report WARN image "$img is older than .config: stale build?"
    else
      report PASS image "$img ($((isize / 1024)) KiB)"
    fi
    if have file; then
      report INFO image-type "$(file -b "$BUILD/$img" | cut -c1-100)"
    fi
  else
    report FAIL image "kernel image '${img:-?}' not found: build not finished?"
  fi
  for f in vmlinux System.map; do
    [ -f "$BUILD/$f" ] || report WARN "$f" "$f missing (needed for depmod -F, decoding oopses, crash)"
  done

  # 3. configuration for the target userspace
  # shellcheck disable=SC2086  # word splitting of the lists is intended
  check_syms config-base FAIL $BASE_REQ
  case "$PROFILE" in systemd|all)
    # shellcheck disable=SC2086
    check_syms config-systemd FAIL $SYSTEMD_REQ
    # shellcheck disable=SC2086
    check_syms systemd-optional WARN $SYSTEMD_REC
    [ "$(kconf FW_LOADER_USER_HELPER)" != y ] ||
      report WARN config-systemd "FW_LOADER_USER_HELPER=y: systemd recommends n"
    [ -z "$(kconf UEVENT_HELPER_PATH | sed 's/^n$//')" ] ||
      report WARN config-systemd "UEVENT_HELPER_PATH is set: systemd recommends \"\""
    ;;
  esac
  case "$PROFILE" in container|all)
    # shellcheck disable=SC2086
    check_syms config-container FAIL $CONTAINER_REQ
    # shellcheck disable=SC2086
    check_syms container-optional WARN $CONTAINER_REC ;;
  esac

  if [ "$(kconf MODULES)" != y ]; then
    report INFO modules "CONFIG_MODULES not set: module checks skipped"
    return 0
  fi
  # module list: the installed modules if a staging dir is given, else the
  # build tree's modules.order (other .ko files, e.g. under debian/, are copies)
  if [ -n "$MODULES" ]; then
    moddir=$MODULES/lib/modules/$rel
    find "$moddir" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) \
      2>/dev/null | sort > "$TMP/mods"
  else
    moddir=$BUILD
    sed -n "s|^\\(.*\\)\\.o\$|$BUILD/\\1.ko|p" "$BUILD/modules.order" 2>/dev/null |
      while IFS= read -r m; do [ -f "$m" ] && echo "$m"; done > "$TMP/mods" || true
  fi
  nmods=$(wc -l < "$TMP/mods" | tr -d ' ')
  if [ "$nmods" = 0 ]; then
    report WARN modules "CONFIG_MODULES=y but no module found under $moddir"
    return 0
  fi
  report INFO modules "$nmods module(s) under $moddir"
  have modinfo || PATH=$PATH:/sbin:/usr/sbin
  have modinfo || { report INFO vermagic "modinfo not found (install kmod)"; return 0; }

  # 4. vermagic of a sample
  step=$(( (nmods + SAMPLES - 1) / SAMPLES ))
  awk -v s="$step" 'NR % s == 1 || s == 1' "$TMP/mods" > "$TMP/sample"
  bad="" n=0
  while IFS= read -r m; do
    unpack "$m" "$TMP/m.ko" || { bad="$bad $(basename "$m")(unreadable)"; continue; }
    vm=$(modinfo -F vermagic "$TMP/m.ko" 2>/dev/null | cut -d' ' -f1)
    n=$((n + 1))
    [ "$vm" = "$rel" ] || bad="$bad $(basename "$m")($vm)"
  done < "$TMP/sample"
  if [ -z "$bad" ]; then
    report PASS vermagic "$n/$nmods sampled modules built for $rel"
  else
    report FAIL vermagic "release mismatch:$(echo "$bad" | cut -c1-200)"
  fi

  # 5. unresolved symbols (installed tree only)
  if [ -z "$MODULES" ]; then
    report INFO depmod "no --modules staging dir: unresolved-symbol check skipped"
  elif [ ! -d "$moddir" ]; then
    report INFO depmod "skipped: no lib/modules/$rel in the staging dir"
  elif ! have depmod; then
    report INFO depmod "depmod not found (install kmod)"
  elif [ ! -f "$BUILD/System.map" ]; then
    report INFO depmod "no System.map: unresolved-symbol check skipped"
  else
    depmod -n -e -F "$BUILD/System.map" -b "$MODULES" "$rel" > /dev/null 2> "$TMP/depmod" || true
    nu=$(grep -c 'needs unknown symbol' "$TMP/depmod" || true)
    ne=$(grep -v 'needs unknown symbol' "$TMP/depmod" | grep -c . || true)
    if [ "$nu" -gt 0 ]; then
      report FAIL depmod "$nu unresolved symbol(s):"
      grep 'needs unknown symbol' "$TMP/depmod" | head -n 5 |
        sed 's/^depmod: //; s/^WARNING: //; s|^.*/\([^/]*\.ko[^ ]*\) |\1 |' |
        while IFS= read -r l; do detail "$l"; done
    elif [ "$ne" -gt 0 ]; then
      report WARN depmod "depmod reported:"
      head -n 3 "$TMP/depmod" | while IFS= read -r l; do detail "$l"; done
    else
      report PASS depmod "no unresolved symbols (depmod -n -e -F System.map)"
    fi
  fi

  # 6. module signatures
  force=$(kconf MODULE_SIG_FORCE)
  if [ "$REQUIRE_SIGNED" = 1 ] || [ "$force" = y ]; then
    why=$( [ "$force" = y ] && echo "MODULE_SIG_FORCE=y" || echo "--require-signed")
    if [ "$(kconf MODULE_SIG)" != y ]; then
      report FAIL signatures "$why but CONFIG_MODULE_SIG is not set"
    elif [ "$moddir" = "$BUILD" ]; then
      report WARN signatures "$why: signatures are appended by modules_install; give --modules DIR to check them"
    else
      unsigned="" nu=0 signer=""
      while IFS= read -r m; do
        unpack "$m" "$TMP/m.ko" || { nu=$((nu + 1)); unsigned="$unsigned $(basename "$m")"; continue; }
        s=$(modinfo -F signer "$TMP/m.ko" 2>/dev/null || true)
        if [ -z "$s" ]; then nu=$((nu + 1)); unsigned="$unsigned $(basename "$m")"; else signer=$s; fi
      done < "$TMP/mods"
      if [ "$nu" = 0 ]; then
        report PASS signatures "$nmods/$nmods modules signed ($why), signer \"$signer\""
      else
        report FAIL signatures "$nu/$nmods modules NOT signed ($why):$(echo "$unsigned" | cut -c1-160)"
      fi
    fi
  elif [ "$(kconf MODULE_SIG)" = y ]; then
    report INFO signatures "MODULE_SIG=y without MODULE_SIG_FORCE: unsigned modules load but taint (E)"
  fi

  # 7. private signing key
  key=$(kconf MODULE_SIG_KEY)
  case "$key" in n|pkcs11:*) key="" ;; /*) ;; *) key=$BUILD/$key ;; esac
  if [ -n "$key" ] && [ -f "$key" ] && grep -q 'PRIVATE KEY' "$key" 2>/dev/null; then
    report WARN signing-key "private key in $key: never ship it (packages, images, artifacts)"
  elif [ -f "$BUILD/certs/signing_key.pem" ]; then
    report WARN signing-key "private key in $BUILD/certs/signing_key.pem: never ship it"
  fi

  # 8. BTF (BPF CO-RE tools, systemd RestrictFileSystems=)
  if [ "$(kconf DEBUG_INFO_BTF)" = y ]; then
    if [ -f "$BUILD/vmlinux" ] && have readelf && readelf -S "$BUILD/vmlinux" 2>/dev/null | grep -q '\.BTF'; then
      report PASS btf "vmlinux has a .BTF section"
    else
      report WARN btf "DEBUG_INFO_BTF=y but no .BTF section found in vmlinux"
    fi
  fi

  # 9. space in /boot
  if [ "$isize" -gt 0 ] && [ -d /boot ]; then
    free=$(df -Pk /boot 2>/dev/null | awk 'NR == 2 { print $4 }')
    if [ -n "$free" ]; then
      need=$(( isize * 2 / 1024 ))
      if [ "$free" -lt "$need" ]; then
        report WARN boot-space "/boot: $((free / 1024)) MiB free, image $((isize / 1048576)) MiB (+ initramfs): remove old kernels"
      else
        report INFO boot-space "/boot: $((free / 1024)) MiB free, image $((isize / 1048576)) MiB (+ initramfs)"
      fi
    fi
  fi
}

# --- system ----------------------------------------------------------------------------------
loaded_modules() { awk '{ print $1 }' /proc/modules 2>/dev/null | sort; }

cmd_system() {
  rel=$(uname -r)
  info "running kernel: $rel"
  if [ -d "/lib/modules/$rel" ]; then
    report PASS modules-dir "/lib/modules/$rel present"
  else
    report WARN modules-dir "/lib/modules/$rel missing: modules cannot be loaded"
  fi
  check_taint
  check_klog

  if [ -d /run/systemd/system ] && have systemctl; then
    if systemctl --failed --no-legend --plain > "$TMP/failed" 2>/dev/null; then
      n=$(grep -c . "$TMP/failed" || true)
      if [ "$n" = 0 ]; then
        report PASS systemd-units "no failed units"
      else
        report WARN systemd-units "$n failed unit(s): $(awk '{ print $1 }' "$TMP/failed" | head -n 8 | tr '\n' ' ' | sed 's/ $//')"
      fi
    else
      report INFO systemd-units "systemctl --failed did not run"
    fi
  else
    report INFO systemd-units "not a systemd system"
  fi

  vdir=/sys/devices/system/cpu/vulnerabilities
  if [ -d "$vdir" ]; then
    nv=0 nall=0
    for f in "$vdir"/*; do
      [ -r "$f" ] || continue
      nall=$((nall + 1))
      v=$(cat "$f" 2>/dev/null || true)
      case "$v" in
        Vulnerable*) nv=$((nv + 1)); report WARN cpu-vuln "$(basename "$f"): $(echo "$v" | cut -c1-90)" ;;
      esac
    done
    [ "$nv" -gt 0 ] || report PASS cpu-vuln "$nall entries, none \"Vulnerable\""
  else
    report INFO cpu-vuln "$vdir not available"
  fi

  if [ -r /sys/kernel/security/lockdown ]; then
    report INFO lockdown "$(cat /sys/kernel/security/lockdown)"
  else
    report INFO lockdown "not readable or no lockdown LSM"
  fi
  if [ -r /sys/module/module/parameters/sig_enforce ]; then
    report INFO sig_enforce "$(cat /sys/module/module/parameters/sig_enforce)"
  fi
  sb=""
  if have mokutil; then sb=$(mokutil --sb-state 2>/dev/null | head -n 1 || true); fi
  if [ -z "$sb" ]; then
    f=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-e98c0326db69
    if [ -r "$f" ]; then  # 4 bytes of attributes, then the value
      case "$(od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ')" in
        1) sb="SecureBoot enabled" ;; 0) sb="SecureBoot disabled" ;;
      esac
    fi
  fi
  if [ -n "$sb" ]; then report INFO secure-boot "$sb"
  elif [ -d /sys/firmware/efi ]; then report INFO secure-boot "UEFI boot, state unknown"
  else report INFO secure-boot "legacy BIOS boot (or no EFI runtime)"
  fi

  loaded_modules > "$TMP/now"
  report INFO modules "$(wc -l < "$TMP/now" | tr -d ' ') module(s) loaded"
  if [ -n "$BASELINE" ]; then
    if [ ! -r "$BASELINE" ]; then
      report FAIL baseline "baseline not readable: $BASELINE"
    else
      grep -v '^#' "$BASELINE" | sort > "$TMP/base"
      comm -23 "$TMP/base" "$TMP/now" > "$TMP/gone"
      comm -13 "$TMP/base" "$TMP/now" > "$TMP/new"
      ng=$(grep -c . "$TMP/gone" || true); nn=$(grep -c . "$TMP/new" || true)
      from=$(sed -n 's/^# kernel //p' "$BASELINE" | head -n 1)
      if [ "$ng" = 0 ]; then
        report PASS baseline "every module of the baseline${from:+ ($from)} is loaded"
      else
        report WARN baseline "$ng baseline module(s) not loaded: $(head -n 12 "$TMP/gone" | tr '\n' ' ' | sed 's/ $//')"
      fi
      [ "$nn" = 0 ] || report INFO baseline "$nn new module(s): $(head -n 12 "$TMP/new" | tr '\n' ' ' | sed 's/ $//')"
    fi
  fi
  if [ -n "$SAVE_BASELINE" ]; then
    { printf '# kernel %s\n# saved %s by %s\n' "$rel" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$PROG"
      cat "$TMP/now"; } > "$SAVE_BASELINE" || die "cannot write $SAVE_BASELINE"
    report INFO baseline "saved $(wc -l < "$TMP/now" | tr -d ' ') module names to $SAVE_BASELINE"
  fi
}

# --- qemu-script -------------------------------------------------------------------------------
cmd_qemu_script() {
  # single-quoted for the generated script
  q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
  cat <<EOF
#!/bin/sh
# Guest-side sanity checks generated by $PROG.
# Usage: kernel-qemu-test.sh -k IMAGE [-M STAGING] -r THIS_FILE
# Works with BusyBox and util-linux. Exit code: 0 all checks passed, 1 a check failed.
MODULE=$(q "$MODULE")
CMDLINE=$(q "$CMDLINE")
IGNORE=$(q "$IGNORE")
STRICT=$STRICT
SPLATS=$(q "$SPLATS")
EOF
  cat <<'EOF'
fail=0 warn=0
say() { echo "$1  $2"; }
[ -x /bin/busybox ] && /bin/busybox --install -s /bin 2>/dev/null
filter() { if [ -n "$IGNORE" ]; then grep -E -v -- "$IGNORE"; else cat; fi; }

say INFO "release $(uname -r)"
t=$(cat /proc/sys/kernel/tainted)
if [ "$t" = 0 ]; then say PASS "taint 0"; else say FAIL "taint $t (decode: tools/debugging/kernel-chktaint $t)"; fail=1; fi

dmesg -r > /tmp/klog 2>/dev/null || dmesg > /tmp/klog
errs=$(sed -n 's/^<\([0-9]*\)>/\1 /p' /tmp/klog | while read -r pri msg; do
         [ $((pri % 8)) -le 3 ] && echo "$msg"; done | filter)
if [ -z "$errs" ]; then say PASS "no err-or-higher kernel messages"
else say WARN "kernel errors:"; echo "$errs" | head -n 10 | sed 's/^/      /'; warn=1; fi
splat=$(sed 's/^<[0-9]*>//' /tmp/klog | grep -E -- "$SPLATS" | filter)
if [ -z "$splat" ]; then say PASS "no kernel splat"
else say FAIL "kernel splat:"; echo "$splat" | head -n 10 | sed 's/^/      /'; fail=1; fi

if [ -n "$CMDLINE" ]; then
  case " $(cat /proc/cmdline) " in
    *"$CMDLINE"*) say PASS "cmdline contains '$CMDLINE'" ;;
    *) say FAIL "cmdline lacks '$CMDLINE': $(cat /proc/cmdline)"; fail=1 ;;
  esac
fi

if [ -r /proc/config.gz ]; then
  say INFO "/proc/config.gz: $(zcat /proc/config.gz | grep -c '^CONFIG_') options set"
fi

if [ -n "$MODULE" ]; then
  if modprobe "$MODULE" 2>/tmp/modprobe.err && grep -q "^$(echo "$MODULE" | tr - _) " /proc/modules; then
    say PASS "modprobe $MODULE"
    if modprobe -r "$MODULE" 2>/dev/null || rmmod "$MODULE" 2>/dev/null; then say PASS "unload $MODULE"
    else say WARN "cannot unload $MODULE"; warn=1; fi
    t2=$(cat /proc/sys/kernel/tainted)
    [ "$t2" = "$t" ] || { say FAIL "loading $MODULE changed taint to $t2"; fail=1; }
  else
    say FAIL "modprobe $MODULE: $(cat /tmp/modprobe.err)"; fail=1
  fi
fi

[ "$STRICT" = 1 ] && [ "$warn" = 1 ] && fail=1
if [ "$fail" = 0 ]; then echo "guest sanity: OK"; else echo "guest sanity: FAILED"; fi
exit "$fail"
EOF
}

case "$CMD" in
  build)       cmd_build ;;
  system)      cmd_system ;;
  qemu-script) cmd_qemu_script; exit 0 ;;
esac
summary
