import ArgumentParser
import CLIOutput
import Foundation
import HoboControl
import HoboCore
import HoboUICore
import Testing
@testable import hobo

struct UsageTests {
    /// `hobo ui dev wait --bogus >/dev/null 2>&1` fails on the host, before `GuestChannel.ui` could record it.
    @Test func aUIUsageErrorIsRecordedAsAFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-ui-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let failures = UIFailureLog(file: directory.appending(path: "ui-failures.log"))

        #expect(throws: ExitCode.validationFailure) { try UICommand.validate(vm: "dev", arguments: ["wait", "--bogus"], failures: failures) }
        let usageError = try #require(UICommand.usageError(of: ["wait", "--bogus"]))
        #expect(usageError.hasPrefix("Error: ") && usageError.contains("Usage: hobo ui <vm> wait"))
        var recorded = try String(contentsOf: failures.file, encoding: .utf8)
        #expect(recorded.hasSuffix(" hobo ui dev wait --bogus: exit 64\n\(usageError)\n\n"))

        #expect(throws: ValidationError.self) { try UICommand.validate(vm: "dev", arguments: [], failures: failures) }
        recorded = try String(contentsOf: failures.file, encoding: .utf8)
        #expect(recorded.hasSuffix(" hobo ui dev: exit 64\nError: give a command: \(UICommand.commandList)\n\n"))

        // A command hobo-ui would take is the VM's to run, and `GuestChannel.ui`'s to record.
        try UICommand.validate(vm: "dev", arguments: ["wait", "--app", "TextEdit"], failures: failures)
        #expect(try String(contentsOf: failures.file, encoding: .utf8) == recorded)
    }

    /// A hint takes the place of ArgumentParser's error, above the usage of the command that failed.
    @Test func aUIUsageErrorLeadsWithItsHint() throws {
        let arguments = ["scroll", "e99", "--down", "600"]
        let hint = try #require(HoboUI.scrollHint(for: arguments))
        let usageError = try #require(UICommand.usageError(of: arguments))
        #expect(usageError.hasPrefix("Error: \(hint)\nUsage: hobo ui <vm> scroll"))
    }

    @Test func uiHelpIsAboutTheCommandNamed() {
        #expect(UICommand.helpSubject(of: ["key", "--help"]) == HoboUI.Key.self)
        #expect(UICommand.helpSubject(of: ["help", "key"]) == HoboUI.Key.self)
        #expect(UICommand.helpSubject(of: ["click", "e1", "-h"]) == HoboUI.Click.self)
        #expect(UICommand.helpSubject(of: ["help"]) == HoboUI.self)
        #expect(UICommand.helpSubject(of: ["--help"]) == HoboUI.self)
        #expect(UICommand.helpSubject(of: ["key", "cmd+a"]) == nil)
        #expect(UICommand.helpSubject(of: ["type", "--", "--help"]) == nil)
        #expect(UICommand.helpSubject(of: ["type", "--help", "--", "x"]) == HoboUI.TypeText.self)
    }

    /// `hobo ui wait --help` printed `hobo ui`'s help: ArgumentParser took `wait` for the VM.
    @Test func uiHelpForACommandNeedsNoVM() {
        #expect(UICommand.helpSubjectWithoutVM(of: ["wait", "--help"]) == HoboUI.Wait.self)
        #expect(UICommand.helpSubjectWithoutVM(of: ["click", "-h"]) == HoboUI.Click.self)
        #expect(UICommand.helpSubjectWithoutVM(of: ["help", "wait"]) == HoboUI.Wait.self)
        // The rest is `UICommand`'s, as before: its own help, a VM's command, and a VM called key.
        #expect(UICommand.helpSubjectWithoutVM(of: ["--help"]) == nil)
        #expect(UICommand.helpSubjectWithoutVM(of: ["help"]) == nil)
        #expect(UICommand.helpSubjectWithoutVM(of: ["dev", "wait", "--help"]) == nil)
        #expect(UICommand.helpSubjectWithoutVM(of: ["dev", "wait", "--app", "TextEdit"]) == nil)
        #expect(UICommand.helpSubjectWithoutVM(of: ["key", "click", "--help"]) == nil)
        #expect(UICommand.helpSubjectWithoutVM(of: ["wait", "--app", "TextEdit"]) == nil)
    }

    @Test func listsEveryVisibleCommandOnce() {
        let allLines = Usage.text(columns: 100).split(separator: "\n").filter { $0.hasPrefix("USAGE: hobo ") }
        // `hobo ui`'s own commands, parsed by hobo-ui's definitions, follow its help.
        let uiLines = allLines.filter { $0.hasPrefix("USAGE: hobo ui <vm> ") }
        for name in HoboUI.configuration.subcommands.map({ $0._commandName }) {
            #expect(uiLines.filter { $0.hasPrefix("USAGE: hobo ui <vm> \(name) ") }.count == 1, "\(name)")
        }
        let usageLines = allLines.filter { !$0.hasPrefix("USAGE: hobo ui <vm> ") }
        let paths = CommandTree.visibleCommandPaths(of: HoboCommand.self).map(\.path)
        #expect(paths.contains("skill install"))
        // `hobo claude`, the older name of `hobo skill`, still parses and is listed nowhere.
        #expect(!paths.contains { $0.hasPrefix("claude") })
        #expect(throws: Never.self) { try HoboCommand.parseAsRoot(["claude", "install", "--project"]) }
        for path in paths {
            // A group's own line is `hobo skill <subcommand>`; its subcommands' lines are theirs.
            let prefix = "USAGE: hobo \(path)"
            let others = paths.filter { $0.hasPrefix(path + " ") }.map { "USAGE: hobo \($0)" }
            let matches = usageLines.filter { line in
                (line == prefix || line.hasPrefix(prefix + " "))
                    && !others.contains { line == $0 || line.hasPrefix($0 + " ") }
            }
            #expect(matches.count == 1, "\(prefix)")
        }
    }

    /// All of it is too long for one tool result, so an agent asks for the commands it will use.
    @Test func namingCommandsPrintsOnlyTheirsAndTheConventions() throws {
        let text = Usage.text(of: ["snapshot", "ui"], columns: 100)
        let usageLines = text.split(separator: "\n").filter { $0.hasPrefix("USAGE: hobo ") }
        let expected = ["ui <name> ", "ui <vm> snapshot ", "ui <vm> key ", "snapshot <subcommand>", "snapshot save ", "snapshot restore "]
        for prefix in expected {
            #expect(usageLines.filter { $0.hasPrefix("USAGE: hobo " + prefix) }.count == 1, "\(prefix)")
        }
        #expect(usageLines.allSatisfy { $0.hasPrefix("USAGE: hobo ui ") || $0.hasPrefix("USAGE: hobo snapshot ") })
        #expect(text.hasSuffix(Usage.conventions.trimmingCharacters(in: .whitespacesAndNewlines)))
        // What the skill's example asks for fits in one tool result: Claude Code's Bash keeps 30,000
        // characters.
        #expect(Usage.text(of: ["start", "exec", "cp", "ui", "screenshot"], columns: 80).utf8.count < 28_000)
        #expect(Usage.text(columns: 100).contains(text.components(separatedBy: "\n\n").first!))
    }

    @Test func namingACommandHoboHasntGotIsAUsageError() throws {
        #expect(try Usage.parse([]).commands.isEmpty)
        #expect(try Usage.parse(["ui", "skill"]).commands == ["ui", "skill"])
        #expect(throws: (any Error).self) { try Usage.parse(["uii"]) }
        // A subcommand comes with its command.
        #expect(throws: (any Error).self) { try Usage.parse(["save"]) }
        #expect(Usage.topLevelCommands.contains("usage") && !Usage.topLevelCommands.contains { $0.hasPrefix("_") })
    }

    @Test func endsWithTheConventions() {
        #expect(Usage.text(columns: 100).hasSuffix(Usage.conventions.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
}

struct InitOptionTests {
    @Test func serverIsOnlyForLinux() throws {
        #expect(throws: (any Error).self) { try Init.parse(["--server"]) }
        _ = try Init.parse(["--os", "linux", "--server"])
    }

    @Test func outputNamesTheRecipeFile() throws {
        #expect(try Init.parse([]).recipeFile == "Hobo.toml")
        #expect(try Init.parse(["--os", "linux", "-o", "linux.toml"]).recipeFile == "linux.toml")
        #expect(try Init.parse(["26B123", "--output", "macos.toml"]).recipeFile == "macos.toml")
    }

    /// An unpinned macOS recipe needs no catalog, so this runs offline.
    @Test func writesTheNamedRecipeAndKeepsAnExistingOne() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipe = dir.appending(path: "macos.toml")
        let output = Output(json: false, style: Init.jsonStyle)

        let reply = try await Init.parse(["-o", recipe.path]).execute(output)
        #expect(reply.text == "Wrote \(recipe.path)")
        #expect(try String(contentsOf: recipe, encoding: .utf8) == Recipe.template)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "Hobo.toml").path))

        try "kept".write(to: recipe, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) { try await Init.parse(["-o", recipe.path]).execute(output) }
        #expect(try String(contentsOf: recipe, encoding: .utf8) == "kept")
        _ = try await Init.parse(["-o", recipe.path, "--force"]).execute(output)
        #expect(try String(contentsOf: recipe, encoding: .utf8) == Recipe.template)
    }

    @Test func outputIsNotADirectory() throws {
        #expect(throws: (any Error).self) { try Init.parse(["-o", "."]) }
        #expect(throws: (any Error).self) { try Init.parse(["-o", "recipes/"]) }
        #expect(throws: (any Error).self) { try Init.parse(["-o", ""]) }
        #expect(throws: (any Error).self) { try Init.parse(["-o", NSTemporaryDirectory(), "--force"]) }
    }
}

struct WaitForSlotFlagTests {
    @Test func startWaitsForASlotOnlyWhenAsked() throws {
        #expect(try Start.parse(["dev", "--ephemeral"]).waitForSlot == false)
        #expect(try Start.parse(["dev", "--ephemeral", "--wait-for-slot"]).waitForSlot)
        #expect(try Start.parse(["dev", "--wait-for-slot"]).waitForSlot)
    }

    @Test func startTakesAWaitTimeoutAndRefusesATypo() throws {
        #expect(try Start.parse(["dev", "--wait-timeout", "2h"]).waitTimeout == WholeDuration(seconds: 7200))
        #expect(try Start.parse(["dev"]).waitTimeout == nil)
        #expect(throws: (any Error).self) { try Start.parse(["dev", "--wait-timeout", "2"]) }
    }
}

struct LeaseOptionTests {
    /// A typo mustn't reach the VM process, whose missing option would mean the standard timeout.
    @Test func startRefusesATypo() throws {
        #expect(try Start.parse(["dev", "--ephemeral"]).idleTimeout == nil)
        #expect(try Start.parse(["dev", "--ephemeral", "--idle-timeout", "off"]).idleTimeout == .off)
        #expect(try Start.parse(["dev", "--ephemeral", "--idle-timeout", "90s"]).idleTimeout == .after(seconds: 90))
        #expect(try Start.parse(["dev", "--ephemeral"]).maxLife == nil)
        #expect(try Start.parse(["dev", "--ephemeral", "--max-life", "off"]).maxLife == .off)
        #expect(try Start.parse(["dev", "--ephemeral", "--max-life", "8h"]).maxLife == .after(seconds: 28800))
        #expect(throws: (any Error).self) { try Start.parse(["dev", "--ephemeral", "--idle-timeout", "30"]) }
        #expect(throws: (any Error).self) { try Start.parse(["dev", "--ephemeral", "--max-life", "3"]) }
    }

    @Test func theVMProcessReadsTheOptionItIsGiven() throws {
        #expect(try VMRun.parse(["dev"]).idleTimeout == nil)
        #expect(try VMRun.parse(["dev", "--idle-timeout", "off"]).idleTimeout == .off)
        #expect(try VMRun.parse(["dev", "--idle-timeout", "90s"]).idleTimeout == .after(seconds: 90))
        #expect(try VMRun.parse(["dev", "--max-life", "8h"]).maxLife == .after(seconds: 28800))
    }
}

struct ExecTimeoutOptionTests {
    @Test func execTakesADurationAndRefusesATypo() throws {
        #expect(try Exec.parse(["dev", "--", "true"]).timeout == nil)
        #expect(try Exec.parse(["dev", "--timeout", "30m", "--", "true"]).timeout == WholeDuration(seconds: 1800))
        // A bare number would otherwise read as seconds to some and minutes to others.
        #expect(throws: (any Error).self) { try Exec.parse(["dev", "--timeout", "30", "--", "true"]) }
        #expect(throws: (any Error).self) { try Exec.parse(["dev", "--timeout", "off", "--", "true"]) }
    }
}

struct ExecStatusTests {
    private struct NoSuchVM: Error, CustomStringConvertible { let description = "no VM named dev" }

    /// 1 and 125 are statuses a command may have too, so they pass through like any other.
    @Test(arguments: [0, 1, 7, 64, 125] as [Int32])
    func theCommandsStatusPassesThrough(status: Int32) throws {
        let reply = try Exec.reply { status }
        #expect(reply.exitStatus == status)
        #expect(reply.value as? GuestCommandResult == GuestCommandResult(exitStatus: status))
    }

    @Test func aTimeoutIsTheCommandsOutcome() throws {
        let reply = try Exec.reply { throw GuestChannelError.timedOut("dev", WholeDuration(seconds: 1)) }
        #expect(reply.exitStatus == 124)
        #expect(reply.value as? GuestCommandResult == GuestCommandResult(exitStatus: 124, timedOut: true))
    }

    @Test func hobosOwnFailureIs125WithItsMessageUnchanged() throws {
        for error in [NoSuchVM(), GuestChannelError.notRunning("dev"), LifecycleError.refused("dev", "busy")] as [any Error] {
            let failure = try #require(throws: HoboFailure.self) { _ = try Exec.reply { throw error } }
            #expect(failure.exitStatus == 125)
            #expect("\(failure)" == "\(error)")
        }
    }

    @Test func aUsageErrorIsStill64() throws {
        let error = try #require(throws: (any Error).self) { try Exec.parse(["dev"]) }
        #expect(Exec.exitCode(for: error) == ExitCode(64))
    }
}

struct StartedByOptionTests {
    @Test func theVMProcessReadsWhatStartedIt() throws {
        let starter = VMStarter(pid: 4821, command: "bash 'run it.sh'", directory: "/src/my app", at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(try VMRun.parse(["dev"]).startedBy == nil)
        #expect(try VMRun.parse(["dev", "--started-by", starter.argument]).startedBy == starter)
        #expect(throws: (any Error).self) { try VMRun.parse(["dev", "--started-by", "not json"]) }
    }
}

struct DeleteOptionTests {
    @Test func jsonNeedsSomethingThatSkipsThePrompt() throws {
        #expect(throws: (any Error).self) { try Delete.parse(["dev", "--json"]) }
        _ = try Delete.parse(["dev", "--json", "--yes"])
        _ = try Delete.parse(["dev", "--json", "--force"])
    }
}

struct ScreenshotOptionTests {
    /// A window partly off the screen's left or top has a frame that starts with "-", which must
    /// not be read as an option.
    @Test func cropTakesAFrameThatStartsOffTheScreen() throws {
        let crop = ScreenshotCrop(x: -40, y: -8, width: 200, height: 100)
        #expect(try Screenshot.parse(["dev", "--crop", "-40,-8,200,100"]).crop == crop)
        #expect(try Screenshot.parse(["dev", "--crop", "-40,-8 200×100", "shot.png"]).crop == crop)
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "--crop", "1,2,3"]) }
    }

    @Test func anAppOrARefFindsTheRectangleInsteadOfCrop() throws {
        #expect(try Screenshot.parse(["dev"]).subject == nil)
        #expect(try Screenshot.parse(["dev", "--app", "TextEdit"]).subject == .app("TextEdit"))
        #expect(try Screenshot.parse(["dev", "--ref", "e12"]).subject == .element(ref: "e12", app: nil))
        #expect(try Screenshot.parse(["dev", "--ref", "e12", "--app", "TextEdit", "shot.png"]).subject == .element(ref: "e12", app: "TextEdit"))
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "--ref", "12"]) }
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "--app", "TextEdit", "--crop", "1,2,3,4"]) }
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "--ref", "e12", "--crop", "1,2,3,4"]) }
    }

    /// The JSON would land in the middle of the PNG's stdout.
    @Test func jsonNeedsTheOutputToBeAFile() throws {
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "--json", "-o", "-"]) }
        _ = try Screenshot.parse(["dev", "--json"])
        _ = try Screenshot.parse(["dev", "--json", "-o", "shot.png"])
        _ = try Screenshot.parse(["dev", "-o", "-"])
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "-", "--json"]) }
        _ = try Screenshot.parse(["dev", "shot.png", "--json"])
        _ = try Screenshot.parse(["dev", "-"])
    }

    @Test func thePathIsTheSecondArgumentOrAnOption() throws {
        #expect(try Screenshot.parse(["dev", "shot.png"]).path == "shot.png")
        #expect(try Screenshot.parse(["dev", "-o", "shot.png"]).outputOption == "shot.png")
        #expect(try Screenshot.parse(["dev", "--output", "shot.png"]).outputOption == "shot.png")
        #expect(throws: (any Error).self) { try Screenshot.parse(["dev", "a.png", "-o", "b.png"]) }
    }
}

struct RemoveOptionTests {
    /// `rm -r` and `rm -rf` are habit; -r has no effect and -f is --force.
    @Test func takesRmsFlags() throws {
        let remove = try Remove.parse(["-rf", "dev:/tmp/app", "dev:b"])
        #expect(remove.force && remove.paths == ["dev:/tmp/app", "dev:b"])
        #expect(try Remove.parse(["dev:a"]).force == false)
    }

    @Test func helpSaysItRemovesFilesNotVMs() {
        #expect(Remove.configuration.abstract.contains("not the VM"))
        #expect(Delete.configuration.abstract.contains("hobo rm"))
    }
}

struct CopyOptionTests {
    /// `cp -r` is habit, so the flag still parses though directories no longer need it.
    @Test func recursiveIsStillAccepted() throws {
        #expect(try Copy.parse(["-r", "build", "dev:/tmp/"]).paths == ["build", "dev:/tmp/"])
        #expect(try Copy.parse(["--recursive", "build", "dev:/tmp/"]).paths == ["build", "dev:/tmp/"])
        #expect(try Copy.parse(["build", "dev:/tmp/"]).paths == ["build", "dev:/tmp/"])
    }

    @Test func replaceIsOffUnlessAsked() throws {
        #expect(try Copy.parse(["build", "dev:/tmp/"]).replace == false)
        #expect(try Copy.parse(["--replace", "build", "dev:/tmp/"]).replace)
    }
}
