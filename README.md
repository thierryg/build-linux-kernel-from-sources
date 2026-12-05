# Building the Linux Kernel from Sources

A modern, end-to-end technical guide to building, signing, packaging,
installing and testing the Linux kernel from sources, plus tested helper
scripts.

The guide covers every major distribution family:

- Debian / Ubuntu / Linux Mint
- Fedora / RHEL / CentOS Stream / AlmaLinux / Rocky
- openSUSE / SLES
- Gentoo
- Arch
- Alpine, NixOS, Void and others

It describes professional techniques: out-of-tree builds, Kconfig fragments,
LLVM, reproducible builds, module signing and Secure Boot, kernel hardening,
validation and sanity checks, compression and boot loaders, cross-compilation,
CI and debugging.

It is the 2026 edition of Thierry GAYET's French article *Compilation d'un
noyau GNU/Linux depuis les sources* (2013, kernel 3.x), translated into US
technical English, then fully reviewed, modernized and expanded. Reference
versions: mainline 7.4-rc, stable 7.3.7, longterm 6.18 / 6.12 / 6.6 / 6.1.

## Contents

| Path | Description |
|---|---|
| [`docs/build-linux-kernel-from-sources.md`](docs/build-linux-kernel-from-sources.md) | Guide source (pandoc Markdown) |
| [`docs/build-linux-kernel-from-sources.pdf`](docs/build-linux-kernel-from-sources.pdf) | Rendered guide (A4) |
| `docs/diagrams/*.dot` | Figures: workflows, flowcharts, sequence diagrams (Graphviz) |
| `docs/style.css`, `docs/build-pdf.sh` | Print stylesheet and Markdown → PDF build script |
| `docs/fr/` | Original French article (2013) |
| [`scripts/`](scripts/) | Helper scripts (see below) |
| [`configs/fragments/`](configs/fragments/) | Kconfig fragments: debug, sanitizers, BTF, ikconfig, PREEMPT_RT, module signing, hardening |

## Guide outline

1. Introduction and workflow
2. Kernel releases and choosing a version
3. Build host prerequisites by distribution
4. Getting the sources (and verifying them)
5. Configuring the kernel
6. Versioning
7. Building
8. Build artifacts
9. Installing: modules, image, initramfs and bootloader
10. Debian, Ubuntu and Linux Mint
11. Fedora, RHEL and derivatives
12. openSUSE and SLES
13. Gentoo
14. Arch Linux, Alpine, NixOS, Void and others
15. Module signing and Secure Boot
16. Patches, out-of-tree modules and DKMS
17. Testing and debugging
18. Validating a kernel: sanity checks and test suites
19. Cross-compilation and embedded targets
20. Optimized and specialized kernels
21. Kernel hardening (configuration, useful patches, major CVEs)
22. Reproducible builds, CI and build acceleration
23. Maintenance targets and documentation
24. Troubleshooting
25. References

Annexes: A. repository scripts, B. distribution cheat sheet, C. Kconfig fragments,
D. compression (modules, kernel image, initramfs, firmware) and boot loaders in depth,
E. kernel configuration per boot loader (PC and embedded) and boot-chain security,
F. the kernel symbol table (System.map, kallsyms, exports, modversions) and its uses,
G. glossary, H. map of the Linux kernel documentation (docs.kernel.org) by chapter.

## Scripts

All scripts are POSIX `sh` and clean under shellcheck. Each one documents
itself with `--help`.

| Script | Role |
|---|---|
| `scripts/kernel-fetch.sh` | Download and verify a release, or shallow-clone a tag/branch and verify the signed tag |
| `scripts/kernel-build.sh` | Out-of-tree configure and build: base config, fragments, local version, LLVM, ccache, packages, reproducible mode, build log |
| `scripts/kernel-sign.sh` | Generate signing keys, sign the image/UKI for Secure Boot (sbsign), sign modules, MOK enrollment, verification |
| `scripts/kernel-secureboot-check.sh` | Secure Boot readiness check (firmware, shim/MOK, lockdown, key pair, image/UKI and module signatures) with FIX commands, a READY/NOT READY verdict and ordered next steps; `fix` generates keys, DER/PEM files and applies safe fixes (dry run unless `--yes`) |
| `scripts/kernel-install.sh` | Distribution-aware install and removal of a custom kernel; **dry run unless `--yes`** |
| `scripts/kernel-sanity-check.sh` | Kernel validation: artifact checks of a build directory before install, post-boot checks of the running system (taint, errors, failed units, module baseline), guest sanity script for QEMU boot tests |
| `scripts/kernel-harden-check.sh` | Offline hardening audit of a kernel `.config`, the boot command line and sysctls (baseline/strict levels, text or CSV) |
| `scripts/kernel-qemu-test.sh` | Boot test in QEMU/KVM with a generated BusyBox initramfs; CI and `git bisect run` friendly |

`kernel-fetch.sh` checks two signatures:

- `sha256sums.asc`, signed by the kernel.org autosigner;
- the developer signature on the uncompressed tar.

The keys are fetched with WKD into a throw-away keyring.

```sh
scripts/kernel-fetch.sh --latest stable --dest ~/src
scripts/kernel-build.sh -s ~/src/linux-7.3.7 -c running -l -custom \
    -f configs/fragments/signing.config -p deb
scripts/kernel-qemu-test.sh -k ~/src/build-7.3.7/arch/x86/boot/bzImage
scripts/kernel-sign.sh genkey --dir ~/keys
scripts/kernel-secureboot-check.sh --key-dir ~/keys --kernel ~/src/build-7.3.7/arch/x86/boot/bzImage
scripts/kernel-install.sh -b ~/src/build-7.3.7 \
    --sign-key ~/keys/signing.key --sign-cert ~/keys/signing.crt   # prints the plan
```

> **Keys:** never commit signing keys. `keys/`, `*.key` and `signing_key.pem`
> are ignored by git.

## Building the guide

```sh
make            # docs/build-linux-kernel-from-sources.pdf
make lint       # shellcheck
make test       # quick self-tests of the scripts (no network, no root)
```

`docs/build-pdf.sh` runs the build in five steps:

1. Graphviz renders the diagrams.
2. Each `<!-- include-code: LANG PATH -->` line is replaced by the file it
   names, so Annexes A and C always show the current scripts and fragments.
3. pandoc converts the Markdown to a self-contained HTML file.
4. Headless Chrome (or WeasyPrint) prints the HTML to an A4 PDF.
5. The script checks that the result is a valid PDF.

Requirements:

- `pandoc`
- `graphviz`
- `google-chrome` / `chromium` (>= 131 for page numbers), or `weasyprint`
- DejaVu fonts

## Author

Thierry GAYET. English 2026 edition, reviewed and completed. The original
French article is in `docs/fr/`.
