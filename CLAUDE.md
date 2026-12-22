# Hobo

First-class CLI for ephemeral VMs (macOS, Linux, Windows) on Apple Silicon hosts, built on Apple's
Virtualization framework: a command-line replacement for VirtualBuddy/Parallels/Fusion. VMs are built from `Hobo.toml` recipes, and there are no boxes. The design record is
`docs/design.md`; read it before architectural changes, and update it when a decision changes.

`CONTRIBUTING.md` is the source for setup, building, testing, docs, the codebase's rules, issue
labels and PRs. Read it before building or testing; what follows adds only what it doesn't say.

## Work tracking

Planned work is tracked in Beads (`bd`, or `todo` / `/todo`), synced to a private repo. Work found
along the way that is out of scope becomes a new todo rather than part of the current change.
Never point Beads' remote at `origin`: hobo's repo is public.

GitHub Issues on `hobo-vm/hobo` is only for what people who use hobo report. Never file our own
work there. A report we take on gets a todo linked to it (`--external-ref gh-<number>`), and
closing the todo means closing the issue too. `#1`–`#139` in older text are GitHub issues; those
that were open on 2026-12-22 became `hobo-<number>`.

Every todo gets an entry under Unreleased in `ChangeLog.md`, written for the people who use hobo
and ending in the todo's ID, e.g. `(hobo-77g)`, with the issue's number too when someone reported
it, e.g. `(hobo-77g, #140)`, or a line in `ChangeLog-skip` when it changes nothing they would
notice. Add it in the todo's own branch, before closing the todo. Both files
merge with `merge=union`, so add lines and never reorder or reword what is there. `make release`
refuses a closed todo with neither (`scripts/changelog.sh check`). `CONTRIBUTING.md`
("Changelog") says more.

## Review

Before closing a todo, run /full-review on its commits, and close only once it has passed or the
user has agreed to skip it. /full-review judges whether the change needs it, except in two areas
that always get the full review, however small the change, because a mistake there loses a VM or
what is in it:

- The VM lifecycle: creating, starting, stopping, saving and restoring state, cloning,
  snapshotting and deleting a VM (`VMLifecycle`, `VMRunner`, `VMStore`, `VMClone`, `VMSnapshot`,
  `SavedState`).
- Anything a guest's data depends on: VM bundles and their disk images, data volumes, and what
  copies or removes files in a guest (`*VMBundle`, `GuestDataVolume`, `GuestCopy`, `GuestRemove`).

## Building and testing

- Anything that boots a VM must use a signed build (`make sign`).
- `make integration-test` holds a host-wide lock, so runs from different worktrees queue.
- Manual VM testing isn't locked: only one worktree boots macOS VMs by hand at a time. Todos that
  need to are labelled `slot:macos-vm`, and `todo` won't start a second one while one is in progress.

## Architecture rules

The rules in `CONTRIBUTING.md` ("Rules of the codebase" and "Compatibility") apply in full. In
particular: all logic lives in `HoboCore`/`HoboVM`, VM processes never take focus, agents test inside
guests via SSH and never by driving the host UI, and never `await` between a `Process`'s `run()` and
`waitUntilExit()`. VMs, recipes and scripts from any released hobo keep working after an upgrade.
