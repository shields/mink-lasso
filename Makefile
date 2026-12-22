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

.PHONY: build coverage diagrams fmt integration lint package probe run sim test version winres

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

lint: actions-lock-verify-local $(GOLANGCI)
	go mod tidy -diff
	$(GOLANGCI) run ./...
	GOOS=windows $(GOLANGCI) run ./...
	bun fmt --no-script --no-config --check

fmt: $(GOLANGCI)
	$(GOLANGCI) fmt ./...
	bun fmt --no-script --no-config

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

actions-lock-install:
	gh extension install github/gh-actions-lock --pin v0.5.1 --force

actions-lock:
	gh actions-lock --no-interactive

actions-lock-verify-local:
	gh actions-lock --verify-local

actions-lock-verify:
	gh actions-lock --verify
