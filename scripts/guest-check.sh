#!/bin/bash
# Checks that an installed hobo runs VMs: boots a throwaway clone of the kept macOS VM and one of the
# kept Linux VM, headless, and runs a command in each. Usage: guest-check.sh <hobo binary>
#
# Run by `make release-test` on the hobo it installed with Homebrew. The nightly tests of main run on a
# development build, not signed as a release is, so this is what shows that the signature and the
# entitlement a release ships with let it create a VM and reach the guest. What a guest can do is the
# integration tests' matter.
#
# HOBO_MACOS_VM and HOBO_LINUX_VM name the kept VMs (make test-vms builds them); one set empty
# leaves that guest out. The clones are deleted at the end, whatever happened, and are ephemeral with
# a short life, so that one this script couldn't delete (a SIGKILL) goes by itself.
set -euo pipefail

hobo=${1:?usage: guest-check.sh <hobo binary>}
clone=""

die() { echo "guest-check: $*" >&2; exit 1; }
delete_clone() {
    [ -z "$clone" ] || "$hobo" delete "$clone" --force > /dev/null 2>&1 || true
    clone=""
}
trap delete_clone EXIT
# An exit, so that the trap above runs.
trap 'exit 130' INT TERM HUP

check() { # check KEPT-VM UNAME
    local vm=$1 uname=$2 said
    [ -n "$vm" ] || return 0
    clone="release-check-$$-${uname}"
    "$hobo" clone "$vm" "$clone" --ephemeral > /dev/null || die "couldn't clone the kept VM $vm"
    # A Mac runs two macOS VMs at most, and the tests of main or another worktree may have both.
    "$hobo" start "$clone" --wait-timeout 30m --max-life 15m || die "the clone of $vm didn't start"
    said=$("$hobo" exec "$clone" --timeout 1m -- uname -s) || die "couldn't run a command in the clone of $vm"
    [ "$said" = "$uname" ] || die "uname -s in the clone of $vm printed '$said', not $uname"
    delete_clone
    echo "guest-check: $hobo booted a clone of $vm and ran a command in it"
}
check "${HOBO_MACOS_VM-macos27}" Darwin
check "${HOBO_LINUX_VM-ubuntu26}" Linux
