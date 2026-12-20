---
title: Getting started
description: Install hobo, build a VM from a recipe, and log in.
---

## Requirements

- An Apple Silicon Mac running macOS 27 or later.
- For Linux guests, `brew install qemu`: its `qemu-img` converts Ubuntu's cloud images.
- For Windows guests, a Windows on Arm ISO from
  [Microsoft](https://www.microsoft.com/en-us/software-download/windows11arm64).

## Install

```sh
brew install hobo-vm/tap/hobo
```

Homebrew installs the [latest release](https://github.com/hobo-vm/hobo/releases/latest),
which is signed with hobo's Developer ID and notarized by Apple. `brew upgrade hobo` moves to a
newer one.

### Upgrading

`brew upgrade hobo` keeps what you have:

- **Your VMs, simulators and emulators** keep working, with their disks and snapshots. Some new
  features and fixes only reach VMs you build after upgrading; the
  [changelog](https://github.com/hobo-vm/hobo/blob/main/ChangeLog.md) says which.
- **Suspended VMs** usually resume, but the saved memory of one, or of a snapshot, may not fit a newer
  hobo. hobo then tells you and keeps it until you choose to boot from the disk with
  `hobo start --cold`. To be safe, shut down VMs with unsaved work before you upgrade.
- **Running VMs** carry on. Now and then a new command needs a VM restarted first, and says so.
- **Recipes** keep working and mean the same.
- **Scripts** keep working. From 1.0.0, a change that would break a command, a flag, an exit status or
  a `--json` field waits for 2.0.0. Until then a better name may be added, and the old one keeps
  working, with a warning. Only a security fix may break something sooner, and the changelog then says
  what to do instead. Scripts should read `--json` and exit statuses, not the text meant for people,
  and ignore fields they don't know.

Your VMs, their snapshots' disks and your recipes keep working in 2.0.0 and later too.

### From source

Building needs Xcode 27 (Swift 6.4 or later) and `brew install lld go`.

```sh
git clone https://github.com/hobo-vm/hobo.git
cd hobo
make install      # builds and signs hobo, installs /usr/local/bin/hobo and /usr/local/share/hobo
```

`make install` may ask for your password if `/usr/local` needs it. `PREFIX=<dir> make install`
installs under another directory instead. If Homebrew had installed a hobo, `make install`
uninstalls it, since it would come first on your `PATH`.

## Your first VM

```sh
hobo init --os linux     # write a Hobo.toml for the newest Ubuntu LTS
hobo create dev          # build a VM named dev from it
hobo start dev           # boot it in the background
hobo ssh dev             # log in as hobo
hobo stop dev
```

For a macOS guest, run `hobo images` to pick a build and `hobo init <build>` to pin the recipe to
it. Then read about [recipes](../features/recipes.md) and the rest of the features in the sidebar.
