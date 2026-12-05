#!/bin/sh
# kernel-fetch.sh - download and verify Linux kernel sources from kernel.org.
#
# Tarball mode (default): downloads linux-X.Y[.Z].tar.xz, verifies it against
# the signed sha256sums.asc AND the developer signature (.tar.sign, made over
# the uncompressed tar), then extracts it. Keys are fetched with WKD into an
# isolated, temporary GnuPG home: your personal keyring is never touched.
#
# Git mode (--git): shallow clone of the mainline or stable tree at a tag or
# branch, with optional signed-tag verification.
#
# Usage:
#   kernel-fetch.sh --latest stable|mainline|longterm   [options]
#   kernel-fetch.sh --version 6.12.120                  [options]
#   kernel-fetch.sh --git --version 7.3.7               [options]
#   kernel-fetch.sh --git --branch linux-6.12.y         [options]
#
# Options:
#   -l, --latest MONIKER   resolve the version from kernel.org/releases.json
#                          (stable, mainline, longterm = newest longterm)
#   -v, --version VER      explicit version (7.3.7, 6.12.120, 7.4-rc5)
#   -g, --git              clone with git instead of downloading a tarball
#   -b, --branch BRANCH    git branch to clone (e.g. linux-6.12.y, master)
#       --depth N          git clone depth (default 1; 0 = full history)
#   -d, --dest DIR         destination directory (default: current directory)
#       --strict           require a signature from a known release key
#                          (Linus Torvalds or Greg Kroah-Hartman)
#       --no-verify        skip verification (strongly discouraged)
#       --keep             keep the downloaded tarball and signatures
#   -n, --dry-run          print what would be done, download nothing
#   -h, --help             show this help
#
# Exit codes: 0 success, 1 failure (download/verification), 2 usage error.
#
# Requirements: curl or wget, xz, tar, gpg (verification), python3 (only for
# --latest), git (only for --git).

set -eu

PROG=kernel-fetch.sh
CDN=https://cdn.kernel.org/pub/linux/kernel
RELEASES_JSON=https://www.kernel.org/releases.json
GIT_MAINLINE=https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git
GIT_STABLE=https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git

# Release signing keys (https://www.kernel.org/signature.html).
KEY_UIDS="torvalds@kernel.org gregkh@kernel.org sashal@kernel.org autosigner@kernel.org"
FPR_TORVALDS=ABAF11C65A2970B130ABE3C479BE3E4300411886
FPR_GREGKH=647F28654894E3BD457199BE38DBBDC86092693E
FPR_AUTOSIGNER=B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
run() { if [ "$DRY_RUN" = 1 ]; then printf '[dry-run] %s\n' "$*"; else "$@"; fi; }

LATEST="" VERSION="" GIT=0 BRANCH="" DEPTH=1 DEST=. STRICT=0 VERIFY=1 KEEP=0 DRY_RUN=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -l|--latest)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; LATEST=$2; shift ;;
    -v|--version) [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; VERSION=$2; shift ;;
    -g|--git)     GIT=1 ;;
    -b|--branch)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BRANCH=$2; shift ;;
    --depth)      [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; DEPTH=$2; shift ;;
    -d|--dest)    [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; DEST=$2; shift ;;
    --strict)     STRICT=1 ;;
    --no-verify)  VERIFY=0 ;;
    --keep)       KEEP=1 ;;
    -n|--dry-run) DRY_RUN=1 ;;
    -h|--help)    usage; exit 0 ;;
    *)            die_usage "unknown argument '$1'" ;;
  esac
  shift
done

case "$DEPTH" in ''|*[!0-9]*) die_usage "--depth must be a number" ;; esac
if [ -n "$LATEST" ] && [ -n "$VERSION" ]; then die_usage "use --latest or --version, not both"; fi
if [ -z "$LATEST" ] && [ -z "$VERSION" ] && [ -z "$BRANCH" ]; then
  die_usage "one of --latest, --version or --branch is required"
fi
if [ -n "$BRANCH" ] && [ "$GIT" = 0 ]; then die_usage "--branch requires --git"; fi

# Download helper: fetch URL [OUTPUT]
fetch() {
  if have curl; then
    if [ "$#" -ge 2 ]; then curl -fsSL --retry 3 -o "$2" "$1"; else curl -fsSL --retry 3 "$1"; fi
  elif have wget; then
    if [ "$#" -ge 2 ]; then wget -q -O "$2" "$1"; else wget -q -O - "$1"; fi
  else
    die "curl or wget is required"
  fi
}

# --- resolve the version -----------------------------------------------------
if [ -n "$LATEST" ]; then
  case "$LATEST" in stable|mainline|longterm) ;; *) die_usage "--latest: stable, mainline or longterm" ;; esac
  have python3 || die "--latest needs python3 to parse $RELEASES_JSON"
  VERSION=$(fetch "$RELEASES_JSON" | python3 -c '
import json, sys
want = sys.argv[1]
for r in json.load(sys.stdin)["releases"]:
    if r["moniker"] == want and not r.get("iseol"):
        print(r["version"]); break
' "$LATEST") || die "cannot read $RELEASES_JSON"
  [ -n "$VERSION" ] || die "no $LATEST release found in $RELEASES_JSON"
  info "latest $LATEST release: $VERSION"
fi

if [ -n "$VERSION" ]; then
  case "$VERSION" in
    [0-9]*.[0-9]*) ;;
    *) die_usage "invalid version '$VERSION' (expected e.g. 7.3.7 or 7.4-rc5)" ;;
  esac
fi
case "$VERSION" in *-rc*) IS_RC=1 ;; *) IS_RC=0 ;; esac

mkdir -p "$DEST"
DEST=$(cd "$DEST" && pwd)

# --- isolated GnuPG home for verification ------------------------------------
GNUPG_TMP=""
cleanup() { [ -n "$GNUPG_TMP" ] && rm -rf "$GNUPG_TMP"; return 0; }
trap cleanup EXIT INT TERM

setup_gpg() {
  have gpg || die "gpg is required for verification (or use --no-verify, not recommended)"
  GNUPG_TMP=$(mktemp -d)
  chmod 700 "$GNUPG_TMP"
  GNUPGHOME=$GNUPG_TMP
  export GNUPGHOME
  info "fetching release signing keys via WKD"
  # shellcheck disable=SC2086
  gpg --batch --quiet --auto-key-locate clear,wkd --locate-keys $KEY_UIDS >/dev/null 2>&1 ||
    gpg --batch --quiet --auto-key-locate clear,wkd,keyserver --locate-keys $KEY_UIDS >/dev/null 2>&1 ||
    true
  gpg --batch --list-keys "$FPR_AUTOSIGNER" >/dev/null 2>&1 || die "could not fetch the kernel.org keys (network/WKD)"
}

# check_status STATUS-TEXT : parses "gpg --status-fd 1" output of a
# verification, prints the signer and sets LAST_FPR (no subshell involved).
check_status() {
  case "$1" in *"[GNUPG:] VALIDSIG "*) ;; *)
    printf '%s\n' "$1" | grep -E 'BADSIG|ERRSIG|NO_PUBKEY|EXPKEYSIG|REVKEYSIG' >&2 || true
    return 1 ;;
  esac
  LAST_FPR=$(printf '%s\n' "$1" | sed -n 's/^\[GNUPG:\] VALIDSIG [0-9A-F]* .* \([0-9A-F]*\)$/\1/p' | head -n 1)
  who=$(printf '%s\n' "$1" | sed -n 's/^\[GNUPG:\] GOODSIG [0-9A-F]* //p' | head -n 1)
  printf '    good signature: %s\n    primary key:    %s\n' "$who" "$LAST_FPR"
}

# --- git mode ------------------------------------------------------------------
if [ "$GIT" = 1 ]; then
  have git || die "git is required for --git"
  if [ -n "$BRANCH" ]; then
    ref=$BRANCH
    case "$BRANCH" in master) url=$GIT_MAINLINE ;; *) url=$GIT_STABLE ;; esac
    dir=$DEST/linux-$BRANCH
  else
    ref=v$VERSION
    # mainline tags (vX.Y, vX.Y-rcN) live in torvalds/linux; point releases in stable/linux
    case "$VERSION" in
      *.*.*) url=$GIT_STABLE ;;
      *)     url=$GIT_MAINLINE ;;
    esac
    dir=$DEST/linux-$VERSION
  fi
  [ ! -e "$dir" ] || die "$dir already exists"
  depth_opt=""
  [ "$DEPTH" -gt 0 ] && depth_opt="--depth=$DEPTH"
  [ -t 2 ] || depth_opt="$depth_opt --quiet"
  info "cloning $url ($ref) into $dir"
  # shellcheck disable=SC2086
  run git clone $depth_opt --branch "$ref" --single-branch "$url" "$dir"
  if [ "$VERIFY" = 1 ] && [ -z "$BRANCH" ] && [ "$DRY_RUN" = 0 ]; then
    setup_gpg
    info "verifying signed tag $ref"
    st=$(git -C "$dir" verify-tag --raw "$ref" 2>&1 || true)
    check_status "$st" || die "tag $ref has no valid signature from a kernel.org release key"
    if [ "$STRICT" = 1 ]; then
      case "$LAST_FPR" in
        "$FPR_TORVALDS"|"$FPR_GREGKH") ;;
        *) die "--strict: signer $LAST_FPR is not a known release key" ;;
      esac
    fi
  elif [ -n "$BRANCH" ]; then
    info "branch checkout: no signed tag to verify (verify a tag after checking it out)"
  fi
  info "done: $dir"
  exit 0
fi

# --- tarball mode ---------------------------------------------------------------
[ -n "$VERSION" ] || die_usage "tarball mode needs --version or --latest"
if [ "$IS_RC" = 1 ]; then
  die "release candidates are not published as signed tarballs: use --git --version $VERSION"
fi
have xz || die "xz is required"
major=${VERSION%%.*}
base=$CDN/v$major.x
tarball=linux-$VERSION.tar.xz
dir=$DEST/linux-$VERSION
[ ! -e "$dir" ] || die "$dir already exists"

work=$DEST
info "downloading $base/$tarball"
run fetch "$base/$tarball" "$work/$tarball.part"
run mv -f "$work/$tarball.part" "$work/$tarball"

if [ "$VERIFY" = 1 ]; then
  run fetch "$base/linux-$VERSION.tar.sign" "$work/linux-$VERSION.tar.sign"
  run fetch "$base/sha256sums.asc" "$work/sha256sums.asc"
  if [ "$DRY_RUN" = 0 ]; then
    setup_gpg
    info "checking sha256sums.asc signature"
    st=$(gpg --batch --status-fd 1 --verify "$work/sha256sums.asc" 2>/dev/null || true)
    check_status "$st" || die "sha256sums.asc: bad or unknown signature"
    [ "$LAST_FPR" = "$FPR_AUTOSIGNER" ] || die "sha256sums.asc is not signed by the kernel.org autosigner"
    info "checking SHA-256 of $tarball"
    sum=$(gpg --batch --decrypt "$work/sha256sums.asc" 2>/dev/null | awk -v f="$tarball" '$2 == f { print $1 }')
    [ -n "$sum" ] || die "$tarball not listed in sha256sums.asc"
    if have sha256sum; then
      got=$(sha256sum "$work/$tarball" | cut -d' ' -f1)
    else
      got=$(shasum -a 256 "$work/$tarball" | cut -d' ' -f1)
    fi
    [ "$got" = "$sum" ] || die "SHA-256 mismatch for $tarball"
    printf '    sha256 OK: %s\n' "$got"
    info "checking developer signature (over the uncompressed tar)"
    st=$(xz -dc "$work/$tarball" | gpg --batch --status-fd 1 --verify "$work/linux-$VERSION.tar.sign" - 2>/dev/null || true)
    check_status "$st" || die "linux-$VERSION.tar.sign: bad or unknown signature"
    if [ "$STRICT" = 1 ]; then
      case "$LAST_FPR" in
        "$FPR_TORVALDS"|"$FPR_GREGKH") ;;
        *) die "--strict: signer $LAST_FPR is not a known release key" ;;
      esac
    fi
  fi
else
  printf '%s: WARNING: verification disabled (--no-verify)\n' "$PROG" >&2
fi

info "extracting into $dir"
run tar -C "$DEST" -xJf "$work/$tarball"
if [ "$KEEP" = 0 ]; then
  run rm -f "$work/$tarball" "$work/linux-$VERSION.tar.sign" "$work/sha256sums.asc"
fi
info "done: $dir"
