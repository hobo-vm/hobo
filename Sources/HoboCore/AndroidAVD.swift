import Foundation

/// An Android emulator's virtual device, as the emulator's own files describe it (decision 29), in
/// its bundle's `avd` directory: `<id>.ini`, which says where the device is, and `<id>.avd`, its
/// settings and disks. The ID is random and the bundle's own, so that the processes that run the
/// device can be told from every other emulator's (`AndroidProcess`).
///
/// The settings are written afresh at every start, from `config.json`: the emulator wants absolute
/// paths, and a bundle can be renamed, or its CPUs and memory changed, between two starts.
public struct AndroidAVD: Equatable, Sendable {
    public static let directoryName = "avd"

    /// The emulator's `ANDROID_AVD_HOME`.
    public var home: URL
    public var id: String

    var settings: URL { home.appending(path: "\(id).ini") }
    var device: URL { home.appending(path: "\(id).avd", directoryHint: .isDirectory) }
    /// What the emulator printed in its last run.
    public var log: URL { home.appending(path: "emulator.log") }

    private init(home: URL, id: String) {
        self.home = home
        self.id = id
    }

    private static func home(in bundle: URL) -> URL { bundle.appending(path: directoryName, directoryHint: .isDirectory) }

    /// The device in `bundle`; nil if it has none, as every other guest's hasn't.
    public init?(in bundle: URL) {
        let home = Self.home(in: bundle)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        guard let settings = names.first(where: { $0.wholeMatch(of: /hobo-[0-9a-f]{16}\.ini/) != nil }) else { return nil }
        self.init(home: home, id: String(settings.dropLast(".ini".count)))
    }

    private static func newID() -> String { "hobo-" + String(format: "%016llx", UInt64.random(in: .min ... .max)) }

    /// Makes a new, empty device in `bundle`. The emulator makes its disks at its first start.
    public static func make(in bundle: URL) throws -> AndroidAVD {
        let avd = AndroidAVD(home: home(in: bundle), id: newID())
        try FileManager.default.createDirectory(at: avd.device, withIntermediateDirectories: true)
        // Named before it can run, so that whatever it leaves running can be found.
        try Data().write(to: avd.settings)
        return avd
    }

    /// What one run leaves that the next, or a copy, is better without: locks, and the settings the
    /// emulator worked out, which name the device by its path.
    private static func isLeftover(_ name: String) -> Bool {
        name.hasSuffix(".lock") || name == "hardware-qemu.ini" || name == "emu-launch-params.txt"
    }

    /// Copies this device, which must not be running, into `bundle` under an ID of its own: a clone
    /// of its files, so instant on APFS. Its disks name the files they build on by name alone, so
    /// they work where they are put.
    @discardableResult
    public func copy(to bundle: URL) throws -> AndroidAVD {
        let copy = AndroidAVD(home: Self.home(in: bundle), id: Self.newID())
        try FileManager.default.createDirectory(at: copy.home, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: device, to: copy.device)
        for name in try FileManager.default.contentsOfDirectory(atPath: copy.device.path) where Self.isLeftover(name) {
            try FileManager.default.removeItem(at: copy.device.appending(path: name))
        }
        try Data().write(to: copy.settings)
        return copy
    }

    /// Writes the emulator's settings for the device `config` describes.
    public func write(_ config: VMConfig, android: AndroidDevice) throws {
        let type = try AndroidDeviceType.named(android.device)
        let target = "android-\(android.apiLevel)"
        try Self.ini([("avd.ini.encoding", "UTF-8"), ("path", device.path), ("target", target)]).write(to: settings, atomically: true, encoding: .utf8)
        try Self.ini([
            ("AvdId", id), ("avd.ini.encoding", "UTF-8"), ("target", target),
            ("image.sysdir.1", AndroidSDK.imagePath(apiLevel: android.apiLevel, variant: android.variant) + "/"),
            ("tag.id", android.variant), ("PlayStore.enabled", android.variant.contains("playstore") ? "yes" : "no"),
            ("abi.type", AndroidSDK.abi), ("hw.cpu.arch", "arm64"),
            ("hw.cpu.ncore", String(config.cpus)), ("hw.ramSize", String(config.memory >> 20)),
            ("disk.dataPartition.size", "\(config.disk >> 20)M"),
            ("hw.lcd.width", String(type.width)), ("hw.lcd.height", String(type.height)), ("hw.lcd.density", String(type.density)),
            ("hw.initialOrientation", type.width > type.height ? "landscape" : "portrait"),
            // A hardware keyboard, so the on-screen one stays out of the way unless it's asked for.
            ("hw.keyboard", "yes"), ("hw.mainKeys", "no"),
            ("hw.gpu.enabled", "yes"), ("hw.gpu.mode", "auto"),
            // Every start is a boot: the emulator's saved states are many times the size of the rest.
            ("fastboot.forceColdBoot", "yes"), ("fastboot.forceFastBoot", "no"),
        ]).write(to: device.appending(path: "config.ini"), atomically: true, encoding: .utf8)
    }

    private static func ini(_ values: [(String, String)]) -> String { values.map { "\($0)=\($1)\n" }.joined() }

    /// The emulator's command line: headless, taking nothing from whoever is at the Mac and sending
    /// nothing to Google. `-grpc` is left off, since it listens on every interface, for anyone.
    public func emulatorArguments(ports: AndroidPorts) -> [String] {
        [
            AndroidProcess.emulatorMark, id, "-ports", "\(ports.console),\(ports.adb)",
            "-no-window", "-no-audio", "-no-boot-anim", "-no-snapshot", "-no-metrics",
        ]
    }

    /// What the emulator is told by its environment. `ANDROID_USER_HOME` is left as it is: its adb
    /// key is the user's own, so their `adb connect` needs no approval in the guest.
    public func environment(sdk: AndroidSDK, ports: AndroidPorts) -> [String: String] {
        [
            "ANDROID_HOME": sdk.root.path, "ANDROID_SDK_ROOT": sdk.root.path, "ANDROID_AVD_HOME": home.path,
            "ANDROID_ADB_SERVER_PORT": String(ports.server),
        ]
    }

    /// Ends whatever still runs the device (`AndroidProcess.end`).
    public func end(gently: Bool) { AndroidProcess.end(id, gently: gently) }
}
