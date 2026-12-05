#!/bin/sh
# kernel-install.sh - distribution-aware installation of a kernel built out of
# tree: modules, (optionally signed) image, initramfs and bootloader entry.
#
# DRY RUN BY DEFAULT: the plan is printed; nothing is changed until --yes.
# For packaged installs (recommended on Debian/Fedora/SUSE/Arch), build a
# package instead (kernel-build.sh --package deb|rpm|pacman) and install it
# with the package manager.
#
# Usage:
#   kernel-install.sh --build DIR [options]
#   kernel-install.sh --remove RELEASE [options]
#
# Options:
#   -b, --build DIR        kernel build directory (O= of the build)
#   -s, --src DIR          kernel source tree (default: read from DIR/Makefile)
#   -k, --sign-key FILE    sign the image for Secure Boot with this key ...
#   -c, --sign-cert FILE   ... and this certificate (uses kernel-sign.sh)
#       --strip            strip debug symbols from installed modules
#       --no-bootloader    do not update the bootloader configuration
#       --remove RELEASE   remove an installed custom kernel instead
#       --distro ID        force the distribution family instead of detecting it
#                          (debian, fedora, suse, gentoo, arch, alpine, void, generic)
#   -y, --yes              execute the plan (default: dry run)
#   -h, --help             show this help
#
# Exit codes: 0 success, 1 failure, 2 usage error.

set -eu

PROG=kernel-install.sh
HERE=$(cd "$(dirname "$0")" && pwd)

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

BUILD="" SRC="" SIGN_KEY="" SIGN_CERT="" STRIP=0 BOOTLOADER=1 REMOVE="" DISTRO="" YES=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -b|--build)     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BUILD=$2; shift ;;
    -s|--src)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; SRC=$2; shift ;;
    -k|--sign-key)  [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; SIGN_KEY=$2; shift ;;
    -c|--sign-cert) [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; SIGN_CERT=$2; shift ;;
    --strip)        STRIP=1 ;;
    --no-bootloader) BOOTLOADER=0 ;;
    --remove)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; REMOVE=$2; shift ;;
    --distro)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; DISTRO=$2; shift ;;
    -y|--yes)       YES=1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              die_usage "unknown argument '$1'" ;;
  esac
  shift
done

if [ -z "$BUILD" ] && [ -z "$REMOVE" ]; then die_usage "--build DIR or --remove RELEASE is required"; fi
if [ -n "$SIGN_KEY" ] || [ -n "$SIGN_CERT" ]; then
  [ -r "$SIGN_KEY" ] && [ -r "$SIGN_CERT" ] || die_usage "--sign-key and --sign-cert must both be readable files"
fi

# --- distribution family -------------------------------------------------------------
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
      void)                                        echo void; return ;;
      nixos)                                       echo nixos; return ;;
    esac
  done
  echo generic
}
FAMILY=${DISTRO:-$(detect_family)}
case "$FAMILY" in
  debian|fedora|suse|gentoo|arch|alpine|void|generic) ;;
  nixos) die "NixOS manages kernels declaratively: use boot.kernelPackages / linuxManualConfig in configuration.nix (Chapter 14)" ;;
  *) die_usage "unknown --distro '$FAMILY'" ;;
esac

SUDO=""
[ "$(id -u)" -eq 0 ] || SUDO=sudo

# --- plan / execute ----------------------------------------------------------------------
STEP=0
step() { # step DESCRIPTION COMMAND...
  STEP=$((STEP + 1))
  desc=$1; shift
  printf '\n[%d] %s\n    $' "$STEP" "$desc"; printf ' %s' "$@"; printf '\n'
  if [ "$YES" = 1 ]; then "$@" || die "step $STEP failed: $desc"; fi
}

has_installkernel() { [ -x /sbin/installkernel ] || [ -x /usr/sbin/installkernel ] || [ -x "$HOME/bin/installkernel" ]; }

grub_cfg_cmd() { # prints the GRUB regeneration command of this system, if any
  if have update-grub; then echo "update-grub"
  elif have grub2-mkconfig; then
    if [ -d /boot/grub2 ]; then echo "grub2-mkconfig -o /boot/grub2/grub.cfg"; fi
  elif have grub-mkconfig && [ -d /boot/grub ]; then echo "grub-mkconfig -o /boot/grub/grub.cfg"
  fi
}

bootloader_step() { # regenerate the bootloader configuration (manual installs)
  [ "$BOOTLOADER" = 1 ] || { info "bootloader update skipped (--no-bootloader)"; return 0; }
  if have bootctl && bootctl is-installed >/dev/null 2>&1 && have kernel-install; then
    return 0   # handled by kernel-install (Boot Loader Specification entries)
  fi
  cmd=$(grub_cfg_cmd)
  if [ -n "$cmd" ]; then
    # shellcheck disable=SC2086
    step "regenerate the GRUB configuration" $SUDO $cmd
  elif have update-extlinux; then
    step "regenerate the extlinux configuration" $SUDO update-extlinux
  else
    printf '\n    note: no known bootloader tool found: add a boot entry for the new kernel manually\n'
  fi
}

initramfs_step() { # initramfs_step RELEASE
  rel=$1
  case "$FAMILY" in
    arch)   step "generate the initramfs (mkinitcpio)" $SUDO mkinitcpio -k "$rel" -g "/boot/initramfs-$rel.img" ;;
    alpine) step "generate the initramfs (mkinitfs)" $SUDO mkinitfs -o "/boot/initramfs-$rel" "$rel" ;;
    *)
      if have dracut; then
        step "generate the initramfs (dracut)" $SUDO dracut --force "/boot/initramfs-$rel.img" "$rel"
      elif have update-initramfs; then
        step "generate the initramfs (initramfs-tools)" $SUDO update-initramfs -c -k "$rel"
      elif have mkinitcpio; then
        step "generate the initramfs (mkinitcpio)" $SUDO mkinitcpio -k "$rel" -g "/boot/initramfs-$rel.img"
      else
        printf '\n    note: no initramfs generator found: make sure the root filesystem driver is built in (=y)\n'
      fi ;;
  esac
}

# --- removal ----------------------------------------------------------------------------------
if [ -n "$REMOVE" ]; then
  rel=$REMOVE
  case "$rel" in */*|''|.*) die_usage "invalid release '$rel'" ;; esac
  [ "$rel" != "$(uname -r)" ] || die "refusing to remove the running kernel ($rel)"
  if have dpkg-query && dpkg-query -W "linux-image-$rel" >/dev/null 2>&1; then
    die "linux-image-$rel is a package: remove it with 'sudo apt remove linux-image-$rel'"
  fi
  if have rpm && rpm -qf "/lib/modules/$rel" >/dev/null 2>&1; then
    die "/lib/modules/$rel belongs to a package: remove it with the package manager (dnf/zypper)"
  fi
  info "removing custom kernel $rel ($FAMILY family)$( [ "$YES" = 0 ] && echo ' - DRY RUN')"
  if have kernel-install && { [ "$FAMILY" = fedora ] || { have bootctl && bootctl is-installed >/dev/null 2>&1; }; }; then
    step "remove boot entry, image and initramfs (kernel-install)" $SUDO kernel-install remove "$rel"
  fi
  step "remove kernel image, System.map, config and initramfs from /boot" \
    $SUDO rm -f "/boot/vmlinuz-$rel" "/boot/System.map-$rel" "/boot/config-$rel" \
    "/boot/initrd.img-$rel" "/boot/initramfs-$rel.img" "/boot/initramfs-$rel"
  step "remove the modules" $SUDO rm -rf "/lib/modules/$rel"
  bootloader_step
  [ "$YES" = 1 ] || printf '\nDry run only. Re-run with --yes to execute.\n'
  exit 0
fi

# --- installation -------------------------------------------------------------------------------
[ -f "$BUILD/Makefile" ] && [ -f "$BUILD/.config" ] || die "not a kernel build directory: $BUILD"
BUILD=$(cd "$BUILD" && pwd)
if [ -z "$SRC" ]; then
  # an O= build directory has a generated Makefile that includes the source tree's
  SRC=$(sed -n 's/^include \(.*\)\/Makefile$/\1/p' "$BUILD/Makefile" | head -n 1)
  [ -n "$SRC" ] || SRC=$BUILD
fi
[ -f "$SRC/Kconfig" ] || die "kernel source tree not found (use --src)"
rel=$(make -s -C "$SRC" O="$BUILD" kernelrelease)
img_rel=$(make -s -C "$SRC" O="$BUILD" image_name)
img=$BUILD/$img_rel
[ -f "$img" ] || die "kernel image $img not found: build the kernel first"
[ "$rel" != "$(uname -r)" ] || printf '%s: warning: %s is the running kernel release: files will be overwritten\n' "$PROG" "$rel" >&2

info "installing $rel ($FAMILY family)$( [ "$YES" = 0 ] && echo ' - DRY RUN')"
info "image: $img"

strip_arg=""
[ "$STRIP" = 0 ] || strip_arg="INSTALL_MOD_STRIP=1"
# shellcheck disable=SC2086
step "install the modules into /lib/modules/$rel" $SUDO make -C "$SRC" O="$BUILD" $strip_arg modules_install

if [ -n "$SIGN_KEY" ]; then
  signed=$BUILD/$(basename "$img").signed
  step "sign the image for Secure Boot" "$HERE/kernel-sign.sh" image --key "$SIGN_KEY" --cert "$SIGN_CERT" --output "$signed" "$img"
  img=$signed
fi

case "$FAMILY" in
  debian|fedora|suse|gentoo)
    if has_installkernel || [ "$YES" = 0 ]; then
      # installkernel runs the distribution hooks: initramfs + bootloader entry
      # (debian: /etc/kernel/postinst.d; fedora/suse: kernel-install, dracut, BLS/grubby;
      # gentoo: sys-kernel/installkernel with its USE flags)
      step "install the image via installkernel (initramfs + bootloader hooks)" \
        $SUDO make -C "$SRC" O="$BUILD" KBUILD_IMAGE="$img" install
      has_installkernel || printf '    note: /sbin/installkernel not found on this system: --yes would fail\n'
    else
      die "installkernel not found: install it (debianutils / grubby / dracut / sys-kernel/installkernel)"
    fi ;;
  *)
    if have kernel-install && have bootctl && bootctl is-installed >/dev/null 2>&1; then
      step "install with kernel-install (BLS entry, initramfs)" $SUDO kernel-install add "$rel" "$img"
    else
      step "copy the kernel image" $SUDO install -m 0644 "$img" "/boot/vmlinuz-$rel"
      step "copy System.map and config" $SUDO sh -c \
        "install -m 0644 '$BUILD/System.map' '/boot/System.map-$rel' && install -m 0644 '$BUILD/.config' '/boot/config-$rel'"
      initramfs_step "$rel"
      bootloader_step
    fi ;;
esac

if [ "$YES" = 0 ]; then
  printf '\nDry run only. Re-run with --yes to execute.\n'
else
  info "installed $rel. Keep the previous kernel as a fallback; reboot and check 'uname -r'."
fi
