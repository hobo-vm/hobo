RELEASE := .build/release
# Laid out as Homebrew lays out a formula (docs/design.md decision 22): the CLI in bin/hobo and the
# payloads (agents, hobo-ui, Windows boot files and scripts, VM icon signs) in share/hobo beside it.
STAGE := .build/hobo
BIN := $(STAGE)/bin/hobo
PREFIX ?= /usr/local

.DEFAULT_GOAL := help
.PHONY: help build sign install install-release release release-test test integration-test build-test integration-lock test-vms ci-install ci-uninstall readme readme-check windows-ui windows-ui-check android-ui android-ui-check site site-preview site-deploy site-test clean

help: ## List targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-18s %s\n", $$1, $$2}'

build: ## Release build
	swift build -c release

# The staged tree, signed with the identity HOBO_SIGN_IDENTITY names ("-" is ad hoc), else with the
# first Developer ID in the keychain, else ad hoc. macOS takes each ad-hoc build for a new app, and
# asks again for what the last was allowed; under a Developer ID they are all one app. Its Mach-O
# files are signed with the hardened runtime: the CLI with the virtualization entitlement, and the two
# that run in macOS guests. Under a named identity, as in make release, each gets a secure timestamp
# too, which notarization needs; under one found here none does, so a build needs no network.
GUEST_MACHO := $(STAGE)/share/hobo/hobo-ui $(STAGE)/share/hobo/hobo-agent-darwin
# By its SHA-1, as a renewed certificate has the name of the one before it.
FOUND_IDENTITY = $(shell security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application: / {print $$2; exit}')
# filter-out, not filter: an identity's name is several words, and one of them may be a "-".
SIGN_AS = $(if $(HOBO_SIGN_IDENTITY),"$(HOBO_SIGN_IDENTITY)" $(if $(filter-out -,$(HOBO_SIGN_IDENTITY)),--timestamp),"$(or $(FOUND_IDENTITY),-)" --timestamp=none)
CODESIGN = codesign --force --options runtime --sign $(SIGN_AS)
sign: build ## Stage .build/hobo (bin/hobo, share/hobo, Aizy's plugin) and sign it: the CLI with the virtualization entitlement
	rm -rf $(STAGE)
	install -d $(STAGE)/bin $(STAGE)/share/hobo
	install -m 755 $(RELEASE)/hobo $(BIN)
	cp -R $(RELEASE)/hobo_HoboVM.bundle/Contents/Resources/ $(STAGE)/share/hobo/
	install -d $(STAGE)/share/aizy/plugins/hobo
	install -m 644 aizy-plugin/aizy.json $(STAGE)/share/aizy/plugins/hobo/
	$(CODESIGN) $(GUEST_MACHO)
	$(CODESIGN) --entitlements entitlements.plist $(BIN)

# Copies the staged tree into PREFIX (with sudo if it needs it), removes the hobos that would shadow
# it (Homebrew's, and the binary older builds installed in ~/.local/bin), and refreshes hobo's global
# Claude skill if one is installed, so it matches the new binary.
SKILL := $(HOME)/.claude/skills/hobo/SKILL.md
install: sign ## Install bin/hobo and share/hobo under PREFIX (default /usr/local)
	@if command -v brew > /dev/null && brew list --formula hobo > /dev/null 2>&1; then \
	  echo "install: uninstalling the hobo Homebrew installed, which would shadow this build"; \
	  brew uninstall --formula hobo; fi
	@copy='rm -f $(PREFIX)/bin/hobo && rm -rf $(PREFIX)/share/hobo && install -d $(PREFIX)/bin $(PREFIX)/share/hobo && install -m 755 $(BIN) $(PREFIX)/bin/hobo && ditto $(STAGE)/share/hobo $(PREFIX)/share/hobo'; \
	  sh -c "$$copy" 2>/dev/null || sudo sh -c "$$copy"
	rm -f $(HOME)/.local/bin/hobo
	@if grep -qs '^hobo-version:' $(SKILL); then $(PREFIX)/bin/hobo claude install; fi
	@echo "A shell that already ran hobo remembers its old path: run hash -r there, or open a new shell"

# The way back: scripts/install-release.sh installs the tap's newest release with Homebrew, then
# removes what install put under PREFIX.
install-release: ## Go back to the release: brew install hobo-vm/tap/hobo, then remove the make install copy under PREFIX
	PREFIX="$(PREFIX)" scripts/install-release.sh

# A release is cut from origin's main (this repo's with UNPUSHED=1) by scripts/release.sh, in a clone of its own; scripts/package.sh makes what it publishes.
release: ## Release origin's main once its recorded tests passed: tarball, tag, GitHub release and Homebrew tap, then install-release (VERSION=x.y.z, default the next minor; FULL_TEST=1 runs the tests here; UNPUSHED=1 does too, and releases main here with its unpushed commits)
	VERSION="$(VERSION)" PREFIX="$(PREFIX)" FULL_TEST="$(FULL_TEST)" UNPUSHED="$(UNPUSHED)" scripts/release.sh

release-test: sign ## Package .build/dist (tarball, formula), brew install the formula from the local tarball, and boot a macOS and a Linux guest with it
	$(KEPT_VMS) scripts/package.sh --test

test: readme-check windows-ui-check android-ui-check site-test ## README and hobo ui backend checks, the docs site's checks, the release scripts' tests, then unit tests
	Tests/release/changelog-test.sh
	Tests/release/stop-test-vms-test.sh
	Tests/release/integration-test-test.sh
	Tests/release/build-test-needed-test.sh
	Tests/release/release-test.sh
	Tests/release/guest-check-test.sh
	Tests/release/notarize-test.sh
	Tests/release/sign-test.sh
	Tests/release/install-release-test.sh
	Tests/release/ci-test.sh
	node --test scripts/ci-scrub.test.mjs
	swift test
	cd Agent && go test ./...

# README.md's feature tour is generated from docs/features/*.md (site/scripts/readme.mjs).
readme: ## Regenerate README.md's features from docs/features
	node site/scripts/readme.mjs

readme-check: ## Fail if README.md is out of date with docs/features
	node site/scripts/readme.mjs --check

# hobo ui's Windows backend is built in a Windows VM and committed (scripts/windows-ui.sh).
windows-ui: ## Rebuild hobo ui's Windows backend in a Windows build VM
	scripts/windows-ui.sh build

windows-ui-check: ## Fail if hobo ui's Windows backend is out of date with UIWindows/
	scripts/windows-ui.sh check

# hobo ui's Android helper is built with a JDK and the Android SDK and committed (scripts/android-ui.sh).
android-ui: ## Rebuild hobo ui's Android helper, which needs a JDK and the Android SDK
	scripts/android-ui.sh build

android-ui-check: ## Fail if hobo ui's Android helper is out of date with UIAndroid/
	scripts/android-ui.sh check

site: ## Build the hobo.gsquared.app docs site from docs/ into site/dist
	scripts/site.sh build

site-preview: ## Serve the docs site with live reload from docs/, and open it in the browser
	scripts/site.sh preview

site-deploy: ## Build the docs site and publish it to hobo.gsquared.app; make release does this too
	scripts/site.sh deploy

site-test: ## Test of the docs site's scripts, then its check of the pages: links, images, and nothing private
	node --test 'site/scripts/*.test.mjs'
	node site/scripts/check.mjs

# The test runner can't hold the entitlement, so VM tests drive the signed binary. A host-wide
# lock queues runs from different worktrees: only 2 macOS guests fit on a host. Inside it,
# scripts/integration-test.sh stops the VMs a killed run left, before the tests and after them, and
# first waits for an unlocked screen, a free macOS VM slot and the kept VMs, HOBO_INTEGRATION_WAIT
# seconds at most (600).
INTEGRATION_LOCK := $(or $(HOBO_HOME),$(HOME)/.hobo)/integration.lock
# The kept VMs the guest tests clone, built from Tests/HoboVMTests/recipes by test-vms. Set one
# empty to leave that guest out; a missing one stops the run before its tests.
HOBO_MACOS_VM ?= macos27
HOBO_MACOS26_VM ?= macos26
HOBO_LINUX_VM ?= ubuntu26
HOBO_WINDOWS_VM ?= windows11
KEPT_VMS = HOBO_MACOS_VM=$(HOBO_MACOS_VM) HOBO_MACOS26_VM=$(HOBO_MACOS26_VM) HOBO_LINUX_VM=$(HOBO_LINUX_VM) HOBO_WINDOWS_VM=$(HOBO_WINDOWS_VM)
# The iOS simulator test makes its own simulator, from a runtime Xcode has. Set it empty to leave it out.
HOBO_IOS_SIMULATOR ?= 1
# The Android emulator test makes its own too, from a system image the Android SDK here has.
HOBO_ANDROID_EMULATOR ?= 1
integration-test: sign ## Tests that drive the signed binary, on clones of the kept VMs
	@mkdir -p $(dir $(INTEGRATION_LOCK))
	$(KEPT_VMS) HOBO_IOS_SIMULATOR=$(HOBO_IOS_SIMULATOR) HOBO_ANDROID_EMULATOR=$(HOBO_ANDROID_EMULATOR) HOBO_INTEGRATION=1 HOBO_BIN=$(abspath $(BIN)) lockf $(INTEGRATION_LOCK) scripts/integration-test.sh

# The builds take longer than all the other tests and test only create, so they run nightly and for
# a change to what they cover (scripts/build-test-needed.sh; CONTRIBUTING.md lists it).
HOBO_OS_BUILDS ?= macos linux windows
build-test: sign ## Build each guest OS from scratch with the signed binary and check it (HOBO_OS_BUILDS="linux" for some; Windows needs HOBO_WINDOWS_ISO)
	@mkdir -p $(dir $(INTEGRATION_LOCK))
	HOBO_OS_BUILDS="$(HOBO_OS_BUILDS)" HOBO_INTEGRATION=1 HOBO_BIN=$(abspath $(BIN)) lockf $(INTEGRATION_LOCK) scripts/integration-test.sh builds

integration-lock: ## Print the path of the integration tests' lock (scripts/ci.sh looks whether it is free)
	@echo $(INTEGRATION_LOCK)

test-vms: sign ## Build the kept VMs the guest tests clone, any that are missing (Windows needs HOBO_WINDOWS_ISO)
	$(KEPT_VMS) HOBO_BIN=$(abspath $(BIN)) scripts/test-vms.sh

# main is tested on the Mac that does hobo's testing, after merges and every night, by a
# LaunchAgent that runs scripts/ci.sh; make release reads its results.
ci-install: ## Test main on this Mac after merges and every night (scripts/ci.sh)
	scripts/ci.sh install

ci-uninstall: ## Stop testing main on this Mac
	scripts/ci.sh uninstall

clean: ## Remove build products
	swift package clean
