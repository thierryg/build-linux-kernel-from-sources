# Makefile - build the guide and check the scripts.
#
#   make            docs/build-linux-kernel-from-sources.pdf
#   make lint       shellcheck the scripts
#   make test       quick self-tests of the scripts (no network, no root)
#   make clean      remove documentation build intermediates

DOC_MD  := docs/build-linux-kernel-from-sources.md
DOC_PDF := docs/build-linux-kernel-from-sources.pdf
SCRIPTS := $(wildcard scripts/*.sh)

.PHONY: all pdf lint test clean

all: pdf

pdf: $(DOC_PDF)

$(DOC_PDF): $(DOC_MD) docs/style.css docs/build-pdf.sh $(wildcard docs/diagrams/*.dot) $(SCRIPTS) $(wildcard configs/fragments/*.config)
	docs/build-pdf.sh $(DOC_MD) $@

lint:
	shellcheck $(SCRIPTS) docs/build-pdf.sh

test: lint
	@for s in $(SCRIPTS); do sh $$s --help >/dev/null || { echo "FAIL: $$s --help"; exit 1; }; done
	@sh scripts/kernel-fetch.sh --bogus >/dev/null 2>&1; [ $$? -eq 2 ] || { echo "FAIL: usage exit code"; exit 1; }
	@t=$$(mktemp -d); sh scripts/kernel-sign.sh genkey --dir $$t/k >/dev/null && \
	  sh scripts/kernel-sign.sh enroll --cert $$t/k/signing.der >/dev/null && rm -rf $$t
	@sh scripts/kernel-harden-check.sh --bogus >/dev/null 2>&1; [ $$? -eq 2 ] || { echo "FAIL: kernel-harden-check usage exit code"; exit 1; }
	@t=$$(mktemp); printf 'CONFIG_64BIT=y\n# CONFIG_STACKPROTECTOR is not set\n' > $$t; \
	  sh scripts/kernel-harden-check.sh -c $$t --arch x86_64 >/dev/null 2>&1; rc=$$?; rm -f $$t; \
	  [ $$rc -eq 1 ] || { echo "FAIL: kernel-harden-check must fail on a weak config (rc=$$rc)"; exit 1; }
	@sh scripts/kernel-sanity-check.sh build >/dev/null 2>&1; [ $$? -eq 2 ] || { echo "FAIL: kernel-sanity-check usage exit code"; exit 1; }
	@t=$$(mktemp -d); sh scripts/kernel-sanity-check.sh build -b $$t >/dev/null 2>&1; rc=$$?; rmdir $$t; \
	  [ $$rc -eq 1 ] || { echo "FAIL: kernel-sanity-check must reject a non-build directory (rc=$$rc)"; exit 1; }
	@t=$$(mktemp); sh scripts/kernel-sanity-check.sh qemu-script -m loop -c console= > $$t && sh -n $$t && \
	  grep -q 'exit "$$fail"' $$t; rc=$$?; rm -f $$t; [ $$rc -eq 0 ] || { echo "FAIL: kernel-sanity-check qemu-script"; exit 1; }
	@sh scripts/kernel-sanity-check.sh system -q >/dev/null 2>&1; [ $$? -le 1 ] || { echo "FAIL: kernel-sanity-check system"; exit 1; }
	@sh scripts/kernel-secureboot-check.sh --bogus >/dev/null 2>&1; [ $$? -eq 2 ] || { echo "FAIL: kernel-secureboot-check.sh usage exit code"; exit 1; }
	@t=$$(mktemp -d); sh scripts/kernel-secureboot-check.sh fix --yes --only keys --key-dir $$t/k >/dev/null && \
	  sh scripts/kernel-secureboot-check.sh check --only keys --key-dir $$t/k --strict -q >/dev/null && \
	  { ! command -v python3 >/dev/null || sh scripts/kernel-secureboot-check.sh --only keys --key-dir $$t/k --format json | python3 -m json.tool >/dev/null; } && \
	  rm -rf $$t || { echo "FAIL: kernel-secureboot-check.sh fix/check/json ($$t)"; exit 1; }
	@echo "self-tests passed"

clean:
	rm -rf docs/build
