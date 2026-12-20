---
title: Getting inside
description: SSH in, run commands, copy files and share folders, with no keys or addresses to look up.
sidebar:
  order: 40
---

`hobo ssh` logs in, `hobo exec` runs a command and exits with its status, and `hobo cp` copies
files either way. There are no keys or IP addresses to look up: hobo knows each VM's address and
logs in with hobo's own well-known key. Host folders can be shared into the guest, read-only if you like.

```console
$ hobo exec dev -- uname -a
Linux dev 7.0.0-38-generic #38-Ubuntu SMP PREEMPT_DYNAMIC Fri Sep  4 09:28:02 UTC 2026 aarch64 GNU/Linux

$ hobo cp ./notes.txt dev:/tmp/
$ hobo ssh dev
```

<!-- more -->

## SSH

```sh
hobo ssh dev                    # a login shell
hobo ssh dev -- uptime          # a command instead
hobo ssh dev --print            # the ssh command line, to use elsewhere
```

`hobo ssh` runs the system's `ssh` as the `hobo` user, so the session, the exit status and any
command behave just as plain `ssh` does. `--print` gives a command line you can paste into scripts,
IDEs or `rsync -e`.

Every connection hobo makes to a guest, `hobo ssh` included, ignores your `~/.ssh/config` and
forwards neither your SSH agent nor X11, so a `Host *` with `ForwardAgent`, `RemoteForward`,
`ProxyCommand` or `ControlMaster` never reaches a guest. hobo knows each guest's address, so it
needs nothing from that file.

## Run commands

```sh
hobo exec dev -- make test
hobo exec dev -- sh -c 'cd /src && make test | tee test.log'
hobo exec win -- powershell.exe -Command 'Get-Process | Select-Object -First 5'
```

- The command runs as `hobo`, without stdin or a terminal, and `hobo exec` exits with its
  status, so it fits in scripts and CI. When hobo itself fails (there is no such VM, it isn't
  running, or the connection is lost), it exits 125, so a script can tell that from a failed
  command.
- Its arguments are quoted for the guest's shell. For pipes and redirection, run a shell
  yourself: `sh -c '…'`, or `powershell.exe -Command '…'` on Windows.
- It returns when the command exits. A process the command left running in the background
  keeps running, so `hobo exec dev -- sh -c 'server >server.log 2>&1 &'` starts a server and
  comes straight back. What such a process writes to the command's own output after that is
  dropped, so send its output to a file.
- `--timeout 30m` ends a command still running after that long, and `hobo exec` exits 124
  saying so. Without it a command that hangs, such as an install stuck on a prompt nobody can
  see, waits for ever, and keeps an ephemeral VM from timing out while it does.
- `--gui` runs the command in the desktop session instead. See
  [Screenshots and GUI testing](./gui-testing.md).
- `--json` prints `{"exitStatus": …}`, with `"timedOut": true` when `--timeout` ended the
  command, and sends the command's output to stderr.

## Copy files

```sh
hobo cp ./app.zip dev:/tmp/            # host to guest
hobo cp dev:/var/log/system.log .      # guest to host
hobo cp ./build dev:/Users/hobo/       # a directory, with everything in it
```

One side names the guest as `<vm>:<path>`, and a guest path that is relative, or starts `~/`, is
from the `hobo` user's home, as it is for `hobo rm`. Paths are placed as `scp` places them: a
source goes inside a destination directory that exists, under its own name, and otherwise becomes
the destination itself. Unlike `scp`, one directory onto a directory of its own name is that
directory, so `./MyApp.app` onto `dev:/Applications/MyApp.app` lands on the old `MyApp.app`, not
inside it (end the destination in `/` to copy into it). And the directories above a destination
are made if they aren't there, in the guest or on the host, so
`hobo cp ./x.plist dev:Library/LaunchAgents/x.plist` works on a fresh guest.

Copying onto a directory that is already there merges into it, so files the new copy doesn't have
stay. `--replace` removes whatever each source would land on first. Neither ever puts a file where
a directory is, or a directory where a file is: that copy fails and changes nothing. A copy that
worked prints one line, `Copied ./build/MyApp.app to dev:/Applications/`.

```sh
hobo cp --replace ./build/MyApp.app dev:/Applications/            # no leftovers from the old MyApp.app
hobo cp --replace ./build/MyApp.app dev:/Applications/MyApp.app   # the same
```

Copying from a guest to the Mac never follows a link that is inside the destination, whether it
was already there or came with the copy: such a link is replaced as a file would be, and nothing
lands where it points. The destination you name is followed if it is itself a link. Links come
over as links, and one that points outside the destination, such as a Python environment's
`bin/python`, is named in a warning.

## Remove files

```sh
hobo rm dev:/tmp/app.zip dev:/Users/hobo/build    # a directory goes with everything in it
hobo rm -f dev:/tmp/maybe-there                    # no failure if it's already gone
```

`hobo rm` removes files and directories inside a VM, never the VM itself: that is `hobo delete`.
Every path names the guest as `<vm>:<path>`, and a relative one, or one starting `~/`, is from the `hobo` user's home.
It won't remove `/`, the home directory or what holds it. A removal that worked prints one line,
`Removed dev:/tmp/app.zip`.

## Share folders

```sh
hobo set dev --share ~/src            # every start
hobo set dev --share ~/data:ro        # read-only
hobo start dev --share ~/scratch      # this run only
hobo set dev --unshare src
```

A shared folder appears in the guest at:

| Guest | Path |
| --- | --- |
| macOS | `/Volumes/My Shared Files/<folder>` |
| Linux | `/mnt/hobo/<folder>` |
| Windows | `Z:\<folder>` |

`hobo set` needs the VM stopped. `--unshare` runs before `--share`, so
`hobo set dev --unshare src --share ~/src:ro` makes a share read-only.

## The VM's address

```console
$ hobo ip dev
192.168.64.6
```

Every VM is on macOS's shared NAT network: it reaches the internet and the host, and the host
reaches it at that address.

What a guest can reach, plainly:

- The internet, and every machine on your local network.
- Your Mac, at `192.168.64.1`: any service on it that listens on all interfaces, not only on
  `127.0.0.1`, answers a guest too.
- Not other guests: VMs can't reach each other.

Nothing outside your Mac can reach a guest. [`SECURITY.md`](https://github.com/hobo-vm/hobo/blob/main/SECURITY.md) in hobo's repository says what hobo does
and doesn't protect.
