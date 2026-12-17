---
title: Clones and ephemeral VMs
description: Copy a VM instantly, or start a throwaway copy that deletes itself when you're done.
sidebar:
  order: 70
---

`hobo clone` copies a stopped VM instantly, since APFS shares the disk blocks until either VM
changes them, and the copy can run beside the original. `hobo start --ephemeral` goes one step
further: it boots a throwaway clone that deletes itself when it stops, after half an hour idle, or
after three hours however busy. Build a VM once, then try anything in a fresh copy.

```console
$ hobo start dev --ephemeral
Cloned dev to dev-6b62
Starting dev-6b62
  waiting for a DHCP lease
  waiting for SSH on 192.168.64.6
dev-6b62 is running (192.168.64.6); deleted after 30m idle or 3h running

$ hobo stop dev-6b62
  shutting down over SSH
Stopped and deleted dev-6b62, which was ephemeral
```

<!-- more -->

## Clone

```sh
hobo clone dev experiment
hobo clone dev throwaway --ephemeral   # deleted after its first run
```

A clone is left stopped, and `clone` says how to boot it. For a throwaway copy to boot right away,
`hobo start dev --ephemeral` clones and boots in one step.

- The source must be stopped.
- A clone gets its own machine identifier, serial number and MAC address, so it runs beside the
  original with its own network address.
- It shares the source's disk blocks until either one changes them, so a clone of an 80 GB VM
  takes a few seconds and almost no space. `hobo list`'s `TOTAL` counts shared blocks once.
- Snapshots aren't copied.

## Ephemeral VMs

```sh
hobo start dev --ephemeral                    # clone, start, print the clone's name
hobo start dev --ephemeral --idle-timeout 2h  # or 90s, 30m, off
hobo start dev --ephemeral --max-life 8h      # for a session longer than 3 hours
hobo start dev --ephemeral --wait-for-slot    # wait if two macOS VMs are already running
```

An ephemeral VM is named `<vm>-<4 hex digits>`, and `hobo list` marks it `ephemeral`, with the time
it has left. It's deleted:

- when it stops, however it stops: `hobo stop`, a shutdown inside the guest, or a crash;
- when it has sat idle for its timeout, 30 minutes unless `--idle-timeout` says otherwise. Any
  hobo command on it except `list` resets the clock; plain SSH doesn't;
- when it has run for its maximum life, 3 hours unless `--max-life` says otherwise, however busy
  it is, so a script left polling it with `hobo exec` can't keep it up. Only a showing window holds
  it off; closing the window then stops the VM;
- when the `hobo start --ephemeral` or `hobo clone --ephemeral` making it is killed before the
  clone is finished: the half-made clone goes the next time a hobo command looks at the VMs.

`hobo list -v` says what started each one: the process that ran `hobo start` (or the
`hobo snapshot restore` that set it running again), and in which directory, which tells apart the
clones of runs that share a Mac.

A suspended ephemeral VM is kept, and `hobo discard` deletes it. Ephemeral VMs can't have snapshots.

Apple lets a Mac run two macOS VMs at once, so a third `hobo start` fails, naming the two that are
running. With `--wait-for-slot` it waits for one of them to stop instead, which suits test runs
that share a Mac. It works without `--ephemeral` too. While it waits it says which VMs hold the
slots, what started each and how long each has left before its idle timeout deletes it, and says
so again when the holders change. A slot held by another app's VM (VirtualBuddy, UTM, Parallels) or
another hobo store's is counted, but hobo can't see whose it is. It waits until you interrupt it,
or with `--wait-timeout 2h` (or `90s`, `30m`) gives up after that long, with the same report.

## Keep one

```sh
hobo set dev-6b62 --keep
hobo rename dev-6b62 repro-1234
```

`--keep` turns an ephemeral VM into a regular one, even while it's running, so an experiment that
found something can stay. `rename` needs it stopped or suspended, so to keep what it is running,
`hobo suspend` it first and `hobo start` it under its new name.
