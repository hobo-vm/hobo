# Contributing to hobo

hobo is a CLI for ephemeral macOS, Linux and Windows VMs on Apple Silicon Macs, built on Apple's
Virtualization framework. This file covers building it, testing it, and getting a change merged.
The design record is [`docs/design.md`](docs/design.md): read it before an architectural change,
and update it when a decision changes.

## Setup

- An Apple Silicon Mac on macOS 27 or later, with Xcode 27 (Swift 6.4+).
- `brew install lld go node`. The Windows boot driver (`Firmware/WindowsBoot`) and the guest agent
  (`Agent/`, Go) are compiled during the Swift build. Node runs the docs scripts and the site.

## Building and testing

| Command | What it does |
| --- | --- |
| `swift build` | Debug build |
| `make test` | README and Windows backend checks, the docs site's checks (`make site-test`), the scripts' own tests, `swift test`, and `go test` in `Agent/` |
| `make sign` | Release build staged in `.build/hobo` (`bin/hobo`, `share/hobo`), and `aizy-plugin/` as `share/aizy/plugins/hobo`, signed (see [Signing](#signing)), the CLI with the virtualization entitlement |
| `make install` | `make sign`, then copies `bin/hobo` and `share/hobo` under `/usr/local` (`PREFIX`), uninstalling a hobo Homebrew installed. Aizy's plugin comes only with Homebrew's |
| `make install-release` | The way back: installs the newest release with Homebrew (`brew install hobo-vm/tap/hobo`, or `brew upgrade`), then removes the `make install` copy under `PREFIX` and the tap `make release-test` left, and says which hobo is now on `PATH` |
| `make help` | Every target |

After either switch, a shell that already ran `hobo` remembers the old path: run `hash -r` there,
or open a new one, or bash fails with `No such file or directory`.

`make test` is what a change has to pass. It needs no VMs.

### Signing

`make sign`, and so every target that builds on it, signs with the first Developer ID Application
certificate in your keychain, and ad hoc when there is none, which works too. The difference is what
macOS remembers: it takes every ad-hoc build for a new app, and asks again for whatever you allowed
the last one, while builds signed with a Developer ID are all one app. `HOBO_SIGN_IDENTITY` names
another identity, and `HOBO_SIGN_IDENTITY=-` signs ad hoc. Only a named identity adds Apple's secure
timestamp, which needs the network and which only a release needs.

Signing with a certificate needs its key, and the keychain is locked in an SSH session, where codesign
then fails with `errSecInternalComponent`. Run `security unlock-keychain` first, or sign ad hoc.

An Android emulator can put up one dialog of its own, for `qemu-system-aarch64-headless`, when an
app in it looks for devices on the local network. It is Google's program under Google's signature,
so one answer lasts, and hobo works the same either way.

### Tests that boot VMs

Creating or starting a VM needs the `com.apple.security.virtualization` entitlement
(`entitlements.plist`), which only a signed build has. The test runner can't hold it, so the
VM tests in `Tests/HoboVMTests` drive the signed binary from `make sign`, and run only through
`make integration-test`.

Most of them run on throwaway clones of four kept VMs: `macos27`, `macos26`, `ubuntu26` and
`windows11`. Everything is tested on macOS 27; on macOS 26, an older guest than the host, only that
hobo-agent and `hobo ui` work in it. Build any that are missing first:

```sh
make test-vms HOBO_WINDOWS_ISO=~/Downloads/Win11_Arm64.iso   # Windows needs a Windows on Arm ISO
make integration-test
```

- `HOBO_MACOS_VM=`, `HOBO_MACOS26_VM=`, `HOBO_LINUX_VM=` or `HOBO_WINDOWS_VM=` set empty leaves that
  guest out; `HOBO_MACOS_VM` is the macOS 27 one. A kept VM that is missing fails its tests rather
  than skipping them.
- `make test-vms` leaves a kept VM that is already there as it is, so a change to its recipe
  (`Tests/HoboVMTests/recipes`) doesn't reach it. The recipes give each guest 4 GB of memory, for a Mac
  with 16 GB: `hobo set macos27 --memory 4GB` brings one built with more down to that, as it does
  `windows11`. For any other change, delete the kept VM and build it again.
- The iOS simulator test makes its own simulator, so it needs Xcode with an iOS runtime
  (`xcodebuild -downloadPlatform iOS`). `HOBO_IOS_SIMULATOR=` set empty leaves it out.
- The Android emulator test makes its own emulator, so it needs the Android SDK's `emulator`,
  `platform-tools` and an `arm64-v8a` system image. `HOBO_ANDROID_EMULATOR=` set empty leaves it out.
- The guests are tested one after another, so that a Mac with 16 GB of memory can run them all. A
  suite that boots a guest says so with `.oneGuestAtATime` (`Tests/HoboVMTests/OneGuestAtATime.swift`);
  the others run alongside.
- A Mac runs at most two macOS guests at once, so `make integration-test` takes a host-wide lock,
  and runs from different checkouts queue. Inside it, before the tests and after them, it stops the
  VMs a killed run of this checkout left running (`scripts/stop-test-vms.sh`): a test that is
  killed never reaches its own `hobo stop`.
- Before the tests it checks what would fail them whatever the change (`scripts/integration-test.sh`):
  the screen must be unlocked (a suspended VM can't be resumed while it is locked), a macOS VM slot
  free, counting every app's VMs, and the kept VMs there and stopped. It waits up to 10 minutes for
  the screen, a slot or a running kept VM, saying which, and stops at once for a kept VM that is
  missing. `HOBO_INTEGRATION_WAIT=` sets how many seconds it waits; `0` doesn't wait. It keeps the
  display awake while it runs, and says at the end if the screen locked all the same.
- Run it for a change that touches VMs, guests or the agent. Say in the PR which guests you ran.

### The build tests

`make integration-test` builds no OS. The tests that do, a `hobo create` of macOS, of Ubuntu without
and with its desktop, and of Windows (`Tests/HoboVMTests/OSBuildTests.swift`), take longer than all
the others together, depend on downloads and test only `create`. They have a target of their own:

```sh
make build-test HOBO_WINDOWS_ISO=~/Downloads/Win11_Arm64.iso   # without an ISO, no Windows build
make build-test HOBO_OS_BUILDS=linux                           # some guests only: macos linux windows
```

They use no kept VMs, and take the same lock. The Mac that tests `main` runs them every night. Run
them yourself for a change to creation, provisioning or a guest's setup, which is one that touches
any of these:

<!-- build-test-paths:start -->
- Creating a VM: `Sources/HoboVM/VMCreator.swift`, `Sources/HoboVM/*VMBundle.swift`,
  `Sources/HoboVM/GuestVM.swift`, `Sources/HoboVM/GuestSSH.swift`,
  `Sources/HoboVM/AttachedDisks.swift`, `Sources/HoboVM/GuestDataVolume.swift`,
  `Sources/HoboVM/SIPRecoveryStep.swift`, `Sources/HoboCore/GPTHeader.swift`
- Install images: `Sources/HoboCore/ImageIndex.swift`, `Sources/HoboCore/IPSWCatalog.swift`,
  `Sources/HoboCore/UbuntuCatalog.swift`, `Sources/HoboVM/WindowsInstallMedia.swift`,
  `Firmware/WindowsBoot`, `Plugins/WindowsBootPlugin`
- Recipes and provisioning: `Sources/HoboCore/Recipe*.swift`, `Sources/HoboCore/Provisioner.swift`,
  `Sources/HoboVM/Provisioning.swift`
- A guest's setup: `Sources/HoboCore/Conventions.swift`, `Sources/HoboCore/SeededSetup.swift`,
  `Sources/HoboCore/GUITestingGrants.swift`, `Sources/HoboCore/CloudInit.swift`,
  `Sources/HoboCore/WindowsGuest.swift`, `Sources/HoboVM/Resources/Windows`
- What create installs of the agent: `Agent/stub.go`, `Agent/main.go`, `Agent/protocol.go`,
  `Agent/platform_*.go`, `Agent/vsock_*.go`, `Agent/gnome_linux.go`, `Agent/gnome-extension`,
  `Agent/build.sh`, `Plugins/HoboAgentPlugin`
- The tests: `Tests/HoboVMTests/OSBuildTests.swift`
<!-- build-test-paths:end -->

`scripts/build-test-needed.sh` reads that list, and prints which of them your branch changed. Add a
file here when it starts to decide what `create` makes, and change its entry when it moves: `make
test` fails for an entry that matches nothing.

### Tests of main

Nobody has to remember to test `main`: the Mac that does hobo's testing does it every night
(`scripts/ci.sh`). A merge or a push starts nothing. Set it up once on that Mac, which needs
everything `make integration-test` does (the kept VMs, Xcode's iOS runtime, the Android SDK) and
`gh` signed in with access to the repo. Set it never to lock its screen, or the VM tests wait for
you to unlock it:

```sh
make ci-install      # clones the repo to ~/.hobo/ci/checkout and loads a LaunchAgent
make ci-uninstall    # stops it, and a run that is going; the checkout, todos and logs stay
```

`make ci-install` needs `bd` (`brew install beads`) and a checkout with the project's todos in it: it
copies them to `~/.hobo/ci/todos`, where the runner files failures and sees who has the macOS VM slot.

- **Every night**, from 01:00 and until 07:00 at the latest: `make test` five times, then each kept VM's
  recipe built from scratch as `nightly-macos`, `nightly-macos26`, `nightly-linux` and
  `nightly-windows`, tested once and deleted, then `make build-test`, then `make integration-test`
  three times. A test that fails in any pass fails the night. Windows is built only when
  `~/.hobo/ci/config` names an installer (`HOBO_WINDOWS_ISO=<path>`); the top of `scripts/ci.sh`
  lists what else that file may set.
- **Results** are commit statuses on the commit that ran: `hobo/test`, `hobo/vm-tests`,
  `hobo/build-tests` and `hobo/nightly`. A commit passed a set of tests when one of the night's
  passes did, and the status names what failed in the others. `scripts/ci.sh status` prints those of
  `origin/main`, and the open test failures. `make release` looks up the last commit that passed
  each set (see [Releasing](#releasing)).
- **To see or stop it:** on the Mac it runs on, `scripts/ci.sh running` says which commit is being
  tested and since when, and `scripts/ci.sh stop` stops it and deletes its VMs.
- **A failure** files a todo (see [Issues and todos](#issues-and-todos)) titled
  `Test failure on main: <test>`, a P1 bug labelled `test-failure`, with the failed test's output,
  or adds a comment to the unfinished todo with that title. Close it with the fix, as any todo.
  The full log stays on the testing Mac, in `~/.hobo/ci/logs/<commit>/`, for 30 days.
- **It gives way.** It doesn't start while `make release` runs on the same Mac, which offers to stop
  one that is going. It never waits in line for the integration lock, and takes it anew for each
  pass, so your `make integration-test` waits for one pass at most. While a `slot:macos-vm`
  todo is in progress, no VM test runs; a nightly that finds no VM result since the night before
  then runs them without the macOS guests. When the Mac isn't ready for the VM tests (the screen
  is locked, or a kept VM is in use) it asks again until 07:00, and the nightly's result says so.
- The runner's own log is `~/.hobo/ci/ci.log`. launchd doesn't wake a sleeping Mac, so on a
  laptop schedule a wake before the nightly: `sudo pmset repeat wakeorpoweron MTWRFSU 00:55:00`.

### hobo ui's Windows backend

`Sources/HoboVM/Resources/UI/hobo-ui-windows.exe` is built from `UIWindows/` and committed, and
`make test` fails while it is older than its sources. After changing `UIWindows/`, rebuild it
with `make windows-ui`. That runs the build in a Windows VM called `windows-build`;
`scripts/windows-ui.sh` says how to make one.

### hobo ui's Android helper

`Sources/HoboVM/Resources/UI/hobo-ui-android.jar` is built from `UIAndroid/` and committed in the
same way. After changing `UIAndroid/`, rebuild it with `make android-ui`, which needs Java and the
Android SDK's `platforms;android-36` and `build-tools;36.0.0`.

### Spikes and manual probes

hobo cleans up what it starts itself. It does not clean up what a spike in `spikes/` or a
manual probe starts by hand outside hobo: `simctl` devices in a private device set,
`idb_companion`, helper daemons, emulators. Shut down and delete each of these before the session
ends, even when the spike fails or stops partway, and say in the final report that you did. A
device in a private set (`simctl --set`) doesn't show in a plain `xcrun simctl list`, so nobody
else will find it. One left booted in a temporary folder keeps running after the nightly cleanup
removes its files, and its services crash over and over, filling the screen with crash reports.
Give a new spike's cleanup steps in its README, next to the commands that start things.

## Releasing

A release is a `v<version>` tag, a GitHub release with a tarball of the staged tree, and the
formula in [`hobo-vm/homebrew-tap`](https://github.com/hobo-vm/homebrew-tap), which is what
`brew install hobo-vm/tap/hobo` installs. A maintainer cuts one from `main`:

```sh
make release
```

A release is signed with a Developer ID and notarized by Apple, so it needs two things on the
release Mac, which never go in the repo:

- A **Developer ID Application** certificate and its key, in the login keychain. `make release`
  uses the one the keychain has, or the one `HOBO_SIGN_IDENTITY` names when there are several.
- An **App Store Connect API key** for Apple's notary service, the one your apps share:
  `~/.config/gsquared-beta/app-store-connect.env` sets `ASC_KEY_ID` and `ASC_ISSUER_ID`, and the
  key is `app-store-connect/AuthKey_<ASC_KEY_ID>.p8` beside it. `ASC_ENV` names another such
  file. It is a file and not a notarytool keychain profile, which can't be read while the screen
  is locked.

`make release` checks both before it builds, and refuses without them: there is no ad-hoc release.

No file states the version: a build takes it from the checkout's tags (`git describe`, in
`scripts/version.sh`), so `hobo --version` prints `0.2.0` when built at `v0.2.0` and
`0.2.0-3-g1a2b3c4` three commits later.

It takes no options. What there is to choose, it asks before it builds anything, and Enter takes the
usual answer:

- **The nightly tests**, when they are running on this Mac: stop them, or let them compete.
- **Commits on your `main` that `origin` doesn't have:** push and release them (Enter); release them
  but keep them private until the release is published, for a fix that mustn't be public before the
  version that has it; or leave them out. When `origin`'s `main` also has commits that yours lacks,
  and all of them are earlier releases' own, it first offers to merge them into your `main` (Enter),
  since yours can't be released without them. When they are someone else's work, merge them in
  yourself first, with `git pull --no-rebase origin main`.
- **The version:** Enter takes the next minor after the latest tag.
- **The VM tests (35 minutes) and the OS builds (40 minutes):** run each here first, or skip it.
  There is no question about tests the nightly saw pass on this very commit. Otherwise you see the
  last commit that passed them, what failed since, and the risk of skipping them: Claude
  (`scripts/release-risk.sh`, with the `claude` command) reads what changed since that commit and
  says what could break. Enter skips them when the risk is low, and otherwise runs them, as it does
  when the risk couldn't be assessed.

`make test`, and a check that the signed build installs and boots a macOS and a Linux guest, always
run. What you skip, the next nightly tests, so a regression in what only those tests cover can be
out before it is found.

It works in a clone of its own, `~/.hobo/release/checkout`, so you can run it from any branch, and go
on making worktrees and merging while it runs. Your `main` changes only by a merge of `origin`'s
`main` into it: at the start if you say so, and at the end (step 9). `scripts/release.sh` does this:

1. It refuses while a closed todo has neither a changelog entry nor a skip line (see
   [Changelog](#changelog)), asks the questions above, and then pushes your `main` if you chose
   that.
2. It makes `ChangeLog.md`'s Unreleased section the version's, and commits and tags that in the
   clone.
3. It runs `make test` and the slow tests you chose. `make release-test` then builds it signed with
   the Developer ID, packages it, installs it with Homebrew, and boots a macOS and a Linux guest
   with it, so it needs those two kept VMs.
4. `scripts/notarize.sh` sends the tarball's Mach-O files (`bin/hobo`, and `hobo-ui` and
   `hobo-agent-darwin`, which run in macOS guests) to Apple's notary service and waits for it to
   accept them, which takes a few minutes. A rejection prints the notary log.
5. It shows what it would publish and asks. If you say no, or anything failed, the clone is deleted
   and nothing has left your machine but the commits you chose to push. Ctrl-C does the same: it
   stops the running step (killing it if it hasn't stopped after 30 seconds, or at a second Ctrl-C).
   What a run killed outright (`kill -9`) leaves, the next `make release` deletes.
6. If you say yes, it pushes the tag, creates the GitHub release with the version's changelog
   section as its notes, commits the formula to the tap, and pushes the release's commit to `main`
   last, merged with whatever `main` got meanwhile. If one of these fails, it says what is left to
   do by hand and keeps the clone for it.
7. It publishes the docs site from the release's commit (`scripts/site.sh deploy`; see
   [Docs](#docs)), so the site describes the hobo people install. The release stands if that fails,
   and it prints `run: make site-deploy`.
8. It runs `make install-release`, which installs the release as a user would, with `brew install
   hobo-vm/tap/hobo`, and removes a `make install` build, so your Mac runs what was just published.
   It checks that Homebrew's `hobo --version` prints the new version, and then removes the local
   tap step 3 installed from, `hobo-vm/release-test`: with a hobo in two taps, `brew upgrade hobo`
   refuses ("Formulae found in multiple taps").
9. It merges `origin`'s `main`, which now has the release's commit, into your `main`, where that is
   checked out, so that the next release can take what you merge from here on. It is a merge and
   never a rebase, which would rewrite merged commits that aren't pushed yet. When it can't (`main`
   is checked out nowhere, its checkout has uncommitted changes, or the two don't merge by
   themselves), it changes nothing and prints the command that does it, `git pull --no-rebase
   origin main`; the release is out either way. Never a plain `git pull` where `pull.rebase` or
   `branch.main.rebase` is set.

`make release-test` is the part to run when you change the packaging. It writes the tarball and
the formula to `.build/dist`, installs the formula with Homebrew from the local tarball (through
a local tap, `hobo-vm/release-test`) and runs `brew test`, then checks that the binaries Homebrew
installed are the packaged ones byte for byte, so their signature survives, and boots throwaway
clones of the kept macOS and Linux VMs with the installed hobo and runs a command in each
(`scripts/guest-check.sh`; `HOBO_MACOS_VM=` or `HOBO_LINUX_VM=` set empty leaves one out). Nothing is published. If Homebrew
already had a hobo installed, this build replaces it, and stays with its tap until `make
install-release` goes back to the release and removes the tap; otherwise the test uninstalls its
own, so it doesn't shadow a `make install` build, and removes the tap, also when it fails.

The formula is generated from `packaging/hobo.rb.in`: edit that, never the tap's copy, which the
next release overwrites.

## Rules of the codebase

- **All logic lives in `HoboCore` and `HoboVM`.** The CLI (`Sources/hobo`) and the MCP server
  (`HoboMCP`) are thin frontends over them and must not diverge.
- **Each VM is owned by its own `hobo _vm-run` process under launchd.** Clients talk to it over a
  Unix socket (`HoboControl`). State on disk is the source of truth; there is no central daemon.
- **hobo never takes focus on the host.** VM processes use the `.accessory` activation policy, and
  tests never open host windows or touch the Dock. Test inside guests over SSH or the agent, never
  by driving the host's UI.
- **Never `await` between a `Process`'s `run()` and `waitUntilExit()`.** `waitUntilExit` on a
  thread other than the one that launched the process can block for good. Wait on a
  `terminationHandler` instead (`spikes/waituntilexit`).
- **macOS 27 is the minimum** (`Package.swift`), so macOS 27 APIs need no availability checks.
  The exception is the package `HoboUI/`: `hobo-ui` runs inside macOS guests, back to macOS 15, so
  it is built for that, and what it does has to work there.
- **An upgrade keeps what people have.** hobo is public, and people run it with VMs, recipes and
  scripts they made with earlier releases. See [Compatibility](#compatibility).

## Compatibility

What an upgrade promises, counting from any released version (decision 31 in `docs/design.md` says
why). What it says of kept VMs, their snapshots' disks and recipes doesn't end at 2.0.0. [Getting started](docs/site/getting-started.md#upgrading) tells users the same, so change both
together.

- **Kept VMs, simulators and emulators keep working.** One made by any release still lists, starts,
  clones, snapshots and deletes as it did, with its disk and its snapshots' disks, and nobody has to
  build it again to keep it. A field added to a stored file (`config.json`, `snapshot.json`,
  `run.json`) is optional or has a default (`MissingAs`), and hobo converts a format that has to
  change. A new feature or a fix inside the guest may need a newly built VM; its changelog line says
  so.
- **Saved memory is best effort.** A suspended VM or a live snapshot may not resume after an upgrade.
  hobo then says so, keeps the saved state and points to `hobo start --cold`. It never discards
  memory by itself.
- **Running VMs may need a restart, never a power cut.** An upgrade doesn't disturb a running VM. A
  new command may refuse one that an older hobo started, with an error that says to restart it, and
  the changelog says when a release needs that. `hobo list` and a plain `hobo stop` must keep working
  on it, so a change that bumps `ControlProtocol.version` has to keep `status` and `stop` working
  with VM processes that speak the older versions.
- **Commands, flags, exit statuses and `--json`.** Additions are free in any release. From 1.0.0,
  removing or renaming one, or changing what it means, waits for 2.0.0. Within 1.x a better name may
  be added, and the old form then keeps working until 2.0.0, with a warning on stderr. Only a
  security fix may break something at once, with a line under Changed that says what to do instead.
  Text for people (tables, messages, the wording of errors) isn't covered. A VM's `config` in
  `--json` has a field list of its own (`VMSummary.Config`), so a field added to `config.json` stays
  private until it is added there.
- **Recipes.** One that was valid for a release stays valid and means the same. New keys are
  optional, and a change to an existing key keeps the old form working, past 2.0.0 too; only a
  security fix may break one, with a changelog line. What hobo sets up in every new VM may change,
  with a changelog line. What a recipe downloads is outside hobo's control.
- **The host and the guest agent need no compatibility.** A guest fetches the agent from its host at
  every boot, so their protocol may change freely, with a bump of its version (decided 2026-12-17,
  #85). Only a resumed VM can still run an older agent, which then says to restart the VM. What can
  never change is the stub's fetch and the vsock ports, since a VM keeps the stub it was created
  with (`Agent/stub.go`, `Agent/protocol.go`).

## Docs

Each feature has a page in `docs/features/`, and README.md's feature tour is generated from them.
When a change alters what a user sees, update that feature's page and run `make readme`;
`make test` fails while the README is stale. `make site-preview` serves the docs site,
[hobo.gsquared.app](https://hobo.gsquared.app/), with live reload: an Astro Starlight project in
`site/` whose pages are `docs/site/` (home, getting started) and `docs/features/`.

The site is published by `make release` once the release is out, so it describes the hobo people
have installed, not `main`. `make site-deploy` publishes a fix to the pages between releases.
Both run `scripts/site.sh deploy`, which builds the site and runs `npx wrangler deploy`; the
Worker, its custom domain and its certificate are all declared in `site/wrangler.jsonc`, so
nothing is set up in Cloudflare's dashboard. The Mac that publishes must be signed in to
Cloudflare once, with `npx wrangler login` in `site/`.

`make site-test` (in `make test`, and run again by the site's build) checks the pages before they
go public: every relative link goes to a file that is there, every image is in `docs/images`,
and no page holds anything private (an email address, a home folder other than `/Users/me` or a
guest's `/Users/hobo`, a tailnet name or address).

## Changelog

`ChangeLog.md` says what each release changed for the people who use hobo. Every change adds one
plain line to it, in its own branch: at the end of the `### Added`, `### Changed` or `### Fixed`
list under `## Unreleased`, ending in parentheses with the todo's ID, the number of the issue that
reported it, or both, e.g. "- `hobo start --wait-for-slot` waits for a macOS VM slot
(hobo-77g, #140)". A pull request from outside names its issue, and a maintainer adds the todo's
ID. A todo that changes nothing a user would notice gets a line in `ChangeLog-skip` instead: its
ID, then why.

Both files merge with `merge=union` (`.gitattributes`), so branches that each add a line never
conflict. Add lines, and never reorder or reword what is there.

`scripts/changelog.sh check` lists the closed todos with neither, and `make release` refuses
while there is one. A todo closed without being done needs neither, once it has the label
`abandoned`. `scripts/changelog.sh notes VERSION` prints a version's section. The script
and its test (`Tests/release/changelog-test.sh`, run by `make test`) are shared with other
projects and name nothing of hobo's.

## Issues and todos

GitHub Issues is for what people who use hobo report: bugs, and features they miss. The maintainers'
own plans are todos in a private [Beads](https://github.com/gastownhall/beads) database, so an
issue number up to #139 may be planned work from before 2026-12-22, when the two were split.

A report that is taken on gets a todo that links to it, and the conversation stays in the issue.
Both are closed when the work is done. Nobody outside needs the todos to contribute.

For maintainers, `bd ready` lists what can be started, and `bd update <id> --claim` starts it:

| Field | Meaning |
| --- | --- |
| Priority | `P0`–`P4`, `P0` the most urgent |
| Type | `bug`, `feature`, `task`, or `spike`, which finds out whether something can work |
| Status `deferred` | Shelved |
| Label `slot:macos-vm` | Needs to boot macOS VMs by hand. Only one such todo is in progress at a time, since a Mac runs two macOS guests at most |
| Label `abandoned` | Closed without being done, so it needs no changelog entry |
| Label `test-failure` | A test that failed on `main`, filed by `scripts/ci.sh` |
| External ref `gh-<number>` | The GitHub issue that reported it |

To set the todos up in a checkout, name the private repo they sync to. Without `--remote`, `bd init`
syncs to `origin`, which is public:

```sh
bd init --remote git+ssh://git@github.com/<owner>/<planning-repo>.git \
    --setup-exclude --skip-agents --skip-hooks --non-interactive
git checkout .gitignore    # bd adds lines of its own
```

`make release` needs this too: it syncs the todos and checks them against the changelog.

## Pull requests

- Branch from `main`, and open a PR back to it. A maintainer reviews it; one approval merges it.
- Keep a PR to one change, with its tests and its docs.
- Commit messages describe the behavior that changed, as one sentence, e.g. "cp makes the
  directories above a file's destination in the guest, as it already did for a directory".

## The name

The code is Apache-2.0, and forks are welcome. The name "Hobo" and the logo are not covered by
the license (its section 6), so please give a fork that you distribute a different name.
