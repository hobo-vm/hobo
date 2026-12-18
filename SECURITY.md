# Security

## What hobo is for

Hobo gives an agent, or a person, a safer place to test than your own Mac. An agent working in
an ephemeral VM can do nothing there that it couldn't do on the Mac itself. Hobo keeps those
changes off your Mac: whatever an agent installs, changes or breaks stays in a VM that is deleted
afterwards.

Hobo is not a sandbox for hostile code, and it is not a way to hand out VMs to other people.
Don't run software in a guest that you wouldn't run on your Mac, and don't give anyone a guest you
wouldn't give an account on your Mac.

## What hobo protects

- **Your Mac's files from what comes out of a guest.** `hobo cp` from a guest writes only inside
  the destination you name. A link inside that destination is never followed, and a link in the
  copy that points outside it lands as a link, with a warning.
- **Your files from recipes.** A recipe's file paths must stay inside the recipe's folder.
  `hobo create` and `hobo provision` refuse anything else unless you pass `--allow-host-paths` on
  the command line. A recipe can't turn this on for itself.
- **Your ssh settings and agent from guests.** Hobo's ssh and scp connections to guests, `hobo ssh`
  included, don't read `~/.ssh/config` and never forward your ssh agent or X11 display.

## What it doesn't protect

- **The network.** A guest reaches the internet, your local network, and any service on your
  Mac that listens on all interfaces (the Mac is `192.168.64.1` from a guest). Guests can't reach
  each other. Nothing outside your Mac can connect to a guest.
- **Guest logins.** Every guest has a `hobo` user with password `hobo` and passwordless sudo, and
  accepts hobo's ssh key, which is published with hobo. Since only your Mac can reach a guest, this
  matters only against another user account on the same Mac.
- **Simulators and emulators.** An iOS simulator isn't a VM: its apps run as your own processes,
  on your Mac's network. An Android emulator is a VM that reaches your Mac at `10.0.2.2`.

## Reporting a problem

Report a security problem privately through GitHub: on the
[hobo repository](https://github.com/hobo-vm/hobo), open the **Security** tab and choose
**Report a vulnerability**. Please don't open a public issue for it.
