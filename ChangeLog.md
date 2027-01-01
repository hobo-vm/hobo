# Changelog

What each release of hobo changed for the people who use it. An entry for an issue ends in the
issue's number. A new entry goes at the end of its list under Unreleased (`scripts/changelog.sh`
says how the file is kept).

## Unreleased

### Added

### Changed

### Fixed

## 0.14.0 - 2027-01-01

### Added

- `hobo skill install` gives Codex and Antigravity hobo's skill too, in `~/.agents/skills/hobo`, besides Claude Code's in `~/.claude/skills/hobo`, and `hobo skill uninstall` removes both. `hobo claude install` and `hobo claude uninstall` still work, and now do the same. If you have the skill from an earlier hobo, run `hobo skill install` after upgrading to add the second copy (hobo-8xz)

### Fixed

- If you release hobo or run `make release-test`, `brew upgrade hobo` no longer fails afterwards with "Formulae found in multiple taps": the local tap the test installs from, `hobo-vm/release-test`, is removed when the test is over, or by `make install-release` when the test's hobo stayed installed. `make install-release` also removes one that an earlier release left (hobo-jxj)

## 0.13.2 - 2027-01-01

### Added

- The figures in hobo's line in Aizy's sidebar are spaced apart, where they ran together, and each has its own tooltip: `Hobo v0.14.0  VMs 2/5  macOS 1/2  Disk 80 GB used` (hobo-js8)

## 0.13.1 - 2027-01-01

### Added

- With hobo installed by Homebrew, Aizy's sidebar has a line for it under the computer's name: how many VMs run, how many macOS slots they take, and the disk they use. It takes an Aizy that shows plugins' statuses (hobo-alm)
- hobo's line in Aizy's sidebar starts with hobo's version and says that the disk space is used, such as `Hobo v0.14.0  2/5 VMs  1/2 macOS  80 GB used` (hobo-w37)

## 0.13.0 - 2027-01-01

### Added

- With hobo installed by Homebrew, Aizy's sidebar has a line for it under the computer's name: how many VMs run, how many macOS slots they take, and the disk they use. It takes an Aizy that shows plugins' statuses (hobo-alm)

### Fixed

- hobo downloads an image to a Downloads folder on an external disk, where it said the disk had nothing free (hobo-alm)

## 0.12.0 - 2026-12-23

### Added

- The docs say what upgrading hobo keeps working (your VMs, snapshots, recipes and scripts) and what it may not, such as a suspended VM's saved memory: see Upgrading in Getting started (#92)
- From 1.0.0, commands, flags, exit statuses and `--json` change in a way that breaks a script only in 2.0.0, unless a security fix needs it sooner. Within 1.x an old form keeps working, with a warning, when a better one is added: see Upgrading in Getting started (#135)
- `hobo stop`, `suspend`, `discard` and `snapshot restore` give the VM's `name` in their `--json` result, as `start` does (#135)
- `hobo ui` works on macOS 15 and macOS 26 guests, where it needed one on macOS 27. A VM built with `[gui_testing]` needs no rebuilding (hobo-zb6)

### Changed

- `hobo exec` exits 125 when hobo itself fails (no such VM, one that isn't running, a lost connection), where it exited 1, so a script can tell that from a command that failed. A script that checks for 1 to notice a missing or stopped VM should check for 125 (#135)
- `hobo images --json` prints `{"images":[…]}` for macOS, Linux and iOS, as it did for Android, and `hobo snapshot list --json` prints `{"snapshots":[…]}`, where both printed a bare array. In `jq`, use `.images[]` and `.snapshots[]` in place of `.[]` (#135)
- A VM's `config` in `--json` no longer has `nicMatchedByDriver`, which was hobo's own bookkeeping and has no replacement: a script that reads it should stop. The other fields are unchanged (#135)

### Fixed

- `hobo create` of a Windows VM no longer now and then hangs for good at "Booting", once Windows is installed: when the guest doesn't answer hobo it is asked again, and if it never does, create stops with an error. `hobo stop` no longer waits for good on such a guest either, and nor does `hobo start` as the guest boots or resumes. When a guest doesn't accept hobo's connection within 30 seconds, `hobo exec`, `cp` and `ui` stop with an error that says so, and `hobo start` after `hobo set --disk` carries on and leaves growing the guest's filesystem to the next start; a command that has started still runs as long as it needs (#18)
- An ephemeral VM is no longer now and then deleted while it starts, when another hobo command runs at the same moment. If a VM's files do go while it starts, `hobo start` says so within seconds rather than after 10 minutes, and stops what was left running (#130)
- `hobo screenshot`, `hobo cp` and `hobo exec` no longer lose data on its way out of a Windows guest when the Mac is slow to take it. They failed with `hobo-agent sent a frame of unknown type` or `closed the connection before the request finished`, every time for a screenshot on a Mac with 8 GB, and data that still can't be sent now always ends in an error, where a gap could have passed for success. Windows VMs you already have get the fix when they next start (#132)
- Interrupting `hobo create` of a Windows VM, with Ctrl-C say, while it has the installer or its install media attached can no longer affect another disk. If another disk or disk image was attached at just that moment, hobo could eject it, or, more rarely still, erase it (#133)
- Interrupting `hobo create` of a macOS VM while it has the VM's disk mounted no longer leaves the disk attached, holding on to the space of the deleted VM until the Mac restarts (#133)
- `hobo ui` on a Windows guest no longer now and then fails with `Could not open the process token (COMException)` when an app or one of its windows closes or crashes while hobo reads it: it reads again (#136)
- `hobo ui <simulator> button lock` twice and then `button home` unlocks an iOS simulator, as the docs say, however quickly they follow each other. The second `button lock` could be lost while the device was still going to sleep, which left it at the lock screen. `button lock` now returns once the screen has gone dark or lit up, a second or two later. A simulator that is already running gets this when it next starts (hobo-3ar)
- When Xcode's simulator frameworks refuse something hobo asks of an iOS simulator, such as `hobo ui <simulator> rotate`, hobo reports the reason, where the simulator's process could crash (hobo-d8d)
- Starting an Android emulator no longer has macOS ask whether to allow hobo to find devices on local networks, which it did again for each ad-hoc build from source. An app in the emulator that looks for devices on your network can still bring up that question, once, for `qemu-system-aarch64-headless`, Google's emulator (hobo-27a)
- `make sign` and `make install` sign hobo with the Developer ID in your keychain when there is one, so macOS takes each build from source for the same app. Without one they sign ad hoc, as before, and `HOBO_SIGN_IDENTITY=-` asks for that (hobo-27a)
- `hobo ui` on an iOS simulator no longer now and then ends with `the VM process closed the connection without answering`, and the simulator's hobo process with it, while the home screen or an app is coming up. An element that gives no usable position is shown without one (hobo-cvu)

## 0.11.0 - 2026-12-19

### Added

- `SECURITY.md` says what hobo is for, what it protects and what it doesn't, and how to report a security problem privately. The hobo skill tells agents to treat what comes out of a guest as untrusted, keep credentials out of guests and share folders read-only, and the docs say what a guest can reach on the network (#98)

### Changed

- hobo's connections to guests (`hobo ssh`, and the ssh and scp it runs for you) no longer use settings from your `~/.ssh/config`, and never forward your SSH agent or X11, so a global `ForwardAgent`, `RemoteForward`, `ProxyCommand` or `ControlMaster` no longer reaches a guest (#97)
- `hobo create` and `hobo provision` stop when a recipe's steps name a file outside the recipe's folder (an absolute path, `~`, `..` or a symlink out of it), so a recipe someone else wrote can't copy your SSH keys or other files into a VM. A recipe that relies on such paths now needs `--allow-host-paths` on each command, or its files moved next to it; `hobo validate` warns about them (#96)
- Releases are signed with hobo's Developer ID and notarized by Apple, so macOS lets a downloaded hobo run without a warning, and `codesign -dv $(which hobo)` shows who made it. Homebrew installs them as they come, without signing them again (#101)
- `hobo exec` on a Windows guest created from now on runs a PowerShell command, such as `Get-Date` or a script, in about half a second where it took about three, and a `powershell.exe` command in about a quarter of a second where it took one: create precompiles the parts of .NET Framework that PowerShell uses, so each PowerShell starts in about 150 ms rather than half a second, and a PowerShell command runs in the PowerShell that `exec` starts rather than a second one (#106)

### Fixed

- Stopping or deleting an Android emulator no longer now and then leaves its emulator or adb server running, which happened when macOS briefly couldn't read the process's command line (#94)
- `hobo cp` from a guest no longer follows links on the Mac while copying in: a link inside the destination is replaced as a file would be, and a link the copy brings that points outside the destination lands with a warning naming it (#95)
- A new Windows VM keeps the Mac's time zone. Windows' first-run setup was putting it back to Pacific time (#107)
- `hobo ui type` on a Linux guest no longer now and then types a character's code in place of the character, such as `2713` for ✓, or doubles an accent, when the guest is busy (#105)
- `hobo create` of a macOS VM no longer now and then fails with "conventions exited with status 1" on a busy Mac: it tries again for up to 5 minutes when the new VM's Spotlight is too busy to turn indexing off, and says why if it still can't (#117)
- `hobo app launch --wait` on an iOS simulator no longer now and then fails with "has since exited or crashed", or prints the output of more than one try, for an app that exits as soon as it has run (#118)
- `hobo create` of a Linux VM with a desktop no longer fails when one of the downloads breaks while Ubuntu installs Firefox: the desktop step that `hobo init --os linux` writes now tries the install up to three times. A recipe you already have keeps its old step; `hobo init --os linux -o new.toml` writes one with the new step to copy from (#124)
- `hobo ui` on a Windows guest no longer now and then fails with `IndexOutOfRangeException` when something in the app goes away while hobo reads its elements, such as in File Explorer: it reads them again, and an error it can't avoid says in words what failed (#129)

## 0.10.0 - 2026-12-17

### Added

- hobo runs Android emulators with the Android SDK on your Mac, headless and with the commands a VM has: `hobo init --os android` and `hobo create` make one, `hobo start --ephemeral` boots a throwaway copy with its apps and settings, and `exec`, `cp`, `rm`, `app`, `screenshot` and `hobo ui` work in it (#60)
- If you build hobo from source, `make install-release` takes you back to the release: it installs the newest one with Homebrew, removes the copy `make install` put in `/usr/local`, and says which hobo is now on your PATH. `make install` and `make install-release` both remind you to run `hash -r` in a shell that ran hobo before (#93)

### Changed

- `hobo exec` on a Windows guest starts a program itself rather than through PowerShell, so a command such as `cmd /c` or `git` comes back in under a tenth of a second where it took one and a half to two, and a `powershell.exe` command one and a half to two seconds sooner. A program on PATH now wins over a PowerShell alias of its name, so `curl`, `where`, `sort`, `sc` and `fc` run the Windows programs of those names. Cmdlets such as `Get-Date`, and scripts, run through PowerShell as before (#85)

### Fixed

- A throwaway clone whose `hobo start --ephemeral` or `hobo clone --ephemeral` was killed partway through making it is deleted the next time hobo looks at your VMs, where before it stayed in `hobo list` as `failed` until you deleted it (#90)

## 0.9.0 - 2026-12-06

### Added

- `hobo ui click --text` and `click --role` take `--index n` to click the nth element that matches, in the order a snapshot lists them, where before several matches meant taking a snapshot and clicking by ref (#79)

### Changed

- An iOS simulator's clone, throwaway (`hobo start --ephemeral`) or kept (`hobo clone`), is a new simulator of the same device and iOS version, without the source's apps or settings, and the source can be running while it is made; a throwaway one takes about 20 seconds longer to start. Install the app under test into each run's simulator with `hobo app install` (#80)

### Fixed

- An iOS simulator whose device is gone from hobo's files fails to start saying that its device is missing, where, and to delete the simulator and create it again, where before it gave only simctl's bare "Invalid device" (#81)
- `hobo ui type`, and a click or other action aimed at an element, on a Windows guest fail saying why when Windows blocks the input or keeps another app in front, where before some or all of what was typed could be lost without a word (#74)
- `hobo cp` from a guest no longer fails now and then with "Broken pipe" after it has copied everything (#75)
- `hobo ui rotate`, `keyboard` and `button` take `--app` as every other `hobo ui` command does, and pass over it, where before they failed with "Unknown option '--app'" (#78)
- `hobo ui` on an iOS simulator shows the rows of an iPad app's sidebar and the buttons on a sheet's navigation bar, such as Cancel and Done, which were missing from snapshots and couldn't be clicked by text (#77)
- `hobo ui key`, `click`, `drag`, `scroll` and `hover` on a Linux or Windows guest fail saying why when the guest refuses the input, such as Windows blocking it or a key the guest's keyboard doesn't have, where before they said they had done it (#76)
- A renamed iOS simulator, and the source of a simulator's clone, no longer get files written back under the old name or into the source's own data each time they or the clone start, which left a broken entry under the old name in `hobo list` (#80)
- `hobo app launch` straight after an app's first `hobo app install` on an iOS simulator starts the app, where before it could fail with "did not return a process handle" (#80)

## 0.8.0 - 2026-12-05

### Added

- `hobo ui <simulator> button home` presses an iOS simulator's Home button, and `--count 2` opens the app switcher; `button lock` locks or wakes the device, and `--hold 2` brings up Siri (#68)

## 0.7.0 - 2026-12-05

### Added

- hobo runs iOS simulators with the commands it has for VMs: `hobo init --os ios` and `hobo create` make one from a runtime Xcode has installed, `hobo start --ephemeral` boots a throwaway clone of it headless in a few seconds, `hobo app install` and `hobo app launch` put an app in it and start it, and `hobo exec` and `hobo screenshot` work on it; Simulator.app never opens, and `hobo ui` on a simulator is still to come (#37)
- `hobo view` and `hobo start --gui` open a window onto an iOS simulator, showing its screen live inside the frame of the device it is: click or drag to touch it, type to use it as a hardware keyboard, and press the buttons on its frame; closing the window keeps it running or shuts it down (#67)
- `hobo ui` drives an iOS simulator's app headless, with Simulator.app still closed: it reads the screen's elements, taps, long-presses (`click --hold`), swipes, scrolls, types (accented letters as keys, other scripts and emoji pasted), presses keys such as Escape and Control-letters, turns the device (`hobo ui rotate`) and shows or hides the on-screen keyboard (`hobo ui keyboard`), and `hobo screenshot --app` and `--ref` work on a simulator (#61)

### Changed

- The guidance hobo gives agents says that on a Windows guest each `hobo exec` already sees what an install added to PATH, so they stop rebuilding PATH by hand after `winget install` (#63)
- `hobo list` says that a Windows or Linux VM is Arm (`Windows 11 Pro on Arm (26300)`, `Ubuntu 26.04 arm64`), and the agent guidance says every guest is arm64, so builds and downloads pick arm64 rather than x64; VMs built before this release show the old name until built again (#64)
- The docs at [hobo.gsquared.app](https://hobo.gsquared.app/) are published with each release, so they describe the hobo you can install rather than changes not yet released (#66)

### Fixed

- A Windows VM's clock matches the Mac's even when the Windows being installed is older than the Mac's time zone: it picks a zone of its own that keeps the same time, such as for British Columbia, which no longer changes its clocks (#65)
- `hobo exec` on a Windows guest runs a command of any length up to the 32767 characters Windows allows on a command line, where one of about 700 characters failed with "The parameter is incorrect"; past that limit it now says so, in Windows VMs built from this release on (#62)

## 0.6.0 - 2026-12-02

### Added

- `hobo start --wait-for-slot` says which VMs hold the macOS VM slots, what started each and how long each has left, and `--wait-timeout 2h` gives up after that long instead of waiting for ever (#58)

### Changed

- A new macOS VM has Spotlight indexing off, so a `brew install` in a clone no longer waits for hours on Homebrew's Spotlight query for Xcode; a recipe that needs Spotlight turns it on with a provision step running `mdutil -a -i on`, and VMs built before this release keep indexing until built again (#54)

### Fixed

- An ephemeral VM stops after 3 hours running however busy it is (`hobo start --max-life` changes that), so a script that keeps running commands in a forgotten clone no longer keeps it up for good (#57)
- A clone of a macOS VM no longer starts its screen saver and locks its screen after 20 idle minutes; VMs built before this release still do, and need building again (#52)
- `hobo ui` and `hobo screenshot --app` say when a macOS guest's screen is locked, where they failed as if what they looked for wasn't there or captured the lock screen (#52)

## 0.5.0 - 2026-12-01

### Added

- `hobo start --wait-for-slot` waits for a macOS VM slot instead of failing when two macOS VMs are running (#16)
- `hobo ui hover` moves the pointer to an element or a point without clicking, for what an app shows under the pointer
- `hobo exec --timeout 30m` ends a guest command still running after that long and exits 124, so a command that hangs, such as an install stuck in a clone, no longer waits for ever (#51)
- `hobo list -v` says what started each running VM, the script or command that ran `hobo start` and the directory it ran in, so runs sharing a Mac can tell their ephemeral clones apart; `hobo list --json` has it as `startedBy` (#53)

### Changed

- `hobo ui click --role` with no `--text` clicks the one element of that role, such as the arrow of a macOS split button
- `hobo ui at` takes `--app` and ignores it, as `click <x,y>` does, so a script can give every `ui` command its `--app`

### Fixed

- `hobo ui key` names the element a macOS app says has the focus: in an app with a SwiftUI sidebar list it named a cell of the list whichever view had the keyboard

## 0.4.0 - 2026-11-24

### Added

- `hobo ui key` says what had the focus when the key was pressed
- `hobo screenshot --app` and `--ref` crop the picture to an app's windows or to one element
- `hobo usage <command>...` prints only those commands' help, and the conventions
- A `hobo ui` command that fails is recorded in `~/.hobo/ui-failures.log` with what it printed

### Fixed

- `hobo ui <command> --help` prints that command's help without a VM's name
- `hobo ui wait --app` finds an app that launches after the wait began, on a macOS guest
- `hobo ui` waits for macOS's login cover to go before a click, which failed just after a boot as "covered at its centre by window of loginwindow"

## 0.3.0 - 2026-11-24

### Changed

- `hobo cp` says what it copied and `hobo rm` what it removed
- `hobo ui choose` waits for the app's file dialog to show, and fails at once for an app that isn't running

### Fixed

- `hobo exec` returns when its command exits: a process the command left running kept it from returning on a macOS or Linux guest

## 0.2.0 - 2026-11-23

### Changed

- A VM's icon is the size of the app icons beside it in the Dock and the app switcher

## 0.1.0 - 2026-11-23

### Added

- The first release: `brew install hobo-vm/tap/hobo` installs it (#13)
- The README and the docs site say how to install it with Homebrew (#22)
- The docs are at [hobo.gsquared.app](https://hobo.gsquared.app/) (#42)
