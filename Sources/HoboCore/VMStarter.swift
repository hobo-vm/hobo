import Darwin
import Foundation

/// What started a VM's current run: the process that ran `hobo start`, or the `hobo snapshot
/// restore` that resumed a live snapshot (that `hobo`'s parent, since `hobo` itself exits once the
/// guest answers), and where. `hobo list` shows it, so runs sharing a Mac can tell their VMs apart: two
/// runs of one script have the same command, but usually not the same directory, and never the
/// same pid while both are alive.
public struct VMStarter: Codable, Equatable, Sendable {
    /// The starting process's pid. It may have exited since, and the pid been reused.
    public var pid: Int32
    /// Its command line, as a person would paste it into a shell; nil if it couldn't be read.
    public var command: String?
    /// The directory that command ran in.
    public var directory: String
    /// When it ran.
    public var at: Date

    public init(pid: Int32, command: String?, directory: String, at: Date) {
        self.pid = pid
        self.command = command
        self.directory = directory
        self.at = at
    }

    /// This process's starter: its parent, and this process's working directory.
    public static func current(at date: Date = .now) -> VMStarter {
        let parent = getppid()
        return VMStarter(
            pid: parent,
            command: arguments(of: parent).map(shellCommandLine),
            directory: FileManager.default.currentDirectoryPath,
            at: date
        )
    }

    /// The argv of process `pid`, or nil if it is gone or isn't this user's.
    static func arguments(of pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        return parseProcArgs(Array(buffer.prefix(size)))
    }

    /// The argv in a `KERN_PROCARGS2` buffer: argc (an Int32), the executable's path, NUL padding,
    /// then argc NUL-terminated arguments (and the environment, which is left alone).
    static func parseProcArgs(_ buffer: [UInt8]) -> [String]? {
        guard buffer.count > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return nil }
        var index = MemoryLayout<Int32>.size
        while index < buffer.count, buffer[index] != 0 { index += 1 } // The executable's path.
        while index < buffer.count, buffer[index] == 0 { index += 1 } // Its padding.
        var arguments: [String] = []
        while arguments.count < argc, index < buffer.count {
            let end = buffer[index...].firstIndex(of: 0) ?? buffer.count
            arguments.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return arguments.count == Int(argc) ? arguments : nil
    }

    /// The value passed to `hobo _vm-run --started-by`; `init(argument:)` reads it back.
    public var argument: String {
        // Encoding plain strings, numbers and a date can't fail.
        String(decoding: (try? VMConfig.encoder.encode(self)) ?? Data(), as: UTF8.self)
    }

    public init(argument: String) throws {
        self = try VMConfig.decoder.decode(VMStarter.self, from: Data(argument.utf8))
    }

    /// `started by 4821 bash run.sh, in ~/src/app, 14:02`, as `hobo list -v` and the wait for a
    /// macOS VM slot show it: the pid, the command if it could be read, the directory and when,
    /// with the date too if it wasn't today. A newline or tab in the command or directory (make
    /// passes a recipe's continued lines to `sh -c` as one argument) is shown as `\n` or `\t`, so
    /// the text stays on one line.
    public func text(now: Date = .now) -> String {
        let who = command.map { "\(pid) \(Self.oneLine($0))" } ?? String(pid)
        let directory = Self.oneLine((directory as NSString).abbreviatingWithTildeInPath)
        let today = Calendar.current.isDate(at, inSameDayAs: now)
        let when = at.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
        return "started by \(who), in \(directory), \(when)"
    }

    private static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
