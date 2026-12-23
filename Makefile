# Copyright © 2026 Michael Shields
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

.PHONY: build coverage diagrams fmt integration lint package probe run setup sim test version winres

GO_TEST_FLAGS ?= -race -count=1
COVERAGE_FILE := coverage.out
EXE := dist/Mink Lasso.exe

# Packages held to 100% statement coverage. The walk binding needs a Windows
# desktop session and the main packages are one-liners, so they are excluded.
COVER_PKGS = $(shell go list ./... | grep -v -e /cmd/ -e /internal/ui/walkui)

# gitcalver.org: the committer date of HEAD in UTC, then the number of commits
# reachable from HEAD that share that UTC date.
VERSION ?= $(shell d=$$(TZ=UTC git log -1 --date=format-local:%Y%m%d --format=%cd 2>/dev/null); \
	if [ -n "$$d" ]; then echo "$$d.$$(TZ=UTC git log --date=format-local:%Y%m%d --format=%cd | grep -c "^$$d$$")"; \
	else echo dev; fi)

LDFLAGS := -H windowsgui -s -w -X msrl.dev/mink-lasso/internal/app.version=$(VERSION)

# A Windows version resource also holds the version as four 16-bit numbers, so
# 20260922.2 becomes 2026.9.22.2 (go-winres reads the 09 that sed leaves as 9).
# Its version strings keep the gitcalver form.
FIXED_VERSION := $(or $(shell echo $(VERSION) | sed -nE 's/^([0-9]{4})([0-9]{2})([0-9]{2})\.([0-9]+)$$/\1.\2.\3.\4/p'),0.0.0.0)

# `go tool` builds tools for $(GOOS), so the Windows lint pass needs a
# host-built linter binary.
TOOLS := dist/tools
ifeq ($(OS),Windows_NT)
HOST_EXE := .exe
endif
GOLANGCI := $(TOOLS)/golangci-lint$(HOST_EXE)

$(GOLANGCI): go.mod go.sum
	go build -o $@ github.com/golangci/golangci-lint/v2/cmd/golangci-lint

# package.json pins Bun as its platform builds. Recipes run this machine's as
# $(BUN) because GNU Make 3.81, which macOS ships, finds a recipe's command on
# the PATH it started with; the scripts that recipes run get the exported PATH.
# Windows has no pinned build here and separates PATH with a semicolon, so
# recipes run the Bun on PATH there, and nothing installs it.
.PHONY: bun-install
ifeq ($(OS),Windows_NT)
BUN := bun
bun-install:
else
BUN_BUILD := bun-$(shell uname -sm | LC_ALL=C tr 'A-Z ' 'a-z-' | sed 's/arm64/aarch64/; s/x86_64/x64/')
BUN := $(CURDIR)/node_modules/@oven/$(BUN_BUILD)/bin/bun
BUN_VERSION := $(or $(shell sed -n 's/.*"@oven\/$(BUN_BUILD)":[[:space:]]*"\([^"]*\)".*/\1/p' package.json),none)
export PATH := $(dir $(BUN)):$(PATH)

# Every target that runs Bun depends on bun-install, which runs on every make:
# bun install finds what is out of date and changes nothing otherwise. bun.lock
# is a prerequisite because, with no lockfile, bun install --frozen-lockfile
# installs whatever it resolves and succeeds. CI bootstraps from packageManager,
# so it must equal the pinned version. The install runs the pinned build when it
# is current and otherwise a Bun from outside node_modules, since the build it
# replaces may be broken or too old to read bun.lock. Its report goes to stderr
# so that stdout carries only the output of the targets that depend on it. bun
# install only warns when a download fails and keeps an older build, so the
# version is checked afterwards. The recipe deletes nothing in node_modules,
# since another make's install may be writing the build.
bun-install: bun.lock
	@grep -q '"packageManager":[[:space:]]*"bun@$(BUN_VERSION)"' package.json || { echo "package.json must pin @oven/$(BUN_BUILD) and set packageManager to bun@ that version." >&2; exit 1; }
	@if test "$$($(BUN) --version 2>/dev/null)" = "$(BUN_VERSION)"; then $(BUN) install --frozen-lockfile >&2; else PATH='$(subst ','\'',$(subst $(dir $(BUN)):,,$(PATH)))' bun install --frozen-lockfile >&2; fi
	@test "$$($(BUN) --version 2>/dev/null)" = "$(BUN_VERSION)" || { echo "bun install did not install Bun $(BUN_VERSION) at $(BUN). Remove node_modules/@oven/$(BUN_BUILD)/package.json and run make again; if that fails, run bun pm cache rm first." >&2; exit 1; }
endif

setup: bun-install

lint: bun-install actions-lock-verify-local $(GOLANGCI)
	go mod tidy -diff
	$(GOLANGCI) run ./...
	GOOS=windows $(GOLANGCI) run ./...
	$(BUN) fmt --no-script --no-config --check

fmt: bun-install $(GOLANGCI)
	$(GOLANGCI) fmt ./...
	$(BUN) fmt --no-script --no-config

test:
	go test $(GO_TEST_FLAGS) ./...

coverage:
	@untested=$$(go list -f '{{if not (or .TestGoFiles .XTestGoFiles)}}{{.ImportPath}}{{end}}' $(COVER_PKGS)); \
	if [ -n "$$untested" ]; then echo "FAIL: packages without tests:"; echo "$$untested"; exit 1; fi
	go test $(GO_TEST_FLAGS) -covermode=atomic -coverprofile=$(COVERAGE_FILE) $(COVER_PKGS)
	@LC_ALL=C awk 'NR>1{t+=$$2;if($$3>0)c+=$$2} \
	  END{printf "Coverage: %.1f%%\n",(t>0?100*c/t:0); \
	  if(c!=t){print "FAIL: coverage is not 100.0%; uncovered blocks:";exit 1}}' $(COVERAGE_FILE) \
	  || { awk 'NR>1&&$$2>0&&$$3==0' $(COVERAGE_FILE); exit 1; }

version:
	@echo $(VERSION)

winres:
	go tool go-winres make --in build/winres.json --out cmd/mink-lasso/rsrc --arch amd64

MMDC_IMAGE := ghcr.io/mermaid-js/mermaid-cli/mermaid-cli:12.0.1@sha256:18938e53497376d524e04b1fc0bf7b6d61a491ce9ff7032bb2855d57155acb10
# The container runs as the caller so it can write to the checkout, and that
# user needs a HOME that Chrome can write to.
MMDC := docker run --rm -u "$$(id -u):$$(id -g)" -e HOME=/tmp -v "$(CURDIR):/data" $(MMDC_IMAGE) -b transparent

diagrams:
	for f in docs/*.mmd; do \
		[ -e "$$f" ] || continue; \
		base=$${f%.mmd}; \
		$(MMDC) -i "$$f" -o "$$base.svg" && \
		$(MMDC) -i "$$f" -o "$$base-dark.svg" -t redux-dark-color || exit 1; \
	done

# The version exists only at build time, so the version resource is patched into
# the exe instead of living in the committed .syso.
build:
	CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "$(LDFLAGS)" -o "$(EXE)" ./cmd/mink-lasso
	sed -e 's/@FIXED_VERSION@/$(FIXED_VERSION)/' -e 's/@VERSION@/$(VERSION)/' build/version.json > dist/version.json
	go tool go-winres patch --in dist/version.json --no-backup "$(EXE)"

# GitHub replaces spaces in release asset names; a ZIP preserves the exe's name.
package: build
	zip -j -FS dist/mink-lasso.zip "$(EXE)"

# Run the app natively in headless mode, e.g. against the simulator:
#   make run RUN_ARGS="-watch /tmp/w -serial G3-1 -address 127.0.0.1:65535"
run:
	go run ./cmd/mink-lasso -headless $(RUN_ARGS)

sim:
	go run ./cmd/masso-sim $(SIM_ARGS)

# Runs against a real controller; every test skips unless MINK_LASSO_SERIAL is set.
integration: build
	MINK_LASSO_EXE="$(CURDIR)/$(EXE)" go test -tags integration -count=1 -v -timeout 15m ./internal/integration/...

# Runs the opt-in controller probes that check docs/protocol.md; every
# probe skips unless MINK_LASSO_SERIAL is set. See README.md's "Controller
# probes" section.
probe:
	MINK_LASSO_PROBE=1 go test -tags integration -run '^TestProbe$$' -count=1 -v -timeout 30m ./internal/integration/...

.PHONY: actions-lock-install actions-lock actions-lock-verify-local actions-lock-verify

# `gh extension install` leaves an installed extension unchanged, and `--force`
# upgrades an out-of-date one to the latest release, unpinned. Remove it first.
actions-lock-install:
	installed=$$(gh extension list) && \
		if printf '%s\n' "$$installed" | grep -q '^gh actions-lock[[:space:]]'; then gh extension remove actions-lock; fi
	gh extension install github/gh-actions-lock --pin v0.5.1

actions-lock:
	gh actions-lock --no-interactive

actions-lock-verify-local:
	gh actions-lock --verify-local

actions-lock-verify:
	gh actions-lock --verify
