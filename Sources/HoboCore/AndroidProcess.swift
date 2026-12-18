import Foundation

/// A process that runs an AVD: its emulator, or the adb server that goes with it. Both outlive a
/// hobo process that is killed, and both name the AVD's ID, which is random, on their command line,
/// so they can be found by it.
public struct AndroidProcess: Equatable, Sendable {
    public var pid: pid_t
    public var arguments: [String]

    static let emulatorMark = "-avd"
    static let serverMark = "--one-device"

    public init(pid: pid_t, arguments: [String]) {
        self.pid = pid
        self.arguments = arguments
    }

    private func value(after option: String) -> String? {
        arguments.firstIndex(of: option).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    func isEmulator(of id: String) -> Bool { value(after: Self.emulatorMark) == id }
    func isServer(of id: String) -> Bool { value(after: Self.serverMark) == id }

    /// An emulator's ports, from its `-ports <console>,<adb>`.
    var ports: AndroidPorts? {
        value(after: "-ports")?.split(separator: ",").first.flatMap { Int($0) }.map(AndroidPorts.init(console:))
    }

    /// This user's processes that run the AVD `id`.
    public static func running(_ id: String) -> [AndroidProcess] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return [] }
        // Room for what starts between the two calls.
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 64)
        size = processes.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &processes, &size, nil, 0) == 0 else { return [] }
        return processes.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { process in
            let pid = process.kp_proc.p_pid
            guard pid > 0, let arguments = commandLine(of: pid) else { return nil }
            let candidate = AndroidProcess(pid: pid, arguments: arguments)
            return candidate.isEmulator(of: id) || candidate.isServer(of: id) ? candidate : nil
        }
    }

    /// How long a process that is there may keep its arguments unreadable.
    static let unreadableTime: TimeInterval = 1

    /// A process's arguments, the program's path first; nil for one that has gone.
    static func commandLine(of pid: pid_t) -> [String]? {
        // macOS fails the read now and then for a moment (EIO, or EINVAL) while a process starts or forks,
        // which would hide it from `running` or have `end` take it for gone.
        let deadline = Date.now.addingTimeInterval(unreadableTime)
        while true {
            if let arguments = readCommandLine(of: pid) { return arguments }
            guard exists(pid), Date.now < deadline else { return nil }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// Whether `pid` is a process that hasn't exited, a zombie being one that has.
    private static func exists(_ pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        return Int32(info.kp_proc.p_stat) != SZOMB
    }

    private static func readCommandLine(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        // The argument count, the program's path, zeros to a word boundary, then each argument and
        // each environment variable ended by a zero.
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var rest = bytes[MemoryLayout<Int32>.size..<size]
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }
        var arguments: [String] = []
        while arguments.count < count, let end = rest.firstIndex(of: 0) {
            arguments.append(String(decoding: rest[rest.startIndex..<end], as: UTF8.self))
            rest = rest[(end + 1)...]
        }
        return arguments
    }

    /// How long Android may take to shut down when asked, and an emulator to close its disks when
    /// told to exit, before it is killed.
    static let shutDownTime: TimeInterval = 30, exitTime: TimeInterval = 5

    /// Ends what runs the AVD `id`, if anything does, as it might after a hobo process was killed.
    /// `gently`, Android is first asked to shut down, so that what it hasn't written isn't lost:
    /// not worth the wait for an AVD about to be deleted.
    public static func end(_ id: String, gently: Bool) {
        let found = running(id)
        guard !found.isEmpty else { return }
        if gently, let emulator = found.first(where: { $0.isEmulator(of: id) }), let ports = emulator.ports,
           // Without its server, adb would start one that outlives this.
           let server = found.first(where: { $0.isServer(of: id) }), let path = server.arguments.first {
            let adb = Adb(executable: URL(filePath: path), ports: ports)
            if (try? adb.shellOutput(Adb.shutDownScript, timeout: 10))?.status == 0 { wait(shutDownTime) { !isRunning(emulator, as: id) } }
        }
        for process in found where isRunning(process, as: id) { kill(process.pid, SIGTERM) }
        wait(exitTime) { !found.contains { isRunning($0, as: id) } }
        for process in found where isRunning(process, as: id) { kill(process.pid, SIGKILL) }
        wait(exitTime) { !found.contains { isRunning($0, as: id) } }
    }

    /// Whether `process` is still there, and still the AVD's: its PID may be another's by now.
    private static func isRunning(_ process: AndroidProcess, as id: String) -> Bool {
        guard let arguments = commandLine(of: process.pid) else { return false }
        let now = AndroidProcess(pid: process.pid, arguments: arguments)
        return now.isEmulator(of: id) || now.isServer(of: id)
    }

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !done(), Date.now < deadline { Thread.sleep(forTimeInterval: 0.1) }
    }
}
