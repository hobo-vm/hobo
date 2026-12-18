import Foundation
import HoboCore
import Testing
@testable import HoboVM

/// `hobo ssh --print` prints a line meant to be pasted into the host's shell. Needs no VM.
@Suite struct GuestSSHCommandLineTests {
    let ssh = GuestSSH(host: "192.168.64.2", auth: .key(URL(filePath: "/Users/me/My Keys/id")))

    @Test func quotesArgumentsTheShellWouldChange() {
        let line = ssh.commandLine(["echo", "a;b", "$HOME", "", "it's"])
        #expect(line.hasSuffix(#" hobo@192.168.64.2 -- echo 'a;b' '$HOME' '' 'it'\''s'"#))
        #expect(line.contains(" -i '/Users/me/My Keys/id' "))
        #expect(line.contains(" -o StrictHostKeyChecking=no "))
    }
}

/// Every ssh and scp hobo runs to a guest (`hobo ssh`, exec, rm, cp, provisioning) ignores the
/// user's `~/.ssh/config` and forwards neither the agent nor X11.
@Suite struct GuestSSHIgnoresUserConfigTests {
    static let guests = [
        GuestSSH(host: "192.168.64.2", auth: .key(URL(filePath: "/k/id"))),
        GuestSSH(host: "192.168.64.2", auth: .password("pw")),
    ]

    /// Whether `arguments` has `flag` followed at once by `value`.
    func has(_ arguments: [String], _ flag: String, _ value: String) -> Bool {
        zip(arguments, arguments.dropFirst()).contains { $0 == (flag, value) }
    }

    func expectIsolated(_ arguments: [String]) {
        #expect(has(arguments, "-F", "/dev/null"))
        #expect(has(arguments, "-o", "ForwardAgent=no"))
        #expect(has(arguments, "-o", "ForwardX11=no"))
    }

    @Test func loginAndCommands() {
        for ssh in Self.guests {
            expectIsolated(ssh.sshArguments())
            expectIsolated(ssh.sshArguments(["rm", "-rf", "/tmp/x"]))
        }
    }

    /// `-F /dev/null` also drops macOS's `/etc/ssh/ssh_config`, whose `SendEnv` gives the guest
    /// the host's locale; without it a login to a macOS guest runs in the C locale.
    @Test func sendsLocale() {
        for ssh in Self.guests {
            #expect(has(ssh.sshArguments(), "-o", "SendEnv=LANG LC_*"))
        }
    }

    /// `hobo ssh --print`'s line, pasted into a shell, keeps `-F /dev/null` and gives ssh
    /// `SendEnv=LANG LC_*` as one argument, unsplit and unglobbed.
    @Test func printedLine() {
        let line = Self.guests[0].commandLine()
        #expect(line.contains(" -F /dev/null "))
        #expect(line.contains(" -o 'SendEnv=LANG LC_*' "))
    }

    @Test func copies() {
        for ssh in Self.guests {
            expectIsolated(ssh.scpArguments(GuestCopy(direction: .toGuest, sources: ["/a"], destination: "/tmp/")))
            expectIsolated(ssh.scpArguments(GuestCopy(direction: .fromGuest, sources: ["/a"], destination: "/tmp/")))
            expectIsolated(ssh.uploadArguments(URL(filePath: "/work/provision"), to: "/tmp/provision"))
        }
    }
}

@Suite struct ResumeClockTests {
    /// macOS `date`'s `mmddHHMMccyy.ss`, in UTC whatever the host's time zone.
    @Test func macSetClockCommandUsesUTC() {
        let date = Date(timeIntervalSince1970: 1_800_000_007) // 2027-01-15 08:00:07 UTC
        #expect(MacVMBundle.setClockCommand(date) == "sudo -n date -u 011508002027.07 >/dev/null")
    }

    /// Epoch seconds: uutils `date` (Ubuntu 26.04) rejects the macOS form.
    @Test func linuxSetClockCommandUsesEpochSeconds() {
        let date = Date(timeIntervalSince1970: 1_800_000_007.25)
        #expect(LinuxVMBundle.setClockCommand(date) == "sudo -n date -u -s @1800000007.250 >/dev/null")
    }
}
