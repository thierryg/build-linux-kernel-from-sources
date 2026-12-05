#!/bin/sh
# kernel-build.sh - configure and build a Linux kernel out of tree, the
# professional way: separate build directory, reproducible configuration
# (base config + Kconfig fragments), logged build, optional packaging.
#
# Usage:
#   kernel-build.sh [options] [-- EXTRA_MAKE_ARGS...]
#
# Options:
#   -s, --src DIR           kernel source tree (default: current directory)
#   -o, --out DIR           build directory, O= (default: <src>/../build-<version>)
#   -c, --config SOURCE     base configuration (default: keep, or defconfig if none):
#                             keep      reuse <out>/.config
#                             running   config of the running kernel
#                                       (/boot/config-$(uname -r) or /proc/config.gz)
#                             defconfig | tinyconfig | allnoconfig | allmodconfig |
#                             localmodconfig | <name>_defconfig (any make target)
#                             FILE      an existing .config file
#   -f, --fragment FILE     Kconfig fragment merged on top (repeatable)
#   -l, --localversion STR  append STR to the kernel release (CONFIG_LOCALVERSION)
#       --llvm              build with Clang/LLVM (LLVM=1)
#       --ccache            use ccache as compiler launcher
#   -j, --jobs N            parallel jobs (default: number of CPUs)
#   -t, --target TARGET     make target (default: all); repeatable
#   -p, --package TYPE      build packages: deb (bindeb-pkg), rpm (binrpm-pkg),
#                           pacman (pacman-pkg), tar (tarzst-pkg), dir (dir-pkg)
#       --reproducible      fixed KBUILD_BUILD_{TIMESTAMP,USER,HOST}
#       --keep-certs        do not clear distro certificate paths
#                           (CONFIG_SYSTEM_TRUSTED_KEYS/REVOCATION_KEYS)
#       --config-only       stop after the configuration step
#   -n, --dry-run           print the commands, do not run them
#   -q, --quiet             less output (build log still written)
#   -h, --help              show this help
#
# ARCH and CROSS_COMPILE are taken from the environment (cross builds);
# on an x86_64 host ARCH defaults to x86_64 (64-bit even for tinyconfig).
# The build log is written to <out>/build.log. Exit code: 0 success,
# 1 build/config failure, 2 usage error.
#
# Examples:
#   kernel-build.sh -s linux-7.3.7 -c running -l -custom -p deb
#   kernel-build.sh -s linux -c defconfig -f configs/fragments/debug.config --llvm
#   kernel-build.sh -s linux -o /tmp/kb -c tinyconfig -t bzImage

set -eu

PROG=kernel-build.sh

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { [ "$QUIET" = 1 ] || printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
ncpus() { getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 2; }

SRC=. OUT="" CONFIG="" FRAGMENTS="" LOCALVERSION="" LLVM=0 CCACHE=0 JOBS=""
TARGETS="" PACKAGE="" REPRO=0 KEEP_CERTS=0 CONFIG_ONLY=0 DRY_RUN=0 QUIET=0
NL='
'

while [ "$#" -gt 0 ]; do
  case "$1" in
    -s|--src)          [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; SRC=$2; shift ;;
    -o|--out)          [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; OUT=$2; shift ;;
    -c|--config)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CONFIG=$2; shift ;;
    -f|--fragment)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"
                       [ -r "$2" ] || die_usage "fragment not readable: $2"
                       FRAGMENTS="$FRAGMENTS$(cd "$(dirname "$2")" && pwd)/$(basename "$2")$NL"; shift ;;
    -l|--localversion) [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; LOCALVERSION=$2; shift ;;
    --llvm)            LLVM=1 ;;
    --ccache)          CCACHE=1 ;;
    -j|--jobs)         [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; JOBS=$2; shift ;;
    -t|--target)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; TARGETS="$TARGETS $2"; shift ;;
    -p|--package)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; PACKAGE=$2; shift ;;
    --reproducible)    REPRO=1 ;;
    --keep-certs)      KEEP_CERTS=1 ;;
    --config-only)     CONFIG_ONLY=1 ;;
    -n|--dry-run)      DRY_RUN=1 ;;
    -q|--quiet)        QUIET=1 ;;
    -h|--help)         usage; exit 0 ;;
    --)                shift; break ;;
    *)                 die_usage "unknown argument '$1'" ;;
  esac
  shift
done
EXTRA="$*"

# --- validation ------------------------------------------------------------------
[ -f "$SRC/Makefile" ] && [ -f "$SRC/Kconfig" ] || die "not a kernel source tree: $SRC"
SRC=$(cd "$SRC" && pwd)
[ -n "$JOBS" ] || JOBS=$(ncpus)
case "$JOBS" in ''|*[!0-9]*|0) die_usage "--jobs must be a positive number" ;; esac

case "$PACKAGE" in
  '')     ;;
  deb)    TARGETS="$TARGETS bindeb-pkg" ;;
  rpm)    TARGETS="$TARGETS binrpm-pkg" ;;
  pacman) TARGETS="$TARGETS pacman-pkg" ;;
  tar)    TARGETS="$TARGETS tarzst-pkg" ;;
  dir)    TARGETS="$TARGETS dir-pkg" ;;
  *)      die_usage "--package: deb, rpm, pacman, tar or dir" ;;
esac
[ -n "$TARGETS" ] || TARGETS=all

for t in make gcc flex bison bc perl; do
  [ "$LLVM" = 1 ] && [ "$t" = gcc ] && t=clang
  have "$t" || die "missing build dependency: $t (see Chapter 3 of the guide)"
done
[ "$CCACHE" = 0 ] || have ccache || die "--ccache: ccache not installed"
[ "$LLVM" = 0 ] || have ld.lld || die "--llvm: ld.lld not found (install lld)"

kversion=$(make -s -C "$SRC" kernelversion 2>/dev/null) || die "cannot read the kernel version"
[ -n "$OUT" ] || OUT=$(dirname "$SRC")/build-$kversion
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
case "$OUT/" in "$SRC/"*) die "the build directory must be outside the source tree" ;; esac
if [ -f "$SRC/.config" ] || [ -d "$SRC/include/config" ]; then
  die "source tree is not clean (in-tree build detected): run 'make -C $SRC mrproper' first"
fi

LOG=$OUT/build.log
[ "$DRY_RUN" = 1 ] || : > "$LOG"

# On an x86_64 host ARCH defaults to "x86", and targets such as tinyconfig or
# allnoconfig then produce a 32-bit kernel: ask for x86_64 explicitly. An ARCH
# (and CROSS_COMPILE) set in the environment is honored as is.
if [ -z "${ARCH:-}" ] && [ "$(uname -m)" = x86_64 ]; then ARCH=x86_64; fi
[ -z "${ARCH:-}" ] || export ARCH

# make arguments shared by every invocation
set -- -C "$SRC" O="$OUT"
[ "$LLVM" = 1 ] && set -- "$@" LLVM=1
if [ "$CCACHE" = 1 ]; then
  if [ "$LLVM" = 1 ]; then set -- "$@" CC="ccache clang"; else set -- "$@" CC="ccache gcc"; fi
fi
if [ "$REPRO" = 1 ]; then
  # Timestamp of the release: the top Makefile mtime is stable for a tarball;
  # a git checkout uses the commit date.
  if [ -d "$SRC/.git" ] && have git; then
    ts=$(git -C "$SRC" log -1 --format=%cd --date=rfc2822)
  else
    ts=$(LC_ALL=C date -u -r "$SRC/Makefile" '+%a, %d %b %Y %H:%M:%S +0000' 2>/dev/null || LC_ALL=C date -u -R)
  fi
  set -- "$@" KBUILD_BUILD_TIMESTAMP="$ts" KBUILD_BUILD_USER=builder KBUILD_BUILD_HOST=reproducible
fi

# run_make TARGETS... : logged make invocation
run_make() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] make'; printf ' %s' "$@"; printf '\n'; return 0
  fi
  printf '\n### make %s\n' "$*" >> "$LOG"
  if [ "$QUIET" = 1 ]; then
    make "$@" >> "$LOG" 2>&1
  else
    # keep make's exit status through the pipe
    { make "$@" 2>&1; echo "rc=$?" > "$OUT/.kb-rc"; } | tee -a "$LOG"
    rc=$(sed -n 's/^rc=//p' "$OUT/.kb-rc"); rm -f "$OUT/.kb-rc"
    return "$rc"
  fi
}

kconfig() { [ "$DRY_RUN" = 1 ] && { printf '[dry-run] scripts/config %s\n' "$*"; return 0; }
            "$SRC/scripts/config" --file "$OUT/.config" "$@"; }

info "source:  $SRC ($kversion)"
info "output:  $OUT"
info "jobs:    $JOBS$( [ "$LLVM" = 1 ] && echo ', LLVM=1')$( [ "$CCACHE" = 1 ] && echo ', ccache')"

# --- 1. base configuration ----------------------------------------------------------
[ -n "$CONFIG" ] || { if [ -f "$OUT/.config" ]; then CONFIG=keep; else CONFIG=defconfig; fi; }
case "$CONFIG" in
  keep)
    [ -f "$OUT/.config" ] || die "--config keep: no $OUT/.config" ;;
  running)
    krel=$(uname -r)
    if [ -r "/boot/config-$krel" ]; then
      info "base config: /boot/config-$krel"
      [ "$DRY_RUN" = 1 ] || cp "/boot/config-$krel" "$OUT/.config"
    elif [ -r /proc/config.gz ]; then
      info "base config: /proc/config.gz"
      [ "$DRY_RUN" = 1 ] || zcat /proc/config.gz > "$OUT/.config"
    else
      die "no configuration found for the running kernel $krel"
    fi ;;
  */*|*.config|config-*)
    [ -r "$CONFIG" ] || die "config file not readable: $CONFIG"
    info "base config: $CONFIG"
    [ "$DRY_RUN" = 1 ] || cp "$CONFIG" "$OUT/.config" ;;
  localmodconfig)
    [ -f "$OUT/.config" ] || { [ -r "/boot/config-$(uname -r)" ] && cp "/boot/config-$(uname -r)" "$OUT/.config"; } || true
    info "base config: localmodconfig (modules currently loaded)"
    run_make "$@" localmodconfig < /dev/null ;;
  *config)
    info "base config: make $CONFIG"
    run_make "$@" "$CONFIG" ;;
  *)
    die_usage "unknown --config value '$CONFIG'" ;;
esac

# --- 2. fragments ------------------------------------------------------------------------
if [ -n "$FRAGMENTS" ]; then
  # merge_config.sh -m: merge only; -O: output dir. olddefconfig resolves afterwards.
  old_ifs=$IFS; IFS=$NL
  # shellcheck disable=SC2086
  set -f; frags=$(printf '%s' "$FRAGMENTS"); set +f
  for f in $frags; do info "fragment:    $f"; done
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run] scripts/kconfig/merge_config.sh -m -O %s %s/.config %s\n' "$OUT" "$OUT" "$(printf '%s' "$frags" | tr '\n' ' ')"
  else
    # shellcheck disable=SC2086
    (cd "$OUT" && "$SRC/scripts/kconfig/merge_config.sh" -m -O "$OUT" "$OUT/.config" $frags) >> "$LOG" 2>&1 ||
      die "merge_config.sh failed (see $LOG)"
  fi
  IFS=$old_ifs
fi

# --- 3. adjustments ----------------------------------------------------------------------------
if [ -n "$LOCALVERSION" ]; then
  info "localversion: $LOCALVERSION"
  kconfig --set-str LOCALVERSION "$LOCALVERSION"
  kconfig --disable LOCALVERSION_AUTO
fi
if [ "$KEEP_CERTS" = 0 ] && [ "$DRY_RUN" = 0 ]; then
  # Distribution configs point to certificate files that only exist in the
  # distribution's source package (e.g. debian/canonical-certs.pem).
  for sym in SYSTEM_TRUSTED_KEYS SYSTEM_REVOCATION_KEYS; do
    val=$(sed -n "s/^CONFIG_$sym=\"\\(.*\\)\"$/\\1/p" "$OUT/.config")
    if [ -n "$val" ] && [ ! -e "$SRC/$val" ] && [ ! -e "$val" ]; then
      info "clearing CONFIG_$sym=\"$val\" (file not present)"
      kconfig --set-str "$sym" ""
    fi
  done
fi
if [ "$DRY_RUN" = 0 ] && grep -q '^CONFIG_DEBUG_INFO_BTF=y' "$OUT/.config" && ! have pahole; then
  printf '%s: warning: CONFIG_DEBUG_INFO_BTF=y but pahole is missing: disabling BTF\n' "$PROG" >&2
  kconfig --disable DEBUG_INFO_BTF
fi
run_make "$@" olddefconfig

# Fragments may request values that Kconfig dependencies refuse: report them.
if [ -n "$FRAGMENTS" ] && [ "$DRY_RUN" = 0 ]; then
  old_ifs=$IFS; IFS=$NL
  for f in $frags; do
    grep -E '^(CONFIG_[A-Za-z0-9_]+=.*|# CONFIG_[A-Za-z0-9_]+ is not set)$' "$f" | while IFS= read -r line; do
      case "$line" in
        "# "*) sym=${line#\# }; sym=${sym%% *}
               grep -q "^$sym=[ym]" "$OUT/.config" && printf '%s: warning: %s: %s requested off, still on\n' "$PROG" "$(basename "$f")" "$sym" >&2 ;;
        *)     grep -qxF "$line" "$OUT/.config" ||
                 printf '%s: warning: %s: %s not applied (dependency?)\n' "$PROG" "$(basename "$f")" "$line" >&2 ;;
      esac
    done
  done
  IFS=$old_ifs
fi

if [ "$DRY_RUN" = 1 ]; then krelease="?"; else krelease=$(make -s "$@" kernelrelease 2>/dev/null); fi
info "kernel release: $krelease"
[ "$CONFIG_ONLY" = 0 ] || { info "configuration written to $OUT/.config"; exit 0; }

# --- 4. build -----------------------------------------------------------------------------------
start=$(date +%s)
info "building:$TARGETS"
# shellcheck disable=SC2086
run_make "$@" -j"$JOBS" $TARGETS $EXTRA || die "build failed (see $LOG)"
end=$(date +%s)

# --- 5. summary ---------------------------------------------------------------------------------
[ "$DRY_RUN" = 1 ] && exit 0
info "build finished in $(( (end - start) / 60 )) min $(( (end - start) % 60 )) s"
img=$(make -s "$@" image_name 2>/dev/null || true)
[ -n "$img" ] && [ -f "$OUT/$img" ] && info "image:   $OUT/$img ($(du -h "$OUT/$img" | cut -f1))"
[ -f "$OUT/vmlinux" ] && info "vmlinux: $OUT/vmlinux"
nmod=$(find "$OUT" -name '*.ko' 2>/dev/null | wc -l | tr -d ' ')
[ "$nmod" -gt 0 ] && info "modules: $nmod"
if [ -n "$PACKAGE" ]; then
  info "packages:"
  # bindeb-pkg writes to the parent of O=; the other targets inside O=
  find "$(dirname "$OUT")" "$OUT" -maxdepth 4 -newer "$OUT/.config" -type f \
    \( -name "*$krelease*.deb" -o -name '*.rpm' -o -name '*.pkg.tar.*' -o -name 'linux-*.tar*' \) \
    2>/dev/null | sort -u | sed 's/^/    /'
fi
info "log:     $LOG"
