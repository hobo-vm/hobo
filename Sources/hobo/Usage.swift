import ArgumentParser
import CLIOutput
import HoboCore
import HoboUICore

/// `hobo usage`: the whole reference in one read, for an agent (or a person) learning hobo. It is
/// every visible command's `--help`, generated from the same configurations so it can't drift,
/// followed by the conventions that cut across commands and would otherwise repeat in each one.
/// All of it is longer than an agent's tool result holds, so `hobo usage ui screenshot` prints
/// only those commands' part of it.
struct Usage: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print the full reference: every command's help, then the conventions they share.",
        discussion: """
            Read this once instead of running --help on each command. \
            Naming commands prints only theirs, with their subcommands' and the conventions: hobo usage start exec ui.
            """
    )

    @Argument(help: ArgumentHelp("Print only these commands' help: the commands hobo --help lists.", valueName: "command"))
    var commands: [String] = []

    func validate() throws {
        let known = Self.topLevelCommands
        let unknown = commands.filter { !known.contains($0) }
        if !unknown.isEmpty {
            throw ValidationError("hobo has no command \(unknown.joined(separator: " or ")): its commands are \(known.joined(separator: ", "))")
        }
    }

    func run() {
        print(Self.text(of: commands))
    }

    /// The commands `hobo --help` lists, which `hobo usage <command>` takes.
    static var topLevelCommands: [String] {
        CommandTree.visibleCommandPaths(of: HoboCommand.self).map(\.path).filter { !$0.contains(" ") }
    }

    /// The reference for the top-level commands named, each with its subcommands, in `hobo --help`'s
    /// order; for all of them, under hobo's own help, when none is named.
    static func text(of named: [String] = [], columns: Int? = nil) -> String {
        let commands = CommandTree.visibleCommandPaths(of: HoboCommand.self)
            .filter { path, _ in named.isEmpty || named.contains { path == $0 || path.hasPrefix($0 + " ") } }
            .map(\.command)
        // `hobo ui`'s own commands are parsed by hobo-ui's definitions, not as subcommands.
        let uiCommands = HoboUI.configuration.subcommands.map { HoboUI.helpMessage(for: $0, columns: columns) }
        let sections = (named.isEmpty ? [HoboCommand.helpMessage(columns: columns)] : [])
            + commands.flatMap { command in
                [HoboCommand.helpMessage(for: command, columns: columns)] + (command == UICommand.self ? uiCommands : [])
            }
            + [conventions]
        return sections
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\n\n" + String(repeating: "─", count: 40) + "\n\n")
    }

    static var conventions: String {
        let json = CommandTree.jsonSupport(of: HoboCommand.self)
        return """
            CONVENTIONS:
              VMs         Each VM is a bundle, ~/Hobo/<name>.hobovm (HOBO_VMS overrides the directory).
                          `hobo list` shows every VM, its state and its disk use.
              Recipes     `create` builds from a \(Recipe.fileName) recipe, ./\(Recipe.fileName) by default.
                          `hobo init` writes a starter (macOS, Ubuntu with --os linux, or Windows with
                          --os windows <iso>) and `hobo validate` checks one. [source] ipsw makes a macOS
                          guest, image a Linux one, iso a Windows one.
              Guest user  `exec`, `cp`, `rm` and `ssh` act as the \(Conventions.username) user
                          (password \(Conventions.password), passwordless sudo; on Windows an elevated
                          administrator, with PowerShell as the shell).
              JSON        Every command takes --json except \(codeList(json.withoutJSON)).
                          Quick commands print one JSON document. These print JSON Lines instead,
                          {"event":"log","message":…} as they go, then {"event":"result","result":…}:
                          \(codeList(json.events)).
                          Sizes are bytes, dates ISO 8601.
              Errors      A failure prints {"error":…} (or an error event) on stdout under --json, the same
                          message on stderr, and hobo exits 1. Usage errors are text on stderr.
              exec, cp,   hobo exits with the guest command's (or scp's) status. With --json their output
              rm          goes to stderr and stdout gets {"exitStatus":…}. `rm` removes files in a VM,
                          never the VM: that is `delete`. `exec --timeout 30m` ends a command still
                          running then and exits 124, with "timedOut":true under --json.
              screenshot  Prints where the PNG went; --json gives {"name":…,"path":…}. --app keeps an
                          app's windows, --ref an element by its `ui snapshot` ref, and --crop
                          x,y,width,height any rectangle. screenshot and exec --gui
                          need a desktop: on macOS a screenshot needs [gui_testing], and a Linux guest
                          built with `init --os linux --server` has none.
              Ephemeral   `start <vm> --ephemeral` boots a new clone of a stopped VM, named <vm>-<4 hex>
                          (printed, and result.name in the --json result event). An ephemeral VM is deleted
                          when it stops, even by crashing, but not when it is suspended. `set <name> --keep`
                          keeps it.
                          It also stops itself after \(IdleTimeout.standard) idle (`start --idle-timeout`, or off), shown by
                          `list`. A hobo command on it resets the clock, except `list`; raw SSH doesn't. A VM
                          not found mid-session has probably expired: start another.
              Snapshots   `snapshot save <vm> <tag>` on a running or suspended VM also saves its memory, and
                          `snapshot restore` returns to that running moment; a stopped VM's has only its
                          disk, and it stays stopped. Restoring over a running or suspended VM takes
                          --force. Ephemeral VMs can't have snapshots.
              Capacity    macOS allows at most 2 running macOS guests per host.
            """
    }

    private static func codeList(_ names: [String]) -> String {
        names.map { "`\($0)`" }.joined(separator: ", ")
    }
}
