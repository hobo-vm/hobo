# Hobo design record

Hobo is a first-class CLI for virtual machines on Apple Silicon Macs: a command-line replacement for
VirtualBuddy, Parallels and VMware Fusion, built on Apple's Virtualization framework. VMs are built from recipes and every guest
gets the same conventions (a `hobo` user, SSH with a well-known key). Decisions
were first reached in a design interview on 2026-10-28; the box/project model was replaced by named
global VMs on 2026-11-01.

## Goals

- Build a VM from a declarative recipe, then live in it: start, stop, SSH, snapshot, restore.
- Cheap experiments: clone a VM instantly, try something, discard the clone.
- Let agents (Claude via MCP or the CLI) drive and UI-test inside clean, disposable VMs **without
  stealing host focus**.
- Test cross-platform desktop apps: macOS, Linux and Windows guests from one CLI.
- Never hide tens of gigabytes: large files live where the user can see and delete them.

## Decisions

### Product

1. **Host and guests.** macOS hosts only. Guests: macOS first-class, then Linux, then Windows 11 on Arm
   (decision 20).
2. **Model.** Hobo manages **named, global VMs**. There are no boxes, no box store, no box packaging or
   catalog, and no project-scoped machines (decided 2026-11-01). macOS IPSWs and VMs are 20 GB+, so a
   build → `.box` tar → untarred box → machine pipeline tripled disk use for no benefit when nobody
   shares built artifacts: people share the recipe and build it themselves. A project-level file that
   attaches VMs to a directory can be added later without changing the core.
3. **Recipe.** A TOML file, conventionally `Hobo.toml` (written by `hobo init`), though `create`
   takes any path. It holds what is needed to build a VM: `[source]`, disk size, default `cpus`
   and `memory`, ordered `[[provision]]` steps, and optional `[gui_testing]`. It contains no host
   state, so it can be handed to someone else to build. A recipe is an input to `create`, not the
   VM's record (the bundle keeps a copy, decision 7): it can live in a project, or an agent or the
   GUI can write one to a temp directory and discard it; the GUI edits a VM through `hobo set`,
   not its recipe. Relative `path`/`source` values resolve against the recipe's directory. Recipes
   should pin sources (IPSW URL + SHA, image URL + SHA, Xcode version + SHA); unpinned sources
   warn. A bare `hobo init` writes `ipsw = "latest"` and says to paste in the pin the first
   `create` prints (decided 2026-11-01: Apple publishes no SHA-256, so pinning there would mean a
   20 GB download); `hobo init <build>` pins a build from `hobo images` (decision 8).
   `[source]` holds exactly one of `ipsw` (a macOS guest), `image` (a Linux cloud image,
   decision 21), `iso` (Windows, decision 20), `simulator` (an iOS simulator, decision 28) or
   `android` (an Android emulator, decision 29), so the key is the guest OS; an `image` is always pinned, since there is no
   "latest" to resolve. Defaults follow the OS: 4 CPUs, 8 GB and 80 GB for macOS, 4 CPUs, 4 GB
   and 32 GB for Linux (enough for a desktop added by a step).
4. **Commands.** VM-centric verbs:
   `init [--os macos|linux] [--server] [<build-or-version>] [-o recipe] [--force]`,
   `images [--os macos|linux] [<build-or-version>] [--all]`, `validate [recipe]`,
   `create <name> [recipe] [--hold-on-failure]`, `list [-v]`,
   `start [--ephemeral] [--gui] [--cold] [--share path] [--idle-timeout d]`, `stop [--force]`,
   `suspend`, `discard`, `ssh <name> [--print] [-- cmd]`, `exec <name> [--gui] -- cmd`, `cp <src>... <dst>`, `rm <vm>:<path>...`, `ip <name>`, `view`, `screenshot`,
   `clone <src> <dst> [--ephemeral]`, `delete <name> [--yes] [--force]`, `rename <old> <new>`,
   `set <name> --cpus/--memory/--disk/--share/--unshare/--keep`, `snapshot save|restore [--force]|list|delete <name> <tag>`,
   `provision <name> [recipe]` (re-run steps on an existing VM),
   `app install|launch|terminate|uninstall <name> …` (an iOS simulator's or Android emulator's apps, decisions 28 and 29), `usage`,
   `skill install|uninstall [--project] [--force]`. A recipe argument defaults
   to `./Hobo.toml`; there is no `--from` and no `--ipsw` override (decided 2026-11-01: the recipe
   names its source). Every command supports `--json` (decided 2026-11-01): a command that finishes
   quickly prints one JSON document; `create`, `start` and `stop`, which take minutes, print JSON
   Lines instead, `{"event":"log","message":…}` as they go and a final `{"event":"result","result":…}`,
   so an agent sees progress. A failure is JSON on stdout too (`{"error":…}`, or an `error` event)
   with exit status 1 (`exec`'s is 125, decision 15), and also `Error: …` on stderr so a pipe into jq doesn't swallow it; usage errors stay text on stderr. Sizes are bytes, dates ISO 8601, and the
   shapes (`VMSummary`, `RecipeSummary`, the lifecycle results) live in the core so `hobo mcp` returns
   the same ones. The top of a result is always an object, never a bare array (2026-12-19, #135):
   `{"vms":[…]}`, `{"snapshots":[…]}`, `{"images":[…]}`, since an array has no room for a field beside
   its entries. The lifecycle results carry the VM's `name`, and a VM's `config` has its own field
   list (`VMSummary.Config`), so `config.json` can gain a field without promising it. A CLI command
   gets all of this by conforming to `OutputCommand`, returning its
   result rather than printing it. `OutputCommand` and the encoder (`CLIJSON`) come from the
   [swift-cli-output](https://github.com/hobo-vm/swift-cli-output) package, extracted from hobo
   so that wisp and candela print `--json` the same way; hobo keeps no copy of either. `delete --json` needs `--yes` or `--force`, since it can't prompt. `ip --json`
   gives the name and IP; `exec --json` and `cp --json` send the guest's output (or scp's) to stderr
   and print `{"exitStatus":…}`, still exiting with that status. `ssh` has no `--json`: it hands the
   terminal to ssh, and `exec` is the scriptable way to run a command. `usage` has no `--json`
   either: its output is reference text (decision 19).
5. **Language.** Swift: swift-argument-parser, swift-cli-output, TOMLKit, modelcontextprotocol/swift-sdk.
6. **Platform.** Apple Silicon only, macOS 27+, for `VZMacGuestProvisioningOptions` (unattended macOS
   setup with SSH) and ASIF disks. macOS guests go back to 15 (`IPSWCatalog.minimumGuestMajor`,
   2026-11-17); `images` and `init` leave older builds out and `create` refuses their IPSW before
   installing. A guest older than 27 ignores the provisioning options and its first boot stays on
   Setup Assistant (seen with 15.6.1), so 15 and 26 get seeded setup instead (decision 10, step 2).
   Apple's licence (enforced by the framework) caps hosts at 2 concurrent macOS guests; Linux and
   Windows guests are uncapped.

### Storage

7. **VM bundles.** Each VM is a visible directory bundle, `~/Hobo/<name>.hobovm`, like
   `~/Parallels` and clear of Fusion's `~/Virtual Machines` (`HOBO_VMS` overrides the directory,
   e.g. for an external SSD), holding the disk, aux and identifier files, `config.json`, the recipe
   it was built from (`recipe.toml`, verbatim), `snapshots/`, and any saved state. Finder shows
   sizes and can move or delete bundles; a vanished bundle is a deleted VM, and Hobo refuses to
   start, rename or delete a bundle that is being built or whose VM process is still running
   (`delete --force` powers a running VM off first, as `stop --force` does).
   Names match `[A-Za-z0-9][A-Za-z0-9._-]{0,62}` (a filename, launchd label and socket name) and
   collide case-insensitively; `create` and `rename` refuse a taken name, with no `--force`.
   `delete` asks for confirmation on a terminal and refuses without one, unless `--yes` or `--force`
   skips it, and `rename` is a directory move (nothing inside the bundle records the name).
   `~/.hobo/` holds only small state: the IPSW index, logs, sockets, launchd plists.
   A macOS guest's Apple ID identity derives from the host's Secure Enclave and host user, so a
   bundle moved to another Mac or user (e.g. on an external SSD) makes the guest re-authenticate.
8. **Install images.** Downloads land in `~/Downloads` under the vendor's filename (e.g.
   `UniversalMac_27.2_26B123_Restore.ipsw`) via `<name>.part`, renamed once the SHA-256 verifies, so
   users can see and delete them. `~/.hobo/images.json` maps each source (URL, or a local file's
   path) → SHA → path with size and mtime, so a 25 GB file isn't rehashed on every use; a changed
   size or mtime rehashes, and a missing or moved file is downloaded again. An unindexed file
   already in `~/Downloads` under the vendor's name is hashed and adopted if it matches; otherwise
   the download takes a Finder-style free name (`<name> 2.ipsw`) and never overwrites it. A stale
   `.part` restarts from scratch; there is no resume, and concurrent downloads of one URL are
   unsupported. A local path in `[source]` is used in place, never copied.
   `ipsw = "latest"` uses `VZMacOSRestoreImage.latestSupported`, warns as unpinned and prints the pin.
   Choosing a version replaces Mist (decided 2026-11-01): `hobo images` lists the macOS IPSWs
   (name, version, build, release date, size; the newest build of each major by default, every
   build with `--all` (decided 2026-11-02, replacing `--latest`);
   `images <build>` shows one build's details, URL and SHA-256 included) from
   ipsw.me's `v4/device/VirtualMac2,1?type=ipsw`, fetched live with no cache, hiding guests newer
   than the host's macOS. Apple publishes only the newest IPSW (what `latestSupported` reads), and
   `softwareupdate --list-full-installers` lists installer apps, not IPSWs, so ipsw.me is the only
   source of the history; it includes each file's SHA-256. `hobo init <build>` looks the build up
   there and writes `[source]` pinned to its URL and SHA-256. Only `images` and `init` read the
   catalog; recipes always hold a URL, so builds never depend on it.
   `images --os linux` (decided 2026-11-02) lists Ubuntu's arm64 server cloud images from Canonical's
   simplestreams index (`cloud-images.ubuntu.com/releases/streams/v1/com.ubuntu.cloud:released:download.json`,
   one fetch with every release's URL, size and SHA-256): the newest release (dated serial, e.g.
   `20261016`, at a URL that never changes) of each supported series by default, every release
   with `--all`, and unsupported series hidden. `images --os linux 26.04` shows one series' newest
   release; `hobo init --os linux [<version>]` pins it, the newest supported LTS without one.
   Ubuntu publishes no desktop cloud images, so a Linux recipe gets a desktop from a step:
   `init --os linux` writes one first, by default (decided 2026-11-02), that installs
   `ubuntu-desktop-minimal`, has GDM log `hobo` in at boot, masks GNOME's welcome wizards
   (`gnome-initial-setup`'s first-login and post-upgrade user services), turns off screen
   blanking and lock, and turns accessibility on for GUI testing (decision 21); `--server` leaves
   it out. The step tries the install up to three times (2026-12-18, #124): Ubuntu's firefox
   package downloads snaps as it installs, which apt doesn't retry, and those downloads now and
   then break (`local error: tls: bad record MAC`; why isn't known). The retry is in this step
   rather than in how `create` runs any step, since a recipe's own steps may not be safe to run
   twice. Firefox stays, as the browser UI tests use, and is named in the install: the desktop only
   recommends it, so a second try would otherwise succeed without it.
   `--os windows` has no catalog: Microsoft offers no download Hobo could pin, so `init` takes the
   path of an ISO the user downloaded, and hashes and checks it. `--os ios` lists the iOS simulator
   runtimes Xcode has installed, and the device types of one (decision 28). `--os android` lists the
   Android SDK's system images (decision 29).
9. **Runtime config.** The recipe supplies defaults; `create` copies them into the bundle's
   `config.json`, which is the truth thereafter: `os`, `cpus`, `memory` and `disk` (bytes),
   `macAddress` (fixed at create, so the DHCP lease and `hobo ip` are stable), `guestOSVersion`,
   `created`, `recipeSHA256` and `sourceSHA256` (`guestOSVersion` is `27.2.0 (26B123)` for
   macOS, names the distribution for Linux, e.g. `Ubuntu 26.04 arm64` from `/etc/os-release`,
   and the edition for Windows, e.g. `Windows 11 Pro on Arm (26300)`: every guest is arm64, and
   saying so in `hobo list` tells an agent which builds to fetch),
   `ephemeral` (decision 12) and, for Linux, `nicMatchedByDriver` (decision 21).
   `hobo set` changes CPUs, memory, disk (grow only) and
   persistent shares, all on a stopped VM, and `--keep` clears `ephemeral`, on a running or
   suspended VM too. `start --share` adds a share for that run only. Clones inherit `config.json`
   but for a new MAC, `created` and `ephemeral`.
   Shares are virtio-fs on the macOS automount tag, so the guest mounts each at
   `/Volumes/My Shared Files/<name>` with nothing to run inside it; the host can't change that
   path, and a provision step can symlink a share somewhere nicer (decided 2026-11-02, over
   per-share tags mounted over SSH, which a reboot inside the guest would lose). A Linux guest
   gets the same multiple-directory share on one fixed tag, `hobo`, which an fstab line written by
   the cloud-init seed at create (`hobo /mnt/hobo virtiofs defaults,nofail 0 0`) mounts at
   `/mnt/hobo`, so shares added later appear at `/mnt/hobo/<name>` with nothing changed in the
   guest. A Linux VM always attaches the device, empty without shares, so `/mnt/hobo` is always a
   mount and nothing written there lands on the guest's disk. The guest sees a shared file's host
   owner, so `hobo` is created with the host user's uid and shared files are its own; the gid
   is left alone (host `staff`, 20, shows as `dialout` on Ubuntu). A macOS guest needs no such
   match: its virtio-fs mount ignores ownership, showing every shared file as the calling user's
   (gid 20; `root` sees 99:99) whatever the host owner, while still enforcing the host's mode bits,
   and files the guest creates belong to the host user (checked 2026-11-02 on a 27.2 guest with a
   uid-502 guest user and root-owned host files, hobo-2gi). Both commands take
   `--share <folder>[:ro]`, named by the folder's basename; names must be unique
   case-insensitively, and a clash is refused with a hint to rename or symlink a folder.
   `set --unshare <name|folder>` runs before `--share`, so one call can make a share read-only.
   `config.json` keeps `shares: [{name, path, readOnly}]` with absolute paths. Shares change only
   on a stopped VM, like the rest of `set`, and `start --share` refuses a running one (live
   changes are deferred, issue #3). A persistent share whose folder has gone (an unplugged
   drive) is left out of that run with a warning and stays in `config.json`; a missing
   `start --share` folder is refused. Recipes declare no shares (host state, decision 3); defaults
   with recipe-relative paths are deferred (issue #4).
   Shares must be folders: virtio-fs rejects volume roots, so Hobo refuses them up front. Guests
   don't Spotlight-index shares, and some guests have shown shared files' creation dates as
   2001-01-01. A macOS guest's disk grow is two steps, verified end to end on a macOS 27.2 guest (2026-11-01, 80 →
   100 GB). On the host, with the VM stopped, `diskutil image resize --image-only --size <n>
   disk.asif` grows the image and moves the trailing `Apple_APFS_Recovery` container to the new
   end, so the free space directly follows the main container. Then in the guest, `sudo diskutil apfs
   resizeContainer disk0s2 0` grows the container live, without a reboot. Recovery is kept: its
   container is intact, the guest still boots normally, and booting with
   `startUpFromMacOSRecovery` reaches the recoveryOS startup options.
   `hobo set --disk` does the host step and updates `config.json`'s `disk`, setting
   `diskGrowPending`. At the next boot the VM process runs the guest step once the agent answers, against
   the boot volume's APFS physical store (looked up with `diskutil info /`, not assumed to be
   `disk0s2`), before `start` reports the VM running, and clears the flag. A Linux guest's host
   step moves the backup GPT instead, and its guest step is `growpart` on the root partition then
   `resize2fs`, both live (cloud-init's growpart, which grew it at create, is off by then). A
   failure is logged and leaves the flag set, so the next start retries. `set` only changes a
   stopped VM, so `config.json` always matches a running one. CPUs and memory are checked against
   the Virtualization framework's host limits. The disk never shrinks (decided 2026-11-02): ASIF
   already returns the guest's freed blocks to the host, so a smaller virtual size saves nothing,
   and shrinking would mean shrinking APFS in the guest and moving Recovery first.

### VM lifecycle

10. **Create.** `hobo create dev` builds in place in the bundle, which holds a `building` marker
    with the creating process's PID until done; `config.json` is written only on success. `hobo list`
    shows `building` while that process lives and `failed` once it is gone (`delete` removes it), and
    `broken` for a bundle with neither a valid `config.json` nor a marker. There are no checkpoints: every create is a full install (decided
    2026-11-01; clone covers "another one like this"). Steps for a macOS guest:
    1. source: resolve and verify the IPSW (decision 8). A guest newer than the host needs Apple's
       Device Support package (or the matching Xcode beta) on the host; without it the install fails
       obscurely, so `create` names the missing package. Disks under ~50 GB can fail macOS updates;
       the default is 80 GB;
    2. base install: `VZMacOSInstaller`, then a first boot with `VZMacGuestProvisioningOptions`
       (`hobo`/`hobo`, auto-login, Remote Login). A guest older than 27 ignores those options, so
       create seeds its Data volume instead, mounted on the host before the first boot
       (`SeededSetup`, 2026-11-17): `/var/db/.AppleSetupDone`, which skips Setup Assistant, and a
       LaunchDaemon that makes the user with `sysadminctl`, sets up auto-login (`/etc/kcpassword`
       and `autoLoginUser`), marks Setup Assistant's per-user panes as seen, and turns Remote Login
       on last. launchd only loads a root-owned daemon, and a file made through the host's mount
       belongs to uid 99 (the mount ignores ownership), so the plist is one of the install's own
       empty root-owned `/etc` files (`find.codes`), renamed into place and written into, which
       keeps its owner; the script empties it and moves it back. Rejected: writing launchd's
       `disabled.plist` to enable sshd (the first boot rewrites it), writing the user straight
       into dslocal (works, but hand-builds a password hash where `sysadminctl` is the system's
       own tool), and scripting Setup Assistant with keystrokes (one script per macOS version).
       The seeded boot doesn't log in, since loginwindow is up before auto-login is set, so create
       always restarts it before waiting for the first login;
    3. conventions, over password SSH: passwordless sudo, hobo's own insecure ed25519 key (2026-11-08) in
       `authorized_keys`, no sleep/screensaver, no automatic updates, no Spotlight indexing, and
       hobo-agent's stub with its LaunchDaemon (decision 15). Indexing is off (decided 2026-12-02,
       #54) because Homebrew's `mdfind` query for Xcode waited 9h45m in a clone of Wisp's test VM,
       twice, and killing it let brew go on. The cause wasn't found: in a clone, the same query
       answered in under 0.05 s just after boot, across cask installs and uninstalls, and while
       Spotlight imported every app in `/System/Applications`; the hang came after hours of UI
       tests in that clone. A throwaway VM rarely needs search, and with indexing off, `mdfind`
       returns no results at once. `mdutil` keeps the setting on each volume, so clones and
       restarts keep it. Turning it off is tried again for up to 5 minutes, until both `/` and the
       data volume say that indexing is off: while Spotlight is still busy with a volume, mdutil
       exits 1 (`unable to perform operation. (-402)`, on stdout), which ended a create on a loaded
       Mac (2026-12-18, #117). A recipe that needs Spotlight runs `mdutil -a -i on` in a provision step;
       a recipe key for it was rejected, since it would add a key and a code path for a rare need.
       The insecure key stays: a per-VM key is deferred (decided 2026-11-01, issue #33). The boot then waits (up to
       5 min) for the first auto-login to finish, signalled by the user's tccd opening its TCC.db:
       SSH answers well before then, and shutting down early left the next boot, where recipe steps
       run, with no GUI session at all (2026-11-02, macOS 27.2). Only the user's own tccd counts:
       Setup Assistant's user (`_mbsetupuser`) has one too. On macOS 27.2.1 the unattended setup
       leaves `/var/db/.AppleSetupTermsOfService`, and with it the first boot sits on Setup
       Assistant's license agreement in `_mbsetupuser`'s session and never logs in, so create
       removes the cookie and, if there was one, restarts before it waits (2026-11-16);
    4. `[security]` if it turns SIP off (decision 17): the one step that needs a person, in
       recoveryOS, then a boot to check it and set the AMFI boot-arg;
    5. TCC grants written from the host into the stopped guest's Data volume (decision 17): Full
       Disk Access for hobo-agent always, and `[gui_testing]`'s if enabled, checked through the
       agent on the next boot, where everything from here on goes through the agent;
    6. recipe `[[provision]]` steps (shell inline/path with `privileged` and `env`, and file), run
       once each. `hobo provision <name> [recipe]` runs a recipe's steps again, in
       order, on a running VM, in its VM process (decision 15): for iterating on steps without a
       30-minute rebuild, or bringing a VM up to date with its recipe. The rest of the recipe is
       ignored, steps should be safe to repeat, and the bundle's `recipe.toml` and `recipeSHA256`
       stay the record of what the VM was built from (decided 2026-11-02);
    7. clean guest shutdown. The disk is ASIF, which returns blocks to the host when the guest's APFS
       TRIMs them, so there is no zero-fill or compaction pass; the build logs the resulting disk size.
       Verified on the host (an attached ASIF shrinks from 1 GB to 14 MB after delete + unmount) and
       from inside a macOS 27.2 guest (2026-11-01: a 5 GB random file grew `disk.asif` by 5.25 GB
       allocated, and deleting it returned all of it within 5 s, with the VM still running). A report
       on eclecticlight.co said macOS 26 guests didn't reclaim ASIF space; that no longer holds on 27.

    During create the guest IP comes from `/var/db/dhcpd_leases` by MAC; SSH is the system `ssh`/`scp`,
    with the password supplied through `SSH_ASKPASS` until the key is in place. A failed or
    interrupted (^C, SIGTERM) create deletes the bundle; `--hold-on-failure` first keeps the failed VM
    up and prints the SSH command, and deletes it on ^C.
11. **Start, stop, suspend.** `start` boots, or resumes saved state if suspended (`--cold` discards
    it). It returns once the guest answers SSH (10 min timeout; a timeout or ^C leaves it booting),
    and if the VM process exits first it prints the tail of its log. Starting a running VM is a
    no-op; a `building`, `failed` or `broken` bundle is refused. `stop` is a clean shutdown, run by
    the VM process so a ^C on the client can't strand it halfway: SSH `sudo shutdown -h now` (2 min)
    if the guest answers SSH, else `requestStop` (30 s), then force. SSH comes first because
    `requestStop` (a virtual power-button press) doesn't shut a macOS guest down, which made every
    stop wait out its timeout (checked 2026-11-01). `--force`
    powers off at once, and kills a VM process that doesn't answer its socket (`launchctl kill
    SIGKILL`). A guest that shuts itself down ends its VM process too. `suspend` saves memory and
    device state and exits the VM process; `hobo list` shows suspended VMs and their state size.
    The VM process pauses the VM, saves into the bundle's `suspending/` (VZ's state plus `run.json`,
    the run's shares, run-only ones included) and renames it to `suspended/`, then powers the paused
    VM off: the guest never runs past the save, so the disk stays as the state expects. A failed
    save resumes the VM and `suspend` reports it. Resuming restores the state with exactly the
    recorded shares (VZ refuses any other configuration), deletes `suspended/` before the guest
    runs again, since the disk then moves on, and sets the guest's clock through the guest channel (checked
    2026-11-02: a resumed guest is behind by the whole suspension). A macOS guest tries `sntp`, else
    takes the host's time; a Linux guest takes the host's time (`date -s @<epoch>`: Ubuntu 26.04's
    uutils `date` rejects the BSD form) and chrony refines it. A macOS guest's shares are also
    remounted through the guest channel: VZ's virtio-fs device restarts on the host, and its old handles fail lookups
    with ENOENT until the mount is replaced (files a guest process had open in a share are lost). A
    Linux guest's mount keeps working across the restore, but its lookups stay cached for a few
    seconds of guest time, which stood still: a file the host added during the suspension isn't
    found until then. Over SSH that time had passed before anything ran; the agent answers within
    a second, so the guest drops its dentry cache instead (`drop_caches`, checked 2026-11-08).
    Resume took about
    6 s and a suspend about 8 s for an 8 GB guest using 1.5 GB. A resume that fails (a share
    folder gone, state the host's VZ can't read) keeps the state and points to `start --cold`.
    Discarding memory is always explicit: `stop` refuses a suspended VM, and `hobo discard` (or
    `start --cold`) throws the state away, leaving it stopped.
    `set` and `start --share` refuse a suspended VM, whose state fits only its old configuration;
    `rename` and `delete` don't.
12. **Clone.** `hobo clone dev exp` APFS-clones the bundle (full copy with a warning across volumes)
    and gives the clone a new machine identifier and MAC so both can run. The source must be stopped.
    The clone keeps the source's aux storage and hardware model; only the identifier and MAC are
    new. Spiked 2026-11-02 on a 27.2 guest and host (hobo-3w5): a clone with a new identifier boots
    to SSH and a GUI login on every boot, reports a new serial number and platform UUID, and runs
    beside its source with network on both. Howard Oakley's boot freeze after replacing the
    identifier did not reproduce. Fresh aux storage as well never leaves firmware (no DHCP lease,
    no disk writes), so aux must be copied. Sharing an identifier also worked, given distinct MACs
    (Tart's way: it keeps a macOS clone's identifier), but the guest's serial is then duplicated,
    which Apple services can notice (Apple ID re-auth, untested here), so Hobo regenerates it.
    Decided 2026-11-03 (hobo-9if): a clone copies the bundle's platform files (`VMBundle.platformFiles`:
    disk, aux or EFI vars, hardware model, identifier, then a new identifier written over it) with
    `COPYFILE_CLONE`, which makes a full copy where it can't clone, plus `recipe.toml` and a
    rewritten `config.json`. `console.log`, snapshots and anything else stay behind. A clone always
    lands in the source's directory, so it is a full copy only if the source bundle is a symlink to
    another volume, which warns. The clone is marked as being built while it copies. The source
    must also be built and readable; a Linux source must match its NIC by driver (decision 21).
    `--ephemeral` (on `clone`, or `start dev --ephemeral`, which clones to `dev-<4 hex>` and starts
    it, printing the name and returning it as `name` in the JSON) records `ephemeral` in
    `config.json`. One rule deletes it, in one place (`VMStore.removeIfEphemeral`; decided
    2026-11-03 after a review found exit paths that each had to remember the call, and
    `discard` that didn't): once it has booted, whenever it has neither a process nor saved state.
    Its VM process writes a `started` marker in the bundle as it boots, so a `clone --ephemeral`
    waits, stopped, for its first start. The VM process applies the rule as it exits, however it
    stops (`hobo stop`, the guest shutting down, a crash, or (hobo-r86) a lease expiring), and the
    store applies it whenever it reads a VM, so a VM whose process was killed, or went with a host
    reboot, or whose saved state was discarded, goes the next time any command looks: with no
    daemon, nothing else could. The rule reads `config.json` then, so `hobo set --keep` keeps it.
    The store asks launchd again right before it deletes (decided 2026-12-19, #130): the job table
    it read first can be older than a start by another command, and a VM deleted as it boots leaves
    a process nothing can find. If launchd doesn't answer, the VM is kept for the next look.
    `start --cold` removes the `started` marker before the saved state, so the VM waits for that
    boot as a new clone does.
    The rule deletes the bundle and the job's plist and socket, and the job's log after a clean exit;
    after a failure the log stays, so a failed `start` can still show why (an auto-named clone's
    name never comes back, so clean logs would pile up). A suspended ephemeral VM is kept, and
    `hobo discard` deletes it. `hobo stop` and `hobo discard` report the deletion
    (`"outcome":"deleted"`), and `hobo list` marks ephemeral VMs. The same rule deletes an
    ephemeral clone whose build died (its process killed while copying, so `abandonCreate` never
    ran; decided 2026-12-17, #90): with no `config.json` yet, the `building` marker's second line,
    `ephemeral`, is what says it was one, and the store deletes it once the marker's process is
    gone. A kept VM's failed build stays `failed` for its owner to look at, until `hobo delete`.
13. **Snapshots.** `hobo snapshot save|restore|list|delete <vm> <tag>`, stored in the bundle's
    `snapshots/<tag>/` as APFS clones of the platform files (`VMBundle.platformFiles`), deleted with
    the VM. A running VM is paused, its state saved (`saveMachineStateTo`), its disk cloned at the
    same instant, and resumed (`.snapshot` on the control socket); its guest clock, which stood
    still, is then set through the guest channel, as a resume does, though its shares need no remount, since the
    device never restarts. A suspended VM's state and disk are cloned as they lie, which also makes
    a live snapshot. Stopped VMs get disk-only snapshots. (Replaces the earlier DiskImageKit overlay plan.)
    Decided 2026-11-03 (hobo-di8), and checked then on a 27.2 guest and host: a VM runs on normally
    after `saveMachineStateTo`, and a disk cloned while it is paused matches the state, even for
    unsynced writes read back with the guest's caches dropped. A save took about 9 s and a
    restore over a running VM about 14 s for an 8 GB guest using 2.5 GB.
    The same testing found a macOS guest, now and then and only in the integration test, ahead of
    the host after a resume by about the time it was frozen, though `sntp` had succeeded (cause not
    found; a dozen restores by hand never showed it). So the clock is compared with the host's
    after NTP, and more than 2 s off takes the host's time.
    - A snapshot's `suspended/` is laid out like a bundle's (`SavedState`), and `snapshot.json`
      records the time, CPUs, memory, disk size and `diskGrowPending`. It is written to
      `snapshots/.saving-<tag>` and renamed into place; the next save or boot deletes a leftover.
    - Restoring clones the files into the bundle's `restoring/`, so running out of space fails
      before the VM loses anything, then renames them over the VM's, the saved state last; the next
      restore or boot deletes what a restore that died left in that folder. A live
      snapshot's state becomes the VM's saved state, and `restore` starts the VM, so the one resume
      path does the clock, the share remount and `start --cold`; if the resume fails the VM stays
      suspended. A window showing on a running VM reopens when a live snapshot comes back. A
      disk-only snapshot leaves it stopped. The snapshot stays, to restore again.
      Fusion's GUI also resumes running, though its `vmrun revertToSnapshot` leaves that to `start`.
    - Over a running or suspended VM, `restore` refuses without `--force`, which powers it off or
      discards its state: discarding memory stays explicit (decision 11), but a guest about to be
      thrown away isn't worth a graceful shutdown. A stopped VM's disk is replaced with no flag.
    - Saved state is only valid for the same CPU/memory config; after a change, restore boots from
      the disk with a warning, keeping the current CPUs and memory. The disk's size goes back with
      the disk (`disk` and `diskGrowPending` in `config.json`): the state still fits it, and
      re-growing would invalidate the state for an unrelated setting.
    - Ephemeral VMs can't have snapshots: `restore --force` must end the process, and with no
      process and no state the rule in decision 12 deletes the VM, snapshots included.
    - A tag follows a VM name's rules, is required, and can't be reused until deleted, since a
      snapshot may be the only copy of a good state. `snapshot delete` works in any VM state.
    - While a save runs, `exec`, `cp`, `suspend` and another save are refused, and a graceful stop
      waits for it. A forced stop powers the VM off at once, so a hung save can't keep it up, then
      gives the save up to 60 s before the process exits (hobo-rok): VZ's VM service finishes a save
      it was writing and holds the bundle's files until then, so an immediate `start` would fail to
      lock `aux.img`. A save that completes is kept; the disk hasn't changed since the pause.
    - Disk usage is reported by `hobo list` (decided 2026-11-04, hobo-vqi), not a `df` command, a
      name that on macOS means free space. `USED` is the VM's own files, in full even where a clone
      shares them; `SNAPSHOTS` is the count and the bytes they hold that the VM's own files don't;
      `TOTAL` counts every block once, so it can be less than the rows add up to. `list -v` and
      `snapshot list` give each snapshot's unique bytes, what deleting it alone frees, so a VM's
      rows can add up to less than its `SNAPSHOTS` figure when snapshots share blocks. `delete`'s
      prompt shows `USED` plus `SNAPSHOTS`. Install images aren't reported: they sit in
      `~/Downloads`, in plain sight.
      All of it comes from comparing physical blocks (`F_LOG2PHYS_EXT`, per volume), because
      nothing cheaper is exact: `ATTR_CMNEXT_PRIVATESIZE` leaves out blocks shared by some but not
      all clones, and `ATTR_CMNEXT_CLONEID` stops matching as soon as a clone diverges (both checked
      2026-11-04). Files whose blocks can't be looked up count as unshared. It reads only metadata:
      a release build's whole `list` took 0.12 s over two clones of a 30 GB disk and two snapshots.
      `VMLifecycle.listing()` and `VMStore.snapshots(of:)` produce these results, so `hobo mcp` gets
      the same ones: usage is only ever measured over every VM, and a frontend only renders.

### Architecture

14. **Process model.** One process per VM: `hobo start` registers a per-user LaunchAgent running
    `hobo _vm-run <name>`, which owns the VM and serves a Unix control socket. CLI and `hobo mcp` are
    thin clients over a shared library. On-disk state is the source of truth; there is no central daemon.
    Every VM runs under launchd, and launchd's job table (one `launchctl list`) is how Hobo knows a
    VM is running; `_vm-run` refuses to run unless its parent is launchd (PID 1). Decided 2026-11-01:
    - The label is `com.hobo.vm.<key>`, where the key is `<first 8 hex of SHA-256 of the store's
      realpath>.<name>`, so two stores (`HOBO_VMS`) can each run a `dev`. The key also names
      `~/.hobo/<key>.sock`, `~/.hobo/<key>.log` (the process's stdout/stderr) and
      `~/.hobo/launchd/<key>.plist`.
    - The job is transient: `RunAtLoad`, no `KeepAlive`, and not in `~/Library/LaunchAgents`, so
      nothing starts at login. After the process exits the job stays loaded, and a nonzero last
      exit status shows as `crashed` in `hobo list` until the next `start` or `stop`. `start`,
      `stop`, `rename` and `delete` boot out a leftover job (bootstrapping a loaded label fails).
    - The control socket (mode 0600) carries one request per connection: a line of JSON with the
      protocol version, answered by a line of JSON (later streaming calls send several). A VM
      process refuses other versions. Paths over `sun_path`'s 103 bytes fail rather than truncate.
    - `_vm-run` is an `NSApplication` (`.accessory`) from the start. It runs AppKit's event loop
      from a synchronous `main`: started inside Swift's async main, the loop never services the
      main actor.
15. **Guest channel.** hobo-agent over virtio-vsock for everything Hobo itself does in a guest, and
    SSH for people (`hobo ssh`, raw `ssh`) and for the steps of a create before the agent is in
    place (a macOS create's conventions step). SSH is the `hobo` user with
    hobo's insecure key; host keys aren't checked, since IPs are reused across VMs and rebuilds. `ssh`/`scp` are spawned with responsibility disclaimed
    (`responsibility_spawnattrs_setdisclaim`, as terminals do), so macOS's Local Network privacy
    sees Apple's `ssh` rather than hobo (decided 2026-11-02): the VM process runs under launchd as
    its own app, an ad-hoc build is a new app on every rebuild, and each one put up an Allow dialog
    that silently failed every SSH probe until someone clicked it. The Android emulator and its adb
    server are spawned the same way (decision 29). `hobo exec`/`cp`/`screenshot` go through the
    control socket, which renews leases (decision 18); agents should use them rather than raw `ssh`.
    **hobo-agent** (decided 2026-11-08, hobo-yis), replacing SSH for Hobo's own traffic:
    - Why: no network in the way (no DHCP lease to find, no Local Network prompt, a guest with its
      NIC down or wedged still answers, as Windows' does after a restore), readiness that is the
      agent answering rather than SSH polling, and one way into the desktop session per guest.
    - One Go program (`Agent/`), with no dependencies: it builds for each guest from the Mac with
      `GOOS`/`GOARCH` alone, in SwiftPM's sandbox (`HoboAgentPlugin`, like the Windows boot driver),
      and the binaries are resources of `HoboVM`, installed in `share/hobo` (`Payloads`,
      decision 22). Building needs `brew install go`.
    - **The stub.** Create installs the agent's binary in the guest, run at boot by the guest's
      service manager as `hobo-agent stub`. The stub fetches the agent from the host on every boot
      (guest port → host port 1100: `{"fetch":"linux-arm64"}`, answered `{"size":n}` and the bytes)
      and execs it, so the agent in a guest is always the hobo running it, clones and old snapshots
      included, with no update step. That exchange is frozen: every stub installed must keep
      working. A stub could have been a script, but no guest has a tool that opens a vsock socket.
      Linux's is a systemd unit from the cloud-init seed (decision 21); macOS's is a LaunchDaemon
      (`com.hobo.agent`, logging to `/var/log/hobo-agent.log`) that create's conventions step
      installs over SSH; Windows' is a startup task as SYSTEM (`hobo-agent`, logging to
      `C:\ProgramData\Hobo\hobo-agent.log`), from the install media (decision 20). A stub that
      fails to fetch retries every second. Windows has no `exec`, so its stub runs the agent as a
      child, and fetches it again if it exits.
    - **vsock in each guest.** Linux and macOS have `AF_VSOCK` in the kernel; the agent calls
      `socket`/`bind`/`connect` itself, since Go's `syscall` has no sockaddr for it (and the agent
      takes no dependencies). Windows gets it from virtio-win's viosock driver, whose .inf also
      installs a Winsock provider: its address family is whatever the driver answers (an IOCTL),
      and the agent calls ws2_32 directly (2026-11-08, virtio-win 0.1.302).
    - **Requests.** The agent runs as root and listens on guest port 1101, accepting only the
      host's CID (2), so a guest process can't reach a root agent over vsock loopback. There is
      no other authentication: only the VM process can reach the device, and `hobo` has
      passwordless sudo anyway. Each request is a connection, opened by the host: one line of
      JSON (`ping`, `exec`, `put`, `get`, `rm`, `clipboard`), then frames both ways (a type byte, a 4-byte
      length, the bytes: stdin (for an `exec` asking for it, which the hobo ui backends speak JSON
      lines over, 2026-11-15), stdout, stderr, tar data, clipboard text, the exit status, or why it
      couldn't run). Frames rather than
      the control socket's JSON lines, so output and copies go unencoded. Closing the connection
      cancels a request, and the agent kills the command's process group (`SIGTERM`, then
      `SIGKILL` after 5 s).
    - A request is answered when its command exits, not when its output ends (2026-11-24): a
      process the command left running can hold the output's pipes open for good, as the subshell
      of `sh -c 'cd x && nohup server >log 2>&1 &'` does, and `exec` then never returned. The
      agent reads the pipes itself (`outputRelay`), and once the command has exited waits only
      until no output has come for 1 s; a read that is waiting on a slow host doesn't count, so
      output already written is never cut off. What comes later is read and dropped, so the
      process that writes it neither blocks nor dies of a closed pipe. ssh waits for the pipes
      instead, which is the hang this avoids.
    - `exec --timeout <d>` (2026-12-01, #51) ends a command still running after `d`, in
      `start --idle-timeout`'s form (`90s`, `30m`, `2h`), and exits 124, as coreutils `timeout`
      does, saying so on stderr; `--json` adds `"timedOut": true`. The client hangs up at the
      deadline, which cancels the request as ^C does, so the agent kills the process group. It
      counts from the request, `--gui`'s wait for the desktop included, in the host's awake time.
      There is no default, so a long build is never cut short unasked: a `brew install` in a
      clone had waited 9h45m on a hung `mdfind`, and a running request holds an ephemeral VM's
      idle timeout, so nothing else ended it. A report on stderr after a silence was rejected,
      since such runs are unattended.
    - `exec` exits 125 when hobo itself fails: no such VM, one that isn't running, a lost connection
      (2026-12-19, #135). It exited 1, as a guest command may, so a script couldn't tell failed tests
      from a missing VM. 125 is `docker run`'s, and what `exec --gui` already used with no desktop.
      Usage errors stay 64 and a timeout 124. `cp` and `rm` still exit 1: scripts rarely need to tell
      whose failure it was.
    - **A ping is given up on after 30 s, and sent again** (2026-12-19, #18). `hobo create` of a
      Windows VM hung three times, once for 13 hours, with the guest up and its agent running: it
      stopped in the ping or in the first command after it, and the wait's 10 minutes were
      checked only between pings. VZ's `connect` ignores its task's cancellation, so the limit
      (`withTimeLimit`) leaves the request behind rather than wait for it, and a connection that
      completes later is closed unused. Create's own steps in a Windows guest, and every create's
      shutdown command, get 10 minutes each; precompiling that runs out of time is a warning, as
      its failure is. `hobo stop` gives its shutdown command 2 minutes, then goes on to wait for
      the guest and force it off. Setting a resumed guest's clock and remounting its shares get a
      minute a command, then warn: `stop` waits for a snapshot save, which ends with the clock.
      Opening a connection has a limit of its own, once for every request (`GuestAgent.init`): a
      guest that hasn't accepted one after 30 s fails the request with an error that says so, be it
      `exec`, `cp`, `ui`, the shared clipboard or growing a guest's disk at start, and one that
      completes later is closed with nothing sent. Time the VM is paused doesn't count, since a
      provision's next step can fall within a snapshot save. Once connected, a request runs as long
      as it takes, above all a disk resize, which must not be cut short. A recipe's steps have no
      other limit, as `exec` has none: how long they take is the recipe's business.
    - A macOS guest's agent sends at most 4 KB a frame (2026-11-17): a macOS 15 guest's vsock
      loses data sent in io.Copy's 32 KB writes, and the host then reads a frame header out of the
      middle of a command's output, 1 to 2 MB in. macOS 27 guests take either.
    - A Windows guest's agent sends again what viosock refuses (2026-12-19, #132). While the host has
      no room for more, viosock 0.1.302 fails a send with `STATUS_BUFFER_TOO_SMALL`, on a blocking
      socket too, where it should wait; on a Mac with 8 GB every screenshot met that, and failed. The
      agent pauses (1 to 50 ms) and tries again, for up to 5 minutes of pauses in which the host
      takes nothing, then ends the connection. Rejected: a 4 KB cap as on macOS, which only makes a
      refusal rarer. virtio-win's source waits since August 2026, but no release hobo installs has
      it, and kept VMs keep the driver they were built with.
    - After a write to the host fails, the agent sends nothing more on that connection, in any guest
      (2026-12-19, #132). It used to go on with the next frame, so the host read a header out of the
      middle of the failed one, or, when the header itself was refused, missed a whole frame of
      output and still got exit status 0. Now the request ends without an exit frame, an error.
    - `exec` runs a command line in `hobo`'s login shell, as sshd does, with a login's
      environment (`HOME`, `USER`, `SHELL`, a system `PATH`, and on Linux the user's runtime
      directory), so the commands written for SSH (`sudo -n …`, the GUI scripts) run unchanged.
      On macOS the command goes through `launchctl asuser` into `hobo`'s launchd bootstrap (the
      agent starts it as root, then becomes `hobo`): a daemon's children are in the System
      bootstrap, where `nohup` fails ("can't detach from console") among other things. SSH logins
      got a Background session from pam_launchd, which has no public API, so plain `exec` is in
      the desktop's bootstrap (Aqua) once `hobo` is logged in, as `--gui` is; `--gui` still
      waits for that login (2026-11-08, macOS 27.2).
      On Windows the agent is a SYSTEM process in session 0, so it starts commands itself
      (checked 2026-11-08 on 11 build 26300): plain `exec` as a logon of `hobo`'s own, with the
      convention's password, elevated (UAC's linked token), through `CreateProcessWithTokenW`, whose
      secondary logon service loads the profile and gives the logon session 0's `winsta0\default`
      (left to inherit the task's window station, commands die with `STATUS_DLL_INIT_FAILED`).
      `--gui` is a `desktop` flag on the request: the console user's token (`WTSQueryUserToken`,
      once Explorer runs in that session, up to 60 s, then 125), elevated, through
      `CreateProcessAsUser` on `winsta0\default`, since `CreateProcessWithTokenW` puts a process in
      session 0 whatever its token's session. Either way what starts is `hobo-agent exec`, as the
      user, which starts suspended in a job object of its own, which a cancel terminates, and has
      no console window. It starts the command itself when it is a program Windows starts as it
      is: a path, or a name whose first directory on PATH holding a candidate holds an .exe or
      .com, not a script (`Agent/execresolve.go`). Anything else (a cmdlet, a script, a batch
      file, a name not on PATH) it hands to `exec.ps1` in PowerShell, as sshd ran it. A program
      wins over a PowerShell alias of its name: `curl` is curl.exe, not Invoke-WebRequest, and
      the same for `where`, `sort`, `sc`, `fc` and `more`, as on macOS and Linux, which have no
      aliases (decided 2026-12-17). Nobody means Invoke-WebRequest by `curl`, and it needs no
      list of the aliases of one PowerShell version. So `curl` in `hobo exec` and typed into
      PowerShell over `hobo ssh` differ. PowerShell takes about a second to start, so this took
      `exec -- cmd /c exit 0` from 1.5–2 s to 75 ms, and a `powershell.exe` command from 2.5–3 s
      to the one PowerShell it starts (2026-12-11, 11 build 26200). A program started directly
      sees Windows' own PATHEXT and PSModulePath, as one started from Explorer does, rather than
      those Windows PowerShell rewrites for its children. The request carries the argv beside
      the PowerShell line, which the agent runs for what it can't start itself. This replaced a scheduled task per
      `--gui` command with its output tailed from files.
    - `cp` is a tar stream: the host's `tar` (no AppleDouble files or extended attributes) makes
      or extracts it, and the agent runs itself as `hobo` to extract or make the guest's side,
      so files belong to `hobo` and relative paths are from its home. Both sides give scp's
      meaning: into a directory that exists, or a single source becomes the destination; a
      directory without `-r`, or a missing source, is reported and fails the copy.
    - `hobo provision` runs in the VM process (a `provision` request, streaming progress and the
      steps' output), so its steps go through the agent too and hold an ephemeral VM's idle
      timeout like any request.
    - Readiness is a `ping` that answers, polled once a second; the guest refuses the connection
      until the agent listens. The DHCP lease is still read, for `hobo ip` and `hobo ssh`, but
      nothing waits for it beyond a few seconds so `start` can print it. A macOS guest's agent
      answers before its network and sshd do, so `hobo ssh` waits (up to a minute) for sshd.
    - Alternatives rejected: an agent per guest OS (three codebases); updating an installed agent
      by version handshake (atomic replace and restart under three service managers, and a broken
      agent can lock itself out); a second, per-user agent for the desktop session (each OS has a
      supported way for root to start a process in it); a fallback to SSH when the agent doesn't
      answer, which would hide its failures.

    Before hobo-agent (decided 2026-11-01), replaced by the above:
    - `hobo ip` asks the VM process, which knows the guest's lease; a stopped VM, or one without a
      lease yet, is an error.
    - `hobo ssh` gets the IP the same way and `execv`s the system `ssh`, so sessions, TTYs and exit
      statuses are plain ssh's; `-- cmd` is passed to ssh as is, and `--print` prints the command.
    - `hobo exec` runs in the VM process over its SSH, without stdin or a TTY; the argv is
      shell-quoted for the guest's login shell. Output streams back as `output` messages (base64
      stdout/stderr chunks), ending with `exited`; the client exits with that status. A client that
      hangs up (^C) cancels the request. Closing a non-TTY ssh session doesn't signal the guest
      command, so the guest shell first prints its PID (a process group leader, since sshd starts
      a new session) and execs the command; on cancel the VM process kills that group over SSH.
    - `hobo cp` is scp-style, `<src>... <dst>`, with exactly one side naming the guest as
      `<vm>:<path>` (a colon after a slash is a host path). A directory is always copied whole;
      `-r` is accepted and does nothing, since refusing a directory without it only cost a
      scripted caller a failed step (decided 2026-11-11). Onto a directory that is already there
      a copy merges, as scp's does; `--replace` removes what each source would land on first, since
      installing a rebuilt `.app` over the last one otherwise needs an `rm -rf` in the guest
      (decided 2026-11-11). Opt-in, so a plain copy never deletes. Unlike scp, a single directory
      onto a directory of its own name is that directory, not a new one inside it, unless the
      destination ends in `/` (decided 2026-11-22): `cp --replace X.app vm:/Applications/X.app`
      exited 0 having made `X.app/X.app`, leaving the old bundle running. A file onto a directory
      of its own name still goes inside it. A source never lands on something of the other kind,
      a file on a directory or a directory on a file, with or without `--replace`: the copy fails
      (decided 2026-11-22), since `--replace` quietly doing something else is how the
      `X.app/X.app` bug went unseen, and the host's tar would otherwise swap them silently. Both
      ways go through the agent as a tar stream; a copy out of the guest is extracted into a
      staging directory and moved into place once it has all arrived, so the host decides where
      it lands from the names and kinds that arrived.
    - `hobo rm <vm>:<path>...` removes guest paths whole (`-r` accepted, as with `cp`), as `hobo`
      through the agent's `rm` request, so an agent never sends `rm -rf` through `exec`: Claude Code
      can't tell a guest path from a host one and blocks that (decided 2026-11-15). Every operand
      must name the guest, and a bare VM name points at `hobo delete`, so `rm` can't be mistaken for
      removing a VM. A missing path fails it unless `-f`, and it refuses `/`, the home and what holds
      it, comparing without case.
16. **Networking.** The system's shared NAT (`VZNATNetworkDeviceAttachment`): every VM is on the same
    bridge (192.168.64.0/24) and reaches the host (192.168.64.1), the LAN and the internet, but
    not another VM: macOS isolates the bridge's clients (two Linux guests on macOS 27.2.1 got
    "Destination Host Unreachable", 2026-12-18). Each VM's MAC is fixed at create,
    so bootpd keeps giving it the same lease, and its IP is read from `/var/db/dhcpd_leases` by MAC,
    which makes `hobo ip` exact. No port forwards or private networks (decided 2026-11-01);
    bridged (`public_network`) is deferred, since it needs a restricted entitlement or a root helper.
    vmnet custom networks (`VZVmnetNetworkDeviceAttachment` with DHCP reservations) were rejected
    (decided 2026-11-01): a VM can only use a network created in its own process, which rules out
    one network shared by per-VM processes, and creating one needs an entitlement.
17. **Display and UI testing.** VMs are headless by default; a headless VM process is an `NSApplication`
    with `.accessory` activation policy, so it never takes focus on its own. `hobo view` opens a window on
    demand; `start --gui` opens one once the guest is ready. No VNC. Decided 2026-11-01:
    - `view` is a control-socket request (no protocol bump: an older VM process just refuses it). It
      errors on a stopped VM rather than booting it, and works while the VM is booting. `start --gui`
      passes `--gui` to `_vm-run`, which opens the window once the guest answers SSH (decided
      2026-11-02: a login prompt or login window shows well before then, so an earlier window
      looked ready when it wasn't), or after the SSH wait times out, so a stuck boot can be looked
      at; on a running VM it sends `view`. `status` reports whether the window is showing.
    - Showing the window brings it to the front and asks for focus, since a human asked for it;
      cooperative activation may still leave focus with the terminal. `view` with `activate: false`
      (2026-11-15) opens it behind every other window with hobo kept out of the Dock, taking
      nothing from the person at the Mac: integration tests use it, since hobo's point is testing
      without interrupting them, and so does a snapshot restore bringing back a window that was
      showing (`_vm-run --gui --no-activate`), which nobody asked to look at. It captures system keys
      (⌘Tab, ⌘Space go to the guest). While the window shows, the process switches to `.regular`
      (Dock, ⌘Tab, its own menu bar, a full-screen Space): as `.accessory` it never owned the menu
      bar, so clicking it sent the window behind the active app. Hidden, it goes back to `.accessory`.
      Its menu has Keep Running in Background, Suspend and Shut Down, but no Quit, which would kill
      the VM. `hobo list` shows `running (window)` while it shows, and what the VM process is doing
      when it isn't plainly running, such as `stopping (saving state)` during a suspend.
    - Closing it asks: Keep Running (hides it; the next `view` re-shows the same window), Suspend
      (the `suspend` sequence; the window hides while the state saves, and comes back with the
      reason if the save fails), Shut Down (the `stop` sequence), or Cancel. The dialog is a sheet,
      so the socket keeps being served.
    - The guest display follows the window's size while it shows, and is set back to the configured
      1920×1200 when it is hidden, so headless runs and screenshots always see that size unless
      someone is watching. A macOS guest has no mode under 1024×640 points, so its window can't be
      made smaller than that (decided 2026-11-08: below it the guest stayed at 1024×640 and the
      window scaled it down). `[gui_testing]` may turn resizing off if that matters. Windows guests
      follow it only with `[windows] resizable_display`; otherwise the display is a fixed 1024×768
      and the window scales it (decision 20).
    - **Shared clipboard** (decided 2026-11-11), for a person at the window; agents use `exec`
      with `pbpaste` and the like. Text only (UTF-8, up to 16 MiB; images are issue #41), only
      while the window shows, always on with no setting, for macOS and Windows guests:
      - Only while it shows, so a headless VM (every agent session, which may be running untrusted
        code) never sees the host's clipboard, which holds passwords and tokens, and a guest's
        copies never overwrite the host's while no one is looking. Rejected: always while running
        (Parallels' way), and a per-VM setting or menu item, until someone asks for one.
      - Through hobo-agent, one way for every guest, rather than VZ's SPICE agent
        (`VZSpiceAgentPortAttachment`), which needs `spice-vdagent` in the guest: there is none for
        macOS, and its clipboard is reported flaky on Wayland. While the window shows, `ClipboardSync`
        holds a `clipboard` request open (reopened every 5 s if it ends, logging each new reason
        once). The agent starts `hobo-agent clipboard` in the desktop session (on macOS, waiting
        for the login as `exec --gui` does, then through `launchctl asuser`; on Windows, with the
        console user's token) and relays text frames between it and the host; hiding the window
        hangs up, which ends the helper. Rejected: a request per change with the host polling (a
        process started in the desktop session twice a second), and a resident per-user helper
        (decision 15 rejected a second agent).
      - Host to guest: when the window is key and `NSPasteboard.changeCount` has moved since the
        pasteboard last matched the guest, the VM process reads it (off the main actor) and sends
        the text; it checks when the window becomes key and every 500 ms while it stays key. A
        programmatic read may bring up macOS's paste privacy alert, which is accepted: the user
        allows Hobo once. With Paste set to Deny (`accessBehavior == .alwaysDeny`) it never
        reads, and logs why once. Rejected: reading only on a paste keystroke, which differs by
        guest and app and never sees a right-click Paste.
      - Guest to host: the helper polls, and sends each new non-empty text; the VM process sets
        the host's pasteboard. The text the guest held when the helper started isn't sent, since
        it would overwrite the host's newer copy. Each side remembers the last text it sent or was
        given, so nothing echoes; when both change at once, the later wins.
      - macOS guests: `pbpaste` every 500 ms and `pbcopy`, with `LANG=en_US.UTF-8` for their
        encoding. The agent builds without cgo, so NSPasteboard is out of reach; turning cgo on
        for the darwin build was rejected, since it would need clang and the SDK in the plugin's
        sandbox. Windows guests: user32's `CF_UNICODETEXT`, read only when
        `GetClipboardSequenceNumber` changes, with CRLF line endings in the guest and LF on the wire.
      - Text crosses in one wire form, LF line endings (any CRs before an LF dropped, other CRs
        kept): idempotent, and unchanged by a trip through Windows' CRLF. The agent's helper puts
        every text in it, the host's and the guest's reads alike, before it writes, compares or
        sends, so its echo check holds whatever the host sent; the host applies the same rule to
        what it reads (`wireText` on each side).
      - Linux guests don't share yet (`VMBundle.sharesClipboard`): reading GNOME's clipboard on
        Wayland from outside a focused app needs the data-control protocol, which mutter may not
        have. Issue #14 spikes `wl-paste --watch` from an agent-started process on
        Ubuntu 26.04, with SPICE the fallback.
    Agents drive the UI **inside the guest**:
    - Commands from hobo-agent (and from SSH) are outside the GUI session's own TCC approvals, and
      TCC blocks them from Accessibility and Screen Recording, so recipe `[gui_testing]` (opt-in)
      pre-grants them. **SIP stays on** (decided
      2026-11-01, replacing "boot to recovery and disable SIP", which needed keystroke scripting of
      recoveryOS): with the VM stopped after the conventions boot, create attaches the ASIF, mounts
      the guest's Data volume (unencrypted, and a regular user's mount ignores ownership, so no root;
      the host's SIP doesn't cover a foreign volume) and writes the rows itself. Inside the guest
      neither database is writable, even by root with Full Disk Access. Verified on a macOS 27.2
      guest (2026-11-01):
      - TCC attributes everything the agent runs to the path launchd started, the stub
        `/usr/local/libexec/hobo-agent`, not the agent it execs (tccd logs it as the request's
        subject; 2026-11-08, macOS 27.2), so its rows are what count, also through `launchctl
        asuser`. Over SSH that was `/usr/libexec/sshd-keygen-wrapper`, which `hobo ssh` users no
        longer get grants for. The defaults also grant `osascript`, `screencapture` and Terminal.
      - Every macOS create grants the agent Full Disk Access (`kTCCServiceSystemPolicyAllFiles`, in
        the system TCC.db): Remote Login gives sshd it by default, and without it the agent can't
        write other apps' containers (replayd's, below) or read much of `~/Library`. `[gui_testing] allow = [...]` adds clients: an absolute path
        or a bundle ID (e.g. an `.xctrunner`).
      - Each client gets Accessibility and Screen Recording (`kTCCServiceAccessibility`,
        `kTCCServiceScreenCapture`) in the system TCC.db, and Automation of System Events
        (`kTCCServiceAppleEvents`), which UI scripting needs, in the user's TCC.db. A row in the system
        database doesn't satisfy Automation. On macOS 27 the user's database moved into tccd's
        container in `/private/var/containers/Data/ProtectedSystem`, found by its metadata. tccd
        creates it during the first auto-login, which the conventions boot waits for (step 3).
      - Apple clients get their designated requirement as `csreq` (`identifier "…" and anchor
        apple`, compiled on the host to the same blob tccd writes). Recipe clients get a NULL `csreq`,
        which tccd honours, so they need not exist yet when the grants are written (provision steps
        run after).
      - MDM was ruled out: `VZMacGuestProvisioningOptions` has no enrollment option, and a PPPC profile
        can't grant Screen Recording anyway.
      - Create then checks through the agent, before the provision steps, that Accessibility
        (`AXIsProcessTrusted`), Screen Recording (`CGPreflightScreenCaptureAccess`; `screencapture`
        succeeds without the grant, leaving windows out) and System Events scripting work, and
        fails otherwise.
      - The grants don't stop replayd's own approval dialog ("requesting to bypass the system private
        window picker"): the first capture by a client with no record raises it, from plain `exec` or
        `--gui`, and it blocks the guest's UI and shows in later screenshots. So create then seeds
        that record through the agent, before anything captures: `ScreenCaptureApprovals.plist` in the
        user's replayd group container, with its alert dates in 2099, for the agent's stub path only,
        which everything the agent runs counts as (decided 2026-11-05, for `sshd-keygen-wrapper`). An app started on its own may count
        separately and still get the dialog when it captures. Checked on 27.2 for 5 captures over
        45 s; whether the record lasts for weeks or across macOS updates is unknown. A VM built
        before this needs rebuilding.
      - On a VM with the grants, `screencapture` (windows included), `open` and System Events
        scripting all work from plain `exec`, in the same way as from `--gui` (checked 2026-11-05 on
        27.2, over SSH's Background session; plain `exec` is now in the desktop's bootstrap anyway). Automation of
        Finder times out from both, since only System Events is granted.
    - Recipe `[security] sip = false` (and `amfi = false`, which needs it) turns SIP and AMFI off,
      for testing ad-hoc signed binaries that claim restricted entitlements (decided 2026-11-02;
      `[gui_testing]` doesn't need it). Checked on a macOS 27.2 guest (2026-11-02): `csrutil disable`
      works in a VZ guest's recoveryOS (Options → Continue, sometimes a language picker, no user
      picker seen, then Utilities › Terminal; it asks y/n, then hobo's password); paste from the host doesn't reach recoveryOS; once SIP is
      off, `sudo nvram boot-args="amfi_get_out_of_my_way=1"` works over SSH, and after a reboot an
      ad-hoc binary with `com.apple.developer.endpoint-security.client` runs instead of being killed.
      With SIP off the system TCC.db is writable inside the guest too.
      - It can't be unattended, so it is the one manual step of a create, and the recipe stays the
        whole record. `create` warns before installing and fails at once outside a GUI session
        (`create` runs under AppKit's loop only when it has one). After the conventions boot it boots
        recoveryOS with the VM window in front (Dock bounce and terminal bell; an unbundled binary
        can't post notifications) and a floating panel of typed steps (no Copy buttons, since paste
        doesn't work) with Cancel Build; closing the window also offers to cancel. The person shutting
        the guest down means done; a normal boot then checks `csrutil status` and sets the boot-arg,
        and if SIP is still on it goes back to recoveryOS with a note on the panel.
      - The provisioning boot checks what the guest runs with (`csrutil status`, `kern.bootargs`),
        fails if it isn't what the recipe asked, and records it as `sip`/`amfi` in `config.json`
        (missing means on, for older bundles). Clones inherit it as guest state.
    - `exec --gui` runs the command in the `hobo` user's Aqua session: `sudo launchctl asuser
      <uid> sudo -u hobo env PATH=… <cmd>` (`asuser` needs root; the inner `sudo` makes it the user
      again and resets the environment, hence `PATH`). It's a `gui` field on the `exec` request, so
      streaming, exit status, cancelling and leases are `exec`'s; killing the process group reaches
      through both `sudo`s (checked 2026-11-05 on 27.2). Auto-login can finish after the agent answers, so
      it waits up to 60 s for `/dev/console` and the `gui/<uid>` domain to be the user's, then exits
      125; holding `running` back instead would slow every start, and leave a VM with broken
      auto-login unreachable by plain `exec`. Decided 2026-11-05.
    - `screenshot <vm> [path]` (or `-o path`) is `exec --gui` of a script, in `GuestChannel`, with no request of its
      own: `screencapture -x` to a temp file (it can't write to stdout), then `cat`. It first asks
      `CGPreflightScreenCaptureAccess` in the guest and fails without the grant, since a capture
      without it succeeds with the windows left out, and that desktop could pass for an app that
      never opened. Asking the guest covers withdrawn grants and clones, which a host-side check of
      the recipe wouldn't. By default the PNG goes to a new `./<vm>-<timestamp>.png`, numbered if
      taken, so a session's shots never replace each other; a path of `-` is stdout, and it prints the path
      (`--json`: `{name, path}`). Decided 2026-11-05.
    - `screenshot --crop x,y,width,height` keeps one rectangle, cut on the host (ImageIO) so it is
      the same for every guest OS. It is in screenshot pixels, as `hobo ui`'s frames are, and also
      parses a frame as `ui snapshot` prints it (`x,y w×h`), so cropping to a window or an element
      is a snapshot and a paste; a rectangle reaching past the screen keeps what is on it. An
      agent had been cropping with `sips` afterwards. Decided 2026-11-16.
    - `screenshot --app <app>` keeps an app's windows and `screenshot --ref e12 [--app <app>]` one
      element, so that isn't a snapshot, `jq` and a `--crop` string (issue #30). `GuestChannel`
      runs `hobo ui snapshot --json --depth 1` of the app, or with `--root <ref>`, and crops to the
      rectangle around every top-level element it lists: for an app that is all its windows, and
      whatever else of its a snapshot puts beside them, such as an open menu. One window of
      several is `--ref` with the window's ref. Decided 2026-11-24.
    - Linux guests have their own `exec --gui` and `screenshot` (decision 21), and Windows guests
      theirs (decision 20).
    - A host-side framebuffer screenshot for wedged guests is deferred.
    - **`hobo ui <vm> <command>`** drives a guest's apps through accessibility (decided
      2026-11-08; the interview is `designs/hobo-ui.md`). It replaces what agents improvised:
      System Events' `click at` returns without clicking in a guest, the guest has no compiler for
      a CGEvent tool, coordinates read off screenshots go stale, and waits were sleeps.
      - `hobo-ui`, a Swift executable in a package of its own, `HoboUI/` (pure logic in `HoboUICore`, unit-tested on
        synthetic trees), a resource of `HoboVM` by `HoboUIPlugin`: host and guest are both arm64
        macOS, so the tool SwiftPM builds for the host is the guest's binary. Not in the Go agent,
        which would need cgo for AX and CGEvent. It ships in `share/hobo` with the other payloads
        (decision 22). It is built for macOS 15, the oldest guest, while the rest of
        hobo needs 27 (2026-12-22): a guest's dyld refuses a binary built for a newer macOS than its
        own ("built for macOS 27.0 which is newer than running OS"), and `platforms` in a
        `Package.swift` is for the whole package, hence `HoboUI/`, which SwiftPM builds for its own
        `platforms` as a dependency of hobo's. `HoboUICore` is linked into the CLI and the VM process
        from there too. `PayloadsTests` holds the dev build's to macOS 15, and `scripts/package.sh`
        the released one.
      - Delivery: a `ui` control request runs `exec --gui` of `hobo-ui` with a `tool` field, and the
        agent fetches the tool on first use each boot (`Agent/tool.go`), over the stub's fetch port
        by a name no stub sends (`ui-darwin-arm64`), into its run directory, root's, which a boot
        clears. The request carries the SHA-256 of the `hobo-ui` the VM process would serve, which
        it reads from the installed app at each fetch, and the agent fetches again when its copy
        differs (2026-11-11): `make install` under a running VM had left its guest on the old one
        until a reboot. So it matches the installed hobo, clones and snapshots included, and
        costs nothing on VMs that never use it. TCC counts it as the agent's stub, which
        `[gui_testing]` grants; without them it fails saying so. Linux (AT-SPI) and Windows (UIA)
        guests take the same commands through the same driver run in the VM process, over thin
        guest backends (2026-11-15, `designs/hobo-ui-linux-windows.md`).
      - Roles are ARIA role names on every guest (2026-11-15), mapped from AX, AT-SPI and UIA roles
        as W3C Core-AAM maps them, plus `window`, `text` and `scrollarea`, so `--role` and agents'
        prompts work alike everywhere; `--json` keeps the native role. Playwright, whose aria
        snapshots the output follows, uses the same names.
      - `hobo` parses the command with `HoboUI`'s definitions (for `--help` and usage errors), then
        sends the arguments unchanged; `hobo-ui` parses them again. One definition, two parsers.
      - Refs: `snapshot` gives each shown element a ref (`e12`) kept in a file per app (by bundle
        ID) in the agent's run directory, mapping it to a locator: the path from the app of (role,
        name, index among siblings with the same role and name), where the name is the identifier,
        else the title, else the label, never the value. A ref keeps its number while its locator
        matches, across snapshots and relaunches; a command walks the locator again and fails as
        stale if nothing is there. One-shot processes, no daemon in the guest.
      - Output is a compact text tree (Playwright's aria snapshots), which agents read for a
        fraction of JSON's tokens; `--json` is for scripts. Unnamed layout groups fold away; without
        `--all`, elements outside their scroll area, zero-size ones and children past 50 are counted.
        Coordinates in and out are screenshot pixels, so a point read off a `screenshot` is the one
        to click, with the VM's window open at Retina or not.
      - `click`, `hover`, `drag`, `scroll`, `type` and `key` are real CGEvents, so focus, hit-testing and
        the responder chain behave as for a person: an agent testing Candela found that bare-key
        shortcuts didn't fire while a collection view had focus, which AXPress would have hidden.
        A click by ref first brings the app forward through AX and hit-tests the point, failing
        with what covers the element. `click --text` (2026-11-11) clicks the one element whose title,
        value or label is exactly the text, `--role` narrowing it to a role as snapshot shows it:
        agents were grepping snapshots for a ref to click. Several matches fail with their lines
        rather than pick one, unless `--index n` (2026-12-06) names which, counting in their listed
        (depth-first, the snapshot's) order: where matches are the same thing shown twice, such as
        an app's icon in an iPad's Dock and again among its recent apps, no narrowing tells them
        apart, and a snapshot taken only for a ref was the step `click --text` exists to save. A
        match inside another match is left to the outer one, as is a
        second match of the same role in the same frame: AppKit can report one menu item twice,
        and an agent's `--role menuitem` failed on the pair. A click made while a pop-up menu is
        open (a window at the pop-up menu level, not at alpha 0, which a closing menu fades
        through) at a point no menu is under (by AX hit-testing: a menu window's bounds take in
        about 75 px of shadow) still happens, but its message says the menu likely swallowed it.
        `click --press` and `menu` use AXPress; `menu` refuses a disabled item and lists a menu's
        items with shortcuts in `key`'s syntax. `click --role` with no `--text` (2026-11-25) clicks
        the one element of a role, for one that shows no text. A SwiftUI `Menu` with a primary
        action is an AXPopUpButton, which AppKit names on some launches and not on others, holding
        the button and an unnamed AXMenuButton (a `segment`) that opens the menu: a click or
        AXPress on the pop-up button or the button runs the primary action, so an agent with
        nothing to find the arrow by clicked a point worked out from the button's frame.
      - `hover <ref|x,y>` (2026-11-25) moves the pointer and presses nothing: an agent testing a
        sidebar that floats out under the pointer could only bring it out with a click on the
        window's edge, and send it away with another. It is aimed as a click is, so by ref the app
        comes forward and an element under something else fails, and the pointer is left there.
      - `at <x,y>` (2026-11-11) prints what a click at a point would reach: the hit-tested element
        and the elements it's in, from its window down, as snapshot lines with refs, in whichever
        app owns it, plus a menu open elsewhere. Agents read points off screenshots and guessed what
        was there, and checking for an open menu took a script in the guest. An element its parent
        doesn't list among its children has no locator, so it's shown without a ref. It takes
        `--app` and doesn't use it (2026-11-25), as `click <x,y>` does: it had refused one with a
        hint, and a script's wrapper that gave every `ui` command its `--app` failed on `at` alone.
      - `type --replace` (2026-11-11) presses Cmd-A before typing, so the text replaces a
        field's contents (and `""` empties it): `type` alone adds at the cursor, and every edit of
        a filled field had been click, `key cmd+a`, `type`.
      - `key` (2026-11-24) prints what had the focus in the frontmost app before the key, with its
        ref: `pressed escape with the focus on textbox …`. An agent's Escape for a popover went
        to the terminal view behind it, which had the focus, and "pressed escape" took a snapshot
        to explain. On macOS it is what the app says has the focus (`AXFocusedUIElement`,
        2026-11-25), not the deepest element that says it is focused, which Linux and Windows
        still go by: every cell of a SwiftUI sidebar list says so whichever view has the
        keyboard, so a key that went to a terminal view was reported on a sidebar cell. A view
        that is no accessibility element has no ref, and is printed as `an element the app
        doesn't list for accessibility (…), in group …`, with the nearest listed element around it.
      - A command that fails is recorded on the host (2026-11-24), in `~/.hobo/ui-failures.log`
        (`UIFailureLog`, written by `GuestChannel.ui`, and by `UICommand` for a usage error,
        which fails on the host as `exit 64` before a VM is asked): its command line, its exit
        status or the error that kept it from running, and what it printed, the newest last, the
        oldest dropped past 1 MB. A test script ran `hobo ui … wait` under `>/dev/null 2>&1` in
        an ephemeral clone; the wait failed once in two runs and nothing was left to say why. The
        record is the host's, not the VM's (`<key>.log` goes with the VM), so it outlives an
        ephemeral clone. There is no command to read it: it is a text file. `hobo ui <command> --help`
        without a VM prints that command's help (`Entry` checks before ArgumentParser, which
        takes the command for the VM's name and printed `hobo ui`'s overview).
      - `choose <path>` (2026-11-11) picks a file or folder in the open or save panel an app is
        showing, found by AppKit's identifiers (`open-panel`, `save-panel`, `GoToWindow`,
        `PathTextField`, `OKButton`): Cmd-Shift-G, the path typed once the sheet's field has focus,
        Return, then a click on the panel's default button, each step waited for and the panel
        gone at the end, or it fails saying which step. A path typed straight into a panel lost
        the character after its first `/`, which opens that sheet. A save panel's Go to Folder
        takes a whole path, putting the last part in the name field, so one flow serves both.
      - Calls take about 0.3 s over the agent (2026-11-08, macOS 27.2), so there is no batch
        command (`run`); hobo-cg1 revisits it. No launch/quit: `exec -- open -n --env … --args …`
        does that, and `wait --app` waits for a window. MCP tools wait for `hobo mcp` (hobo-i2j).
18. **Agent sessions and leases.** Agents work in sessions, not one-shot commands: `start --ephemeral`,
    many `exec`/`screenshot` calls, `stop`. There is no `hobo run`. An agent that dies or forgets
    leaves a clone running and holding one of the 2 macOS guest slots, and with no daemon only its
    own VM process can notice. So an ephemeral VM holds a lease on running: an idle timeout (nothing
    to do with the guest's DHCP lease), after which the VM process runs the normal graceful stop,
    which deletes the clone. `hobo mcp` also stops the ephemeral VMs it started when its session
    ends (hobo-i2j); the timeout is what covers a server that is killed, and CLI agents. A
    leaked clone holds its slot until then, so `start` checks the slots first (`VMLifecycle.checkMacSlot`, 2026-11-16): with
    two of this store's macOS VMs running it fails naming them, before `--ephemeral` clones
    anything or launchd starts a process. VZ's limit also counts other stores' and other apps' VMs,
    which hobo can't see, so its refusal in the VM process stays as the backstop. The VM process
    exits with its own status for that refusal (`VMLifecycle.macVMLimitExitStatus`), so `start`
    fails with the same error either way, and `start --wait-for-slot` (2026-11-25) tries again
    every 5 seconds while that error is what it gets: sessions that share a Mac were wrapping
    `start` in a loop that matched the error's text. It has no queue, so waiters aren't served in
    order: two that see the same free slot both start, and the one VZ refuses goes back to
    waiting. Waits of over 10 hours that printed only the holders' names (hobo#58, 2026-12-01)
    added what started each holder and its idle time left (`MacSlotHolder`), said when the wait
    begins and again when the holders or their starters change, not as their time runs down; a
    slot VZ counts but this store doesn't hold is reported only as outside it, in another store
    or app, since nothing more about it can be known. `--wait-timeout <d>` gives up after `d`
    with the same report, so a caller needn't bound the wait itself. Decided
    2026-11-04 (hobo-r86):
    - Only ephemeral VMs have one; normal VMs were kept on purpose, and aren't deleted anyway.
      `start --idle-timeout <d>` takes a whole number and a unit (`90s`, `30m`, `2h`) or `off`, and
      anything else is an error, so a typo can't turn the cleanup off; the default is 30 min. It
      lasts one run, as an argument to `_vm-run`, not in `config.json`: a resume starts over from
      the default. It is an error on a normal VM and on one already running.
    - `hobo set --keep` ends it: the VM process rereads `config.json` before acting on an expiry
      and when reporting the time left. If the file is unreadable, it stays up and warns.
    - Using the VM renews it, looking doesn't. `status` alone doesn't, or a polling `hobo list`
      would keep every forgotten clone alive, so `list` and the wait loops stay passive. Every other
      request does, including `renew` (`status` that counts), which `hobo ip`, `hobo ssh` and
      `start` on a running VM send. Their own SSH never reaches the socket, so these renew once, and
      a long `hobo ssh` session or raw `ssh` can expire underneath itself. `hobo provision` has a
      process to do better with: it sends `renew` every second while its steps run.
    - A running request holds it (a client that hangs up cancels its request, so an abandoned one
      can't), as does a showing window, whose clicks and keys never reach the socket; the full
      timeout restarts when they end. A window left open is a VM someone can see, not a forgotten one.
    - It counts from the end of the boot sequence, however that ended, so a short timeout can't end
      a guest still booting and a stuck boot still gets cleaned up; and only the host's awake time
      (`SuspendingClock`), so closing a laptop lid mid-session doesn't cost the session its VM.
    - `hobo list` shows `running, ephemeral, 28m left`, `busy` while held by a request, or
      `no timeout`, and `--json` `idleTimeoutSeconds` and `idleSecondsRemaining`. `start` states
      the timeout, since an expiry leaves nothing behind to say why the VM is gone (a kept log or
      record would pile up, as decision 12 says of logs); `hobo usage` and `AgentGuidance` say a VM
      not found mid-session has probably expired.
    - A maximum life bounds the run however busy it is (2026-12-02, #57): a stopped test run left
      two clones up for 11 hours, holding both macOS slots, because a watcher script ran `hobo exec`
      in each every minute and every request renews the idle timeout. `start --max-life <d>` (same
      form, or `off`) defaults to 3h. Like the idle timeout it counts the host's awake time from the
      end of the boot sequence, lasts one run (a resume starts it over), can't change on a running
      VM, and ends with `set --keep`. Nothing renews it, and a running request doesn't hold it, so
      an `exec` in flight fails as under any stop; only a showing window holds it, and closing one
      past it stops the VM at once. `hobo list` shows whichever limit ends first (`busy, 1h 12m left`
      while a request holds the idle timeout), `--json` adds `maxLifeSeconds` and
      `lifeSecondsRemaining`, and `start` says both (`deleted after 30m idle or 3h running`).
      Rejected: expiring once the starter has exited, since an agent's `hobo start` runs from a
      tool call's shell that exits at once; and an `exec` flag that doesn't renew, which helps only
      a watcher whose author knew to pass it.
    - `hobo list` says what started each running VM (2026-12-01, #53): sessions sharing a Mac
      couldn't tell their clones apart. `start` records its parent process (`hobo` itself exits),
      that process's command line and pid, the directory `start` ran in, and the time, and passes
      them to `_vm-run`, whose status reports them: they last one run, like the idle timeout, and
      aren't in `config.json`. Two runs of one script have the same command, so the directory is
      what tells them apart once they've exited. A `--label` was left out: every caller would
      have to pass one, and `clone <src> <name> --ephemeral` already lets one choose a name.
      `--json` has `startedBy` on a running VM, and `list -v` a line under it. `snapshot restore`
      records its own parent the same way when it resumes a live snapshot, as that run is its
      doing; `VMLifecycle.start` has no default for it, so each command that starts a run says.
19. **MCP.** `hobo mcp` is a stdio server with typed tools mirroring the CLI: lifecycle, `exec`
    (with `gui`), `copy_in`/`copy_out`, `screenshot` (image content), `view`, `clone`, `snapshot`, `set`,
    `provision`, `list`. Destructive tools go through the client's normal permission prompts.
    **Agent discovery.** Decided 2026-11-02:
    - `hobo usage` prints the whole reference: every visible command's `--help` (generated by
      ArgumentParser from the same configurations, so it can't drift), then a conventions section
      (`--json` shapes, errors, exit status, the `hobo` user, where VMs live, guest capacity).
      It's plain text and not agent-specific. Reference lives here and nowhere else.
    - A skill for Claude Code, Codex and Antigravity teaches the CLI path. Its description triggers on testing or UI-testing in
      a clean VM; its body is workflow and rules only (the ephemeral session pattern, test inside
      the guest through `hobo exec` and never drive the host UI, `exec --gui` for Aqua, the 2-macOS-guest
      limit) and says "run `hobo usage`" for flags, with the commands it will use
      (`hobo usage start exec ui`): the whole reference is 45 KB, more than one tool result holds,
      and an agent had to page through a saved copy (2026-11-24). MCP clients get the same guidance from the
      server's `instructions` field, built from the same text in `HoboCore` (`AgentGuidance`), so
      there is no MCP skill.
    - `hobo skill install [--project]` and `hobo skill uninstall [--project]` write or remove the
      skill in the two places agents read one from: `~/.claude/skills/hobo/SKILL.md` (Claude Code)
      and `~/.agents/skills/hobo/SKILL.md` (Codex and Antigravity, whose docs both name that
      folder; Claude Code doesn't read it), or the same two under `<git root>` with `--project` (an
      error outside a git repo). The text is embedded in the binary; the file carries a
      `hobo-version` frontmatter line, which all three agents ignore. That line marks the file as
      hobo's: `install` overwrites it and `uninstall` removes the directory only when it's
      present, otherwise both refuse without `--force`, before writing or removing anything in
      either place. Re-running `install` refreshes it, and `make install` and
      `make install-release` refresh the global copies when either is there, which also gives the
      second copy to someone whose earlier hobo wrote only Claude Code's.
    - It is a copy in each place and always both (2027-01-01). One copy with a link from
      `~/.claude/skills/hobo` was rejected: the file is generated, so a link saves nothing anyone
      edits, and it brings the cases where hobo would remove something through a link or leave
      one dangling. hobo makes no link, treats one that leads nowhere as someone else's, and
      removes only the link of one that leads to its skill. Installing only for the agents found
      on the Mac was rejected too: one installed later would lack the skill. The agents' own
      folders (`~/.gemini/config/skills`, `~/.codex/skills`) are not written.
    - The command was `hobo claude install|uninstall` until then, named for Claude when the skill
      was its alone, with a sibling namespace planned for another agent. One folder serves two
      agents, so it became `hobo skill`; `hobo claude` stays as a hidden name for the same
      commands, for scripts written for those releases. `--json` keeps `installed` and `removed`
      as Claude Code's path, as they were, and lists every copy in `paths`.
    - `usage` ships in M1; the skill, `hobo claude` and the shared text ship in M3 with `hobo mcp`,
      since the workflow they teach (ephemeral clones, `exec --gui`, `screenshot`) is M3's.
20. **Windows guests.** Windows 11 on Arm runs on the Virtualization framework like the others, so
    there is one engine and `config.json` doesn't name one. This replaces the plan of a QEMU engine
    (spike 2026-11-02), dropped 2026-11-05 once `spikes/windows-qemu/README.md` (findings 19 to 21)
    had Windows running on VZ, after [Mustafa Akın's post](https://mustafaakin.dev/blog/windows-on-tart/)
    named the two obstacles. Its fork of Tart is FSL-licensed, so nothing is copied from it.
    - **A private API, the main risk.** Windows' boot loader spins forever on one vCPU without PMU
      emulation, which VZ offers only through `VZGenericPlatformConfiguration`'s private
      `_setPerformanceMonitoringUnitEmulationEnabled:`. Hobo checks for the selector and fails with
      a clear error. A macOS release may remove it, which ends Windows guests until there's another
      way; issue #9 rechecks on each release, with QEMU the fallback.
    - **A framebuffer driver of our own.** Windows Boot Manager needs a linear framebuffer, and VZ's
      GOP is Blt-only. `Firmware/WindowsBoot` holds a small UEFI driver and a loader, built from
      source by a SwiftPM build plugin with `clang` and `lld-link` (`brew install lld`), so no binary
      is in git. The driver registers itself as `Driver####` by a bare file path, so an installed
      disk needs no loader of its own but does need its NVRAM: `efi-vars.fd` is a platform file,
      which clones and snapshots copy.
    - **Install with no Setup.** `create` builds a raw disk image with a FAT32 partition (boot files)
      and an exFAT one (the whole ISO, which Setup looks for, then the answer file, drivers and guest
      files), attached as USB storage. Setup's windowsPE pass calls our `install.cmd`, which
      partitions the NVMe disk with Windows last (so `hobo set --disk` can grow it), applies the
      image with DISM, adds the virtio-win drivers (viogpudo, NetKVM, viorng, Balloon, viofs,
      viosock),
      runs `bcdboot` and powers off, leaving its result on the media. The next boot, without the
      media, runs specialize and OOBE, and `SetupComplete.cmd` runs `setup.ps1` as SYSTEM. OOBE runs
      in a session of its own temporary user, `defaultuser0`: it restarts the machine about a minute
      after the first logon, then logs that user on again to finish, clearing the auto-login settings.
      A startup task (`finish-setup.ps1`) waits for that second session to end (up to 5 minutes),
      restores them, registers hobo-agent's startup task, enables sshd and restarts once more. The
      agent answering means it's done. Restarting without waiting raced OOBE by seconds, and when
      OOBE lost, it finished on the VM's first boot after create, logging hobo off (hobo-2o4).
      `OOBEInProgress` and the other Setup flags stay 0 throughout, so they can't be waited on. A
      whole `hobo create` takes about 8 minutes and about 11 GB of ASIF; a stopped VM then starts in
      about 16 s.
      The bypass of Setup is what makes it fast and is also why no TPM or Secure Boot is needed.
    - **Conventions.** `hobo`/`hobo` is an administrator, logged in at boot. The clock is
      `RealTimeIsUniversal`, since VZ's runs on UTC. `setup.ps1` sets the host's time zone, or one
      whose clock agrees when this Windows doesn't know its name. The answer file still has to name
      a zone, and says UTC: with none, OOBE takes Pacific time and sets it again seconds into hobo's
      first logon, over the one `setup.ps1` set (#107). Growing the disk restores the GPT disk GUID
      afterwards: `diskutil image resize` replaces it, and Windows' BCD names its disk by it. What
      Hobo sends is PowerShell (`WindowsGuest`), which the agent runs as sshd runs its shell
      (Win32-OpenSSH, a pinned MSI, with PowerShell 5.1 as `DefaultShell`). The agent hands
      PowerShell the line in a file in the user's Temp directory, which PowerShell reads and
      removes before running it, rather than on its command line: outside the desktop session the
      agent starts PowerShell with `CreateProcessWithTokenW`, which takes a command line of at most
      1024 characters and an environment of not much more than 32767 (#62). The program a command
      names, which `exec.ps1` starts, can have a command line of up to 32767 characters, in the
      desktop session (`--gui`) or out of it. A command's argv travels as base64 of JSON, which
      needs no PowerShell quoting. The ISO is the user's, and virtio-win, OpenSSH and WinFsp are
      pinned downloads through the image index.
    - **PowerShell's part of .NET Framework is precompiled during setup** (2026-12-12, #85; 11 Pro
      build 26200, 6 vCPUs). Windows PowerShell 5.1 runs on .NET Framework, whose native images
      Windows makes in its idle-time maintenance. Windows' image queues PowerShell's assemblies at
      priority 3, which only the non-critical NGEN tasks compile, and a VM that skipped Setup and
      runs in short bursts never got to them: they had never run, and `System.Management.Automation`
      had no native image, so every PowerShell compiled its engine as it started. `-Command exit`
      took 480 ms where it now takes 130.
      `precompile.ps1` loads what a PowerShell running `exec.ps1` loads, and what `screenshot.ps1`
      and `hobo ui`'s backend do, and `ngen install`s each of those assemblies with their
      dependencies: 77 native images, in 40–50 s. `setup.ps1` starts it in the background, so it
      runs alongside OOBE, which restarts the machine a minute or more later whatever the guest is
      doing; it finished 47 s before that restart. Create runs it again as its first step in the
      guest, an 8 s check that finishes whatever the restart cut short. Created one after the
      other with nothing else on the host, a VM took 456 s with it and 450 and 457 s without, and
      11.6 GB either way. Through `hobo exec`, just after a create from 0.10.0's `main` or from
      this change (2026-12-18), a PowerShell command went from 2.7–3.3 s to 0.55–0.6 s, and
      `powershell.exe -NoProfile -Command exit` from 1.0 s to 0.2–0.3 s.
      - Rejected: starting it in `finish-setup.ps1` and waiting for it there. OOBE's last stage
        can be quicker than the compiling, which then added 45–60 s to create.
      - Rejected: `ngen executeQueuedItems`, everything Windows has queued for Arm64 (136 native
        images). After setup it added about 3.5 minutes to create, and 1.5 GB, and gained nothing:
        draining the rest of the queue on a VM with the targeted set left PowerShell's start
        (128 ms) and exec's times as they were.
      - Arm64's only. x64's queue (102 assemblies, 34 s under emulation) and x86's (49) serve only
        emulated .NET Framework programs, and hobo runs none.
      - A failure in setup only costs create time. One in create's step is a warning with ngen's
        own words, and create goes on: the VM works, and its PowerShells are only slower to start.
        When Windows Update services .NET Framework it queues the images again for maintenance;
        running `precompile.ps1` does it at once.
    - **A PowerShell command runs in `exec.ps1`'s own PowerShell** (2026-12-12, #85). A command
      that isn't a program (a cmdlet, alias, function or script) went to a second
      `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command`, and starting
      that was most of its time. `exec.ps1` now runs the same command line itself, set up to behave
      as the second PowerShell would (`Enter-CommandScope` in `common.ps1`):
      - in a dynamic module, whose scope's parent is the global scope where that PowerShell would
        run it, so nothing of `exec.ps1`'s is in sight (nor the agent's `$hoboLine`);
      - piped to `Out-Default`, as the console host pipes a command line, which ends its output
        the same way;
      - with the process scope's execution policy `Bypass`, `$ProgressPreference` silent, and
        `$LASTEXITCODE` and `$Error` empty;
      - and non-interactive. -NonInteractive changes one thing in the host, compared field by
        field: the console host UI's private `throwOnReadAndPrompt`, so a command that reads or
        prompts fails rather than waits. `exec.ps1` sets it by reflection. Windows PowerShell 5.1
        no longer changes, and if the field isn't there the command gets a second PowerShell, as
        before.
      A second PowerShell also runs the command wherever a profile exists, since this PowerShell
      ran it and that one wouldn't, and for `Write-Error` called directly, which reports its
      caller's position, here `exec.ps1`'s. Over 40 cases (exit statuses, errors, quoting,
      prompts, scripts that exit or throw, every stream, non-ASCII output, `--gui`), stdout,
      stderr and the status were byte for byte the old ones. What is left to tell them apart is
      introspection: a script sees the module as its session state's
      (`$ExecutionContext.SessionState.Module`), a module it imports goes into that module rather
      than the global scope (seen only by that script either way), and `Get-PSCallStack` shows
      `exec.ps1`. On a precompiled guest it saves 0.15–0.3 s a command end to end, the old and new
      scripts taking turns on one VM (0.48 s to 0.36 s on 2026-12-12; 0.85 s to 0.54 s for a
      cmdlet and 0.67 s to 0.49 s for a script on a busier host on 2026-12-18), and about 0.9 s on
      one that isn't.
    - **Display: 1024×768 unless the recipe opts in to a patched driver.** virtio-win's `viogpudo`
      can't leave its 1024×768 startup mode under VZ, so by default the VM's display is 1024×768,
      the driver doesn't follow the window, and the window scales it. `[windows] resizable_display
      = true` installs a patched viogpudo instead: the display is 1920×1200 like other guests', and
      follows the window. The cost is test signing (decided 2026-11-07, hobo-y70):
      - **The cause.** viogpudo's mode change (`SetCurrentMode`) detaches and unrefs the resource
        still on the scanout, then creates the new one. VZ refuses `RESOURCE_UNREF` for a resource
        on a scanout (`ERR_INVALID_PARAMETER`); the driver ignores responses and hands the ID back
        to its allocator, so the new resource's `CREATE_2D` fails (`ERR_INVALID_RESOURCE_ID`), as do
        `SET_SCANOUT` and every transfer after it. The host keeps the 1024×768 resource: at
        1920×1200 the window is almost black, at 1024×1000 rows past 768 are dropped, at 1920×768
        updates land with a 1024-pixel stride. Found with the driver's WPP trace; the window
        measurements are from hobo-n64 (2026-11-06/07).
      - **The fix**, Linux's order: create the new resource under a fresh ID and set the scanout to
        it, then unref the old one. Holding the old ID back without reordering isn't enough: VZ
        still refuses the unref, and it only looks right while two IDs alternate. Upstream PR
        virtio-win/kvm-guest-drivers-windows#1717, from the `vz-scanout` branch of a fork
        (`ggal625/kvm-guest-drivers-windows`), whose release `viogpudo-vz-1` Hobo pins: the .inf,
        .sys and .cat, built with the 26H1 EWDK in a Windows VM and signed with upstream's own test
        certificate. Nothing on the Mac can build it, so it's a pinned download, not source in git.
      - **Test signing.** A test-signed driver loads only with `testsigning` on, so `install.cmd`
        adds it with `DISM /ForceUnsigned` (in place of virtio-win's viogpudo, which would outrank
        it) and turns test signing on in the offline BCD. The guest trusts no certificate: test
        mode loads the driver without it. The cost is a "Test Mode" watermark on the desktop, in
        screenshots too, and a guest that loads any test-signed driver, which software checking
        code integrity may notice; hence opt-in. Once a signed virtio-win release has the fix, the
        default becomes resizable and the option goes (issue #11).
      - **Following the window** (2026-11-08, hobo-s1u). VZ reconfigures the display, and the
        driver takes the new size as its custom mode and pulses a named event
        (`VioGpuResolutionEvent<id>`), but Windows switches modes only when something in the desktop
        session asks. virtio-win's helper (`vgpusrv` starting `viogpuap.exe` in the session) never
        does here: its search for the adapter stops at the first display device that isn't the
        virtio GPU, and under VZ the first is Microsoft Basic Display (the session lists it before
        the virtio GPU, which is the primary). Fixing that would mean a second binary built in a
        Windows VM, so Hobo has its own: `display-follower.ps1`, PowerShell with a little C#, which
        does what `viogpuap` does (the driver escape for its ID, which also creates the event; a
        wait on the event; the escape for the custom mode; `ChangeDisplaySettingsEx`) for every
        attached virtio GPU, checking every 2 s as well since the event is only pulsed. A logon task
        (`hobo-display-follower`, as `hobo`, interactive) runs it, so it follows from the first
        boot after create. Create also runs it once (`-Once`) through `exec --gui`: Windows starts
        at 1024×768 whatever the display offers, and the size it sets is saved, so later boots
        start at it.
      - Nothing outside the driver helped (hobo-n64): older releases have the same sequence; `bcdedit
        highestmode`, clearing Windows' saved display configuration and the driver's registry
        settings don't change the first commit; and restarting the display device makes VZ stop the
        VM, as uninstalling the driver does, so the driver goes in at create.
    - **Exec.** hobo-agent starts plain `exec` in session 0 and `exec --gui` (and `screenshot`) in
      `hobo`'s desktop session (decision 15). UI driving uses Windows' built-in UI Automation,
      through `hobo ui` (2026-11-15: `hobo-ui-windows.exe`, a .NET Framework 4.8.1 backend that
      `make windows-ui` builds in a Windows VM and the repo commits with its sources' digest); no
      WinAppDriver, which Microsoft no longer develops.
      `[security]` and `[gui_testing]` are rejected, since no grant is needed; `privileged = false`
      too, since the agent runs everything elevated, as SSH did.
    - **Network after a restore.** The virtio NIC doesn't pass traffic after a VM restore, and
      nothing on the host side fixes it; `Restart-NetAdapter` in the guest does. A startup task
      (`network-watchdog.ps1`) pings the gateway every second and restarts the adapter when it stops
      answering. The first plan was to also compare wall-clock jumps; the ping alone proved enough,
      with the network back about 10 s after a resume (which the agent, over vsock, never needed).
    - **Shares** use viofs and WinFsp: one virtio-fs tag, `hobo`, always attached, with each share a
      folder of `Z:\`. `read_only` holds.
    - **Licensing.** Microsoft's authorized way to virtualize Windows 11 on Arm on Apple Silicon is
      Parallels; check this before relying on Windows guests for work use. Hobo downloads no Windows.
21. **Linux guests.** Recipe `[source] image` + `sha256` (cloud image), set up by cloud-init on VZ;
    all lifecycle commands work the same. Decided 2026-11-02 and verified with Ubuntu 26.04:
    - Ubuntu LTS arm64 server cloud images are the verified distro. Nothing is Ubuntu-specific
      beyond `apt` in the conventions and cleanup, so other cloud-init images may work unverified.
    - The disk: Ubuntu ships compressed qcow2, which VZ can't attach. `qemu-img convert` (Homebrew
      `qemu`, for this tool only; `create` names it if missing) makes a raw image, `diskutil
      image create from --format ASIF` converts that (it stores the zeros too, so a 940 MB image
      becomes 3.6 GB until the guest TRIMs), and `diskutil image resize --image-only` grows it to the
      recipe's `disk`, moving the backup GPT; cloud-init's growpart grows the root filesystem on
      first boot. Each step takes seconds.
    - The bundle holds `disk.asif`, `efi-vars.fd` (`VZEFIVariableStore`) and
      `machine-identifier.bin` (`VZGenericMachineIdentifier`). The VM boots with `VZEFIBootLoader`,
      virtio-gpu at the same 1920×1200 (so `view` works), USB keyboard and pointer, and a virtio
      console written to the bundle's `console.log`; the conventions add `console=hvc0` to the
      kernel command line. The window sizes a Linux guest's display in points, not Retina pixels
      (`VMBundle.hiDPIDisplay`), since Linux doesn't scale its UI by itself; macOS keeps Retina.
      The text console runs at its 1920×1200 boot mode or at the window's size in points, so the
      conventions give it the kernel's built-in Terminus 10×18 font (`fbcon=font:TER10x18`, and
      console-setup's Terminus 10×20, which would otherwise load 8×16 back during boot): 8×16 was
      tiny at the first, 16×32 huge at the second. A failed create logs the console's tail, since the bundle goes with it.
      The disk uses `.cached` caching with `.fsync`, as Lima does, against ext4 corruption seen with
      VZ's default. TRIM works either way: `fstrim` returned 1 GB to the host about 30 s later.
    - Conventions come from a NoCloud seed, a `cidata` ISO (`hdiutil makehybrid`) attached
      read-only as a second disk for create's one boot only: `hobo`/`hobo` with passwordless
      sudo, the insecure key, password SSH, no unattended upgrades, the VM's name as hostname,
      `hobo`'s uid matching the host user's and the fstab line for shares (decision 9),
      and DHCP with `dhcp-identifier: mac`. That last is required: Ubuntu's default DUID client ID
      leaves bootpd's lease without the MAC Hobo looks it up by (and would be shared by a clone,
      since it comes from `/etc/machine-id`). The netplan matches the NIC by driver
      (`virtio_net`), not MAC, so a clone with a new MAC still gets a network, with nothing in the
      guest rewritten (cloud-init is off by then); `config.json` records `nicMatchedByDriver`. Linux
      VMs created before 2026-11-03 matched by MAC, and `clone` refuses them: create them again. The
      seed also writes hobo-agent's stub (`/usr/local/libexec/hobo-agent`, base64 in `write_files`)
      and its systemd unit, started from `runcmd`, so the whole create goes through the agent
      (decision 15). Create waits for `cloud-init status
      --wait` through it, runs the recipe's steps, and cleanup touches
      `/etc/cloud/cloud-init.disabled` and runs `fstrim`, so later boots and clones never re-run
      cloud-init. Recipe-supplied cloud-init user-data was rejected: `[[provision]]` is the one
      provisioning language. Boot to the agent answering takes about 8 s; a create, about 30 s.
    - `[security]` and `[gui_testing]` are macOS-only and fail validation on a Linux recipe: GUI
      testing needs no grant there, only the desktop `init --os linux` writes a step for (decision
      8), so `--server` is the only opt-out. Decided 2026-11-07 and verified on Ubuntu 26.04
      (GNOME 50, Wayland only):
      - `exec --gui` runs as `hobo` straight from its login shell, with no `sudo`, so streaming,
        exit status and cancelling (a kill of the process group, which reaches the app) are
        `exec`'s. It waits up to 60 s, like macOS, for `loginctl` to give `hobo` a graphical
        session and for the systemd user manager to hold its display, then imports that manager's
        environment, which GNOME fills and apps launched from the desktop get (`WAYLAND_DISPLAY`,
        `DISPLAY`, `XAUTHORITY`, `XDG_SESSION_TYPE=wayland` over SSH's `tty`, the accessibility
        variables), keeping the login's `PATH`. With no display manager enabled (`--server`) it exits 125
        at once rather than waiting.
      - `screenshot` goes through the desktop portal's Screenshot API (`interactive=false`), from a
        `python3` script using GLib, since GNOME's own Shell screenshot API refuses callers it
        doesn't know and there is no X session. Unsandboxed callers are app ID `""`, and without
        that ID's `screenshot` permission GNOME asks with a dialog that stays up, with later
        requests waiting behind it. So the script grants it first, each time, through the
        permission store, which covers clones and a grant someone withdrew with no recipe key. The
        portal saves to `~/Pictures`; the script sends the file to stdout and removes it.
      - UI driving is `hobo ui` (2026-11-15, `designs/hobo-ui-linux-windows.md`): AT-SPI from
        Python (`gir1.2-atspi-2.0`) in the guest for trees and actions, and, since AT-SPI's
        synthetic key and mouse events don't reach Wayland apps, a uinput pointer and keyboard the
        script writes directly (the desktop step gives `hobo` `/dev/uinput`). Screen positions,
        stacking and raising come from hobo's GNOME Shell extension (`Agent/gnome-extension`, which
        the agent embeds and installs at start), since AT-SPI's frames are window-relative under
        Wayland. The desktop step
        sets `toolkit-accessibility` in the system dconf database and locks it, since `hobo`'s
        own settings end up holding `false`; Chromium and Electron expose their trees only with
        it on.
    - Rosetta for Linux (the `VZLinuxRosettaDirectoryShare` + binfmt) is
      deferred (hobo-zdb): Apple has said general Rosetta winds down after macOS 27.
28. **iOS simulators.** (Decided 2026-12-05, #37.) The host's iOS Simulator is a fourth guest OS,
    `--os ios`, behind the existing verbs, and not a `hobo sim` family: a second kind of named
    thing would need its own `list`, `clone`, `delete` and lease, where Windows and Linux joined by
    going behind the verbs there were. It is not a VM (it runs on the host's kernel, under
    CoreSimulator, driven by Xcode's `simctl`), so each verb either works on it or refuses it with
    one error, `GuestKindError.unavailable`, that names the feature and gives a hint where
    there is one.
    - **Recipe.** `[source] simulator = "iOS 27.2"` with `device = "iPhone 17"`, the names
      `simctl list` shows; the `simulator` key is the guest OS, as `ipsw`, `image` and `iso` are.
      The runtime is matched by version, not build, so Xcode's updates to a runtime don't break a
      recipe; `config.json` records the build (`guestOSVersion`) and the device (`simulator`: its
      UDID, device type and runtime identifiers). Of two runtimes with one version, the one with
      the shorter identifier wins, which passes over a device-specific build (`…iOS-27-2-iPhone19-4`). `cpus`, `memory`,
      `disk`, `sha256`, `[security]`, `[gui_testing]`, `[windows]` and `[[provision]]` are refused.
      Hobo downloads no runtime: Xcode's store of them isn't hobo's, and `xcodebuild` can't pin a
      build. A missing one fails `create` with what is installed and how to get more.
    - **No provision steps.** A simulator is kept plain, and what a run needs goes into its
      ephemeral clone at run time: `start <sim> --ephemeral`, `app install` the app under test,
      `exec -- defaults write …`, test, stop. Step types of its own (`app`, `exec`) were considered
      again with #80 and left out: an agent should start from the plainest simulator and install
      the app under test separately, and an `app` step would make the bundle keep copies of
      build output for rebuilds to install. A `shell` step run on the host was rejected, since a
      recipe handed to someone would then run code on their Mac; the runtime has no shell of its
      own for one to run in.
    - **A device never moves, and is never copied.** (Decided 2026-12-06, #80.) A CoreSimulator
      device keeps the absolute path it was booted at in its daemons' own files (LaunchServices'
      database, ManagedSettings, the Spotlight index, nsurlsessiond, CloudKit, Shortcuts and more)
      and writes there on every boot, never correcting it. Measured on Xcode 27.2 with plain
      `simctl`: a device moved to a new path wrote 71 paths under its old one on its first boot and
      29 on its second; a `simctl clone` into another set wrote 198 and then 96 paths into its
      source's directory, and one in the same set, as Xcode's parallel testing makes, 72 and 89.
      So a renamed simulator re-created its old bundle as soon as it or a clone booted, and every
      clone wrote into its source's files, while it ran beside it too. Deleting those caches in a
      clone doesn't converge (with six of them gone it wrote into the source's Shortcuts database),
      and rewriting the paths in their SQLite and binary stores isn't hobo's to do.
    - **Storage.** A bundle like any other, `~/Hobo/<name>.hobovm`, holding `config.json` and
      `recipe.toml`; its device set, a `simctl` set of its own with one device, is
      `~/Hobo/.simulators/<set>`, beside the bundles, where it stays for the simulator's life, so
      `rename` moves only the bundle. `<set>` is 8 random hex digits, recorded in `config.json`
      (`simulator.set`) and chosen before `simctl create`, which needs the set's path first; the
      UDID can't name it. Beside the bundles rather than in `~/.hobo`, so a `HOBO_VMS` store keeps
      its own (the integration tests' go with their store) and the set is on the bundles' volume.
      It is no longer than the old `<name>.hobovm/devices`, which matters: a booted device's
      sockets are under it, and socket paths are capped at 103 bytes. Hobo never lists or touches
      the simulators in Xcode's default set; the cost is that Xcode doesn't show hobo's.
      A simulator's disk use (`list`, `usage`) counts its set.
    - **Clone.** A simulator's clone, kept or ephemeral, is a new device of the source's device
      type and runtime (`VMStore.makeSimulatorDevice`), with none of its apps or settings; hobo
      says so as it makes one. Since nothing is read from the source but its config, its source
      may be running. A plain copy of the bundle would keep the device's UDID, and two devices
      with one UDID can't run at once; `simctl clone` gives a new UDID but writes into its source
      (above). So `VMStore.clone`'s copy step changes the config it is given, here to record the
      new device and set. A clone gets no MAC address, and a simulator has no snapshots to leave
      behind. Hobo's priority is the ephemeral run being cleaned up and driven like any guest, not
      a clone's fidelity or speed.
    - **Create** makes the device, boots it once and shuts it down. The first boot takes about 20
      seconds and later ones two or three, so a kept simulator, and a kept clone, pay it once; an
      ephemeral clone pays it as it starts, rather than booting twice. It also proves the
      simulator works.
    - **Process.** One hobo process per running simulator, as for a VM (decision 14): `start`
      registers the same launchd job, and `hobo _vm-run` hands a simulator's bundle to
      `DeviceRunner`, which boots the device (`simctl bootstatus -b`), serves the control socket
      and holds an ephemeral clone's lease (`RunLease`, shared with `VMRunner`). CoreSimulator would
      run the device with no hobo process at all, but then nothing would hold the lease, and
      `list`, `stop` and the lease would each need a second path. The process shuts the device down
      and deletes an ephemeral clone on `stop`, on either limit and on SIGTERM or SIGINT, and it
      ends the run the same way when it sees the device shut down from outside (it looks every 3
      seconds). Killed outright, it leaves the device booted: `stop` on a simulator with no process
      shuts its device set down, and the store does the same before it deletes a bundle and its set
      (`Simctl.retire`), an ephemeral one found without its process included. Deleting also removes
      the logs CoreSimulator keeps per UDID in `~/Library/Logs/CoreSimulator`, which `simctl` leaves.
      A set no bundle names (a `create` or `clone` killed before it wrote its config, a bundle
      deleted from Finder) is shut down and removed by a sweep each time a simulator is created
      or deleted (`VMStore.sweepSimulatorSets`), which waits while any bundle is being built,
      since that build's set isn't named yet.
      A simulator needs no entitlement and takes no macOS guest slot, since both belong to the
      Virtualization framework. It runs headless, and nothing in hobo opens Simulator.app.
    - **Window.** (Decided 2026-12-05, #67.) `view` and `start --gui` show a simulator in a window
      its own process draws (`SimulatorWindow`), as a VM's process draws `VMWindow`, and it comes
      and goes as that one does: a regular app while it shows, `activate: false` for tests, and a
      close that asks Keep Running or Shut Down (there is no state to suspend to). Simulator.app
      was the other way, and was rejected: Xcode 27 no longer ships it (DeviceHub replaced it), and
      it showed one device set at a time, chosen by a preference global to the user's own copy.
      The window uses Xcode's private simulator frameworks, by name through the Objective-C
      runtime, as idb does: CoreSimulator's display port hands over the screen as an IOSurface,
      drawn in a layer and refreshed on each frame, and SimulatorKit's HID client
      (`SimDeviceLegacyHIDClient` with the `IndigoHIDMessageFor…` functions) takes the mouse as a
      finger, typing as a hardware keyboard, and button presses. SimulatorKit's own views were no
      use: they are set up through Swift-only API. Around the screen goes the device's frame,
      drawn from the DeviceKit bundle its device type names (`SimulatorChrome`): nine PDF pieces
      for the body, which reaches `sizing` points past the screen on each side, and the buttons
      `chrome.json` places against its edges, each pressing the HID usage it gives. The window is
      clear, so the device stands alone with a shadow of its own shape, as in Xcode's Simulator,
      which is also what makes a capture of it look like the device. A missing framework or
      method refuses the window with an error and leaves the simulator running. Agents still work
      headless, and open a window only when the person asks for one. #61's input for `hobo ui`
      can reuse the same HID client.
    - **exec** runs `simctl spawn <udid> <tool> …`: one of the runtime's tools, with no shell, since
      the runtime has none (no `sh`, no `sshd`). Output and exit status pass through as for a VM,
      and a client that hangs up ends the tool.
    - **Apps** have a verb family of their own, `hobo app install|launch|terminate|uninstall`,
      and are not overloaded onto `cp` and `exec`, which would then mean something else for one
      kind of guest. `launch` ends a running copy first (`--terminate-running-process`), so the
      app has this launch's environment (`--env`, passed as `SIMCTL_CHILD_*`) and arguments, and
      returns the app's pid and the two files its stdout and stderr go to, in the device's own
      filesystem inside the bundle. `launch --wait` follows those files until the pid is gone.
      It exits 0 however the app ended: `simctl launch --console` reports no exit status either.
      An app that exits at once can be gone before `simctl` reports its launch, which it then calls
      a failure: `--wait` takes that as a run that is over and passes its output on (#118).
      `hobo app` refuses a VM; an Android emulator's APKs fit here too (decision 29).
    - **Screenshots.** The simulator's process takes one itself (`simctl io screenshot`, a control
      request of its own), where a VM's is a command run in the guest. `--crop` works on the PNG
      as for any guest.
    - **Refused:** `ssh`, `ip` (the simulator shares the host's network, so 127.0.0.1 is the
      host), `cp`, `rm`, `start --cold`, `suspend`, `discard`, `snapshot`,
      `provision`, shares, and `set` but for `--keep`.
    - **`hobo ui`** (#61, decided 2026-12-05) runs `UIDriver` in the simulator's own process, over
      the private frameworks Xcode drives a simulator with, loaded with `dlopen` and called through
      the Objective-C runtime: `AccessibilityPlatformTranslation`'s `AXPTranslator`, fed by
      `SimDevice`'s accessibility requests, for the tree (macOS AX roles, so `UIPlatform.iOS`
      shares macOS's role names), and SimulatorKit's HID client for touches and keys, with the
      touch and rotation messages laid out as idb does. Nothing goes in the simulator, no app is
      launched, and nothing takes the foreground. Three spikes (`spikes/sim-private`, `spikes/idb`,
      `spikes/xcuitest-runner`) all worked headless; the XCUITest runner was 6× slower, can't show
      or hide the on-screen keyboard and takes the foreground as it starts, and idb is a 115 MB
      download whose taps lag. The cost: none of it is API, so an Xcode update can break it, and
      the integration test exercises every part.
      - The existing verbs: `click` is a tap and `click --hold` a long press, `drag` a swipe,
        `scroll` a swipe the other way (down shows what is below, as on a Mac). New: `rotate`,
        `keyboard show|hide` (the latter connects or disconnects a hardware keyboard, as
        Simulator.app's menu does) and `button home|lock` (#68: SimulatorKit's
        `IndigoHIDMessageForButton`, `--count` for the app switcher's double press, `--hold` for Siri;
        iOS ignores a lock press while it is still going to sleep, so `button lock` waits for
        SpringBoard's `hasBlankedScreen` state to change, hobo-3ar). `hover`, `menu`, `choose`, `--right`, `--double`, `--mods` on
        a touch and `fn` refuse with the reason. Only the app in front can be driven, so `--app`
        names it or fails pointing at `hobo app launch`, and `wait --app` waits for it in front.
      - Points stay in the screenshot's pixels; touches go in portrait device points, mapped by
        the orientation hobo turned the device to (each start begins in portrait), while frames
        and screenshots follow the interface. A portrait-only app stays portrait on a turned device.
      - `type` sends US-keyboard HID keys, with Option and its dead keys for accents (é is
        Option-e then e), as a Mac's keyboard does. Text with any character no key makes (CJK,
        emoji) goes whole through the simulator's pasteboard and Cmd-V, the pasteboard put back
        after, and the message says so: a paste in the middle of a word gets iOS's smart spaces
        either side ("Caf é"), so it is never split into runs. No Allow Paste prompt appeared.
      - The tree is the one VoiceOver gets (the requests' client type 0), which is fast but
        leaves some groups empty: a SwiftUI sidebar's rows, a sheet's navigation bar's buttons
        (#77, 2026-12-06). A group that comes back empty is asked again as a client that gets the
        whole view tree (type 2, as XCTest sees it), and only such a group: the whole tree for
        every element took 16× as long, with dozens of layout groups and what a sheet covers.
29. **Android emulators.** (Decided 2026-12-15, #60.) The Android Emulator is a fifth guest OS,
    `--os android`, behind the same verbs as the rest (decision 28 says why not a family of its
    own). It isn't a VM of the Virtualization framework's, so what differs between the kinds of
    guest is one table, `GuestFeature.isAvailable(on:)`, that every verb checks.
    - **The SDK is the user's.** Hobo finds it (`ANDROID_HOME`, `ANDROID_SDK_ROOT`, Android Studio's
      place, Homebrew's), downloads nothing and accepts no licence: a missing package fails with the
      `sdkmanager` command that installs it. Hobo writes the virtual device's two `.ini` files
      itself rather than run `avdmanager`, so it needs no Java. The launchd job is told where the
      SDK is, since it doesn't have the shell's environment.
    - **Recipe.** `[source] android = "36"` (the API level, as the SDK names its packages), `variant`
      and `device`, with `cpus`, `memory` and `disk` as a VM has. The device types are a table of
      hobo's own (`AndroidDeviceType`), a screen's size and density each, as the SDK's are inside
      a Java library. `[[provision]]` is refused: unlike a simulator, an emulator can be prepared
      once by hand and cloned, so steps would add little.
    - **Storage and clones.** The bundle holds the device in `avd/`, under an ID of its own
      (`hobo-<16 hex digits>`), which is how its processes are told from any other's. The `.ini` with
      its absolute path is written again at each start, so a rename or a move needs nothing. A clone
      is an APFS copy of the disks under a new ID, so it keeps apps and settings, and its source has
      to be stopped. Emulator snapshots are off: they are tied to the emulator's build and to the
      hardware, and a cold boot takes 15 seconds.
    - **Process.** One hobo process per running emulator, `DeviceRunner`, which simulators share, with
      the emulator and an adb server as its children. The emulator runs headless, with its metrics off
      and no gRPC endpoint, which would listen on every interface with no authentication.
      Killed outright, hobo's process leaves the two running; `stop`, `start`, `delete`, `rename` and
      `clone` find them by the device's ID in their arguments and end them.
    - **adb.** Each emulator has an adb server of its own, which sees that emulator alone, on ports
      from 5700 up. The user's own adb looks for emulators at 5554 to 5585, so it doesn't see hobo's,
      and a Gradle task that installs to every device can't reach one. `start` and `list --json` give
      the address to `adb connect` to. A listening socket claims each group of ports. hobo names the
      server by address (`-H 127.0.0.1`), since adb given only a port starts a background server when
      none answers, which was left running by a boot that was cut short.
    - **The local network.** adb's server looks for wireless devices over mDNS, for which macOS put up
      a Local Network dialog in hobo's name, again for each ad-hoc build; `ADB_MDNS=0` stops that.
      The traffic of Android's own apps can set one off too, so the server and the emulator are spawned
      with responsibility disclaimed (`HostChild`), and it is Google's signed emulator that asks,
      once. A dialog nobody answers fails nothing hobo does (hobo-27a, seen 2026-12-23).
    - **Shutting down** is `sync; svc power shutdown`. `reboot -p` lost settings just written, and
      `svc power shutdown` alone left files written in the last few seconds empty (seen 2026-12-15).
    - **exec, cp, rm** go over adb, as Android's `shell` user. `cp` is a tar stream each way and a
      script that places it as `scp` would, since `adb push` gives up on a symlink. `exec` runs its
      command so that a hangup ends all of its process group, which adb alone leaves running.
    - **`hobo ui`** runs `UIDriver` in hobo's process over a helper in the guest, `UIAndroid`: a jar
      that `app_process` runs as `shell` with the same `UiAutomation` that `uiautomator` uses. Nothing
      is installed, and the app under test needs nothing added. `uiautomator dump` was too slow
      and fails while anything on the screen moves. Turning sets the emulator's accelerometer, as a
      hand would.
    - **Refused:** `ssh`, `ip`, `suspend`, `snapshot`, `provision`, shares, `set --disk`,
      `exec --gui`, `app launch --env`, and `view` and `start --gui` until it has a window (#89).

### Engineering

22. **Install: a CLI in Homebrew's layout.** (Decided 2026-11-13, replacing Hobo.app of 2026-11-08,
    `designs/hobo-app.md`.) hobo is one CLI, `bin/hobo`, with its payloads (the agents, `hobo-ui`, the
    Windows boot driver and scripts, the VM icons' signs) as files in `share/hobo` beside it: the
    layout a Homebrew formula installs. `HoboInstall` resolves the executable's symlinks and finds
    `../share/hobo` from its `bin`; `Payloads` reads from there, or from SwiftPM's resource bundle in a
    bare build (`swift build`, `swift test`). A VM's launchd plist runs that resolved binary
    (`HoboInstall.cli`), so client and VM process are the same build, and in Homebrew a Cellar path.
    `make sign` stages `.build/hobo/{bin,share/hobo}` from SwiftPM's products and signs its Mach-O
    files with the hardened runtime, `bin/hobo` with `entitlements.plist` (see Signing);
    `make integration-test` runs the staged binary, so the tests use the installed layout. `make install`
    copies the tree under `PREFIX` (`/usr/local`, with `sudo` if needed).
    **Signing.** An ad-hoc signature can carry `com.apple.security.virtualization`, which isn't a
    restricted entitlement (so no provisioning profile either way), so anyone can build hobo. But
    macOS keys what the user allowed to the signature, and an ad-hoc one changes with each build, so
    each build asks again. So every build is signed with the keychain's Developer ID when it has one,
    `make sign` and `make install` included, and ad hoc only when it has none (hobo-27a, user's call,
    2026-12-23). The first is taken when there are several, by its SHA-1. Only an identity that
    `HOBO_SIGN_IDENTITY` names gets a secure timestamp: a dev build shouldn't need Apple's server.
    A release is signed with a Developer ID and notarized (issue #101, decided 2026-12-18), so that
    Gatekeeper accepts a downloaded hobo and a reader can check where a release came from:
    - What is signed: the tarball's three Mach-O files, `bin/hobo` and the macOS guests' `hobo-ui`
      and `hobo-agent-darwin`, each with the hardened runtime and a secure timestamp, which the
      notary service requires of every Mach-O it is sent. `hobo-ui` sends no Apple Events, so the
      hardened runtime needs no entitlement of it, and the guests' TCC rows for the agent have no
      `csreq`, so a new signature on the guest binaries changes no grant.
    - The credentials stay on the release Mac, out of the repo: the Developer ID Application
      identity in the keychain (`HOBO_SIGN_IDENTITY`, or the keychain's only one), and the App
      Store Connect API key the developer's apps share, for the notary service (`ASC_ENV`, by
      default `~/.config/gsquared-beta/app-store-connect.env`, with the `.p8` beside it). Not a
      notarytool keychain profile: one can't be read while the screen is locked (user's call,
      2026-12-18).
      `scripts/release.sh` checks both before it builds and exports the identity, so the build
      it checks is signed as it ships; there is no ad-hoc release.
    - `scripts/notarize.sh` sends the Mach-O files out of the packaged tarball, so what Apple
      accepts is what ships, after `make release-test` and before the prompt to publish; a rejection
      ends the release like any failed step. A bare binary can't be stapled (only an app,
      `.pkg` or `.dmg` can), so Gatekeeper looks the ticket up online on first run; a stapled
      package was left out.
    - The formula installs the files as they come and doesn't re-sign: an ad-hoc signature in
      `install` would replace the Developer ID's. They link only system libraries, so Homebrew's
      relinking leaves them alone; `make release-test` checks that the installed files are the
      packaged ones byte for byte, and the formula's test that the signature is valid and has the
      entitlement.
    **Distribution** (issue #13, decided 2026-11-23): GitHub Releases carry `hobo-<version>.tar.gz`,
    the staged tree plus `LICENSE`, and a tap (`hobo-vm/homebrew-tap`, so
    `brew install hobo-vm/tap/hobo`) has a formula that installs `bin` and `share` as they come,
    signed (until #101 it ad-hoc signed `bin/hobo` with an `entitlements.plist` the tarball carried). The formula needs arm64 and macOS 27, and doesn't depend on `qemu`, which
    only Linux guests need: `create` says to install it, and so do the formula's caveats.
    The formula is generated from `packaging/hobo.rb.in` by `scripts/package.sh`, with the tarball's
    URL and SHA-256, so the one that ships is the one that was tested: `make release-test` installs
    it with Homebrew from the local tarball and runs its test (the version, and the entitlement on
    the installed binary).
    **Releases.** A maintainer cuts a release from `origin`'s `main` with `make release`
    (`scripts/release.sh`). No source file states the version: a build tool plugin
    (`HoboVersionPlugin`, `scripts/version.sh`) generates `Hobo.version` from `git describe` against
    the `v<version>` tags before every build, so a release is a tag and no commit. A build at the tag
    reports `0.2.0`, one three commits later `0.2.0-3-g1a2b3c4`, and one with no tags to read (a
    source archive) `0.0.0-dev`. The script asks for the version (the next minor by default)
    and which slow tests to run (decision 30), tags the release, runs `make test` and
    `make release-test`, and asks before publishing. It works in a clone of its own
    (`~/.hobo/release/checkout`, #113), which a failure or a no deletes: in the maintainer's checkout,
    its commit ended up in worktrees made during a release (#71, #81, #103, #106), and merges had to
    stop while one ran. A clone rather than a worktree, which would share its tags and branches with the
    maintainer's repo. If `main` moves meanwhile, the release's commit is merged with it rather than the
    release refused. Publishing pushes the tag, creates the GitHub release, commits the formula to the
    tap and pushes the release's commit to `main` last. It then deploys the docs site (decision 27), and
    a failure there leaves the release standing and says to run `make site-deploy`. Last, the script
    installs the release from the tap with Homebrew, in place of any hobo Homebrew had (the one `make
    release-test` leaves is from its local tap, and Homebrew refuses the same name from a second tap),
    and fails unless that `hobo --version` prints the version released. It then removes that local
    tap, `hobo-vm/release-test`, since `brew upgrade hobo` refuses a name that two taps have; a tap
    that can't be removed is a warning, the release being out. `make release-test` on its own
    removes the tap whenever no hobo from it stays installed. **The GUI was dropped.**
    Hobo.app's library window (list, lifecycle, settings, New VM) duplicated `list` and `set` for a tool
    driven by people at a terminal and by agents through the CLI and MCP, and it was the only reason for
    a bundle, an Info.plist and `/Applications`. VM windows are unaffected: each belongs to its
    `_vm-run` process. `start` refuses a binary without the virtualization entitlement, since a VM
    process failing that way would only say so in its log.
23. **Layout.** One Swift package, whose `hobo` executable is installed with its payloads
    (decision 22), and a local one it depends on, `HoboUI/`, for `hobo ui` (decision 17):
    - `HoboCore`: recipes, the VM store (`VMStore`: bundle paths, names, list, rename, delete) and
      `config.json` (`VMConfig`), image index, provisioners
    - `HoboVM`: VM bundles (`VMBundle`: `MacVMBundle`, `LinuxVMBundle`, `WindowsVMBundle`, each
      building its VZ configuration), VM creation, the VM
      process (`VMRunner`), display, and the host's side of the guest channel (`GuestShell`:
      `GuestAgent`, `GuestSSH`)
    - `Agent`: hobo-agent, in Go, built as resources of `HoboVM` by `HoboAgentPlugin` (decision 15)
    - `HoboUICore` and `hobo-ui`, in `HoboUI/`: `hobo ui`'s commands and the guest-side driver, a
      resource of `HoboVM` through `HoboUIPlugin` (decision 17)
    - `HoboControl`: client ↔ VM-process socket protocol, and the client side of `start`/`stop` (`VMLifecycle`)
    - `HoboMCP`: MCP tools
    - `hobo`: CLI plus hidden `_vm-run` and `mcp` subcommands
    - `HoboVMTests` boot real VMs only with `HOBO_INTEGRATION=1`. The test runner can't hold the
      virtualization entitlement, so they drive the signed `hobo` binary (`make integration-test`).
      Each guest OS has a build test, checking only what `create` makes of a recipe, and a guest
      test on a clone of a kept VM (`macos27`, `ubuntu26`, `windows11`, from `Tests/HoboVMTests/recipes`
      by `make test-vms`) for everything else, so a run covers all three without waiting on a build
      for each, and a create bug can't hide a guest one (decided 2026-11-15). The clone goes into the
      test's own store (`VMStore.clone(from:)`), keeping its launchd job apart from real ones. A
      missing kept VM fails its tests rather than skip them, and `make integration-test` checks for
      one before it starts, along with the screen and the macOS VM slots, which fail tests whatever
      the change (decided 2026-12-18).
      The build tests (`OSBuildTests`) are a target of their own, `make build-test`, and not in the
      normal run (decided 2026-12-23, hobo-111): they took 15½ of a full run's 28½ minutes, test
      only `create`, which most changes don't touch, and fail when a download does. `CONTRIBUTING.md`
      lists the paths that need them, and `scripts/build-test-needed.sh` reads the list there, so
      the rule people read is the one the runner goes by. Building Windows also needs its ISO
      (`HOBO_WINDOWS_ISO`), which hobo can't download.
      macOS guests older than the host are supported back to macOS 15, so a second kept macOS VM,
      `macos26`, gets a test of its own, of only what has to work in an older guest: hobo-agent and
      `hobo ui`. Running the whole macOS test on it too was rejected, for the time it adds to every
      run (decided 2026-12-23).
      The suites that boot a guest take turns (`.oneGuestAtATime`), since all of them together need
      more than the 16 GB of the Mac that tests `main`: it swapped, and tests timed out (decided
      2026-12-23). The lock is in the tests rather than one `swift test` per guest, so a run is still
      one run with one result, and suites that boot nothing run alongside.
      No hosted CI can run them, since they need a macOS 27 host and prepared VMs: decision 30 is
      what tests `main`.
24. **Repo.** `hobo-vm/hobo` (a free GitHub organization), Apache-2.0, `main`. Private until the
    first release and Homebrew tap ship, then public. Maintainers have the Maintain role; once public,
    `main` takes no force-pushes or deletion, and changes from anyone but the owner come in by PR with
    one approval. Decided 2026-11-22.
    Planned work is tracked in Beads, synced to a private repo, and GitHub Issues is only for what
    users report (decided 2026-12-22; until then it held both, and all but one of its issues were
    our own, which hid the reports). A report taken on gets a todo that links to it, and its
    changelog entry names both. `slot:<name>` labels a todo that needs a scarce host resource (one
    in progress at a time). The open issues moved with their numbers, #134 to `hobo-134`, and were
    closed as not planned rather than deleted, since the changelog and this file refer to them.
25. **Naming.** The hobo-and-trains metaphor (Boxcar, roundhouse, depot) was dropped on
    2026-11-01: the recipe is plain `Hobo.toml`.
26. **Logo.** A bindle, a stick with a tied red bandana bag, on a cream macOS icon tile (decided
    2026-11-03). `assets/icon.svg` is the master and `assets/icon-small.svg` the simplified drawing
    for 16-32 px; `swift assets/render.swift` regenerates everything else from them. The bindle is
    hobo's own mark (README, site); VM windows don't use it. Hobo.app's `Hobo.icns` went with the app
    (decision 22).
    **VM icons.** Each VM window has its own icon, to find it among several in the Dock and ⌘Tab and to
    tell them apart (decided 2026-11-04): a hobo sign in chalk on a dark tile, with the VM's
    name in white under it. A SHA-256 of the name picks one of 24 signs and, from separate bits, one of
    8 colors, so a VM's icon never changes and needs no state, and a clone gets its own. Two VMs can
    share a sign or a color, and the name settles it. Long names shrink, then lose their middle, since
    clones differ only in their last characters. The signs (from `assets/draw_signs.py`) are files in
    `share/hobo/Signs`, read through `Payloads`.
    `VMIcon` draws the icon, and `VMWindow` sets it right after the process turns regular and appears
    in the Dock (the Dock ignores one set earlier). The name stays even though it's unreadable in a
    small Dock: ⌘Tab shows icons at about 128 pt, where it reads well, and a process has one image, so
    the two can't differ (2026-11-04: of an image's sizes the Dock shows only the largest, and
    `NSDockTile`'s custom view changes ⌘Tab as well). The drawings are our own, and whether hobos ever
    used these signs is doubtful, so they aren't presented as history.
27. **Docs.** Every feature is described once, in `docs/features/<slug>.md` (decided 2026-11-08):
    frontmatter (`title`, `description`, `sidebar.order`), a short part (a paragraph, an example,
    a screenshot if there is one), a `<!-- more -->` line, then the full guide. `make readme`
    (`site/scripts/readme.mjs`) pastes the short parts, in order, between README.md's
    `features:start`/`features:end` markers, each linking to its page; `make test` and the site
    build fail if the README is out of date, so the two can't disagree. The site,
    hobo.gsquared.app, is Astro Starlight in `site/`, reading `docs/features` and `docs/site` (home
    and getting-started pages) directly, so the files stay plain Markdown that reads well on GitHub;
    a remark plugin turns their links to each other into site URLs. `make release` deploys it with
    `wrangler deploy` once the release is out (decided 2026-12-05, as aizy does), so it describes
    the hobo people have installed rather than `main`, and `make site-deploy` publishes a fix
    between releases; this replaced a Cloudflare Workers Builds deploy on each push to `main`. The
    Worker and its custom domain are declared in `site/wrangler.jsonc`, not set up in a dashboard,
    and `make site-test` refuses a page with a broken link, an image outside `docs/images` or a
    private string before it goes public. Starlight over MkDocs Material, which is in
    maintenance mode, and over a hand-rolled generator, which would have to rebuild search and
    navigation. Screenshots live in `docs/images/`; regenerating them with demo VMs is issue #12.

30. **Testing main.** (Decided 2026-12-18, #112.) Nothing ran after a merge, and most branches
    skip the VM tests, so `main` met them for the first time in `make release`: of 11 release
    attempts from 0.7.0 on, 7 failed a test. Now the Mac that does hobo's testing tests `main`
    itself, every night (`scripts/ci.sh`, installed by `make ci-install`).
    - **What runs it.** A LaunchAgent that runs `ci.sh tick` every five minutes, in a clone of
      its own (`~/.hobo/ci/checkout`) that each run moves to `origin/main`, going on in that
      commit's copy of the script. Its process type is `Standard`: under `Background` macOS throttles
      all it starts, and tests with time limits failed (hobo-yy7). The first tick after
      01:00 runs the nightly, and the others only send what an earlier run couldn't: `make test` five
      times, the kept VMs' recipes built from scratch under names of their own (`nightly-macos` and so
      on), tested once and deleted (a macOS 26 VM among them: create sets up a guest older than macOS 27
      through `SeededSetup`, which no other VM test covers), then the build tests, then the VM tests
      three times, because #75, #80, #94 and #105 each failed only now and then. Rejected: a GitHub
      Actions self-hosted runner, which on a public repo lets a fork's PR run code on the Mac unless
      that is locked down, and adds a service to keep; and a scheduled Claude session, which spends
      model usage on every run. Until 2027-01-01 it also tested each merge. That is gone (hobo-dc0): the
      release Mac is the testing Mac, and a small fix started 80 minutes of tests that nobody saw and
      that competed with its release.
    - **The build tests** (hobo-111) are a target of their own, `make build-test`, and run every
      night. A break from outside, such as a new Ubuntu image, is caught that night.
    - **What counts as a pass** (hobo-dc0). One pass of the night's three: 7 of 16 passes of the VM
      tests on one commit passed, so asking for all three would leave no recent commit to compare a
      release with. The status names what failed in the others, and each still gets its todo.
    - **Where results go.** Commit statuses on the tested commit (`hobo/test`, `hobo/vm-tests`,
      `hobo/build-tests`, `hobo/nightly`), which any Mac reads with `gh` and GitHub shows beside the commit. Rejected:
      git notes (every reader fetches another ref, and nothing shows on GitHub) and a file on the
      testing Mac (`make release` may run elsewhere). Logs stay on the testing Mac, 30 days.
    - **`make release`** (decided 2027-01-01, hobo-dc0) informs and asks, where from 0.12.0 on it
      refused a commit without a recorded pass: a small change then took 80 minutes of tests, and one
      flaky VM test blocked it for good. It takes no options, since nobody remembers them, and asks
      everything before it builds. `make test` and `make release-test` always run: they take minutes,
      and the second boots a macOS and a Linux guest with the signed hobo it installed
      (`scripts/guest-check.sh`), which the nightly's development build doesn't cover. The VM tests and
      the OS builds are a question each, unless the nightly saw them pass on that commit, with the last
      commit that passed them (`ci.sh last-pass`) and the risk of skipping them. Claude judges the risk
      from the diff since that commit (`scripts/release-risk.sh`), as no list of paths can: by the build
      tests' list, a fix to the free-space check of a download needed every OS built. It only advises.
      Enter follows a low risk, and runs the tests at any other or when there is no verdict, so that
      skipping at a risk is a choice. The cost is that a regression in what only the slow tests cover
      can be out before the nightly finds it. Commits that aren't on origin are pushed and released, or
      kept private until the tag makes them public: a security fix pushed first would be public before
      the version that has it. They get the same questions, compared with the last pass on origin. A
      `main` that lacks a commit of origin's can't be released until it has it.
    - **Failures.** One todo per failed test, found by its title (`Test failure on main:
      <test>`), a P1 bug labelled `test-failure`; a failure with an unfinished todo adds
      a comment, and the runner never reopens or closes one. It keeps a copy of the todos of its
      own (`~/.hobo/ci/todos`), which it syncs around each. A todo may be quoted in public,
      so it gets only the failed test's lines, at most 200, with the home folder, the
      host's name and whatever the docs site's check refuses taken out (`scripts/ci-scrub.mjs`
      shares `site/scripts/check.mjs`'s list). A step that fails with no test named is filed as
      the step.
    - **Giving way.** The runner doesn't start while `make release` runs on its Mac, and the release
      offers to stop one that is going (`ci.sh stop`), which then starts again that night. A
      status stays "pending" when its run is killed, so `ci.sh status` says "running" only while the
      runner's lock is held on that Mac. It never waits in line for the integration lock: `lockf`
      has no queue, so a waiting runner could take the lock ahead of a worktree that asked first. It
      looks, and when the lock is taken asks again later. It takes
      the lock anew for each pass, so a worktree waits for one pass at most, and stops at 07:00.
      Rejected: preempting the runner's own run when a worktree wants the lock, since killed runs
      are where leftover VMs come from. While a `slot:macos-vm` todo is in progress no VM test
      runs, nor when the todos can't be synced to see; such a todo can stay open for days, so a nightly that finds no VM result since the
      night before runs them without the macOS guests and the macOS build, and says so. A run tells
      `make integration-test` not to wait for the Mac to be ready (`HOBO_INTEGRATION_WAIT=0`),
      which would be waiting inside the lock; a pass that ran no test is asked for again later,
      and is not a failure, since it says nothing about `main`.

31. **Compatibility across an upgrade.** (Decided 2026-12-19, #92.) hobo is public and people beyond
    its author keep VMs, recipes and scripts made with earlier releases, so an upgrade now makes
    promises, listed under "Compatibility" in `CONTRIBUTING.md`:
    - Kept VMs, simulators and emulators work on, disks and snapshots included. The disk holds what
      people can't recreate. Their saved memory is best effort: losing it costs about what a power
      cut does, and promising it would freeze the virtual hardware hobo gives a VM, with Apple's
      framework still able to refuse the state.
    - An upgrade may ask for running VMs to be restarted, but `list` and a plain `stop` work on them
      whatever `ControlProtocol.version` they speak. A VM process refuses other versions, so without
      that rule only `stop --force`, a power cut, would end it. No release has bumped the version yet.
    - Commands, flags, exit statuses and `--json`: additions are free, and from 1.0.0 a
      breaking change waits for 2.0.0 (decided 2026-12-19, #135). Within 1.x a better name may be
      added, and the old form keeps working until 2.0.0 with a warning. A security fix may break
      something at once, with a changelog line saying what to do instead. A script should not break on
      a routine `brew upgrade` of a 1.x tool, and the surface is small enough that old forms cost
      little to keep. Rejected: the 0.x rule (a changelog line and, where cheap, one more release of
      the old form), and a time limit on old forms within 1.x.
    - Kept VMs, their snapshots' disks and recipes have the stronger promise: it does not end at
      2.0.0. A recipe that was valid stays valid and means the same.
    - The host and the guest agent promise each other nothing, since a guest fetches the host's agent
      at every boot (decided 2026-12-17, #85). Only the stub's fetch and the vsock ports are fixed
      (decision 15). A resumed VM can still run an older agent, which says to restart the VM.

32. **hobo's VMs in Aizy's sidebar.** (Decided 2026-12-31, hobo-alm.) Aizy reads plugins that
    Homebrew packages install in `share/aizy/plugins/<name>/`, and shows the JSON a plugin's command
    prints. hobo ships `aizy-plugin/aizy.json` there, which runs `hobo _aizy-status`. The command is
    hidden and outside decision 31's promise, since Aizy decides its format, and the plugin and the
    command always upgrade together. Rejected: a public `hobo status`, whose name and output would be
    fixed from 1.0.0, and a `jq` script over `hobo list --json`, which is logic outside `HoboCore`.

## Milestones

The 2026-11-01 pivot removed `hobo box build/validate-recipe`, packaging, `BoxMetadata`, roundhouse
checkpoints and the project-scoped Boxcar (`[[machine]]`, `[defaults]`, `forwarded_port`, `run`).
`Recipe` is the `Hobo.toml` parser (no `name`/`version`) and `BoxBuilder` became `VMCreator`, which
builds in a given directory; `ImageIndex` (the `~/Downloads` + `images.json` index) replaced `Depot`.

- **M0, skeleton:** done.
- **M1, a VM you live in:** `init`, `create`, `list`, `start` (headless under launchd via
  `_vm-run`), `stop`, `ssh`, `exec`, `cp`, `ip`, `view`, `delete`, `rename`, `set`, `provision`,
  `usage`.
- **M2, experiments:** `clone`, `--ephemeral`, `suspend`/resume, live and stopped snapshots,
  disk usage in `list` (it reports snapshot sizes, so it follows them).
- **M3, agents:** leases, `[gui_testing]`, `exec --gui`, `screenshot`, `hobo mcp`, the agents'
  skill and `hobo skill install|uninstall`.
- **M4, Linux guests:** done (2026-11-02): `[source] image`, cloud-init conventions, `images`/`init --os linux`; GUI testing (`exec --gui`, `screenshot`, AT-SPI) on 2026-11-07.
- **M5, Windows guests:** on VZ (decision 20): `[source] iso`, `init --os windows`, install with our
  own WinPE script, `exec --gui` in the desktop session, UI Automation.
- **Later:** see the deferred todos (`bd list --status deferred`).

## Comparison with Tart and Lume

Both are Swift CLIs on the Virtualization framework with named VMs, so the core overlaps. Compiled
2026-11-01 from knowledge as of mid-2026; re-check before relying on a detail.

| | Tart (Cirrus Labs) | Lume (trycua/cua) | Hobo |
|---|---|---|---|
| Focus | CI fleets (Orchard, Cirrus Runners) | computer-use agents (Cua) | personal VMs, cross-platform app testing, agents |
| Getting a VM | clone a prebuilt OCI image (e.g. macOS + Xcode) | `lume pull` an OCI image | full install from a recipe |
| Image building | Packer plugin; macOS setup types `boot_command` keys over VNC | unattended presets, also scripting Setup Assistant over VNC | `VZMacGuestProvisioningOptions`, no UI scripting |
| Sharing | push/pull OCI | push/pull OCI | the recipe only (decision 2) |
| Storage | `~/.tart/` (hidden) | `~/.lume/`, configurable | `~/Hobo/<name>.hobovm`, visible |
| Process model | `tart run` in the foreground | `lume serve` HTTP daemon | one `_vm-run` per VM under launchd, no daemon |
| Display | window or VNC | VNC | headless `.accessory`, `view` on demand, no VNC |
| Guest channel | SSH; `tart exec` via a vsock guest agent | SSH; Cua computer server | vsock agent, fetched from the host each boot; SSH for people |
| Snapshots | none (clone instead) | none known | live and stopped |
| Ephemeral VMs | left to Orchard/CI | Cua sandboxes | `--ephemeral` + idle-timeout leases |
| Networking | NAT, bridged, Softnet isolation | NAT, bridged | shared NAT only |
| MCP | no | yes | `hobo mcp` |
| Windows | no | no | yes, through a private VZ setting (M5) |
| Host | macOS 13+ | macOS 13+ | macOS 27+ |
| Licence | Fair Source | MIT | Apache-2.0 |

**Where Hobo differs on purpose.** Unattended macOS setup through Apple's API instead of VNC
keystroke scripts that break each macOS release (the reason for the macOS 27 floor); live
snapshots; a launchd-owned lifecycle that never takes focus; agents driving the UI from inside the
guest with real automation APIs (`[gui_testing]`, `exec --gui`, XCUITest) rather than Lume's
host-side screenshots and clicks; Windows guests; visible storage.

**What Hobo gives up.** Time to the first VM: a Tart user runs macOS + Xcode from a prebuilt image
in minutes, while every Hobo user downloads, installs and provisions (accepted in decision 2; an
optional bundle push/pull could be added later without reviving boxes). Older hosts. Network
isolation (Softnet) and bridged mode. The maturity of tools proven at scale.

**To borrow.** Tart runs clones of one macOS VM side by side. Its `clone` regenerates the MAC,
and the machine identifier only for Linux guests; `tart set --random-serial` gives a macOS VM a new
identifier and keeps its aux storage, which is what Hobo's `clone` does (decision 12).

## Prior art

- [Tart](https://github.com/cirruslabs/tart): Swift VZ CLI with named VMs; reference for macOS installs.
- [Lume](https://github.com/trycua/cua): Swift VZ CLI and daemon behind the Cua computer-use agents.
- [VirtualBuddy](https://github.com/insidegui/VirtualBuddy), [Mist](https://github.com/ninxsoft/Mist):
  macOS guest GUI and IPSW/installer fetching.
- [UTM](https://github.com/utmapp/UTM): QEMU + HVF for Windows on Arm.
- Howard Oakley's [Virtualisation on Apple silicon](https://eclecticlight.co/virtualisation-on-apple-silicon/)
  articles: guest limits, machine identity, shares, ASIF, version gates (reviewed 2026-11-01).
- WWDC26 session 224, "Expand the capabilities of your Virtualization app" (macOS 27 APIs).
