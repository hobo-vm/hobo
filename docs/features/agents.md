---
title: Agents
description: A skill for Claude Code, Codex and Antigravity, and JSON output on every command, so coding agents can test in clean VMs.
sidebar:
  order: 100
---

Hobo is built for coding agents as well as people. `hobo skill install` gives Claude Code, Codex and
Antigravity a skill for testing in clean VMs, every command takes `--json`, and `hobo usage` prints the whole reference
in one read. An agent can start a throwaway VM, build and test inside it, screenshot the desktop, and
leave nothing behind, all without touching the host's screen.

```sh
hobo skill install     # the hobo skill, for Claude Code, Codex and Antigravity
```

<!-- more -->

## The skill

```sh
hobo skill install              # for every project
hobo skill install --project    # for this git repository only
hobo skill uninstall
```

The skill teaches an agent when and how to use hobo: test in an
[ephemeral clone](./clones.md) of a prepared VM, run builds and tests with `hobo exec`, and check
UI with [`hobo screenshot`](./gui-testing.md). Ask the agent to "test this on a clean macOS install"
and it reaches for hobo.

It is written twice, since the agents read different folders:

| Copy | Read by |
| --- | --- |
| `~/.claude/skills/hobo` | Claude Code |
| `~/.agents/skills/hobo` | Codex and Antigravity |

With `--project` the two are `.claude/skills/hobo` and `.agents/skills/hobo` at the root of the
git repository, to commit with it.

`hobo skill install` replaces earlier copies that hobo wrote, but won't overwrite a `hobo` skill
someone else put in either place without `--force`, and then writes neither. Run it again
after `brew upgrade hobo`, which leaves the skill as it was, to match the new hobo and add the copy
an earlier one didn't write; `make install` does that itself. `hobo claude install` and `hobo claude uninstall`, the commands' names when the skill
was Claude Code's alone, still work and do the same.

## JSON output

Every command except `ssh` and `usage` takes `--json`:

```console
$ hobo exec dev --json -- true
{
  "exitStatus" : 0
}
```

- Quick commands print one JSON document.
- Long ones (`create`, `start`, `stop`, `suspend`, `provision`, `snapshot save` and `restore`) print
  JSON Lines: `{"event":"log","message":…}` as they go, then `{"event":"result","result":…}`.
- A failure is `{"error":…}` (or an `error` event) on stdout, with exit status 1, or 125 from `exec`.
  The message goes to stderr too, so piping stdout into `jq` doesn't hide it.
- A list is inside an object: `.vms[]` in `list`, `.snapshots[]` in `snapshot list` and `.images[]` in
  `images`.
- `start`, `stop`, `suspend`, `discard` and `snapshot restore` give the VM's `name` with the
  `outcome`.
- Sizes are bytes and dates ISO 8601.
- A new release may add fields, so ignore ones you don't know.
- A VM (in `list`, and from `create`, `clone`, `set` and `rename`) has its `name` and `state` at the
  top and what it is set to under `config`: `.config.os`, `.config.cpus`, `.config.ephemeral`,
  `.config.guiTesting`. A running VM in `list` has `startedBy`: the `pid`, `command`, `directory`
  and time (`at`) of what ran its `hobo start`, or the `hobo snapshot restore` that set it running
  again.
- `exec` and `cp` send the guest's output to stderr, print `{"exitStatus":…}`, and exit with that
  status.
- From 1.0.0, what scripts rely on (commands, flags, exit statuses and these fields) changes only
  in 2.0.0: see [Upgrading](../site/getting-started.md#upgrading).

## The whole reference at once

```sh
hobo usage
hobo usage start exec ui    # only these commands' help, and the conventions
```

prints every command's help followed by the conventions they share, generated from the same
definitions as `--help`, so it can't fall behind. All of it is longer than an agent's tool result
holds, so the skill has an agent name the commands it will use.

## Leaving no trace

[Ephemeral VMs](./clones.md#ephemeral-vms) are made for agents: each one is deleted when it stops,
and stops itself after 30 minutes idle or 3 hours running, so an agent session that ends abruptly
doesn't leave VMs running. VM windows never take focus unless a person opens one, so agents can work while you keep
using the Mac.
