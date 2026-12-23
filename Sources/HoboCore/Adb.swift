import Foundation

/// The three ports on 127.0.0.1 a running emulator takes: the emulator's console and its adb
/// daemon, side by side as the emulator wants them, and an adb server of its own.
public struct AndroidPorts: Equatable, Sendable {
    public var console: Int

    public init(console: Int) { self.console = console }

    public var adb: Int { console + 1 }
    public var server: Int { console + 2 }

    /// Past the ports an adb server looks for emulators on (5555 to 5585), so that hobo's don't
    /// turn up among the devices of the user's own adb, where they could be taken for theirs.
    static let consoles = Array(stride(from: 5700, to: 5900, by: 4))

    /// Held by the hobo process that runs the emulator, so that another starting at the same moment
    /// takes other ports: an emulator is some time in opening its own.
    var claim: Int { console + 3 }

    /// What `adb connect` takes to reach the emulator from another adb server.
    public var address: String { "127.0.0.1:\(adb)" }
}

/// Four ports no one else is using, kept for as long as this is.
public final class AndroidPortClaim: Sendable {
    public let ports: AndroidPorts
    private let socket: Int32

    /// Takes the first free ports among hobo's.
    public init() throws {
        for console in AndroidPorts.consoles {
            let ports = AndroidPorts(console: console)
            guard let socket = Self.listen(on: ports.claim) else { continue }
            // An emulator whose hobo process was killed still has its own.
            if [ports.console, ports.adb, ports.server].allSatisfy(Self.isFree) {
                self.ports = ports
                self.socket = socket
                return
            }
            close(socket)
        }
        throw AndroidError.noPorts
    }

    deinit { close(socket) }

    private static func withAddress<T>(_ port: Int, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    /// A socket listening on `port` of 127.0.0.1; nil if another is.
    private static func listen(on port: Int) -> Int32? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        // Connections just closed by an emulator on the port don't keep it from the next.
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        guard withAddress(port, { bind(descriptor, $0, $1) }) == 0, Darwin.listen(descriptor, 1) == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    private static func isFree(_ port: Int) -> Bool {
        guard let socket = listen(on: port) else { return false }
        close(socket)
        return true
    }

    /// Whether something answers on `port` of 127.0.0.1.
    static func answers(_ port: Int) -> Bool {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return withAddress(port) { connect(descriptor, $0, $1) } == 0
    }
}

/// `adb`, for one running emulator. Each has an adb server to itself, started and ended with it:
/// a shared one would claim the phones plugged into this Mac from the user's own server, and
/// outlive the last emulator.
public struct Adb: Sendable {
    public typealias Runner = @Sendable (_ arguments: [String], _ timeout: TimeInterval?) throws -> HostTool.Output

    public var executable: URL
    public var ports: AndroidPorts
    let run: Runner

    public init(executable: URL, ports: AndroidPorts, run: Runner? = nil) {
        self.executable = executable
        self.ports = ports
        self.run = run ?? { arguments, timeout in try HostTool.run(executable.path, arguments, timeout: timeout) }
    }

    public static let serverHost = "127.0.0.1"

    /// `adb`'s arguments for `command` on this emulator, for a caller that runs the process itself.
    /// The server is named by its address because adb, finding none on a port alone, starts one in the
    /// background: a command that met the emulator shutting down would leave that running for good,
    /// holding the port. One at an address it only reports missing.
    public func arguments(_ command: [String]) -> [String] {
        ["-H", Self.serverHost, "-P", String(ports.server), "-s", "emulator-\(ports.console)"] + command
    }

    /// The arguments that run `script` in Android's shell: no terminal, its stdout, stderr and exit
    /// status its own. With `input`, adb's stdin is the script's.
    public func shell(_ script: String, input: Bool = false) -> [String] {
        arguments(["shell", "-T"] + (input ? [] : ["-n"]) + [script])
    }

    /// Runs `script` in Android's shell to completion.
    public func shellOutput(_ script: String, timeout: TimeInterval? = nil) throws -> HostTool.Output {
        try run(shell(script), timeout)
    }

    /// Runs `script`, throwing what it said if it failed at `what`.
    @discardableResult
    public func shell(_ script: String, what: String, timeout: TimeInterval? = nil) throws -> String {
        try checked(shell(script), what: what, timeout: timeout)
    }

    /// Runs adb's own `command` on the emulator, throwing what it said if it failed at `what`.
    @discardableResult
    public func command(_ command: [String], what: String, timeout: TimeInterval? = nil) throws -> String {
        try checked(arguments(command), what: what, timeout: timeout)
    }

    private func checked(_ arguments: [String], what: String, timeout: TimeInterval?) throws -> String {
        let output = try run(arguments, timeout)
        guard output.status == 0 else {
            // adb says why on stderr, with its progress on stdout, where pm says why.
            let said = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AndroidError.failed(what, output.status, said.isEmpty ? output.text : said)
        }
        return output.text
    }

    /// Whether the server is up.
    public func serverAnswers() -> Bool { AndroidPortClaim.answers(ports.server) }

    /// Whether Android has finished booting. False while adb can't reach it.
    public func hasBooted() -> Bool {
        (try? shellOutput("getprop sys.boot_completed", timeout: 5))?.text == "1"
    }

    /// Whether shared storage (`/sdcard`) takes files yet, which it does a second or so after Android
    /// says it has booted.
    public func storageIsReady() -> Bool {
        (try? shellOutput("touch /sdcard/.hobo && rm /sdcard/.hobo", timeout: 5))?.status == 0
    }

    /// Shuts Android down as its power menu does, which has the system and its apps write what they
    /// hold: `reboot -p` and the like cut the power under them, and lose settings just changed. Even
    /// so it turns off without flushing the disk, which left files written in the last few seconds
    /// empty, so that comes first.
    public static let shutDownScript = "sync; svc power shutdown"

    /// The server's own command line, for the AVD `id`, which marks it as that one's. It is told to
    /// take only a USB device that isn't there, and the variables keep it off the emulators and
    /// wireless devices it would otherwise look for. `ADB_MDNS` is what stops it looking:
    /// `ADB_MDNS_AUTO_CONNECT` alone has it search the local network all the same, for which macOS
    /// asks the user to allow hobo, whose child it is.
    public static func serverArguments(ports: AndroidPorts, id: String) -> [String] {
        ["-P", String(ports.server), AndroidProcess.serverMark, id, "nodaemon", "server"]
    }

    public static let serverEnvironment = ["ADB_LOCAL_TRANSPORT_MAX_PORT": "5554", "ADB_MDNS": "0", "ADB_MDNS_AUTO_CONNECT": "0"]
}
