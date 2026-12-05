#!/bin/sh
# kernel-sign.sh - signing helper for custom kernels: key generation,
# Secure Boot signature of the kernel image (or UKI), module signatures,
# MOK enrollment and verification.
#
# Usage:
#   kernel-sign.sh genkey  [--dir DIR] [--cn NAME] [--days N]
#   kernel-sign.sh image   --key KEY --cert CERT IMAGE [--output FILE]
#   kernel-sign.sh modules --build DIR --key KEY --cert CERT [--hash ALGO] MODDIR
#   kernel-sign.sh enroll  --cert CERT.der [--yes]
#   kernel-sign.sh verify  [--cert CERT] FILE...
#
# Commands:
#   genkey   create a signing key pair in DIR (default: ./keys):
#              signing.key   private key (PEM, mode 600) - keep it secret
#              signing.crt   certificate (PEM)  -> sbsign --cert
#              signing.der   certificate (DER)  -> mokutil --import
#              signing.pem   key + certificate  -> CONFIG_MODULE_SIG_KEY
#   image    sign a kernel image or UKI for UEFI Secure Boot with sbsign
#            (PE/COFF: x86 bzImage with EFI stub, arm64 Image with EFI stub,
#            UKI); verifies the result with sbverify
#   modules  sign every module (.ko, .ko.xz, .ko.zst, .ko.gz) under MODDIR with
#            the kernel's scripts/sign-file from the build directory DIR
#            (e.g. a staging INSTALL_MOD_PATH, or /lib/modules/<release>)
#   enroll   queue CERT for enrollment in the shim MOK list (mokutil --import);
#            confirm in MokManager at the next boot. Dry run without --yes.
#   verify   show the signatures of kernel images (sbverify) and modules
#            (modinfo signer/sig_key/sig_hashalgo)
#
# Options:
#   --dir DIR        genkey output directory (default: ./keys)
#   --cn NAME        certificate common name (default: "Custom kernel signing key")
#   --days N         certificate validity in days (default: 3650)
#   --key FILE       private key (PEM)
#   --cert FILE      certificate (PEM for sbsign/sign-file, DER for enroll)
#   --output FILE    signed image path (default: sign in place, keeping IMAGE.unsigned)
#   --build DIR      kernel build directory (contains scripts/sign-file)
#   --hash ALGO      module signature hash (default: sha512)
#   --yes            really run mokutil (enroll)
#   -h, --help       show this help
#
# Exit codes: 0 success, 1 failure, 2 usage error.
# Requirements: openssl; sbsigntools (image, verify); kmod (modinfo);
# mokutil (enroll); xz/zstd/gzip for compressed modules.

set -eu

PROG=kernel-sign.sh

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
need() { have "$1" || die "'$1' not found (install $2)"; }

[ "$#" -ge 1 ] || { usage; exit 2; }
CMD=$1; shift
case "$CMD" in
  genkey|image|modules|enroll|verify) ;;
  -h|--help) usage; exit 0 ;;
  *) die_usage "unknown command '$CMD'" ;;
esac

DIR=./keys CN="Custom kernel signing key" DAYS=3650 KEY="" CERT="" OUTPUT=""
BUILD="" HASH=sha512 YES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dir)    [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; DIR=$2; shift ;;
    --cn)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CN=$2; shift ;;
    --days)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; DAYS=$2; shift ;;
    --key)    [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; KEY=$2; shift ;;
    --cert)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; CERT=$2; shift ;;
    --output) [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; OUTPUT=$2; shift ;;
    --build)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BUILD=$2; shift ;;
    --hash)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; HASH=$2; shift ;;
    --yes)    YES=1 ;;
    -h|--help) usage; exit 0 ;;
    --)       shift; break ;;
    -*)       die_usage "unknown option '$1'" ;;
    *)        break ;;
  esac
  shift
done

need_keypair() {
  [ -n "$KEY" ] && [ -r "$KEY" ] || die_usage "--key FILE (readable private key) is required"
  [ -n "$CERT" ] && [ -r "$CERT" ] || die_usage "--cert FILE (readable certificate) is required"
}

# --- genkey ---------------------------------------------------------------------
cmd_genkey() {
  need openssl openssl
  case "$DAYS" in ''|*[!0-9]*) die_usage "--days must be a number" ;; esac
  mkdir -p "$DIR"
  [ ! -e "$DIR/signing.key" ] || die "$DIR/signing.key already exists (refusing to overwrite a key)"
  cfg=$(mktemp)
  # Extensions follow the kernel's certs/default_x509.genkey: digital signature,
  # code signing; no CA. Accepted by shim/MokManager and by the module loader.
  cat > "$cfg" <<EOF
[ req ]
default_bits = 4096
distinguished_name = req_dn
prompt = no
x509_extensions = v3_ext
[ req_dn ]
CN = $CN
[ v3_ext ]
basicConstraints = critical,CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
  old_umask=$(umask); umask 077
  openssl req -new -x509 -newkey rsa:4096 -sha256 -nodes -days "$DAYS" \
    -config "$cfg" -keyout "$DIR/signing.key" -out "$DIR/signing.crt" 2>/dev/null ||
    { rm -f "$cfg"; die "openssl failed"; }
  umask "$old_umask"
  rm -f "$cfg"
  openssl x509 -in "$DIR/signing.crt" -outform DER -out "$DIR/signing.der"
  (umask 077; cat "$DIR/signing.key" "$DIR/signing.crt" > "$DIR/signing.pem")
  info "key pair created in $DIR"
  openssl x509 -in "$DIR/signing.crt" -noout -subject -enddate -fingerprint -sha256 | sed 's/^/    /'
  cat <<EOF
    next steps:
      kernel config : CONFIG_MODULE_SIG_KEY="$(cd "$DIR" && pwd)/signing.pem"
      Secure Boot   : $PROG image --key $DIR/signing.key --cert $DIR/signing.crt <bzImage>
      MOK enrollment: $PROG enroll --cert $DIR/signing.der --yes
EOF
}

# --- image ----------------------------------------------------------------------
cmd_image() {
  need sbsign sbsigntools; need sbverify sbsigntools
  need_keypair
  [ "$#" -eq 1 ] || die_usage "image: exactly one IMAGE is expected"
  img=$1
  [ -r "$img" ] || die "image not readable: $img"
  if [ -n "$OUTPUT" ]; then
    out=$OUTPUT
  else
    out=$img
    cp -p "$img" "$img.unsigned"
    info "original kept as $img.unsigned"
  fi
  src=$img; [ -z "$OUTPUT" ] && src=$img.unsigned
  if sbverify --list "$src" 2>/dev/null | grep -q 'signature 1'; then
    info "note: $src already carries a signature; sbsign adds another one"
  fi
  sbsign --key "$KEY" --cert "$CERT" --output "$out" "$src" ||
    die "sbsign failed (is it a PE/COFF image with an EFI stub? CONFIG_EFI_STUB=y)"
  sbverify --cert "$CERT" "$out" >/dev/null 2>&1 || die "sbverify could not validate $out"
  info "signed: $out"
  sbverify --list "$out" 2>/dev/null | sed 's/^/    /'
}

# --- modules ------------------------------------------------------------------------
# Remove every appended module signature (trailer: signature, 12-byte
# struct module_signature ending with the big-endian signature length, then
# the 28-byte magic), so that re-signing replaces instead of stacking.
strip_sig() { # $1 uncompressed module
  while [ "$(wc -c < "$1")" -gt 40 ] && tail -c 28 "$1" | cmp -s - "$MAGICF"; do
    # shellcheck disable=SC2046  # split the four byte values on purpose
    set -- "$1" $(tail -c 32 "$1" | head -c 4 | od -An -tu1)
    siglen=$(( ($2 << 24) + ($3 << 16) + ($4 << 8) + $5 ))
    size=$(wc -c < "$1")
    keep=$((size - 28 - 12 - siglen))
    [ "$keep" -gt 0 ] || { printf '    corrupt signature trailer: %s\n' "$1" >&2; return 1; }
    truncate -s "$keep" "$1"
  done
}

sign_one() { # $1 module file
  m=$1
  case "$m" in
    *.ko)     cp "$m" "$TMPM" ;;
    *.ko.xz)  xz -dc "$m" > "$TMPM" ;;
    *.ko.zst) zstd -qdc "$m" > "$TMPM" ;;
    *.ko.gz)  gzip -dc "$m" > "$TMPM" ;;
  esac || return 1
  strip_sig "$TMPM" && "$SIGNFILE" "$HASH" "$KEY" "$CERT" "$TMPM" || return 1
  case "$m" in
    *.ko)     cat "$TMPM" > "$m" ;;
    *.ko.xz)  xz -c --check=crc32 --lzma2=dict=1MiB "$TMPM" > "$m" ;;
    *.ko.zst) zstd -q -f -o "$m" "$TMPM" ;;
    *.ko.gz)  gzip -9c "$TMPM" > "$m" ;;
  esac
}

cmd_modules() {
  need_keypair
  [ -n "$BUILD" ] || die_usage "--build DIR is required"
  SIGNFILE=$BUILD/scripts/sign-file
  [ -x "$SIGNFILE" ] || die "$SIGNFILE not found: build the kernel (or 'make scripts') first"
  [ "$#" -eq 1 ] || die_usage "modules: exactly one MODDIR is expected"
  [ -d "$1" ] || die "not a directory: $1"
  have truncate || die "truncate (coreutils) is required"
  TMPM=$(mktemp) MAGICF=$(mktemp)
  trap 'rm -f "$TMPM" "$MAGICF"' EXIT INT TERM
  printf '~Module signature appended~\n' > "$MAGICF"
  n=0 failed=0
  list=$(mktemp)
  find "$1" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) > "$list"
  while IFS= read -r m; do
    if sign_one "$m"; then n=$((n + 1)); else failed=$((failed + 1)); printf '    FAILED: %s\n' "$m" >&2; fi
  done < "$list"
  rm -f "$list"
  info "signed $n module(s) with $HASH$( [ "$failed" -gt 0 ] && echo ", $failed failure(s)")"
  [ "$failed" -eq 0 ] || exit 1
  echo "    note: run depmod if the modules are already installed"
}

# --- enroll ---------------------------------------------------------------------------
cmd_enroll() {
  [ -n "$CERT" ] && [ -r "$CERT" ] || die_usage "--cert CERT.der is required"
  openssl x509 -inform DER -in "$CERT" -noout >/dev/null 2>&1 ||
    die "$CERT is not a DER certificate (use signing.der from genkey)"
  if [ "$YES" = 0 ]; then
    info "dry run: would execute: sudo mokutil --import $CERT"
    echo "    then reboot: MokManager asks for the one-time password set by mokutil"
    echo "    re-run with --yes to proceed"
    return 0
  fi
  need mokutil mokutil
  mokutil --sb-state 2>/dev/null | sed 's/^/    /' || true
  if mokutil --test-key "$CERT" 2>/dev/null | grep -q 'is already enrolled'; then
    info "certificate already enrolled"; return 0
  fi
  sudo mokutil --import "$CERT"
  info "enrollment queued: reboot and confirm in MokManager (Enroll MOK)"
}

# --- verify ---------------------------------------------------------------------------
cmd_verify() {
  [ "$#" -ge 1 ] || die_usage "verify: at least one FILE is expected"
  rc=0
  for f in "$@"; do
    [ -r "$f" ] || { printf '%s: not readable\n' "$f" >&2; rc=1; continue; }
    case "$f" in
      *.ko|*.ko.xz|*.ko.zst|*.ko.gz)
        need modinfo kmod
        # decompress ourselves: kmod may be built without gzip/xz/zstd support
        [ -n "${VDIR:-}" ] || { VDIR=$(mktemp -d); VTMP=$VDIR/module.ko; trap 'rm -rf "$VDIR"' EXIT INT TERM; }
        case "$f" in
          *.ko.xz)  xz -dc "$f" > "$VTMP" ;;
          *.ko.zst) zstd -qdc "$f" > "$VTMP" ;;
          *.ko.gz)  gzip -dc "$f" > "$VTMP" ;;
          *)        cp "$f" "$VTMP" ;;
        esac || { printf '%s: cannot decompress\n' "$f" >&2; rc=1; continue; }
        signer=$(modinfo -F signer "$VTMP" 2>/dev/null || true)
        if [ -n "$signer" ]; then
          printf '%s: signed by "%s" (%s, key %s)\n' "$f" "$signer" \
            "$(modinfo -F sig_hashalgo "$VTMP")" "$(modinfo -F sig_key "$VTMP" | tr -d '\n' | cut -c1-29)"
        else
          printf '%s: NOT signed\n' "$f"; rc=1
        fi ;;
      *)
        need sbverify sbsigntools
        if [ -n "$CERT" ]; then
          if sbverify --cert "$CERT" "$f" >/dev/null 2>&1; then
            printf '%s: signature valid for %s\n' "$f" "$CERT"
          else
            printf '%s: NO valid signature for %s\n' "$f" "$CERT"; rc=1
          fi
        else
          printf '%s:\n' "$f"; sbverify --list "$f" 2>&1 | sed 's/^/    /'
        fi ;;
    esac
  done
  return "$rc"
}

"cmd_$CMD" "$@"
