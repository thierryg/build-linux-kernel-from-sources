#!/bin/sh
# kernel-harden-check.sh - offline audit of a kernel configuration (and,
# optionally, of the running system's command line and sysctls) against a
# built-in list of hardening recommendations. The list matches Chapter 21 of
# the guide and configs/fragments/hardening.config (Linux 7.3.x symbols).
# For a far more complete audit (KSPP, CLIP OS, GrapheneOS, distribution
# recommendations, every architecture), use kernel-hardening-checker:
# https://github.com/a13xp0p0v/kernel-hardening-checker
#
# Usage:
#   kernel-harden-check.sh [options]
#
# Options:
#   -c, --config FILE      kernel .config to check (plain or .gz). Default:
#                          /boot/config-$(uname -r), else /proc/config.gz
#       --cmdline [FILE]   also check a kernel command line (default
#                          /proc/cmdline)
#       --sysctl           also check the running system's sysctls (/proc/sys)
#                          and report the active LSMs and lockdown state
#       --arch ARCH        x86_64 or arm64 (default: from the config,
#                          else from uname -m)
#       --level LEVEL      baseline (default) or strict (adds options that
#                          break some workloads: see Chapter 21)
#       --only-fail        print only FAIL lines (and the summary)
#       --format FORMAT    text (default) or csv
#   -h, --help             show this help
#
# Each check prints OK, FAIL or INFO (not applicable, not available with
# this toolchain, or not readable), the expected and the actual value.
# Command-line checks accept the Kconfig default as an alternative: for
# example init_on_free=1 is satisfied by CONFIG_INIT_ON_FREE_DEFAULT_ON=y.
# Exit code: 0 no FAIL, 1 at least one FAIL (or an error), 2 usage error.
#
# Examples:
#   kernel-harden-check.sh
#   kernel-harden-check.sh -c build/.config --level strict --only-fail
#   kernel-harden-check.sh --cmdline --sysctl --format csv > audit.csv

set -eu

PROG=kernel-harden-check.sh

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { [ "$FORMAT" = csv ] || printf '==> %s\n' "$*"; }

CONFIG="" CMDLINE_FILE="" DO_CMDLINE=0 DO_SYSCTL=0 ARCH="" LEVEL=baseline
ONLY_FAIL=0 FORMAT=text

while [ "$#" -gt 0 ]; do
  case "$1" in
    -c|--config)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CONFIG=$2; shift ;;
    --cmdline)    DO_CMDLINE=1
                  if [ "$#" -ge 2 ] && [ "${2#-}" = "$2" ]; then CMDLINE_FILE=$2; shift; fi ;;
    --sysctl)     DO_SYSCTL=1 ;;
    --arch)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; ARCH=$2; shift ;;
    --level)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; LEVEL=$2; shift ;;
    --only-fail)  ONLY_FAIL=1 ;;
    --format)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; FORMAT=$2; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die_usage "unknown argument '$1'" ;;
  esac
  shift
done

case "$LEVEL" in baseline|strict) ;; *) die_usage "--level: baseline or strict" ;; esac
case "$FORMAT" in text|csv) ;; *) die_usage "--format: text or csv" ;; esac
case "$ARCH" in ''|x86_64|arm64) ;; aarch64) ARCH=arm64 ;; *) die_usage "--arch: x86_64 or arm64" ;; esac

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

# --- inputs ----------------------------------------------------------------------
CFG=""
if [ -z "$CONFIG" ]; then
  if [ -r "/boot/config-$(uname -r)" ]; then CONFIG=/boot/config-$(uname -r)
  elif [ -r /proc/config.gz ]; then CONFIG=/proc/config.gz
  fi
fi
if [ -n "$CONFIG" ]; then
  [ -r "$CONFIG" ] || die "config file not readable: $CONFIG"
  CFG=$TMP/config
  case "$CONFIG" in
    *.gz) gzip -dc "$CONFIG" > "$CFG" || die "cannot decompress $CONFIG" ;;
    *)    cp "$CONFIG" "$CFG" ;;
  esac
  grep -q '^CONFIG_\|^# CONFIG_' "$CFG" || die "not a kernel configuration: $CONFIG"
elif [ "$DO_CMDLINE" = 0 ] && [ "$DO_SYSCTL" = 0 ]; then
  die "no kernel configuration found: use -c FILE"
fi

if [ "$DO_CMDLINE" = 1 ]; then
  [ -n "$CMDLINE_FILE" ] || CMDLINE_FILE=/proc/cmdline
  [ -r "$CMDLINE_FILE" ] || die "command line file not readable: $CMDLINE_FILE"
  CMDLINE=" $(tr '\n' ' ' < "$CMDLINE_FILE") "
fi
[ "$DO_SYSCTL" = 0 ] || [ -d /proc/sys/kernel ] || die "--sysctl: /proc/sys not available"

if [ -z "$ARCH" ]; then
  if [ -n "$CFG" ] && grep -q '^CONFIG_X86_64=y' "$CFG"; then ARCH=x86_64
  elif [ -n "$CFG" ] && grep -q '^CONFIG_ARM64=y' "$CFG"; then ARCH=arm64
  else
    case "$(uname -m)" in
      x86_64) ARCH=x86_64 ;; aarch64|arm64) ARCH=arm64 ;;
      *) die_usage "cannot detect the architecture: use --arch" ;;
    esac
  fi
fi

# --- helpers -----------------------------------------------------------------------
# kval SYM: y, m, a value, "n" (is not set) or "absent"
kval() {
  [ -n "$CFG" ] || { echo "no-config"; return 0; }
  v=$(sed -n "s/^CONFIG_$1=//p" "$CFG" | tail -n 1)
  if [ -n "$v" ]; then echo "$v" | tr -d '"'
  elif grep -q "^# CONFIG_$1 is not set" "$CFG"; then echo n
  else echo absent
  fi
}
# kis SYM: true if SYM=y (or m); "!SYM": true if SYM is not y/m
kis() {
  case "$1" in
    !*) case "$(kval "${1#!}")" in y|m) return 1 ;; *) return 0 ;; esac ;;
    *)  case "$(kval "$1")" in y|m) return 0 ;; *) return 1 ;; esac ;;
  esac
}
# match WANT VALUE: y | n | N | >=N | a/b/c (one of) | ~sub (contains)
match() {
  # POSIX sh has no "local": use names that callers do not use
  m_want=$1 m_got=$2
  case "$m_want" in
    n)    [ "$m_got" = n ] || [ "$m_got" = absent ] ;;
    '>='*) case "$m_got" in ''|*[!0-9]*) return 1 ;; esac; [ "$m_got" -ge "${m_want#>=}" ] ;;
    '~'*) case ",$m_got," in *",${m_want#\~},"*) return 0 ;; *) return 1 ;; esac ;;
    */*)  case "/$m_want/" in *"/$m_got/"*) return 0 ;; *) return 1 ;; esac ;;
    *)    [ "$m_got" = "$m_want" ] ;;
  esac
}

N_OK=0 N_FAIL=0 N_INFO=0
report() { # STATUS TYPE NAME EXPECTED ACTUAL NOTE
  case "$1" in OK) N_OK=$((N_OK + 1)) ;; FAIL) N_FAIL=$((N_FAIL + 1)) ;; *) N_INFO=$((N_INFO + 1)) ;; esac
  [ "$ONLY_FAIL" = 0 ] || [ "$1" = FAIL ] || return 0
  if [ "$FORMAT" = csv ]; then
    printf '%s,%s,%s,"%s","%s","%s"\n' "$1" "$2" "$3" "$4" "$5" "$6"
  else
    printf '%-4s %-7s %-44s exp %-14s got %-12s%s\n' "$1" "$2" "$3" "$4" "$5" "${6:+ ($6)}"
  fi
}

# conditions: "-" none; "t" toolchain-dependent (absent = INFO);
# "req:A,B" skip unless all are y; "alt:A,!B" cmdline absent is OK if any holds
cond_req() {
  for c in $(printf '%s' "$1" | tr ' ' '\n' | sed -n 's/^req://p' | tr ',' ' '); do
    kis "$c" || { echo "$c"; return 0; }
  done
}
cond_alt() {
  for c in $(printf '%s' "$1" | tr ' ' '\n' | sed -n 's/^alt://p' | tr ',' ' '); do
    kis "$c" && { echo "$c"; return 0; }
  done
  return 0
}

check_kconfig() { # NAMES WANT COND NOTE  (NAMES: A,B = any of, e.g. renamed symbols)
  names=$1 want=$2 cond=$3 note=$4
  [ -n "$CFG" ] || return 0
  label=CONFIG_${names%%,*}
  missing=$(cond_req "$cond")
  if [ -n "$missing" ]; then
    report INFO kconfig "$label" "$want" "$(kval "${names%%,*}")" "n/a: CONFIG_${missing#!} not set"
    return 0
  fi
  got="" all_absent=1
  for s in $(printf '%s' "$names" | tr ',' ' '); do
    v=$(kval "$s"); [ "$v" = absent ] || all_absent=0
    [ -n "$got" ] || got=$v
    if match "$want" "$v"; then report OK kconfig "CONFIG_$s" "$want" "$v" ""; return 0; fi
  done
  case " $cond " in
    *" t "*) if [ "$all_absent" = 1 ]; then
               report INFO kconfig "$label" "$want" absent "${note:-needs a newer or different toolchain}"
               return 0
             fi
             note="" ;;
  esac
  report FAIL kconfig "$label" "$want" "$got" "$note"
}

check_cmdline() { # PARAM WANT COND NOTE
  param=$1 want=$2 cond=$3 note=$4
  missing=$(cond_req "$cond")
  if [ -n "$missing" ]; then
    report INFO cmdline "$param" "$want" "-" "n/a: CONFIG_${missing#!} not set"; return 0
  fi
  got="" present=0
  for w in $CMDLINE; do
    case "$w" in
      "$param") present=1; got="(flag)" ;;
      "$param="*) present=1; got=${w#*=} ;;
    esac
  done
  case "$want" in
    '!@') if [ "$present" = 1 ]; then report FAIL cmdline "$param" "absent" "present" "$note"
          else report OK cmdline "$param" "absent" "absent" ""; fi; return 0 ;;
    '!='*) if [ "$present" = 1 ] && [ "$got" = "${want#!=}" ]; then
             report FAIL cmdline "$param" "$want" "$got" "$note"
           else report OK cmdline "$param" "$want" "${got:-absent}" ""; fi; return 0 ;;
  esac
  if [ "$present" = 1 ]; then
    if [ "$want" = '@' ] || match "${want#=}" "$got"; then report OK cmdline "$param" "$want" "$got" ""
    else report FAIL cmdline "$param" "$want" "$got" "$note"; fi
    return 0
  fi
  alt=$(cond_alt "$cond")
  if [ -n "$alt" ]; then report OK cmdline "$param" "$want" "absent" "default from CONFIG_${alt#!}"
  elif [ -z "$CFG" ] && [ -n "$(printf '%s' "$cond" | sed -n 's/.*alt://p')" ]; then
    report INFO cmdline "$param" "$want" "absent" "no config to check the Kconfig default"
  else report FAIL cmdline "$param" "$want" "absent" "$note"; fi
}

check_sysctl() { # NAME WANT COND NOTE
  name=$1 want=$2 note=$4
  f=/proc/sys/$(printf '%s' "$name" | tr . /)
  if [ ! -e "$f" ]; then report INFO sysctl "$name" "$want" absent "not present in this kernel"; return 0; fi
  if ! got=$(cat "$f" 2>/dev/null); then report INFO sysctl "$name" "$want" "?" "not readable: run as root"; return 0; fi
  got=$(printf '%s' "$got" | tr -s '\t ' ' ')
  if match "$want" "$got"; then report OK sysctl "$name" "$want" "$got" ""
  else report FAIL sysctl "$name" "$want" "$got" "$note"; fi
}

# --- the recommendations ----------------------------------------------------------------
# TYPE|LEVEL|ARCH|NAME|WANT|COND|NOTE
#   TYPE k=Kconfig c=cmdline s=sysctl; LEVEL b=baseline+strict, B=baseline only,
#   s=strict only; ARCH all|x86_64|arm64; NAME "A,B" = any of (renamed symbols)
recommendations() {
  cat <<'EOF'
k|b|all|STRICT_KERNEL_RWX|y|-|
k|b|all|STRICT_MODULE_RWX|y|req:MODULES|
k|b|all|DEBUG_WX|y|-|
k|b|all|RANDOMIZE_BASE|y|-|
k|b|x86_64|RANDOMIZE_MEMORY|y|-|
k|b|all|STACKPROTECTOR_STRONG|y|-|
k|b|all|VMAP_STACK|y|-|
k|b|all|RANDOMIZE_KSTACK_OFFSET_DEFAULT|y|-|
k|b|all|SCHED_STACK_END_CHECK|y|-|
k|b|all|INIT_STACK_ALL_ZERO|y|t|needs GCC >= 12 or Clang
k|b|all|KSTACK_ERASE,GCC_PLUGIN_STACKLEAK|y|t|needs GCC plugins or Clang
k|b|all|SLAB_FREELIST_RANDOM|y|-|
k|b|all|SLAB_FREELIST_HARDENED|y|-|
k|b|all|SLAB_BUCKETS|y|-|
k|b|all|KMALLOC_PARTITION_CACHES,RANDOM_KMALLOC_CACHES|y|-|
k|b|all|SLAB_MERGE_DEFAULT|n|-|
k|b|all|SHUFFLE_PAGE_ALLOCATOR|y|-|
k|b|all|INIT_ON_ALLOC_DEFAULT_ON|y|-|
k|b|all|INIT_ON_FREE_DEFAULT_ON|y|-|costly: or init_on_free=1
k|b|all|PAGE_TABLE_CHECK_ENFORCED|y|-|
k|b|all|KFENCE|y|-|
k|b|all|HARDENED_USERCOPY|y|-|
k|b|all|HARDENED_USERCOPY_DEFAULT_ON|y|req:HARDENED_USERCOPY|
k|b|all|FORTIFY_SOURCE|y|-|
k|b|all|UBSAN_BOUNDS|y|-|
k|b|all|UBSAN_TRAP|y|req:UBSAN|
k|b|all|LIST_HARDENED|y|-|
k|b|all|BUG_ON_DATA_CORRUPTION|y|-|
k|b|all|DEFAULT_MMAP_MIN_ADDR|>=65536|-|arm64 with COMPAT: 32768
k|b|all|ZERO_CALL_USED_REGS|y|t|needs GCC >= 11 or Clang
k|b|all|SECURITY_DMESG_RESTRICT|y|-|
k|b|all|PROC_KCORE|n|-|
k|b|all|CFI,CFI_CLANG|y|t|needs Clang (kCFI) and LLVM=1
k|b|x86_64|X86_KERNEL_IBT|y|t|
k|b|x86_64|X86_USER_SHADOW_STACK|y|-|
k|b|all|CPU_MITIGATIONS|y|-|
k|b|x86_64|MITIGATION_SLS|y|-|
k|b|x86_64|X86_INTEL_TSX_MODE_OFF|y|-|or tsx=off
k|b|all|IOMMU_DEFAULT_DMA_STRICT|y|req:IOMMU_SUPPORT|
k|b|x86_64|INTEL_IOMMU_DEFAULT_ON|y|req:INTEL_IOMMU|
k|b|all|EFI_DISABLE_PCI_DMA|y|req:EFI|
k|b|all|RESET_ATTACK_MITIGATION|y|req:EFI_STUB|
k|b|all|STRICT_DEVMEM|y|req:DEVMEM|
k|b|all|IO_STRICT_DEVMEM|y|req:DEVMEM|
k|b|all|DEVPORT|n|-|
k|b|x86_64|X86_IOPL_IOPERM|n|-|
k|b|all|LEGACY_TIOCSTI|n|-|
k|b|all|LDISC_AUTOLOAD|n|-|
k|b|all|LEGACY_PTYS|n|-|
k|b|all|COMPAT_BRK|n|-|
k|b|all|COMPAT_VDSO|n|-|
k|b|x86_64|LEGACY_VSYSCALL_NONE|y|req:X86_VSYSCALL_EMULATION|
k|b|x86_64|X86_X32_ABI|n|-|
k|b|x86_64|IA32_EMULATION_DEFAULT_DISABLED|y|req:IA32_EMULATION|or ia32_emulation=0
k|b|all|DEBUG_FS_ALLOW_NONE|y|req:DEBUG_FS|or debugfs=off
k|b|all|BPF_JIT_ALWAYS_ON|y|req:BPF_SYSCALL|
k|b|all|BPF_UNPRIV_DEFAULT_OFF|y|req:BPF_SYSCALL|
k|b|all|KEXEC|n|-|kexec_load() cannot check signatures
k|b|all|KEXEC_SIG|y|req:KEXEC_FILE|
k|b|all|MODULE_SIG|y|req:MODULES|see signing.config (Chapter 15)
k|b|all|MODULE_FORCE_LOAD|n|-|
k|b|all|MODULE_FORCE_UNLOAD|n|-|
k|b|all|SECCOMP_FILTER|y|-|
k|b|all|SECURITY_YAMA|y|-|
k|b|all|SECURITY_LANDLOCK|y|-|
k|b|all|SECURITY_LOCKDOWN_LSM|y|-|
k|b|all|SECURITY_LOCKDOWN_LSM_EARLY|y|-|
k|b|all|SYN_COOKIES|y|req:INET|
k|b|arm64|ARM64_SW_TTBR0_PAN|y|-|
k|b|arm64|ARM64_PTR_AUTH_KERNEL|y|t|
k|b|arm64|ARM64_BTI_KERNEL|y|t|needs Clang 17-20 in 7.3
k|b|arm64|ARM64_MTE|y|t|needs an assembler with ARMv8.5 MTE
k|b|arm64|SHADOW_CALL_STACK|y|t|needs Clang or GCC >= 12
k|b|arm64|ARM64_E0PD|y|-|
k|b|arm64|ARM64_EPAN|y|-|
k|b|arm64|UNMAP_KERNEL_AT_EL0|y|-|
k|b|arm64|MITIGATE_SPECTRE_BRANCH_HISTORY|y|-|
k|b|arm64|KEXEC_IMAGE_VERIFY_SIG|y|req:KEXEC_SIG|
k|s|all|RANDSTRUCT_FULL|y|t|needs Clang >= 16 or GCC plugins
k|s|all|STATIC_USERMODEHELPER|y|-|needs a usermode helper dispatcher
k|s|all|PANIC_ON_OOPS|y|-|
k|s|all|LOCK_DOWN_KERNEL_FORCE_INTEGRITY,LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY|y|-|or lockdown= at boot
k|s|all|MODULE_SIG_FORCE|y|req:MODULES|
k|s|all|HIBERNATION|n|-|
k|s|all|DEVMEM|n|-|
k|s|all|IO_URING|n|-|or kernel.io_uring_disabled=2
k|s|all|USERFAULTFD|n|-|
k|s|all|BINFMT_MISC|n|-|
k|s|x86_64|MODIFY_LDT_SYSCALL|n|-|needs CONFIG_EXPERT=y
k|s|x86_64|IA32_EMULATION|n|-|
k|s|all|DEBUG_VIRTUAL|y|-|
k|s|all|DEBUG_SG|y|-|
k|s|all|DEBUG_NOTIFIERS|y|-|
c|b|all|init_on_alloc|=1|alt:INIT_ON_ALLOC_DEFAULT_ON|
c|b|all|init_on_free|=1|alt:INIT_ON_FREE_DEFAULT_ON|
c|b|all|slab_nomerge|@|alt:!SLAB_MERGE_DEFAULT|
c|b|all|page_alloc.shuffle|=1/y/Y/on|req:SHUFFLE_PAGE_ALLOCATOR|Kconfig alone does not enable it
c|b|all|randomize_kstack_offset|=1/y/Y/on|alt:RANDOMIZE_KSTACK_OFFSET_DEFAULT|
c|b|all|hardened_usercopy|!=off|req:HARDENED_USERCOPY|
c|b|all|mitigations|!=off|-|never in production
c|b|all|nokaslr|!@|-|
c|b|x86_64|nopti|!@|-|
c|b|all|nospectre_v2|!@|-|
c|b|all|hash_pointers|!=never|-|
c|b|all|no_hash_pointers|!@|-|
c|b|arm64|kpti|!=0|-|
c|b|x86_64|vsyscall|=none|alt:LEGACY_VSYSCALL_NONE,!X86_VSYSCALL_EMULATION|
c|b|all|debugfs|=off|alt:DEBUG_FS_ALLOW_NONE,!DEBUG_FS|
c|b|all|iommu.strict|=1|alt:IOMMU_DEFAULT_DMA_STRICT|
c|b|x86_64|intel_iommu|~on|alt:INTEL_IOMMU_DEFAULT_ON,!INTEL_IOMMU|
c|b|all|efi|~disable_early_pci_dma|alt:EFI_DISABLE_PCI_DMA,!EFI|
c|b|x86_64|ia32_emulation|=0|alt:IA32_EMULATION_DEFAULT_DISABLED,!IA32_EMULATION|
c|s|all|mitigations|=auto,nosmt|-|disables SMT where needed
c|s|all|lockdown|=integrity/confidentiality|alt:LOCK_DOWN_KERNEL_FORCE_INTEGRITY,LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY|
c|s|all|module.sig_enforce|=1|alt:MODULE_SIG_FORCE,!MODULES|
c|s|all|oops|=panic|alt:PANIC_ON_OOPS|
c|s|x86_64|iommu|=force|-|
c|s|all|proc_mem.force_override|=never|alt:PROC_MEM_NO_FORCE|breaks gdb breakpoints via /proc/pid/mem
s|B|all|kernel.kptr_restrict|>=1|-|
s|s|all|kernel.kptr_restrict|2|-|
s|b|all|kernel.dmesg_restrict|1|-|
s|b|all|kernel.perf_event_paranoid|>=2|-|
s|b|all|kernel.unprivileged_bpf_disabled|>=1|-|
s|b|all|net.core.bpf_jit_harden|2|-|
s|B|all|kernel.yama.ptrace_scope|>=1|-|
s|s|all|kernel.yama.ptrace_scope|>=2|-|breaks gdb/strace -p for users
s|b|all|vm.unprivileged_userfaultfd|0|-|
s|b|all|fs.protected_symlinks|1|-|
s|b|all|fs.protected_hardlinks|1|-|
s|b|all|fs.protected_fifos|2|-|
s|b|all|fs.protected_regular|2|-|
s|b|all|fs.suid_dumpable|0|-|
s|b|all|kernel.randomize_va_space|2|-|
s|b|all|dev.tty.ldisc_autoload|0|-|
s|b|all|dev.tty.legacy_tiocsti|0|-|
s|b|x86_64|vm.mmap_min_addr|>=65536|-|
s|b|arm64|vm.mmap_min_addr|>=32768|-|
s|s|all|kernel.io_uring_disabled|>=1|-|
s|s|all|kernel.kexec_load_disabled|1|-|
s|s|all|kernel.modules_disabled|1|-|set once all modules are loaded
s|s|all|kernel.sysrq|0|-|
s|s|all|kernel.panic_on_oops|1|-|
s|s|all|user.max_user_namespaces|0|-|breaks containers and browser sandboxes
s|s|all|kernel.unprivileged_userns_clone|0|-|Debian/linux-hardened only
EOF
}

# --- run ------------------------------------------------------------------------------
info "config:  ${CONFIG:-none}"
[ "$DO_CMDLINE" = 0 ] || info "cmdline: $CMDLINE_FILE"
[ "$DO_SYSCTL" = 0 ] || info "sysctl:  /proc/sys"
info "arch:    $ARCH, level: $LEVEL"
[ "$FORMAT" = text ] || printf 'status,type,name,expected,actual,note\n'

recommendations > "$TMP/recs"
while IFS='|' read -r type lvl arch name rest; do
  case "$lvl:$LEVEL" in b:*|B:baseline|s:strict) ;; *) continue ;; esac
  [ "$arch" = all ] || [ "$arch" = "$ARCH" ] || continue
  want=${rest%%|*}; rest=${rest#*|}; cond=${rest%%|*}; note=${rest#*|}
  case "$type" in
    k) check_kconfig "$name" "$want" "$cond" "$note" ;;
    c) [ "$DO_CMDLINE" = 0 ] || check_cmdline "$name" "$want" "$cond" "$note" ;;
    s) [ "$DO_SYSCTL" = 0 ] || check_sysctl "$name" "$want" "$cond" "$note" ;;
  esac
done < "$TMP/recs"

if [ "$DO_SYSCTL" = 1 ]; then
  lsm=$(cat /sys/kernel/security/lsm 2>/dev/null || echo "?")
  lockdown=$(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/kernel/security/lockdown 2>/dev/null || true)
  report INFO runtime "active LSMs" "-" "$lsm" ""
  report INFO runtime "lockdown" "integrity+" "${lockdown:-n/a}" ""
fi

total=$((N_OK + N_FAIL + N_INFO))
if [ "$FORMAT" = text ]; then
  printf '==> %s checks: %s OK, %s FAIL, %s INFO\n' "$total" "$N_OK" "$N_FAIL" "$N_INFO"
fi
[ "$N_FAIL" = 0 ]
