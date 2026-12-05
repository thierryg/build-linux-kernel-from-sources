#!/bin/sh
# kernel-secureboot-check.sh - check whether this machine, your signing key,
# a kernel image and its modules are ready to boot a custom-signed kernel
# under UEFI Secure Boot (shim + MOK), and help fix what is not.
#
# Usage:
#   kernel-secureboot-check.sh [check] [options]
#   kernel-secureboot-check.sh fix [options] [--yes]
#
# Commands:
#   check   (default) read-only checks. Each check prints PASS, WARN, FAIL,
#           INFO or SKIP and a detail; every WARN/FAIL is followed by "FIX:"
#           lines with the commands that remedy it. A verdict (READY, READY
#           WITH WARNINGS, NOT READY) and an ordered "next steps" list follow.
#           Root is not required: what cannot be read is reported as INFO.
#   fix     guided remediation: checks, then the fixes in order, then the
#           checks again (before/after). Dry run without --yes. With --yes:
#             user level  generate a key pair (kernel-sign.sh genkey) when the
#                         key directory has none, create a missing DER or PEM
#                         certificate, create the combined PEM for
#                         CONFIG_MODULE_SIG_KEY, chmod 600 the private key,
#                         update the --build .config (scripts/config +
#                         make olddefconfig), sign an unsigned --kernel image
#                         and --modules tree you can write to (kernel-sign.sh)
#             root only   mokutil --import of the certificate (MokManager asks
#                         for the one-time password at the next boot), and
#                         signing images/modules you cannot write as a user
#           Never touches firmware variables, never deletes or overwrites keys.
#
# Options:
#   --kernel IMAGE    kernel image (bzImage/Image with EFI stub) or UKI to check
#   --running         same as --kernel /boot/vmlinuz-$(uname -r)
#   --build DIR       kernel build directory (O=): .config, signing key, sign-file
#   --modules DIR     modules tree: staging INSTALL_MOD_PATH or /lib/modules/<rel>
#   --key FILE        signing private key (PEM)
#   --cert FILE       signing certificate (PEM or DER)
#   --key-dir DIR     directory holding the key pair; recognized names:
#                       signing.{key,crt,der,pem}  (kernel-sign.sh genkey)
#                       sb.{key,crt,der,pem}       (Section 15.6)
#                       MOK.{key,priv,crt,der}     (Section 15.3, Ubuntu shim-signed)
#   --cn NAME         common name for "fix" key generation
#                     (default: "<hostname> kernel signing key")
#   --esp DIR         EFI system partition mount point (default: autodetect)
#   --only SECTION    run only SECTION (repeatable): tools, firmware, shim,
#                     kernel, keys, image, build, modules
#   --strict          count WARN as FAIL (verdict NOT READY)
#   -q, --quiet       print only WARN and FAIL checks (and the summary)
#   --no-color        no ANSI colors (also when NO_COLOR is set or not a tty)
#   --format FMT      text (default) or json: an array of
#                     {section, check, status, detail, fix[]}, verdict last
#   --yes             fix: really apply the fixes (default: dry run)
#   -h, --help        show this help
#
# Environment: DISTRO=debian|fedora|suse|arch|gentoo|alpine overrides the
# distribution family used for package names (default: /etc/os-release).
# Exit code: 0 READY (WARNs allowed unless --strict), 1 NOT READY or
# failure, 2 usage error.
#
# Examples:
#   kernel-secureboot-check.sh
#   kernel-secureboot-check.sh --key-dir ~/keys/sb --kernel ~/kbuild/sb/arch/x86/boot/bzImage
#   kernel-secureboot-check.sh --build ~/kbuild/sb --modules /tmp/stage --key-dir ~/keys/sb
#   kernel-secureboot-check.sh fix --key-dir ~/keys/sb --build ~/kbuild/sb
#   kernel-secureboot-check.sh fix --key-dir ~/keys/sb --build ~/kbuild/sb --yes

set -eu

PROG=kernel-secureboot-check.sh
HERE=$(cd "$(dirname "$0")" && pwd)
SIGN="$HERE/kernel-sign.sh"
SIGN_SHOWN="$(dirname "$0")/kernel-sign.sh"   # as typed, for the FIX lines
EFI_GLOBAL=8be4df61-93ca-11d2-aa0d-00e098032b8c
EFI_SHIM=605dab50-e046-4300-abb6-3dd810dd8b23
EFIVARS=/sys/firmware/efi/efivars
TAB=$(printf '\t')

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }

CMD=check
case "${1:-}" in
  check|fix) CMD=$1; shift ;;
  -h|--help) usage; exit 0 ;;
  -*|'') ;;
  *) die_usage "unknown command '$1'" ;;
esac

KERNEL="" RUNNING=0 BUILD="" MODULES="" KEY="" CERT="" KEYDIR="" CN="" ESP=""
ONLY="" STRICT=0 QUIET=0 COLOR=1 FORMAT=text YES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --kernel)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; KERNEL=$2; shift ;;
    --running) RUNNING=1 ;;
    --build)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BUILD=$2; shift ;;
    --modules) [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; MODULES=$2; shift ;;
    --key)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; KEY=$2; shift ;;
    --cert)    [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CERT=$2; shift ;;
    --key-dir) [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; KEYDIR=$2; shift ;;
    --cn)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CN=$2; shift ;;
    --esp)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; ESP=$2; shift ;;
    --only)    [ "$#" -ge 2 ] || die_usage "$1 needs an argument"
               case "$2" in
                 tools|firmware|shim|kernel|keys|image|build|modules) ONLY="$ONLY $2 " ;;
                 *) die_usage "--only: tools, firmware, shim, kernel, keys, image, build or modules" ;;
               esac; shift ;;
    --strict)  STRICT=1 ;;
    -q|--quiet) QUIET=1 ;;
    --no-color) COLOR=0 ;;
    --format)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"
               case "$2" in text|json) FORMAT=$2 ;; *) die_usage "--format: text or json" ;; esac; shift ;;
    --yes)     YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *)         die_usage "unknown argument '$1'" ;;
  esac
  shift
done

[ "$RUNNING" = 0 ] || [ -z "$KERNEL" ] || die_usage "--kernel and --running are mutually exclusive"
[ "$RUNNING" = 0 ] || KERNEL=/boot/vmlinuz-$(uname -r)
[ -z "$BUILD" ] || [ -d "$BUILD" ] || die_usage "--build: not a directory: $BUILD"
[ -z "$MODULES" ] || [ -d "$MODULES" ] || die_usage "--modules: not a directory: $MODULES"
[ -z "$ESP" ] || [ -d "$ESP" ] || die_usage "--esp: not a directory: $ESP"
[ -z "$KEYDIR" ] || [ ! -e "$KEYDIR" ] || [ -d "$KEYDIR" ] || die_usage "--key-dir: not a directory: $KEYDIR"
[ "$CMD" = fix ] || [ "$YES" = 0 ] || die_usage "--yes only applies to 'fix'"
[ "$CMD" = check ] || [ "$FORMAT" = text ] || die_usage "fix: only --format text is supported"
[ -n "$CN" ] || CN="$(uname -n) kernel signing key"
[ "$FORMAT" = text ] && [ -t 1 ] && [ -z "${NO_COLOR:-}" ] || COLOR=0

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM
UID_NOW=$(id -u)
SUDO=""; [ "$UID_NOW" -eq 0 ] || SUDO="sudo "

want() { [ -z "$ONLY" ] || case "$ONLY" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# --- distribution family (same logic as kernel-install.sh) ----------------------------------
detect_family() {
  [ -r /etc/os-release ] || { echo generic; return; }
  # shellcheck disable=SC1091
  ids=$(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}")
  for id in $ids; do
    case "$id" in
      debian|ubuntu|linuxmint|pop|raspbian)        echo debian; return ;;
      fedora|rhel|centos|rocky|almalinux|ol)       echo fedora; return ;;
      opensuse*|sles|sled|suse)                    echo suse; return ;;
      gentoo)                                      echo gentoo; return ;;
      arch|manjaro|endeavouros)                    echo arch; return ;;
      alpine)                                      echo alpine; return ;;
    esac
  done
  echo generic
}
FAMILY=${DISTRO:-$(detect_family)}
case "$FAMILY" in debian|fedora|suse|gentoo|arch|alpine|generic) ;; *) FAMILY=generic ;; esac

# pkg TOOL: package that provides TOOL on this family (empty: not packaged)
pkg() {
  case "$FAMILY:$1" in
    *:openssl) echo openssl ;;
    gentoo:mokutil) echo sys-boot/mokutil ;;
    *:mokutil) echo mokutil ;;
    debian:sbsign|debian:sbverify|alpine:sbsign|alpine:sbverify) echo sbsigntool ;;
    gentoo:sbsign|gentoo:sbverify) echo app-crypt/sbsigntools ;;
    *:sbsign|*:sbverify) echo sbsigntools ;;
    gentoo:pesign) echo app-crypt/pesign ;;
    alpine:pesign) echo "" ;;
    *:pesign) echo pesign ;;
    gentoo:keyctl) echo sys-apps/keyutils ;;
    *:keyctl) echo keyutils ;;
    gentoo:efibootmgr) echo sys-boot/efibootmgr ;;
    *:efibootmgr) echo efibootmgr ;;
    gentoo:efi-readvar) echo app-crypt/efitools ;;
    *:efi-readvar) echo efitools ;;
    gentoo:sbctl) echo app-crypt/sbctl ;;
    *:sbctl) echo sbctl ;;
    gentoo:modinfo) echo sys-apps/kmod ;;
    *:modinfo) echo kmod ;;
    gentoo:objdump) echo sys-devel/binutils ;;
    *:objdump) echo binutils ;;
    gentoo:file) echo sys-apps/file ;;
    *:file) echo file ;;
    debian:xz) echo xz-utils ;;
    gentoo:xz) echo app-arch/xz-utils ;;
    gentoo:zstd|gentoo:gzip) echo "app-arch/$1" ;;
    debian:sign-file) echo "linux-headers-$(uname -r)" ;;
    fedora:sign-file) echo kernel-devel ;;
    suse:sign-file) echo kernel-default-devel ;;
    arch:sign-file) echo linux-headers ;;
    alpine:sign-file) echo linux-lts-dev ;;
    *:sign-file) echo "" ;;
    *) echo "$1" ;;
  esac
}
# install_cmd PACKAGE...: the package manager command line
install_cmd() {
  case "$FAMILY" in
    debian) echo "${SUDO}apt install $*" ;;
    fedora) echo "${SUDO}dnf install $*" ;;
    suse)   echo "${SUDO}zypper install $*" ;;
    arch)   echo "${SUDO}pacman -S $*" ;;
    gentoo) echo "${SUDO}emerge --ask $*" ;;
    alpine) echo "${SUDO}apk add $*" ;;
    *)      echo "install: $* (apt/dnf/zypper/pacman/emerge/apk)" ;;
  esac
}

# --- reporting ------------------------------------------------------------------------------
# Records go to $REC (one line per event, tab separated) so that the JSON
# output and the ordered next-steps list can be built at the end:
#   R <seq> <status> <section> <check> <detail>
#   N <seq> <note line>                 (extra detail line)
#   F <seq> <priority> <fix line>
# Fix priorities give the order of the next steps:
P_TOOLS=1 P_KEYS=2 P_ENROLL=3 P_IMAGE=4 P_MODULES=5 P_INSTALL=6 P_REBOOT=7 P_OTHER=8
SEQ=0 SHOWN=0 SILENT=0 SECTION=""
NPASS=0 NWARN=0 NFAIL=0 NINFO=0 NSKIP=0
if [ "$COLOR" = 1 ]; then
  C_PASS=$(printf '\033[32m') C_WARN=$(printf '\033[33m') C_FAIL=$(printf '\033[31m')
  C_INFO=$(printf '\033[36m') C_SKIP=$(printf '\033[2m') C_BOLD=$(printf '\033[1m') C_OFF=$(printf '\033[0m')
else
  C_PASS="" C_WARN="" C_FAIL="" C_INFO="" C_SKIP="" C_BOLD="" C_OFF=""
fi
out() { [ "$SILENT" = 1 ] || [ "$FORMAT" != text ] || printf '%s\n' "$*"; }
clean() { printf '%s' "$*" | tr '\t\n' '  '; }

section() {
  SECTION=$1
  [ "$QUIET" = 1 ] || out ""
  [ "$QUIET" = 1 ] || out "${C_BOLD}== $1 ==${C_OFF}"
}
# report STATUS CHECK DETAIL
report() {
  SEQ=$((SEQ + 1))
  case "$1" in
    PASS) NPASS=$((NPASS + 1)); c=$C_PASS ;;
    WARN) NWARN=$((NWARN + 1)); c=$C_WARN ;;
    FAIL) NFAIL=$((NFAIL + 1)); c=$C_FAIL ;;
    INFO) NINFO=$((NINFO + 1)); c=$C_INFO ;;
    SKIP) NSKIP=$((NSKIP + 1)); c=$C_SKIP ;;
  esac
  printf 'R\t%s\t%s\t%s\t%s\t%s\n' "$SEQ" "$1" "$SECTION" "$2" "$(clean "$3")" >> "$REC"
  SHOWN=1
  if [ "$QUIET" = 1 ] && [ "$1" != WARN ] && [ "$1" != FAIL ]; then SHOWN=0; return 0; fi
  [ "$SILENT" = 1 ] || [ "$FORMAT" != text ] ||
    printf '%s%-4s%s  %-20s %s\n' "$c" "$1" "$C_OFF" "$2" "$3"
}
# note LINE: extra detail line under the previous check
note() {
  printf 'N\t%s\t%s\n' "$SEQ" "$(clean "$1")" >> "$REC"
  [ "$SHOWN" = 0 ] || out "      $1"
}
# fix PRIORITY LINE: remedy for the previous check
fix() {
  printf 'F\t%s\t%s\t%s\n' "$SEQ" "$1" "$(clean "$2")" >> "$REC"
  [ "$SHOWN" = 0 ] || out "      FIX: $2"
}

# --- small helpers --------------------------------------------------------------------------
# efivar_byte NAME GUID: first data byte of an EFI variable (skips the 4-byte
# attribute header); empty when absent or unreadable
efivar_byte() {
  f=$EFIVARS/$1-$2
  [ -r "$f" ] || return 0
  od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ' || true
}
# (efivarfs reports st_size 0 to wc on stdin: read the data)
filesize() { cat "$1" 2>/dev/null | wc -c | tr -d ' '; }
perm_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }
owner_of() { stat -c '%U' "$1" 2>/dev/null || stat -f '%Su' "$1" 2>/dev/null; }
abspath() { (cd "$(dirname "$1")" 2>/dev/null && printf '%s/%s\n' "$(pwd)" "$(basename "$1")") || printf '%s\n' "$1"; }
# hexnorm: upper-case hex without colons or leading zero bytes
hexnorm() { tr -d ': \n' | tr 'a-fx' 'A-FX' | sed 's/^0X//; s/^\(00\)*//'; }

# cert_pem FILE OUT: write FILE (PEM or DER certificate) as PEM to OUT
cert_pem() {
  openssl x509 -in "$1" -out "$2" 2>/dev/null ||
    openssl x509 -inform DER -in "$1" -out "$2" 2>/dev/null
}
cert_is_der() { openssl x509 -inform DER -in "$1" -noout 2>/dev/null; }
cert_fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'; }

# --- key resolution -------------------------------------------------------------------------
# Sets KEY CERT DER PEMC from --key/--cert/--key-dir (explicit options win).
resolve_keys() {
  R_KEY=$KEY R_CERT=$CERT R_DER="" R_PEMC="" R_BASE=""
  if [ -n "$KEYDIR" ] && [ -d "$KEYDIR" ]; then
    for base in signing sb MOK; do
      k=""; c=""; d=""; p=""
      for e in key priv; do [ -e "$KEYDIR/$base.$e" ] && { k=$KEYDIR/$base.$e; break; }; done
      [ -e "$KEYDIR/$base.crt" ] && c=$KEYDIR/$base.crt
      [ -e "$KEYDIR/$base.der" ] && d=$KEYDIR/$base.der
      [ -e "$KEYDIR/$base.pem" ] && p=$KEYDIR/$base.pem
      [ -n "$k$c$d$p" ] || continue
      [ -n "$R_KEY" ] || R_KEY=$k
      [ -n "$R_CERT" ] || R_CERT=$c
      R_DER=$d R_PEMC=$p R_BASE=$base
      break
    done
    [ -n "${R_BASE:-}" ] || R_BASE=signing
    # DER only (Ubuntu MOK.der): use it as the certificate
    if [ -z "$R_CERT" ] && [ -n "$R_DER" ]; then R_CERT=$R_DER; fi
  fi
  if [ -n "$R_CERT" ] && [ -z "$R_DER" ] && [ -r "$R_CERT" ] && cert_is_der "$R_CERT"; then R_DER=$R_CERT; fi
  KEY_SET=0; [ -z "$KEY$CERT$KEYDIR" ] || KEY_SET=1
}

# --- tools ----------------------------------------------------------------------------------
SIGNFILE=""
tool_line() { # tool_line TOOL REQUIRED(1/0) PURPOSE
  if p=$(command -v "$1" 2>/dev/null); then
    report PASS "$1" "$p"
  else
    pk=$(pkg "$1")
    if [ "$2" = 1 ]; then report WARN "$1" "not found: $3"; else report INFO "$1" "not found (optional): $3"; fi
    if [ -n "$pk" ]; then fix "$P_TOOLS" "$(install_cmd "$pk")"; else fix "$P_TOOLS" "not packaged on $FAMILY: build $1 from source"; fi
  fi
}
check_tools() {
  section tools
  tool_line openssl 1 "key generation and certificate checks"
  tool_line mokutil 1 "Secure Boot state, MOK list and enrollment"
  tool_line sbsign 1 "signing kernel images and UKIs (sbsigntools)"
  tool_line sbverify 1 "verifying image signatures (sbsigntools)"
  tool_line pesign 0 "Fedora/RHEL NSS-based image signing (Section 15.3.4)"
  tool_line keyctl 1 "listing the kernel keyrings (keyutils)"
  tool_line efibootmgr 1 "listing UEFI boot entries"
  tool_line efi-readvar 0 "dumping PK/KEK/db/dbx (efitools); mokutil --db is used otherwise"
  tool_line sbctl 0 "owning the db keys instead of shim/MOK (Section 15.5.2)"
  tool_line modinfo 1 "reading module signatures (kmod)"
  tool_line objdump 0 "listing UKI PE sections (binutils)"
  tool_line file 0 "identifying image types"
  SIGNFILE=""
  for c in ${BUILD:+"$BUILD/scripts/sign-file"} "/lib/modules/$(uname -r)/build/scripts/sign-file" \
           "/usr/src/kernels/$(uname -r)/scripts/sign-file" "/usr/src/linux-headers-$(uname -r)/scripts/sign-file"; do
    [ -x "$c" ] && { SIGNFILE=$c; break; }
  done
  if [ -n "$SIGNFILE" ]; then
    report PASS sign-file "$SIGNFILE"
  else
    report WARN sign-file "scripts/sign-file not found (needed to sign modules by hand)"
    if [ -n "$BUILD" ]; then fix "$P_TOOLS" "make -C <linux-src> O=$BUILD scripts   # builds scripts/sign-file"
    else fix "$P_TOOLS" "$(install_cmd "$(pkg sign-file)")   # or pass --build DIR of your kernel build"; fi
  fi
  return 0
}

# --- firmware -------------------------------------------------------------------------------
UEFI=0 SB="" SETUP=""
check_firmware() {
  section firmware
  if [ -d /sys/firmware/efi ]; then
    UEFI=1
    report PASS uefi "booted in UEFI mode ($(cat /sys/firmware/efi/fw_platform_size 2>/dev/null || echo '?')-bit firmware)"
  else
    UEFI=0
    report FAIL uefi "not booted in UEFI mode (legacy BIOS/CSM): Secure Boot is impossible"
    fix "$P_REBOOT" "in the firmware setup: disable CSM/Legacy boot, then reinstall the boot loader for UEFI (grub-install --target=x86_64-efi)"
    return 0
  fi
  SB=$(efivar_byte SecureBoot "$EFI_GLOBAL") SETUP=$(efivar_byte SetupMode "$EFI_GLOBAL")
  audit=$(efivar_byte AuditMode "$EFI_GLOBAL") deployed=$(efivar_byte DeployedMode "$EFI_GLOBAL")
  src=efivars
  if [ -z "$SB" ] && have mokutil; then
    src="mokutil --sb-state"
    case "$(mokutil --sb-state 2>/dev/null)" in
      *"SecureBoot enabled"*) SB=1 ;; *"SecureBoot disabled"*) SB=0 ;;
    esac
  fi
  case "$SB" in
    1) report PASS secure-boot "enabled ($src)" ;;
    0) report WARN secure-boot "disabled ($src): firmware boots anything, nothing is enforced"
       fix "$P_REBOOT" "once the image is signed and the key enrolled: enable Secure Boot in the firmware setup, reboot, re-run this check" ;;
    *) report INFO secure-boot "unknown: SecureBoot variable not readable and no mokutil"
       fix "$P_TOOLS" "$(install_cmd "$(pkg mokutil)")" ;;
  esac
  case "$SETUP" in
    0) report PASS setup-mode "user mode (a Platform Key is enrolled)" ;;
    1) report WARN setup-mode "Setup Mode: no Platform Key; any OS-level process can enroll keys"
       note "opportunity: own the keys with sbctl (sbctl create-keys && sbctl enroll-keys --microsoft)"
       note "risk: until a PK is enrolled, Secure Boot protects nothing"
       fix "$P_REBOOT" "${SUDO}sbctl create-keys && ${SUDO}sbctl enroll-keys --microsoft   # or restore factory keys in the firmware setup" ;;
    *) report INFO setup-mode "SetupMode variable not readable" ;;
  esac
  [ -z "$audit$deployed" ] || report INFO audit-deployed "AuditMode=${audit:-?} DeployedMode=${deployed:-?} (UEFI 2.5+ modes; DeployedMode=1 locks the PK)"
  for v in PK:$EFI_GLOBAL KEK:$EFI_GLOBAL db:d719b2cb-3d3a-4596-a3bc-dad00e67656f dbx:d719b2cb-3d3a-4596-a3bc-dad00e67656f; do
    n=${v%%:*} f=$EFIVARS/${v%%:*}-${v#*:}
    if [ -e "$f" ]; then
      report INFO "var-$n" "present, $(( $(filesize "$f") - 4 )) bytes"
    elif [ "$n" = PK ] || [ "$n" = db ]; then
      report WARN "var-$n" "absent: firmware has no $n (Setup Mode or keys cleared)"
      fix "$P_REBOOT" "restore the factory Secure Boot keys in the firmware setup, or enroll your own with sbctl (Section 15.5.2)"
    else
      report INFO "var-$n" "absent"
    fi
  done
  # certificate subjects in db
  subj=""
  if have mokutil; then
    subj=$(mokutil --db 2>/dev/null | sed -n 's/^ *Subject: *//p' || true)
    kek=$(mokutil --kek 2>/dev/null | sed -n 's/^ *Subject: *//p' || true)
    pk=$(mokutil --pk 2>/dev/null | sed -n 's/^ *Subject: *//p' || true)
  fi
  if [ -z "$subj" ] && have efi-readvar; then
    subj=$(efi-readvar -v db 2>/dev/null | sed -n 's/.*Subject: *//p' || true)
    kek=$(efi-readvar -v KEK 2>/dev/null | sed -n 's/.*Subject: *//p' || true)
    pk=$(efi-readvar -v PK 2>/dev/null | sed -n 's/.*Subject: *//p' || true)
  fi
  if [ -n "$subj" ]; then
    report INFO db-certs "$(printf '%s\n' "$subj" | grep -c .) certificate(s) in db"
    printf '%s\n' "$subj" | sed 's/.*CN *= *//' | while IFS= read -r s; do note "db: $s"; done
    [ -z "${kek:-}" ] || printf '%s\n' "$kek" | sed 's/.*CN *= *//' | while IFS= read -r s; do note "KEK: $s"; done
    [ -z "${pk:-}" ] || printf '%s\n' "$pk" | sed 's/.*CN *= *//' | while IFS= read -r s; do note "PK: $s"; done
    ms11=0 ms23=0
    printf '%s\n' "$subj" | grep -q 'Microsoft Corporation UEFI CA 2011' && ms11=1
    printf '%s\n' "$subj" | grep -q 'Microsoft UEFI CA 2023' && ms23=1
    if [ "$ms23" = 1 ]; then
      report PASS ms-uefi-ca "Microsoft UEFI CA 2023 in db$( [ "$ms11" = 1 ] && echo ' (and the 2011 CA)'): current shim releases boot"
    elif [ "$ms11" = 1 ]; then
      report WARN ms-uefi-ca "only the Microsoft UEFI CA 2011 in db: new shim releases are signed with the 2023 CA"
      fix "$P_OTHER" "${SUDO}fwupdmgr refresh && ${SUDO}fwupdmgr update   # KEK/db updates; or a vendor firmware update"
    else
      report WARN ms-uefi-ca "no Microsoft UEFI CA in db: a Microsoft-signed shim cannot boot (own keys/sbctl setup?)"
      fix "$P_OTHER" "use your own db keys (sbctl, Section 15.5.2), or restore the factory keys in the firmware setup"
    fi
  else
    report INFO db-certs "certificate subjects not readable (mokutil --db / efi-readvar unavailable)"
    fix "$P_TOOLS" "$(install_cmd "$(pkg mokutil)")"
  fi
  if have mokutil && sbat=$(mokutil --list-sbat-revocations 2>/dev/null) && [ -n "$sbat" ]; then
    report INFO sbat-level "$(printf '%s' "$sbat" | tr '\n' ' ' | sed 's/ $//')"
  else
    report INFO sbat-level "SBAT revocation level not available (mokutil >= 0.6 needed)"
  fi
  report INFO dbx-updates "keep dbx/SBAT revocations current with the firmware update service"
  fix "$P_OTHER" "fwupdmgr get-updates   # dbx updates appear as 'UEFI dbx'"
  return 0
}

# --- shim / MOK -----------------------------------------------------------------------------
SHIM="" ENROLLED=unknown
detect_esp() {
  [ -z "$ESP" ] || { printf '%s\n' "$ESP"; return; }
  if have bootctl; then
    p=$(bootctl --print-esp-path 2>/dev/null || true)
    [ -z "$p" ] || { printf '%s\n' "$p"; return; }
  fi
  if have findmnt; then
    for d in /boot/efi /efi /boot; do
      t=$(findmnt -n -o FSTYPE --mountpoint "$d" 2>/dev/null || true)
      [ "$t" = vfat ] && { printf '%s\n' "$d"; return; }
    done
  fi
  return 0
}
# enroll_fix: the FIX lines that queue the certificate for MOK enrollment
enroll_fix() {
  fix "$P_ENROLL" "${SUDO}mokutil --import ${C_DER_SHOWN:-CERT.der}   # or: $SIGN_SHOWN enroll --cert ${C_DER_SHOWN:-CERT.der} --yes"
  fix "$P_ENROLL" "choose a one-time password; reboot; MokManager: Enroll MOK -> View key -> Continue -> Yes -> password -> Reboot"
}
# boot_label LINE: label of an "efibootmgr -v" BootXXXX line (the device path
# follows after a tab on new versions, after a space on old ones)
boot_label() {
  printf '%s\n' "$1" | sed "s/^Boot[0-9A-Fa-f]*\*\{0,1\} *//; s/$TAB.*//" |
    sed 's/ *HD(.*//; s/ *PciRoot(.*//; s/ *VenHw(.*//; s/ *VenMedia(.*//; s/ *BBS(.*//; s/ *FvVol(.*//; s/ *$//'
}
# mok_test DER: enrolled / not / pending / unknown
mok_test() {
  r=$(mokutil --test-key "$1" 2>/dev/null || true)
  case "$r" in
    *"already enrolled"*) echo enrolled ;;
    *"already in the enrollment request"*) echo pending ;;
    *"not enrolled"*) echo not ;;
    *) echo unknown ;;
  esac
}
check_shim() {
  section shim
  [ "$UEFI" = 1 ] || [ -d /sys/firmware/efi ] || { report SKIP shim "not a UEFI boot"; return 0; }
  esp=$(detect_esp)
  if [ -z "$esp" ] && ! have bootctl && ! have findmnt; then
    report INFO esp "not detected (no bootctl or findmnt): pass --esp DIR"
  elif [ -z "$esp" ]; then
    report WARN esp "EFI system partition not found (pass --esp DIR)"
    fix "$P_OTHER" "findmnt -t vfat   # then: $PROG --esp <mount point>"
  elif [ -r "$esp" ] && [ -x "$esp" ]; then
    report PASS esp "$esp"
    found=$(find "$esp" -maxdepth 4 -type f \( -iname 'shim*.efi' -o -iname 'grub*.efi' -o -iname 'mm*.efi' \
      -o -iname 'systemd-boot*.efi' \) 2>/dev/null | sort || true)
    shims=$(printf '%s\n' "$found" | grep -i '/shim[a-z0-9]*\.efi$' || true)
    if [ -n "$shims" ]; then
      report PASS shim-binary "$(printf '%s\n' "$shims" | head -1)"
      SHIM=yes
    else
      report WARN shim-binary "no shimx64.efi/shimaa64.efi under $esp (direct or own-keys boot?)"
      case "$FAMILY" in fedora) sp=shim-x64 ;; debian) sp=shim-signed ;; *) sp=shim ;; esac
      fix "$P_INSTALL" "$(install_cmd "$sp")   # or use sbctl own keys (Section 15.5.2)"
    fi
    printf '%s\n' "$found" | grep -v '^$' | while IFS= read -r f; do note "ESP: ${f#"$esp"}"; done
    uki=$(find "$esp/EFI/Linux" -maxdepth 1 -iname '*.efi' 2>/dev/null | head -5 || true)
    [ -z "$uki" ] || report INFO uki-on-esp "$(printf '%s' "$uki" | tr '\n' ' ')"
  else
    report INFO esp "$esp (not readable as uid $UID_NOW: run as root to list its files)"
  fi
  if have efibootmgr && eb=$(efibootmgr -v 2>/dev/null); then
    cur=$(printf '%s\n' "$eb" | sed -n 's/^BootCurrent: *//p')
    line=""; [ -z "$cur" ] || line=$(printf '%s\n' "$eb" | grep "^Boot$cur" | head -1 || true)
    path=$(printf '%s\n' "$line" | sed -n 's/.*File(\([^)]*\)).*/\1/p')
    label=$(boot_label "$line")
    case "$path" in
      *[Ss][Hh][Ii][Mm]*) report PASS boot-entry "booted via shim: Boot$cur '$label' $path"; SHIM=yes ;;
      "") report INFO boot-entry "BootCurrent=$cur ($label): no file path" ;;
      *) report INFO boot-entry "booted Boot$cur '$label' $path (not shim)"; [ -n "$SHIM" ] || SHIM=no ;;
    esac
    printf '%s\n' "$eb" | grep -i 'shim' > "$TMP/eb" || true
    while IFS= read -r l; do
      note "$(printf '%s' "$l" | sed 's/^\(Boot[0-9A-Fa-f]*\).*/\1/') '$(boot_label "$l")' $(printf '%s' "$l" | sed -n 's/.*File(\([^)]*\)).*/\1/p')"
    done < "$TMP/eb"
  else
    report INFO boot-entry "efibootmgr unavailable or no access to the boot entries"
  fi
  # shim validation: MokSBStateRT only exists when validation is disabled
  if [ -e "$EFIVARS/MokSBStateRT-$EFI_SHIM" ] ||
     { have mokutil && mokutil --sb-state 2>/dev/null | grep -qi 'validation is disabled'; }; then
    report WARN shim-validation "disabled in shim (mokutil --disable-validation): shim boots anything"
    fix "$P_REBOOT" "${SUDO}mokutil --enable-validation   # confirm in MokManager at the next boot"
  elif have mokutil || [ -e "$EFIVARS/MokListRT-$EFI_SHIM" ]; then
    report PASS shim-validation "enabled (no MokSBStateRT variable)"
  else
    report INFO shim-validation "unknown (no shim variables, no mokutil)"
  fi
  trusted=$(efivar_byte MokListTrustedRT "$EFI_SHIM")
  if [ "$trusted" = 1 ]; then
    report PASS mok-trusted "MokListTrustedRT=1: MOK keys go to .machine (trusted for modules if CONFIG_INTEGRITY_MACHINE_KEYRING=y)"
  elif [ -e "$EFIVARS/MokListRT-$EFI_SHIM" ]; then
    report WARN mok-trusted "MokListTrustedRT not set: MOK keys only reach .platform (kexec), not module verification"
    fix "$P_ENROLL" "${SUDO}mokutil --trust-mok   # confirm in MokManager at the next boot"
  fi
  have mokutil || { report INFO mok-list "mokutil not installed"; fix "$P_TOOLS" "$(install_cmd "$(pkg mokutil)")"; return 0; }
  enr=$(mokutil --list-enrolled 2>/dev/null || true)
  n=$(printf '%s\n' "$enr" | grep -c 'Subject:' || true)
  report INFO mok-list "$n enrolled MOK certificate(s)"
  printf '%s\n' "$enr" | awk '/SHA1 Fingerprint:/{fp=$3} /Subject:/{sub(/^.*Subject: */,""); s=$0; sub(/^.*CN *= */,"",s); print "MOK: " s " (SHA1 " fp ")"}' |
    while IFS= read -r l; do note "$l"; done
  new=$(mokutil --list-new 2>/dev/null | grep 'Subject:' | sed 's/.*CN *= *//' || true)
  if [ -n "$new" ]; then
    report WARN mok-pending "enrollment request pending: $(printf '%s' "$new" | tr '\n' ',' | sed 's/,$//')"
    fix "$P_REBOOT" "reboot; in MokManager: Enroll MOK -> View key -> Continue -> Yes -> one-time password -> Reboot"
  else
    report PASS mok-pending "no pending enrollment request"
  fi
  if [ -n "${C_DER:-}" ]; then
    ENROLLED=$(mok_test "$C_DER")
    case "$ENROLLED" in
      enrolled) report PASS cert-enrolled "$CERT_SHOWN is enrolled in MOK" ;;
      pending)  report WARN cert-enrolled "$CERT_SHOWN is queued for enrollment: confirm it in MokManager at the next boot"
                fix "$P_REBOOT" "reboot; in MokManager: Enroll MOK -> View key (check the CN) -> Continue -> Yes -> password" ;;
      not)      if [ "$SB" = 1 ] && [ "$SHIM" != no ]; then sev=FAIL; else sev=WARN; fi
                report "$sev" cert-enrolled "$CERT_SHOWN is NOT enrolled: shim will refuse images signed with it"
                enroll_fix ;;
      *)        report INFO cert-enrolled "mokutil --test-key gave no answer for $CERT_SHOWN" ;;
    esac
  elif [ "$KEY_SET" = 1 ]; then
    report SKIP cert-enrolled "no readable certificate to test"
  fi
  # DKMS / akmods MOK (locations differ per distribution and dkms version)
  dk=""
  for c in /var/lib/dkms/mok.pub /var/lib/shim-signed/mok/MOK.der /etc/pki/akmods/certs/public_key.der; do
    [ -r "$c" ] && { dk=$c; break; }
  done
  if [ -n "$dk" ]; then
    case "$(mok_test "$dk")" in
      enrolled) report PASS dkms-mok "$dk is enrolled (DKMS/akmods modules will load)" ;;
      pending)  report WARN dkms-mok "$dk is queued: confirm in MokManager at the next boot"
                fix "$P_REBOOT" "reboot and confirm the request in MokManager" ;;
      not)      report WARN dkms-mok "$dk exists but is not enrolled: DKMS modules will be refused under lockdown"
                fix "$P_ENROLL" "${SUDO}mokutil --import $dk   # Ubuntu: sudo update-secureboot-policy --enroll-key" ;;
      *)        report INFO dkms-mok "$dk (enrollment state unknown)" ;;
    esac
  else
    report INFO dkms-mok "no DKMS/akmods MOK found (/var/lib/dkms/mok.pub, /var/lib/shim-signed/mok/MOK.der, /etc/pki/akmods/certs/public_key.der)"
  fi
  return 0
}

# --- running kernel -------------------------------------------------------------------------
# Kconfig symbols verified in the Linux 7.3.7 tree; anything else is reported
# as "not in mainline" (distribution patches such as LOCK_DOWN_IN_SECURE_BOOT).
MAINLINE_SYMS=" MODULE_SIG MODULE_SIG_FORCE MODULE_SIG_ALL MODULE_SIG_FORMAT MODULE_SIG_HASH MODULE_SIG_KEY
 MODULE_SIG_SHA256 MODULE_SIG_SHA384 MODULE_SIG_SHA512 MODULE_SIG_SHA3_256 MODULE_SIG_SHA3_384 MODULE_SIG_SHA3_512
 MODULE_SIG_KEY_TYPE_RSA MODULE_SIG_KEY_TYPE_ECDSA MODULE_SIG_KEY_TYPE_MLDSA_44 MODULE_SIG_KEY_TYPE_MLDSA_65
 MODULE_SIG_KEY_TYPE_MLDSA_87 SECURITY_LOCKDOWN_LSM SECURITY_LOCKDOWN_LSM_EARLY LOCK_DOWN_KERNEL_FORCE_NONE
 LOCK_DOWN_KERNEL_FORCE_INTEGRITY LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY EFI_STUB LOAD_UEFI_KEYS
 INTEGRITY_PLATFORM_KEYRING INTEGRITY_MACHINE_KEYRING INTEGRITY_CA_MACHINE_KEYRING INTEGRITY_CA_MACHINE_KEYRING_MAX
 INTEGRITY_TRUSTED_KEYRING
 SYSTEM_TRUSTED_KEYRING SYSTEM_TRUSTED_KEYS SECONDARY_TRUSTED_KEYRING SYSTEM_BLACKLIST_KEYRING SYSTEM_REVOCATION_LIST
 SYSTEM_REVOCATION_KEYS KEXEC_SIG KEXEC_SIG_FORCE KEXEC_BZIMAGE_VERIFY_SIG KEXEC_IMAGE_VERIFY_SIG IMA_ARCH_POLICY "
# shellcheck disable=SC2086,SC2116  # one line, single spaces, for the " SYM " matching below
MAINLINE_SYMS=" $(echo $MAINLINE_SYMS) "
cfgval() { # cfgval FILE SYMBOL -> value (y, m, "str") or empty
  sed -n "s/^CONFIG_$2=//p" "$1" | head -1
}
# config_checks FILE ORIGIN: the Secure Boot related options of a .config
cfix() { CFG_CHANGED=1; fix "$P_MODULES" "$1"; }
config_checks() {
  f=$1 origin=$2 scfg="${BUILD_SRC:-<linux-src>}/scripts/config --file $3"
  y() { [ "$(cfgval "$f" "$1")" = y ]; }
  sev_cfg=WARN; [ "$SECTION" = build ] && sev_cfg=FAIL
  if y MODULE_SIG; then report PASS MODULE_SIG "y ($origin)"
  else report "$sev_cfg" MODULE_SIG "not set: module signatures are not checked"; cfix "$scfg -e MODULE_SIG && make olddefconfig"; fi
  lsm=0; y SECURITY_LOCKDOWN_LSM && lsm=1
  if y MODULE_SIG_FORCE; then report PASS MODULE_SIG_FORCE "y: unsigned modules are refused"
  elif [ "$lsm" = 1 ]; then report INFO MODULE_SIG_FORCE "n: permissive; lockdown or module.sig_enforce=1 enforces signatures"
  else report WARN MODULE_SIG_FORCE "n and no lockdown LSM: unsigned modules load (taint E)"
       cfix "$scfg -e MODULE_SIG_FORCE   # or boot with module.sig_enforce=1"; fi
  if y MODULE_SIG_ALL; then report PASS MODULE_SIG_ALL "y: modules_install signs every module"
  else report WARN MODULE_SIG_ALL "not set: modules_install does not sign"
       cfix "$scfg -e MODULE_SIG_ALL   # or: $SIGN_SHOWN modules --build DIR --key K --cert C STAGING"; fi
  h=$(sed -n 's/^CONFIG_MODULE_SIG_\(SHA[0-9_]*\)=y$/\1/p' "$f" | head -1)
  case " $MAINLINE_SYMS " in
    *" MODULE_SIG_$h "*) report PASS MODULE_SIG_HASH "$h ($(cfgval "$f" MODULE_SIG_HASH))" ;;
    *) if [ -n "$h" ]; then report WARN MODULE_SIG_HASH "$h is not in mainline 7.3.7 (SHA-1/SHA-224 were removed)"
       else report WARN MODULE_SIG_HASH "no MODULE_SIG_SHA* selected"; fi
       cfix "$scfg -e MODULE_SIG_SHA512" ;;
  esac
  if [ "$lsm" = 1 ]; then report PASS SECURITY_LOCKDOWN_LSM "y"
  else report WARN SECURITY_LOCKDOWN_LSM "not set: no lockdown, root can bypass module signing (/dev/mem, kexec)"
       cfix "$scfg -e SECURITY_LOCKDOWN_LSM -e SECURITY_LOCKDOWN_LSM_EARLY"; fi
  if y SECURITY_LOCKDOWN_LSM_EARLY; then report PASS SECURITY_LOCKDOWN_LSM_EARLY "y"
  elif [ "$lsm" = 1 ]; then report WARN SECURITY_LOCKDOWN_LSM_EARLY "not set: early boot parameters are not covered"
       cfix "$scfg -e SECURITY_LOCKDOWN_LSM_EARLY"; fi
  for m in NONE INTEGRITY CONFIDENTIALITY; do
    y "LOCK_DOWN_KERNEL_FORCE_$m" && report INFO LOCK_DOWN_KERNEL_FORCE "$m$( [ "$m" = NONE ] && echo ' (default; lockdown= on the command line or a distro patch decides)')"
  done
  # distribution-only lockdown symbols, and any other unknown symbol of the family
  # (read from a file, not a pipe: report must run in this shell to count)
  grep -E '^CONFIG_(LOCK_DOWN_[A-Z_]*|MODULE_SIG_[A-Z0-9_]*|INTEGRITY_[A-Z_]*KEYRING[A-Z_]*|KEXEC_[A-Z_]*SIG[A-Z_]*)=' "$f" 2>/dev/null |
    sed 's/^CONFIG_\([A-Z0-9_]*\)=\(.*\)/\1 \2/' > "$TMP/syms" || true
  while read -r s v; do
      case "$MAINLINE_SYMS" in *" $s "*) continue ;; esac
      report INFO "$s" "=$v: not in mainline 7.3.7 (distribution patch)"
      case "$s" in LOCK_DOWN_IN_*SECURE_BOOT)
        note "a kernel.org build loses it (olddefconfig drops it): add lockdown=integrity to the command line"
        fix "$P_INSTALL" "add lockdown=integrity to GRUB_CMDLINE_LINUX (or -e LOCK_DOWN_KERNEL_FORCE_INTEGRITY)" ;;
      esac
    done < "$TMP/syms"
  if y EFI_STUB; then report PASS EFI_STUB "y: the image is a PE/COFF binary sbsign can sign"
  else report FAIL EFI_STUB "not set: the image cannot carry an Authenticode signature"; cfix "$scfg -e EFI -e EFI_STUB"; fi
  if y INTEGRITY_PLATFORM_KEYRING; then report PASS INTEGRITY_PLATFORM_KEYRING "y: UEFI db (and MOK without .machine) loaded into .platform"
  else report WARN INTEGRITY_PLATFORM_KEYRING "not set: UEFI db/MOK keys are not loaded at all"
       cfix "$scfg -e INTEGRITY -e INTEGRITY_SIGNATURE -e INTEGRITY_ASYMMETRIC_KEYS -e SYSTEM_BLACKLIST_KEYRING -e INTEGRITY_PLATFORM_KEYRING"; fi
  for s in LOAD_UEFI_KEYS SECONDARY_TRUSTED_KEYRING; do
    if y "$s"; then report PASS "$s" "y"
    else report WARN "$s" "not set"; cfix "$scfg -e $s"; fi
  done
  if y INTEGRITY_MACHINE_KEYRING; then report PASS INTEGRITY_MACHINE_KEYRING "y: MOK keys reach .machine (linked into .secondary_trusted_keys)"
  else report WARN INTEGRITY_MACHINE_KEYRING "not set: MOK keys only reach .platform; modules signed with a MOK key are refused unless the key is built in"
       cfix "$scfg -e INTEGRITY_MACHINE_KEYRING   # needs SECONDARY_TRUSTED_KEYRING, LOAD_UEFI_KEYS, SYSTEM_BLACKLIST_KEYRING"; fi
  if y INTEGRITY_CA_MACHINE_KEYRING; then
    report WARN INTEGRITY_CA_MACHINE_KEYRING "y: only CA MOK keys enter .machine; a CA:FALSE signing key ends up in .platform"
    cfix "$scfg -d INTEGRITY_CA_MACHINE_KEYRING   # or build your key in (MODULE_SIG_KEY)"
  fi
  for s in SYSTEM_TRUSTED_KEYS SYSTEM_REVOCATION_KEYS; do
    v=$(cfgval "$f" "$s" | sed 's/^"//; s/"$//')
    [ -n "$v" ] || { [ "$s" = SYSTEM_TRUSTED_KEYS ] && report INFO "$s" '"" (no extra built-in certificates)'; continue; }
    if [ "$SECTION" = build ]; then
      ok=0; for b in "$v" "$(dirname "$3")/$v" "$(dirname "$3")/source/$v"; do if [ -r "$b" ]; then ok=1; fi; done
      if [ "$ok" = 1 ]; then report PASS "$s" "\"$v\" exists"
      else report FAIL "$s" "\"$v\" does not exist: the build stops at certs/ (distribution path?)"
           cfix "$scfg --set-str $s \"\""; fi
    else
      report INFO "$s" "\"$v\" (distribution path: clear it when you seed a build from this config)"
      fix "$P_MODULES" "<linux-src>/scripts/config --file <build>/.config --set-str $s \"\""
    fi
  done
  if y KEXEC_SIG; then report PASS KEXEC_SIG "y: kexec_file_load verifies images (kdump under lockdown)"
  elif y KEXEC_FILE; then report WARN KEXEC_SIG "not set: kexec/kdump will be refused under lockdown"; cfix "$scfg -e KEXEC_SIG"
  else report INFO KEXEC_SIG "not set (no KEXEC_FILE)"; fi
  y KEXEC_SIG_FORCE && report INFO KEXEC_SIG_FORCE "y: unsigned kexec images always refused"
  y KEXEC_BZIMAGE_VERIFY_SIG && report PASS KEXEC_BZIMAGE_VERIFY_SIG "y"
  if y IMA_ARCH_POLICY; then report INFO IMA_ARCH_POLICY "y: under Secure Boot IMA measures kexec images and modules (and appraises them when KEXEC_SIG/MODULE_SIG are off)"
  else report INFO IMA_ARCH_POLICY "not set"; fi
  return 0
}

TAINT_TABLE='0 P proprietary module
1 F module force loaded
2 S out-of-specification system
3 R module force unloaded
4 M machine check
5 B bad page
6 U userspace taint
7 D kernel died (oops/BUG)
8 A ACPI table overridden
9 W kernel warning
10 C staging driver
11 I firmware workaround
12 O out-of-tree module
13 E unsigned module
14 L soft lockup
15 K live patched
16 X distribution taint
17 T randstruct build
18 N test run'
check_kernel() {
  section kernel
  report INFO release "$(uname -r)"
  if [ -r /sys/kernel/security/lockdown ]; then
    ld=$(cat /sys/kernel/security/lockdown)
    mode=$(printf '%s' "$ld" | sed -n 's/.*\[\([a-z]*\)\].*/\1/p')
    case "$mode" in
      integrity|confidentiality) report PASS lockdown "$ld" ;;
      none) if [ "$SB" = 1 ]; then sev=WARN; else sev=INFO; fi
            report "$sev" lockdown "$ld (not locked down)"
            fix "$P_INSTALL" "add lockdown=integrity to the kernel command line (a kernel.org build has no Secure Boot auto-lockdown)" ;;
      *) report INFO lockdown "$ld" ;;
    esac
  else
    report INFO lockdown "/sys/kernel/security/lockdown missing (no lockdown LSM, or securityfs not mounted)"
  fi
  se=$(cat /sys/module/module/parameters/sig_enforce 2>/dev/null || true)
  case "$se" in
    Y) report PASS sig_enforce "Y: unsigned modules are refused" ;;
    N) report WARN sig_enforce "N: unsigned modules load and taint the kernel (E)"
       fix "$P_INSTALL" "add module.sig_enforce=1 (or lockdown=integrity) to the command line" ;;
    *) report INFO sig_enforce "not available (CONFIG_MODULE_SIG not set?)" ;;
  esac
  t=$(cat /proc/sys/kernel/tainted 2>/dev/null || echo "")
  if [ "$t" = 0 ]; then report PASS taint "0"
  elif [ -n "$t" ]; then
    letters=$(printf '%s\n' "$TAINT_TABLE" | while read -r b l d; do
      if [ $(( (t >> b) & 1 )) = 1 ]; then printf '%s(%s) ' "$l" "$d"; fi; done | sed 's/ $//')
    if [ $(( (t >> 13) & 1 )) = 1 ]; then
      report WARN taint "$t: $letters"
      fix "$P_MODULES" "sign the out-of-tree modules: $SIGN_SHOWN modules --build DIR --key K --cert C MODDIR (or DKMS with the MOK)"
    else
      report INFO taint "$t: $letters"
    fi
    for m in /sys/module/*/taint; do
      tt=$(cat "$m" 2>/dev/null || true)
      case "$tt" in *E*|*O*) mm=${m%/taint}; note "${mm##*/}: $tt" ;; esac
    done
  fi
  # keyrings
  kr=$(grep -E ' keyring +\.(builtin_trusted_keys|secondary_trusted_keys|platform|machine|blacklist)' /proc/keys 2>/dev/null || true)
  if [ -n "$kr" ]; then
    report PASS keyrings "$(printf '%s\n' "$kr" | awk '{print $9 $10}' | tr '\n' ' ')"
  else
    report INFO keyrings ".builtin_trusted_keys/.secondary_trusted_keys/.machine/.platform not visible as uid $UID_NOW (root needed)"
    fix "$P_OTHER" "sudo keyctl show %:.builtin_trusted_keys; sudo keyctl list %:.machine; sudo keyctl list %:.platform"
  fi
  if have keyctl && [ "$UID_NOW" -eq 0 ]; then
    for k in .builtin_trusted_keys .secondary_trusted_keys .machine .platform; do
      c=$(keyctl list "%:$k" 2>/dev/null | grep -c 'asymmetric' || true)
      note "$k: $c key(s)"
    done
  fi
  cfg="" src=""
  if [ -r "/boot/config-$(uname -r)" ]; then cfg=/boot/config-$(uname -r) src=$cfg
  elif [ -r /proc/config.gz ]; then cfg=$TMP/running.config src=/proc/config.gz; gzip -dc /proc/config.gz > "$cfg"
  fi
  if [ -n "$cfg" ]; then config_checks "$cfg" "$src" "<build>/.config"
  else report INFO config "running config not found (/boot/config-$(uname -r), /proc/config.gz)"; fi
  return 0
}

# --- keys -----------------------------------------------------------------------------------
KEY_OK=0 C_DER="" C_PEM="" CERT_SHOWN="" C_DER_SHOWN=""
NEED_GENKEY=0 NEED_DER=0 NEED_CRT=0 NEED_PEMC=0 NEED_CHMOD="" NEED_CHMOD_DIR=""
prepare_cert() { # convert the resolved certificate to PEM and DER in $TMP
  C_DER="" C_PEM=""
  [ -n "$R_CERT" ] && [ -r "$R_CERT" ] || return 0
  cert_pem "$R_CERT" "$TMP/cert.pem" || return 0
  C_PEM=$TMP/cert.pem
  openssl x509 -in "$C_PEM" -outform DER -out "$TMP/cert.der" 2>/dev/null && C_DER=$TMP/cert.der
  CERT_SHOWN=$R_CERT C_DER_SHOWN=${R_DER:-$R_CERT}
  [ -n "$R_DER" ] || C_DER_SHOWN="${R_CERT%.*}.der"
}
key_perm_check() { # key_perm_check FILE LABEL
  p=$(perm_of "$1"); o=$(owner_of "$1")
  others=$(( 0$p & 7 )) group=$(( (0$p >> 3) & 7 ))
  if [ "$others" -ne 0 ]; then
    report FAIL "$2-mode" "$1 is mode $p (readable by everyone): treat the key as compromised if it was ever shared"
    fix "$P_KEYS" "chmod 600 $1"; NEED_CHMOD="$NEED_CHMOD $1"
  elif [ "$group" -ne 0 ]; then
    report WARN "$2-mode" "$1 is mode $p (group access)"
    fix "$P_KEYS" "chmod 600 $1"; NEED_CHMOD="$NEED_CHMOD $1"
  else
    report PASS "$2-mode" "$p, owner $o"
  fi
  if [ "$o" != "$(id -un)" ] && [ "$o" != root ]; then
    report WARN "$2-owner" "owned by $o, not by you or root"
    fix "$P_KEYS" "${SUDO}chown $(id -un) $1"
  fi
}
check_keys() {
  section keys
  if [ "$KEY_SET" = 0 ]; then
    report WARN key "no signing key given: cannot tell whether your kernel can be signed and trusted"
    fix "$P_KEYS" "$SIGN_SHOWN genkey --dir ~/keys/sb --cn \"$CN\"   # then re-run with --key-dir ~/keys/sb"
    return 0
  fi
  kd=${KEYDIR:-$(dirname "${R_KEY:-$R_CERT}")}
  if [ -z "$R_KEY" ] && [ -z "$R_CERT" ]; then
    report FAIL key "no key pair in $KEYDIR (signing.*, sb.*, MOK.*)"
    fix "$P_KEYS" "$SIGN_SHOWN genkey --dir $KEYDIR --cn \"$CN\""
    NEED_GENKEY=1
    return 0
  fi
  # private key
  if [ -z "$R_KEY" ]; then
    report WARN key "no private key found next to $R_CERT: you can check enrollment but not sign"
    fix "$P_KEYS" "point --key to the private key (it never leaves the signing machine)"
  elif [ ! -r "$R_KEY" ]; then
    report INFO key "$R_KEY not readable as uid $UID_NOW (root-owned key?): content checks skipped"
    key_perm_check "$R_KEY" key
  else
    report PASS key "$R_KEY"
    key_perm_check "$R_KEY" key
  fi
  # certificate
  if [ -z "$R_CERT" ]; then
    report FAIL cert "no certificate (.crt/.der) found for $R_KEY"
    fix "$P_KEYS" "openssl req -new -x509 -key $R_KEY -sha256 -days 3650 -subj \"/CN=$CN/\" -addext extendedKeyUsage=codeSigning -out ${R_KEY%.*}.crt"
    return 0
  fi
  prepare_cert
  if [ -z "$C_PEM" ]; then
    report FAIL cert "$R_CERT is not a readable X.509 certificate (PEM or DER)"
    fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir> --cn \"$CN\""
    return 0
  fi
  report PASS cert "$R_CERT: $(openssl x509 -in "$C_PEM" -noout -subject | sed 's/^subject= *//')"
  note "serial $(openssl x509 -in "$C_PEM" -noout -serial | sed 's/.*=//'), SHA-256 $(cert_fp "$C_PEM")"
  if cert_is_der "$R_CERT"; then
    CRT_TARGET=${R_CERT%.*}.crt
    report WARN cert-pem "no PEM certificate ($CRT_TARGET): sbsign and sign-file want PEM"
    fix "$P_KEYS" "openssl x509 -inform DER -in $R_CERT -out $CRT_TARGET"; NEED_CRT=1
  fi
  # key / certificate match
  if [ -n "$R_KEY" ] && [ -r "$R_KEY" ]; then
    if openssl pkey -in "$R_KEY" -pubout -passin pass: -out "$TMP/key.pub" 2>/dev/null </dev/null; then
      openssl x509 -in "$C_PEM" -noout -pubkey > "$TMP/cert.pub" 2>/dev/null
      if cmp -s "$TMP/key.pub" "$TMP/cert.pub"; then
        report PASS key-match "private key matches the certificate"; KEY_OK=1
      else
        report FAIL key-match "private key does NOT match the certificate: signatures would not verify"
        fix "$P_KEYS" "use the matching pair, or generate a new one: $SIGN_SHOWN genkey --dir <new dir> --cn \"$CN\""
      fi
    else
      report INFO key-match "private key is encrypted or not a PEM key: match not checked"; KEY_OK=1
    fi
  fi
  # algorithm and size
  txt=$(openssl x509 -in "$C_PEM" -noout -text 2>/dev/null)
  alg=$(printf '%s\n' "$txt" | sed -n 's/^ *Public Key Algorithm: *//p' | head -1)
  bits=$(printf '%s\n' "$txt" | sed -n 's/^ *Public-Key: *(\([0-9]*\) bit).*/\1/p' | head -1)
  sigalg=$(printf '%s\n' "$txt" | sed -n 's/^ *Signature Algorithm: *//p' | head -1)
  case "$alg" in
    rsaEncryption)
      if [ "${bits:-0}" -lt 2048 ]; then report FAIL key-algo "RSA $bits: too weak"; fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir>   # RSA 4096"
      elif [ "$bits" -lt 3072 ]; then report PASS key-algo "RSA $bits (accepted by shim and the kernel; 3072/4096 for new keys)"
      else report PASS key-algo "RSA $bits"; fi ;;
    id-ecPublicKey)
      curve=$(printf '%s\n' "$txt" | sed -n 's/^ *NIST CURVE: *//p' | head -1)
      report WARN key-algo "EC ${curve:-$bits bit}: fine for module signing (P-384 with SHA-384+), but shim/MokManager builds may only verify RSA Authenticode signatures"
      fix "$P_KEYS" "for MOK/image signing prefer RSA: $SIGN_SHOWN genkey --dir <new dir>   # RSA 4096" ;;
    *) report WARN key-algo "${alg:-unknown} ($bits bit): unusual for Secure Boot (RSA expected)"
       fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir>   # RSA 4096" ;;
  esac
  case "$sigalg" in
    *sha1*|*SHA1*|*md5*) report WARN cert-sigalg "$sigalg: weak certificate signature hash"; fix "$P_KEYS" "regenerate with SHA-256 or stronger ($SIGN_SHOWN genkey)" ;;
    *) report PASS cert-sigalg "$sigalg" ;;
  esac
  # validity
  nb=$(openssl x509 -in "$C_PEM" -noout -startdate | sed 's/.*=//')
  na=$(openssl x509 -in "$C_PEM" -noout -enddate | sed 's/.*=//')
  nbs=$(date -d "$nb" +%s 2>/dev/null || echo "")
  if ! openssl x509 -in "$C_PEM" -noout -checkend 0 >/dev/null 2>&1; then
    report WARN validity "expired on $na"
    note "firmware and shim have no trusted clock and ignore dates; sbverify accepts it too. The kernel only"
    note "rejects signatures whose PKCS#7 signing time is outside the window: sign-file omits it except for ML-DSA."
    note "Renew anyway: signing policies, HSMs and auditors refuse expired certificates."
    fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir> --cn \"$CN\" --days 3650   # then enroll and re-sign"
  elif [ -n "$nbs" ] && [ "$nbs" -gt "$(date +%s)" ]; then
    report WARN validity "not valid before $nb (clock or certificate wrong)"
    fix "$P_KEYS" "check the system clock (timedatectl), or regenerate the certificate"
  elif ! openssl x509 -in "$C_PEM" -noout -checkend 2592000 >/dev/null 2>&1; then
    report WARN validity "expires within 30 days ($na)"
    fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir> --cn \"$CN\"   # enroll the new key before this one expires"
  else
    report PASS validity "$nb -> $na"
  fi
  # extensions
  eku=$(openssl x509 -in "$C_PEM" -noout -ext extendedKeyUsage 2>/dev/null | sed -n '2,$p' | tr -d '\n' | sed 's/^ *//')
  case "$eku" in
    *"Code Signing"*) report PASS eku "$eku" ;;
    "") report WARN eku "no extendedKeyUsage: add codeSigning to sign kernel images for shim (module-only keys can do without)"
        fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir>   # sets extendedKeyUsage=codeSigning" ;;
    *)  report WARN eku "$eku: codeSigning missing (needed for kernel images)"
        fix "$P_KEYS" "$SIGN_SHOWN genkey --dir <new dir>   # sets extendedKeyUsage=codeSigning" ;;
  esac
  case "$eku" in *1.3.6.1.4.1.2312.16.1.2*)
    note "module-signing EKU (1.3.6.1.4.1.2312.16.1.2) present: the key is marked for module signing" ;;
  esac
  bc=$(openssl x509 -in "$C_PEM" -noout -ext basicConstraints 2>/dev/null | sed -n '2,$p' | tr -d '\n' | sed 's/^ *//')
  case "$bc" in
    *CA:FALSE*) report PASS basic-constraints "$bc" ;;
    *CA:TRUE*) report WARN basic-constraints "$bc: a CA certificate is handled differently by .machine (INTEGRITY_CA_MACHINE_KEYRING)"
               fix "$P_KEYS" "use a leaf signing certificate: $SIGN_SHOWN genkey --dir <new dir>" ;;
    *) report INFO basic-constraints "absent (genkey sets critical,CA:FALSE)" ;;
  esac
  # DER copy
  if [ -n "$R_DER" ] && [ "$R_DER" != "$R_CERT" ]; then
    if [ "$(openssl x509 -inform DER -in "$R_DER" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')" = "$(cert_fp "$C_PEM")" ]; then
      report PASS cert-der "$R_DER matches the PEM certificate"
    else
      report FAIL cert-der "$R_DER does not match $R_CERT"
      fix "$P_KEYS" "openssl x509 -in $R_CERT -outform DER -out $R_DER.new   # check, then replace $R_DER (keep a copy)"
    fi
  elif [ -z "$R_DER" ]; then
    d=${R_CERT%.*}.der
    report WARN cert-der "no DER certificate: mokutil --import wants DER"
    fix "$P_KEYS" "openssl x509 -in $R_CERT -outform DER -out $d"; NEED_DER=1
    C_DER_SHOWN=$d
  else
    report PASS cert-der "$R_DER (DER)"
  fi
  # combined PEM for CONFIG_MODULE_SIG_KEY
  pc=${R_PEMC:-}
  [ -n "$pc" ] || [ -z "$R_KEY" ] || pc=${R_KEY%.*}.pem
  if [ -n "$pc" ] && [ -e "$pc" ]; then
    if [ ! -r "$pc" ]; then
      report INFO module-sig-key "$pc not readable as uid $UID_NOW"
    elif grep -q 'PRIVATE KEY' "$pc" && grep -q 'BEGIN CERTIFICATE' "$pc" &&
         [ "$(cert_fp "$pc")" = "$(cert_fp "$C_PEM")" ]; then
      report PASS module-sig-key "$pc (key + certificate) for CONFIG_MODULE_SIG_KEY"
      key_perm_check "$pc" module-sig-key
    else
      report FAIL module-sig-key "$pc is not key + matching certificate"
      fix "$P_KEYS" "(umask 077; cat $R_KEY $R_CERT > $pc.new)   # check, then replace $pc"
    fi
  elif [ -n "$R_KEY" ]; then
    report WARN module-sig-key "no combined PEM (key + certificate) for CONFIG_MODULE_SIG_KEY"
    fix "$P_KEYS" "(umask 077; cat $R_KEY $R_CERT > $pc)"; NEED_PEMC=1; R_PEMC=$pc
  fi
  # location
  kd=$(cd "$kd" 2>/dev/null && pwd || echo "$kd")
  if have git && git -C "$kd" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [ -n "$R_KEY" ] && git -C "$kd" check-ignore -q "$R_KEY" 2>/dev/null; then
      report INFO key-location "$kd is inside a git work tree, but the key is ignored"
    else
      report WARN key-location "$kd is inside a git work tree: the private key may get committed"
      fix "$P_KEYS" "move the keys out of the repository: install -d -m 0700 ~/keys/sb && mv $kd/* ~/keys/sb/"
    fi
  fi
  dp=$(perm_of "$kd")
  if [ -n "$dp" ] && [ $(( 0$dp & 2 )) -ne 0 ]; then
    report WARN key-dir "$kd is mode $dp (world-writable): anyone can replace the key"
    fix "$P_KEYS" "chmod 700 $kd"; NEED_CHMOD_DIR=$kd
  elif [ -n "$dp" ] && [ $(( 0$dp & 4 )) -ne 0 ]; then
    report WARN key-dir "$kd is mode $dp (world-readable directory)"
    fix "$P_KEYS" "chmod 700 $kd"; NEED_CHMOD_DIR=$kd
  elif [ -n "$dp" ]; then
    report PASS key-dir "$kd mode $dp"
  fi
  return 0
}

# --- image ----------------------------------------------------------------------------------
check_image() {
  section image
  if [ -z "$KERNEL" ]; then report SKIP image "no --kernel IMAGE or --running given"; return 0; fi
  if [ ! -e "$KERNEL" ]; then
    report FAIL image "$KERNEL does not exist"; fix "$P_INSTALL" "build the kernel, or pass the right --kernel path"; return 0
  fi
  if [ ! -r "$KERNEL" ]; then
    report WARN image "$KERNEL not readable as uid $UID_NOW (mode $(perm_of "$KERNEL")): signature not checked"
    fix "$P_OTHER" "sudo sh $0 --only image --kernel $KERNEL${R_CERT:+ --cert $R_CERT}"
    return 0
  fi
  ft=$(file -b "$KERNEL" 2>/dev/null || echo "?")
  # PE/COFF: "MZ" at 0, "PE\0\0" at the offset stored at 0x3c
  mz=$(od -An -c -N2 "$KERNEL" | tr -d ' ')
  off=$(od -An -tu4 -j60 -N4 "$KERNEL" 2>/dev/null | tr -d ' ')
  pe=""; [ -n "$off" ] && pe=$(od -An -c -j"$off" -N2 "$KERNEL" 2>/dev/null | tr -d ' ')
  if [ "$mz" = MZ ] && [ "$pe" = PE ]; then
    report PASS image-type "PE/COFF: $ft"
  else
    report FAIL image-type "not a PE/COFF image ($ft): needs CONFIG_EFI_STUB=y"
    fix "$P_MODULES" "<linux-src>/scripts/config --file <build>/.config -e EFI -e EFI_STUB, rebuild"
    return 0
  fi
  secs=""; uki=0
  if have objdump; then
    secs=$(objdump -h "$KERNEL" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {printf "%s ", $2}' | sed 's/ $//')
    case " $secs " in *" .linux "*) uki=1 ;; esac
  fi
  if [ "$uki" = 1 ]; then
    report INFO uki "Unified Kernel Image, sections: $secs"
    for s in .linux .initrd .cmdline .sbat; do
      case " $secs " in *" $s "*) ;; *) note "missing section $s" ;; esac
    done
  elif [ -n "$secs" ]; then
    report INFO pe-sections "$secs"
  fi
  case " $secs " in
    *" .sbat "*) report PASS sbat "SBAT metadata present" ;;
    *) report INFO sbat "no .sbat section: a UKI started directly by shim needs one (ukify adds it); a kernel loaded through GRUB's shim_lock usually does not, check your shim's policy"
       note "7.3.7 can embed one in the EFI stub: CONFIG_EFI_SBAT_FILE=\"<your sbat.csv>\" (the SBAT policy is the signer's, upstream defines none)" ;;
  esac
  have sbverify || { report WARN signature "sbverify not installed"; fix "$P_TOOLS" "$(install_cmd "$(pkg sbverify)")"; return 0; }
  list=$(sbverify --list "$KERNEL" 2>&1 || true)
  nsig=$(printf '%s\n' "$list" | grep -c '^signature [0-9]' || true)
  if [ "$nsig" -eq 0 ]; then
    if [ "$SB" = 0 ]; then sev=WARN; else sev=FAIL; fi
    report "$sev" signature "unsigned: shim/GRUB will stop with 'bad shim signature'"
    if [ -n "$R_KEY" ] && [ -n "$R_CERT" ]; then
      fix "$P_IMAGE" "$SIGN_SHOWN image --key $R_KEY --cert $R_CERT $KERNEL   # keeps $KERNEL.unsigned"
    else
      fix "$P_IMAGE" "$SIGN_SHOWN image --key ${R_KEY:-KEY} --cert ${R_CERT:-CERT} $KERNEL"
    fi
    NEED_SIGN_IMAGE=1
    return 0
  fi
  issuers=$(printf '%s\n' "$list" | sed -n '/image signature issuers:/,/image signature certificates:/s/^ *- *//p' | tr '\n' ';' | sed 's/;$//')
  if [ "$nsig" -gt 1 ]; then
    report WARN signature "$nsig signatures ($issuers): multiple signatures confuse some firmware"
    fix "$P_IMAGE" "sbattach --remove $KERNEL   # until sbverify --list shows no signature; then:"
    fix "$P_IMAGE" "$SIGN_SHOWN image --key ${R_KEY:-KEY} --cert ${R_CERT:-CERT} $KERNEL"
  else
    report PASS signature "1 signature, issuer $issuers"
  fi
  trusted=0
  if [ -n "$C_PEM" ]; then
    if sbverify --cert "$C_PEM" "$KERNEL" >/dev/null 2>&1; then
      report PASS verify-cert "signature verifies against $R_CERT"
      [ "$ENROLLED" = enrolled ] && trusted=1
    else
      report FAIL verify-cert "signature does NOT verify against $R_CERT"
      fix "$P_IMAGE" "re-sign: sbattach --remove $KERNEL; $SIGN_SHOWN image --key ${R_KEY:-KEY} --cert $R_CERT $KERNEL"
    fi
  fi
  # enrolled MOK certificates (the shim vendor certificate is listed there as well) and db
  if have mokutil; then
    mkdir -p "$TMP/mok" "$TMP/db"
    (cd "$TMP/mok" && mokutil --export >/dev/null 2>&1) || true
    (cd "$TMP/db" && mokutil --db --export >/dev/null 2>&1) || true
    hit=""
    for d in "$TMP"/mok/*.der "$TMP"/db/*.der; do
      [ -e "$d" ] || continue
      openssl x509 -inform DER -in "$d" -out "$d.pem" 2>/dev/null || continue
      if sbverify --cert "$d.pem" "$KERNEL" >/dev/null 2>&1; then
        hit="$(basename "$d" .der): $(openssl x509 -in "$d.pem" -noout -subject | sed 's/.*CN *= *//')"
        break
      fi
    done
    if [ -n "$hit" ]; then
      report PASS verify-trusted "verifies against enrolled $hit"
    elif ! ls "$TMP"/mok/*.der "$TMP"/db/*.der >/dev/null 2>&1; then
      report INFO verify-trusted "MOK/db certificates could not be exported (mokutil --export)"
    elif [ "$trusted" = 1 ]; then
      report PASS verify-trusted "verifies against $R_CERT, which is enrolled"
    else
      if [ "$SB" = 1 ]; then sev=FAIL; else sev=WARN; fi
      report "$sev" verify-trusted "no enrolled MOK or db certificate validates this image: it will not boot under Secure Boot"
      if [ "$ENROLLED" = pending ]; then
        fix "$P_REBOOT" "the certificate is queued: reboot and confirm it in MokManager"
      else
        enroll_fix
      fi
    fi
  else
    report INFO verify-trusted "mokutil not installed: enrolled certificates not checked"
    fix "$P_TOOLS" "$(install_cmd "$(pkg mokutil)")"
  fi
  return 0
}

# --- build directory ------------------------------------------------------------------------
BUILD_KEYPEM=""
check_build() {
  section build
  if [ -z "$BUILD" ]; then report SKIP build "no --build DIR given"; return 0; fi
  if [ ! -r "$BUILD/.config" ]; then
    report FAIL config "$BUILD/.config missing"; fix "$P_MODULES" "configure first: scripts/kernel-build.sh --out $BUILD --config-only"; return 0
  fi
  report INFO build "$BUILD ($(cat "$BUILD/include/config/kernel.release" 2>/dev/null || echo 'release unknown'))"
  BUILD_SRC=""; [ -d "$BUILD/source" ] && BUILD_SRC=$(cd "$BUILD/source" && pwd -P)
  BUILD_SRC_SHOWN=${BUILD_SRC:-<linux-src>}
  CFG_CHANGED=0
  config_checks "$BUILD/.config" "$BUILD/.config" "$BUILD/.config"
  sk=$(cfgval "$BUILD/.config" MODULE_SIG_KEY | sed 's/^"//; s/"$//')
  case "$sk" in
    "") report WARN MODULE_SIG_KEY "not set" ;;
    pkcs11:*) report INFO MODULE_SIG_KEY "$sk (PKCS#11 token: KBUILD_SIGN_PIN may be needed)" ;;
    *)
      case "$sk" in /*) skp=$sk ;; *) skp=$BUILD/$sk ;; esac
      if [ "$sk" = certs/signing_key.pem ]; then
        report WARN MODULE_SIG_KEY "default certs/signing_key.pem: a random per-build key"
        note "its certificate is built into .builtin_trusted_keys of THIS kernel only; it is not enrolled in MOK,"
        note "so out-of-tree/DKMS modules need this exact file to be signed later, and other kernels refuse them"
        note "trust model: modules are checked against .builtin_trusted_keys and .secondary_trusted_keys, which"
        note "links .machine (MOK keys) when INTEGRITY_MACHINE_KEYRING=y; .platform (db) is only used for kexec"
        if [ -n "$R_PEMC" ] || [ -n "$R_KEY" ]; then
          cfix "$BUILD_SRC_SHOWN/scripts/config --file $BUILD/.config --set-str MODULE_SIG_KEY $(abspath "${R_PEMC:-${R_KEY%.*}.pem}")"
          NEED_BUILDCFG=1
        else
          fix "$P_MODULES" "$SIGN_SHOWN genkey --dir ~/keys/sb; then --set-str MODULE_SIG_KEY ~/keys/sb/signing.pem"
        fi
      elif [ -r "$skp" ]; then
        report PASS MODULE_SIG_KEY "$sk exists"
      else
        report FAIL MODULE_SIG_KEY "$sk does not exist: modules_install cannot sign"
        cfix "$BUILD_SRC_SHOWN/scripts/config --file $BUILD/.config --set-str MODULE_SIG_KEY <your signing.pem>"
      fi
      [ -r "$skp" ] && BUILD_KEYPEM=$skp ;;
  esac
  if [ -n "$C_PEM" ]; then
    inb=0
    [ -n "$BUILD_KEYPEM" ] && [ "$(cert_fp "$BUILD_KEYPEM")" = "$(cert_fp "$C_PEM")" ] && inb=1
    tk=$(cfgval "$BUILD/.config" SYSTEM_TRUSTED_KEYS | sed 's/^"//; s/"$//')
    if [ "$inb" = 0 ] && [ -n "$tk" ]; then
      case "$tk" in /*) tkp=$tk ;; *) tkp=$BUILD/$tk ;; esac
      if [ -r "$tkp" ]; then
        fp=$(cert_fp "$C_PEM")
        # split the bundle and compare each certificate
        awk -v d="$TMP/tk" '/BEGIN CERT/{n++} n{print > (d n ".pem")}' "$tkp"
        for c in "$TMP"/tk*.pem; do [ -e "$c" ] && [ "$(cert_fp "$c")" = "$fp" ] && inb=2; done
      fi
    fi
    case "$inb" in
      1) report PASS cert-built-in "your certificate is MODULE_SIG_KEY: it lands in .builtin_trusted_keys" ;;
      2) report PASS cert-built-in "your certificate is in SYSTEM_TRUSTED_KEYS ($tk)" ;;
      *) report WARN cert-built-in "your certificate is not built in: modules signed with it load only via .machine (MOK + INTEGRITY_MACHINE_KEYRING)"
         note "alternative: add the certificate to a PEM bundle and --set-str SYSTEM_TRUSTED_KEYS <bundle>"
         cfix "$BUILD_SRC_SHOWN/scripts/config --file $BUILD/.config --set-str MODULE_SIG_KEY $(abspath "${R_PEMC:-${R_KEY%.*}.pem}")"
         NEED_BUILDCFG=1 ;;
    esac
  fi
  if [ "$CFG_CHANGED" = 1 ]; then
    report INFO apply-config "apply the scripts/config changes above, then resolve the dependencies"
    fix "$P_MODULES" "make -C $BUILD_SRC_SHOWN O=$BUILD olddefconfig   # then rebuild"
  fi
  if [ -e "$BUILD/certs/signing_key.pem" ]; then
    p=$(perm_of "$BUILD/certs/signing_key.pem")
    if [ $(( 0$p & 4 )) -ne 0 ]; then
      report WARN build-key "certs/signing_key.pem is mode $p (world-readable)"
      fix "$P_KEYS" "chmod 600 $BUILD/certs/signing_key.pem"
    else
      report INFO build-key "certs/signing_key.pem present (mode $p): private, never ship or commit it"
    fi
  fi
  return 0
}

# --- modules --------------------------------------------------------------------------------
# cms_signer MODULE: "signer<TAB>key id<TAB>hash" decoded with openssl from the
# appended PKCS#7/CMS blob (trailer: blob, 12-byte struct module_signature
# whose last 4 bytes are the big-endian blob length, 28-byte magic). Used
# when modinfo prints nothing: kmod built without OpenSSL, or kmod 29 with a
# subject-key-identifier signature (sign-file -k).
cms_signer() {
  # shellcheck disable=SC2046  # split the four byte values on purpose
  set -- "$1" $(tail -c 32 "$1" | head -c 4 | od -An -tu1)
  n=$(( ($2 << 24) + ($3 << 16) + ($4 << 8) + $5 ))
  tail -c $((n + 40)) "$1" | head -c "$n" > "$TMP/sig.p7"
  openssl cms -cmsout -print -inform DER -in "$TMP/sig.p7" 2>/dev/null | awk '
    /signerInfos:/ {si = 1}
    si && /issuer:/ && s == "" {sub(/^.*issuer: */, ""); s = $0; sub(/^.*CN *= */, "", s)}
    si && /serialNumber:/ && k == "" {
      sub(/^.*serialNumber: *(0x)?/, ""); x = toupper($0); if (length(x) % 2) x = "0" x
      for (i = 1; i <= length(x); i += 2) k = k (i > 1 ? ":" : "") substr(x, i, 2) }
    si && /d.subjectKeyIdentifier:/ {skid = 1; next}
    skid && /^ *[0-9a-f][0-9a-f][0-9a-f][0-9a-f] - / {
      x = substr($0, index($0, " - ") + 3, 47); gsub(/-/, " ", x); n = split(x, b, " ")
      for (i = 1; i <= n; i++) if (b[i] ~ /^[0-9a-f][0-9a-f]$/) k = k (k == "" ? "" : ":") toupper(b[i])
      next }
    skid {skid = 0; s = "(subject key id)"}
    si && /digestAlgorithm:/ {da = 1; next}
    da && /algorithm:/ && h == "" {h = $2; da = 0}
    END {if (k != "") printf "%s\t%s\t%s\n", (s == "" ? "?" : s), k, h; else print "(undecodable)\t\t"}'
}
check_modules() {
  section modules
  if [ -z "$MODULES" ]; then
    report SKIP modules "no --modules DIR given"
    [ -z "$BUILD" ] || fix "$P_OTHER" "make -C <linux-src> O=$BUILD INSTALL_MOD_PATH=/tmp/stage modules_install; then --modules /tmp/stage"
    return 0
  fi
  have modinfo || have openssl || { report WARN modules "neither modinfo (kmod) nor openssl installed"; fix "$P_TOOLS" "$(install_cmd "$(pkg modinfo)")"; return 0; }
  printf '~Module signature appended~\n' > "$TMP/magic"
  find "$MODULES" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) > "$TMP/mods" 2>/dev/null || true
  total=$(grep -c . "$TMP/mods" || true)
  if [ "$total" -eq 0 ]; then report WARN modules "no .ko files under $MODULES"; fix "$P_INSTALL" "make modules_install INSTALL_MOD_PATH=…"; return 0; fi
  : > "$TMP/sigs"; nsig=0 nuns=0 nbad=0
  m1=$TMP/m.ko
  while IFS= read -r f; do
    # decompress ourselves: kmod may be built without zlib/xz/zstd support
    case "$f" in
      *.ko.xz)  xz -dc "$f" > "$m1" 2>/dev/null ;;
      *.ko.zst) zstd -qdc "$f" > "$m1" 2>/dev/null ;;
      *.ko.gz)  gzip -dc "$f" > "$m1" 2>/dev/null ;;
      *)        m1=$f; true ;;
    esac || { nbad=$((nbad + 1)); m1=$TMP/m.ko; continue; }
    if tail -c 28 "$m1" | cmp -s - "$TMP/magic"; then
      nsig=$((nsig + 1))
      line=""
      have modinfo && line=$(modinfo "$m1" 2>/dev/null | awk '
        /^signer:/{sub(/^signer: */,""); s=$0} /^sig_key:/{sub(/^sig_key: */,""); k=$0}
        /^sig_hashalgo:/{sub(/^sig_hashalgo: */,""); h=$0}
        END{if (s != "") printf "%s\t%s\t%s\n", s, k, h}')
      [ -n "$line" ] || line=$(cms_signer "$m1")
      printf '%s\n' "$line" >> "$TMP/sigs"
    else
      nuns=$((nuns + 1)); [ "$nuns" -le 5 ] && printf '%s\n' "$f" >> "$TMP/unsigned"
    fi
    m1=$TMP/m.ko
  done < "$TMP/mods"
  report INFO modules "$total module(s) under $MODULES"
  if [ "$nbad" -gt 0 ]; then
    report WARN decompress "$nbad module(s) could not be decompressed"
    fix "$P_TOOLS" "$(install_cmd "$(pkg xz)" "$(pkg zstd)" "$(pkg gzip)")"
  fi
  if [ "$nuns" -gt 0 ]; then
    report FAIL unsigned "$nuns of $total module(s) unsigned: refused under lockdown or MODULE_SIG_FORCE"
    while IFS= read -r u; do note "e.g. $u"; done < "$TMP/unsigned"
    if [ -n "$BUILD" ] && [ -n "$R_KEY" ]; then
      fix "$P_MODULES" "$SIGN_SHOWN modules --build $BUILD --key $R_KEY --cert ${R_CERT} $MODULES"
    else
      fix "$P_MODULES" "$SIGN_SHOWN modules --build <build dir> --key K --cert C $MODULES   # or set MODULE_SIG_ALL and MODULE_SIG_KEY, then modules_install"
    fi
    NEED_SIGN_MODULES=1
  else
    report PASS signed "all $total module(s) carry a signature"
  fi
  [ "$nsig" -gt 0 ] || return 0
  sort "$TMP/sigs" | uniq -c | sort -rn > "$TMP/dist"
  report INFO signers "$(wc -l < "$TMP/dist" | tr -d ' ') distinct signer/key/hash combination(s)"
  while read -r c rest; do
    note "$c x $(printf '%s' "$rest" | awk -F'\t' '{printf "\"%s\" key %s %s", $1, ($2==""?"?":$2), $3}')"
  done < "$TMP/dist"
  if [ -n "$BUILD" ]; then
    hb=$(cfgval "$BUILD/.config" MODULE_SIG_HASH | tr -d '"')
    other=$(awk -F'\t' -v h="$hb" '$3!="" && $3!=h' "$TMP/sigs" | wc -l | tr -d ' ')
    if [ -n "$hb" ] && [ "$other" -gt 0 ]; then
      report WARN sig-hash "$other module(s) not signed with $hb (CONFIG_MODULE_SIG_HASH): 'unsupported crypto' unless that hash is built in"
      fix "$P_MODULES" "$SIGN_SHOWN modules --build $BUILD --key K --cert C --hash $hb $MODULES"
    fi
  fi
  # which certificate signed them: modinfo's sig_key is the certificate serial
  # number (sign-file default, issuer+serial); with sign-file -k it would be the
  # subject key identifier, which kmod 29 does not decode at all
  match_cert() { # match_cert PEM LABEL
    ser=$(openssl x509 -in "$1" -noout -serial 2>/dev/null | sed 's/.*=//' | hexnorm)
    ski=$(openssl x509 -in "$1" -noout -ext subjectKeyIdentifier 2>/dev/null | sed -n 2p | hexnorm)
    n=0
    while IFS="$TAB" read -r _ k _; do
      kk=$(printf '%s' "$k" | hexnorm)
      [ -n "$kk" ] && { [ "$kk" = "$ser" ] || [ "$kk" = "$ski" ]; } && n=$((n + 1))
    done < "$TMP/sigs"
    printf '%s\n' "$n"
  }
  if [ -n "$C_PEM" ]; then
    n=$(match_cert "$C_PEM")
    if [ "$n" -eq "$nsig" ]; then
      report PASS signer-match "all $nsig signed module(s) carry the key id of $R_CERT (serial number or subject key id)"
    else
      report WARN signer-match "$n of $nsig signed module(s) match $R_CERT; the others need another trusted key"
      fix "$P_MODULES" "$SIGN_SHOWN modules --build ${BUILD:-<build dir>} --key ${R_KEY:-K} --cert $R_CERT $MODULES   # replaces the old signatures"
      NEED_SIGN_MODULES=1
    fi
  fi
  if [ -n "$BUILD_KEYPEM" ]; then
    n=$(match_cert "$BUILD_KEYPEM")
    [ "$n" -eq 0 ] || report INFO signer-build-key "$n module(s) signed with the build's MODULE_SIG_KEY (trusted by that kernel via .builtin_trusted_keys)"
  fi
  return 0
}

# --- running everything ---------------------------------------------------------------------
run_checks() { # run_checks RECORD_FILE
  REC=$1; : > "$REC"
  SEQ=0 NPASS=0 NWARN=0 NFAIL=0 NINFO=0 NSKIP=0
  NEED_GENKEY=0 NEED_DER=0 NEED_CRT=0 NEED_PEMC=0 NEED_CHMOD="" NEED_CHMOD_DIR="" NEED_BUILDCFG=0
  NEED_SIGN_IMAGE=0 NEED_SIGN_MODULES=0 ENROLLED=unknown KEY_OK=0 SHIM="" UEFI=0 CRT_TARGET=""
  rm -f "$TMP"/unsigned "$TMP"/tk*.pem
  resolve_keys
  prepare_cert
  [ -n "$R_CERT" ] || CERT_SHOWN=""
  [ "$SILENT" = 1 ] || [ "$FORMAT" != text ] || [ "$QUIET" = 1 ] ||
    printf '%s%s %s%s on %s, kernel %s, %s family\n' "$C_BOLD" "$PROG" "$CMD" "$C_OFF" "$(uname -n)" "$(uname -r)" "$FAMILY"
  # firmware state is needed by the later sections even when not displayed
  if ! want firmware; then
    SB=$(efivar_byte SecureBoot "$EFI_GLOBAL"); [ -d /sys/firmware/efi ] && UEFI=1
  fi
  want tools && check_tools
  want firmware && check_firmware
  want shim && check_shim
  want kernel && check_kernel
  want keys && check_keys
  want image && check_image
  want build && check_build
  want modules && check_modules
  if [ "$NFAIL" -gt 0 ]; then VERDICT="NOT READY"
  elif [ "$NWARN" -gt 0 ] && [ "$STRICT" = 1 ]; then VERDICT="NOT READY"
  elif [ "$NWARN" -gt 0 ]; then VERDICT="READY WITH WARNINGS"
  else VERDICT=READY; fi
  return 0
}

summary() { # summary RECORD_FILE
  [ "$FORMAT" = text ] || return 0
  printf '\n%sSummary:%s %d PASS, %d WARN, %d FAIL, %d INFO, %d SKIP\n' "$C_BOLD" "$C_OFF" "$NPASS" "$NWARN" "$NFAIL" "$NINFO" "$NSKIP"
  case "$VERDICT" in
    READY) c=$C_PASS ;; "NOT READY") c=$C_FAIL ;; *) c=$C_WARN ;;
  esac
  printf '%sVerdict: %s%s%s\n' "$C_BOLD" "$c" "$VERDICT" "$C_OFF"
  # next steps: the FIX lines of WARN/FAIL checks, by priority, deduplicated
  awk -F'\t' '$1=="R" && ($3=="WARN" || $3=="FAIL" || $5=="apply-config") {bad[$2]=$4 "/" $5}
              $1=="F" && ($2 in bad) {print $3 "\t" $2 "\t" bad[$2] "\t" $4}' "$1" |
    sort -t "$TAB" -k1,1n -k2,2n -s > "$TMP/steps"
  [ -s "$TMP/steps" ] || return 0
  printf '\nNext steps (in order):\n'
  awk -F'\t' '
    { if (seen[$4]++) next
      if ($2 != last) { n++; printf "%2d. [%s]\n", n, $3; last = $2 }
      printf "      %s\n", $4 }
    END { printf "%2d. re-run this check (after the reboot, if a key was enrolled or a kernel installed)\n", n + 1 }' "$TMP/steps"
}

json() { # json RECORD_FILE
  awk -F'\t' -v verdict="$VERDICT" -v np="$NPASS" -v nw="$NWARN" -v nf="$NFAIL" -v ni="$NINFO" -v ns="$NSKIP" '
    function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, " ", s); return s }
    $1=="R" { n++; id[n]=$2; st[$2]=$3; sec[$2]=$4; ck[$2]=$5; dt[$2]=$6 }
    $1=="N" { dt[$2] = dt[$2] "\n" $3 }
    $1=="F" { fx[$2] = fx[$2] (fx[$2]==""?"":"\t") $4 }
    END {
      printf "[\n"
      for (i = 1; i <= n; i++) {
        k = id[i]; d = dt[k]; gsub(/\n/, "\\n", d)
        printf "  {\"section\": \"%s\", \"check\": \"%s\", \"status\": \"%s\", \"detail\": \"%s\", \"fix\": [", esc(sec[k]), esc(ck[k]), st[k], esc(d)
        m = split(fx[k], a, "\t")
        for (j = 1; j <= m; j++) printf "%s\"%s\"", (j > 1 ? ", " : ""), esc(a[j])
        printf "]},\n"
      }
      printf "  {\"section\": \"summary\", \"check\": \"verdict\", \"status\": \"%s\", \"detail\": \"%s: %d PASS, %d WARN, %d FAIL, %d INFO, %d SKIP\", \"fix\": []}\n]\n", \
        (verdict == "READY" ? "PASS" : (verdict == "NOT READY" ? "FAIL" : "WARN")), verdict, np, nw, nf, ni, ns
    }' "$1"
}

# --- fix ------------------------------------------------------------------------------------
ACTIONS=0
# act LEVEL DESCRIPTION COMMAND...: LEVEL user (needs --yes) or root (needs --yes and uid 0)
act() {
  level=$1 desc=$2; shift 2
  ACTIONS=$((ACTIONS + 1))
  printf '\n[%d] %s\n    $' "$ACTIONS" "$desc"
  for a in "$@"; do
    [ "$a" = "$SIGN" ] && a=$SIGN_SHOWN
    case "$a" in
      *[!A-Za-z0-9_./=:%+,@-]*|"") printf " '%s'" "$(printf '%s' "$a" | sed "s/'/'\\\\''/g")" ;;
      *) printf ' %s' "$a" ;;
    esac
  done
  printf '\n'
  if [ "$YES" = 0 ]; then echo "    (dry run: re-run with --yes)"; return 0; fi
  if [ "$level" = root ] && [ "$UID_NOW" -ne 0 ]; then echo "    (root action: run it yourself, or re-run this fix as root)"; return 0; fi
  if "$@"; then echo "    done"; else echo "    FAILED (exit $?)"; fi
}
writable() { [ -w "$1" ] && [ -w "$(dirname "$1")" ]; }
do_fix() {
  [ -x "$SIGN" ] || [ -r "$SIGN" ] || die "kernel-sign.sh not found next to $PROG"
  printf '%s%s fix%s (%s)\n' "$C_BOLD" "$PROG" "$C_OFF" "$( [ "$YES" = 1 ] && echo "applying user-level fixes$( [ "$UID_NOW" -eq 0 ] && echo ' and root actions')" || echo 'dry run')"
  printf '\n%s--- before ---%s\n' "$C_BOLD" "$C_OFF"
  QUIET_SAVE=$QUIET; QUIET=1
  run_checks "$TMP/before"
  echo; summary "$TMP/before" | sed -n "/^Summary/,/^Verdict/p"
  B_PASS=$NPASS B_WARN=$NWARN B_FAIL=$NFAIL B_VERDICT=$VERDICT
  printf '\n%s--- fixes ---%s\n' "$C_BOLD" "$C_OFF"
  # 1. key pair
  if [ "$NEED_GENKEY" = 1 ]; then
    [ -d "$KEYDIR" ] || act user "create the key directory, private to you" install -d -m 0700 "$KEYDIR"
    act user "generate a key pair in $KEYDIR" sh "$SIGN" genkey --dir "$KEYDIR" --cn "$CN"
    if [ "$YES" = 1 ]; then SILENT=1; run_checks "$TMP/mid"; SILENT=0
    else
      R_KEY=$KEYDIR/signing.key R_CERT=$KEYDIR/signing.crt R_DER=$KEYDIR/signing.der R_PEMC=$KEYDIR/signing.pem KEY_OK=1
      [ "$SB" != 1 ] || ENROLLED=not
      [ -z "$BUILD" ] || NEED_BUILDCFG=1
      [ -z "$KERNEL" ] || NEED_SIGN_IMAGE=1
      [ -z "$MODULES" ] || NEED_SIGN_MODULES=1
    fi
  fi
  if [ "$NEED_CRT" = 1 ] && [ ! -e "$CRT_TARGET" ]; then
    act user "create the PEM certificate from the DER one" openssl x509 -inform DER -in "$R_CERT" -out "$CRT_TARGET"
    R_CERT=$CRT_TARGET
  fi
  if [ "$NEED_DER" = 1 ] && [ ! -e "${R_CERT%.*}.der" ]; then
    act user "create the DER certificate for mokutil" openssl x509 -in "$R_CERT" -outform DER -out "${R_CERT%.*}.der"
    R_DER=${R_CERT%.*}.der
  fi
  if [ "$NEED_PEMC" = 1 ] && [ "$KEY_OK" = 1 ]; then
    # shellcheck disable=SC2016  # expanded by the inner shell
    act user "create the combined key + certificate PEM for CONFIG_MODULE_SIG_KEY" \
      sh -c 'umask 077 && [ ! -e "$3" ] && cat "$1" "$2" > "$3"' sh "$R_KEY" "$R_CERT" "$R_PEMC"
  elif [ "$NEED_PEMC" = 1 ]; then
    echo; echo "    (combined PEM not created: the key and certificate do not match)"
  fi
  if [ -n "$NEED_CHMOD_DIR" ] && [ "$(owner_of "$NEED_CHMOD_DIR")" = "$(id -un)" ]; then
    act user "make the key directory private" chmod 700 "$NEED_CHMOD_DIR"
  fi
  for f in $NEED_CHMOD; do
    if [ "$(owner_of "$f")" = "$(id -un)" ]; then act user "restrict the private key" chmod 600 "$f"
    else act root "restrict the private key" chmod 600 "$f"; fi
  done
  # 2. build configuration
  if [ -n "$BUILD" ] && [ -r "$BUILD/.config" ]; then
    src=""; [ -d "$BUILD/source" ] && src=$(cd "$BUILD/source" && pwd -P)
    [ -n "$src" ] || { [ -x "$BUILD/scripts/config" ] && src=$BUILD; }
    set --
    [ "$(cfgval "$BUILD/.config" MODULE_SIG)" = y ] || set -- "$@" -e MODULE_SIG
    [ "$(cfgval "$BUILD/.config" MODULE_SIG_ALL)" = y ] || set -- "$@" -e MODULE_SIG_ALL
    grep -q '^CONFIG_MODULE_SIG_SHA[0-9_]*=y' "$BUILD/.config" || set -- "$@" -e MODULE_SIG_SHA512
    # dependencies first: INTEGRITY_PLATFORM_KEYRING needs INTEGRITY_ASYMMETRIC_KEYS
    # (-> INTEGRITY_SIGNATURE -> INTEGRITY) and SYSTEM_BLACKLIST_KEYRING
    for s in EFI_STUB SECURITY SECURITY_LOCKDOWN_LSM SECURITY_LOCKDOWN_LSM_EARLY INTEGRITY INTEGRITY_SIGNATURE \
             INTEGRITY_ASYMMETRIC_KEYS SYSTEM_BLACKLIST_KEYRING INTEGRITY_PLATFORM_KEYRING LOAD_UEFI_KEYS \
             SECONDARY_TRUSTED_KEYRING INTEGRITY_MACHINE_KEYRING; do
      [ "$(cfgval "$BUILD/.config" "$s")" = y ] || set -- "$@" -e "$s"
    done
    for s in SYSTEM_TRUSTED_KEYS SYSTEM_REVOCATION_KEYS; do
      v=$(cfgval "$BUILD/.config" "$s" | sed 's/^"//; s/"$//')
      [ -z "$v" ] || [ -r "$v" ] || [ -r "$BUILD/$v" ] || [ -r "${src:-/nonexistent}/$v" ] || set -- "$@" --set-str "$s" ""
    done
    if [ "$NEED_BUILDCFG" = 1 ] && [ -n "$R_PEMC" ]; then set -- "$@" --set-str MODULE_SIG_KEY "$(abspath "$R_PEMC")"; fi
    if [ "$#" -gt 0 ]; then
      if [ -z "$src" ]; then
        echo; echo "    build: $BUILD has no 'source' link to the kernel tree; run by hand:"
        printf '      <linux-src>/scripts/config --file %s/.config' "$BUILD"; printf ' %s' "$@"; printf '\n'
      else
        act user "update the signing options in $BUILD/.config" "$src/scripts/config" --file "$BUILD/.config" "$@"
        act user "resolve dependencies (make olddefconfig)" make -s -C "$src" O="$(cd "$BUILD" && pwd)" olddefconfig
        echo "    note: MODULE_SIG_FORCE is left as is (Section 15.1: -e MODULE_SIG_FORCE for strict enforcement)"
      fi
    fi
  fi
  # 3. MOK enrollment
  if [ "$ENROLLED" = not ] && [ -n "$R_DER" ]; then
    if have sudo; then act root "queue the certificate for MOK enrollment" sh "$SIGN" enroll --cert "$R_DER" --yes
    else act root "queue the certificate for MOK enrollment" mokutil --import "$R_DER"; fi
    echo "    mokutil asks for a one-time password. At the next boot shim starts MokManager:"
    echo "    Enroll MOK -> View key (check the CN) -> Continue -> Yes -> password -> Reboot."
  elif [ "$ENROLLED" = pending ]; then
    echo; echo "    MOK: enrollment already queued; reboot and confirm it in MokManager"
  fi
  # 4. image
  if [ "$NEED_SIGN_IMAGE" = 1 ] && [ -n "$R_KEY" ] && [ -n "$R_CERT" ]; then
    lvl=root; writable "$KERNEL" && lvl=user
    act "$lvl" "sign the kernel image (keeps $KERNEL.unsigned)" sh "$SIGN" image --key "$R_KEY" --cert "$R_CERT" "$KERNEL"
  fi
  # 5. modules
  if [ "$NEED_SIGN_MODULES" = 1 ] && [ -n "$BUILD" ] && [ -n "$R_KEY" ] && [ -n "$R_CERT" ]; then
    lvl=root; [ -w "$MODULES" ] && lvl=user
    act "$lvl" "sign (or re-sign) every module under $MODULES" sh "$SIGN" modules --build "$BUILD" --key "$R_KEY" --cert "$R_CERT" "$MODULES"
  elif [ "$NEED_SIGN_MODULES" = 1 ]; then
    echo; echo "    modules: pass --build DIR (for scripts/sign-file) and a key to sign them"
  fi
  [ "$ACTIONS" -gt 0 ] || { echo; echo "    nothing this script can fix automatically; see the next steps below"; }
  if [ "$YES" = 0 ]; then
    QUIET=$QUIET_SAVE
    printf '\n(dry run: nothing was changed, so the checks were not run again; re-run with --yes)\n'
    [ "$VERDICT" != "NOT READY" ]; return
  fi
  printf '\n%s--- after ---%s\n' "$C_BOLD" "$C_OFF"
  run_checks "$TMP/after"
  QUIET=$QUIET_SAVE
  summary "$TMP/after"
  printf '\nBefore/after: PASS %d -> %d, WARN %d -> %d, FAIL %d -> %d; %s -> %s\n' \
    "$B_PASS" "$NPASS" "$B_WARN" "$NWARN" "$B_FAIL" "$NFAIL" "$B_VERDICT" "$VERDICT"
}

if [ "$CMD" = fix ]; then
  do_fix || exit 1
else
  run_checks "$TMP/rec"
  if [ "$FORMAT" = json ]; then json "$TMP/rec"; else summary "$TMP/rec"; fi
fi
[ "$VERDICT" != "NOT READY" ]
