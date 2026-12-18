import Foundation
import TOMLKit

/// A VM recipe, conventionally `Hobo.toml`: the source, default hardware and `[[provision]]` steps
/// to build a VM from. It holds no host-specific state, so it can be handed to someone else.
/// `[source] ipsw` builds a macOS guest, `[source] image` a Linux one (a cloud image),
/// `[source] iso` a Windows one (an installer ISO), and `[source] simulator` an iOS simulator,
/// which has only its source: no hardware, and no steps (decision 28). `[source] android` makes an
/// Android emulator, which has hardware but no steps (decision 29).
public struct Recipe: Equatable, Sendable {
    /// The file `hobo init` writes and `hobo validate` reads by default.
    public static let fileName = "Hobo.toml"
    public static let defaultCPUs = 4

    /// Memory when the recipe gives none: enough for macOS or Windows, or for a Linux desktop.
    public static func defaultMemory(for os: VMConfig.OS) -> ByteSize {
        switch os {
        case .macOS, .windows: ByteSize(bytes: 8 << 30)
        case .linux, .android: ByteSize(bytes: 4 << 30)
        case .iOS: ByteSize(bytes: 0)
        }
    }

    /// Disk when the recipe gives none. macOS updates can fail under about 50 GB, and Windows 11's
    /// own minimum is 64 GB. An emulator's is for the apps and files put in it: its system is the
    /// SDK's, shared by every emulator on it.
    public static func defaultDisk(for os: VMConfig.OS) -> ByteSize {
        switch os {
        case .macOS: ByteSize(bytes: 80 << 30)
        case .linux: ByteSize(bytes: 32 << 30)
        case .windows: ByteSize(bytes: 64 << 30)
        case .android: ByteSize(bytes: 8 << 30)
        case .iOS: ByteSize(bytes: 0)
        }
    }

    /// `.macOS` for `[source] ipsw`, `.linux` for `[source] image`, `.windows` for `[source] iso`,
    /// `.iOS` for `[source] simulator`, `.android` for `[source] android`.
    public var os: VMConfig.OS
    /// 0 for a simulator, which has no hardware of its own, as `memory` and `disk` are.
    public var cpus: Int
    public var memory: ByteSize
    public var disk: ByteSize
    public var source: Source
    public var provisioners: [Provisioner]
    /// `[gui_testing]` when enabled: TCC pre-grants so agents can drive the guest UI with `hobo exec`.
    public var guiTesting: GUITesting?
    /// `[security]`: SIP and AMFI, on unless the recipe turns them off.
    public var security: Security
    /// `[windows]`: Windows guests only.
    public var windows: Windows
    /// The recipe's directory; relative `path`/`source` values resolve against it.
    public var directory: URL

    /// Where the install image (an IPSW, a Linux cloud image, or a Windows ISO) comes from, or
    /// which simulator or emulator to make.
    public enum Source: Equatable, Sendable {
        /// The newest IPSW this host supports. Unpinned, so builds warn. macOS only.
        case latest
        case remote(URL, sha256: String)
        case local(URL, sha256: String)
        /// An iOS runtime Xcode has installed, by name (`iOS 27.2`), and a device type's name
        /// (`iPhone 17`). Pinned as far as it can be: Xcode updates a runtime's build in place.
        case simulator(runtime: String, device: String)
        /// A system image the Android SDK has installed, and one of hobo's device types. Pinned as a
        /// simulator's is: the SDK updates an image's revision in place.
        case android(AndroidDevice)

        public var isPinned: Bool { self != .latest }
    }

    /// Turning SIP off needs a person: `create` boots recoveryOS and waits for `csrutil disable`.
    /// AMFI off is the `amfi_get_out_of_my_way=1` boot-arg, set in the guest once SIP is off, so ad-hoc
    /// signed binaries may claim restricted entitlements.
    public struct Security: Equatable, Sendable {
        public var sip = true
        public var amfi = true

        public init(sip: Bool = true, amfi: Bool = true) {
            self.sip = sip
            self.amfi = amfi
        }
    }

    /// `resizable_display` installs a patched viogpudo, test-signed, in place of virtio-win's, so the
    /// display can leave its 1024×768 startup size: 1920×1200, following the window. Test signing
    /// puts a "Test Mode" watermark on the desktop and lets the guest load any test-signed driver
    /// (design.md decision 20).
    public struct Windows: Equatable, Sendable {
        public var resizableDisplay = false

        public init(resizableDisplay: Bool = false) {
            self.resizableDisplay = resizableDisplay
        }
    }

    public struct GUITesting: Equatable, Sendable {
        /// Clients granted on top of `GUITestingGrants.defaultClients`: absolute paths or bundle IDs.
        public var allow: [String]
    }

    public static func parse(_ toml: String, directory: URL) throws -> Recipe {
        let raw = try TOMLDecoder().decode(RawRecipe.self, from: toml)
        let (os, source) = try source(from: raw.source, directory: directory)
        if os != .macOS {
            // Both are TCC, SIP and AMFI: macOS mechanisms with no counterpart here. On Windows a
            // desktop-session process can drive other apps with no grant at all.
            if raw.security != nil { throw RecipeError.macOSOnly("[security]") }
            if raw.guiTesting != nil { throw RecipeError.macOSOnly("[gui_testing]") }
        }
        if os != .windows, raw.windows != nil { throw RecipeError.windowsOnly("[windows]") }
        if os == .iOS {
            // A simulator runs on the host, with the host's CPUs and memory, and has no shell for a
            // step to run in: it is prepared by hand and cloned.
            for (key, given) in [("cpus", raw.cpus != nil), ("memory", raw.memory != nil), ("disk", raw.disk != nil)] where given {
                throw RecipeError.notForSimulator(key)
            }
            if raw.provision?.isEmpty == false { throw RecipeError.notForSimulator("[[provision]]") }
        }
        // Prepared with hobo app and hobo exec, which its clones keep.
        if os == .android, raw.provision?.isEmpty == false { throw RecipeError.notForEmulator("[[provision]]") }
        let recipe = Recipe(
            os: os,
            cpus: raw.cpus ?? (os == .iOS ? 0 : defaultCPUs),
            memory: raw.memory ?? defaultMemory(for: os),
            disk: raw.disk ?? defaultDisk(for: os),
            source: source,
            provisioners: raw.provision ?? [],
            guiTesting: raw.guiTesting?.enabled == true ? GUITesting(allow: raw.guiTesting?.allow ?? []) : nil,
            security: Security(sip: raw.security?.sip ?? true, amfi: raw.security?.amfi ?? true),
            windows: Windows(resizableDisplay: raw.windows?.resizableDisplay ?? false),
            directory: directory
        )
        // Caught here rather than by diskutil or VZ after the IPSW download.
        if os != .iOS {
            if recipe.cpus < 1 { throw RecipeError.invalidHardware("cpus must be at least 1") }
            if recipe.memory.bytes == 0 { throw RecipeError.invalidHardware("memory must be more than 0") }
            if recipe.disk.bytes == 0 { throw RecipeError.invalidHardware("disk must be more than 0") }
        }
        for (index, step) in recipe.provisioners.enumerated() {
            if let problem = step.problem { throw RecipeError.invalidProvisioner(index, problem) }
            // hobo-agent runs steps as hobo elevated, as SSH did, with no way to run as anything less.
            if os == .windows, step.privileged == false {
                throw RecipeError.invalidProvisioner(index, "privileged = false isn't available on Windows, where steps run as hobo, an administrator")
            }
        }
        if !recipe.security.amfi && recipe.security.sip { throw RecipeError.amfiNeedsSIPOff }
        for client in recipe.guiTesting?.allow ?? [] {
            if client.isEmpty || client.contains(where: \.isWhitespace) || (client.contains("/") && !client.hasPrefix("/")) {
                throw RecipeError.invalidGUITestingClient(client)
            }
        }
        return recipe
    }

    public static func load(from url: URL) throws -> Recipe {
        if !FileManager.default.fileExists(atPath: url.path) { throw RecipeError.notFound(url.relativePath) }
        return try parse(String(contentsOf: url, encoding: .utf8), directory: url.deletingLastPathComponent())
    }

    public func resolve(_ path: String) -> URL { resolveHostPath(path, relativeTo: directory) }

    /// Host files the recipe refers to that do not exist. Checked by `hobo validate` and
    /// before a build, so a typo fails in seconds instead of after a 30-minute install.
    public func missingFiles() -> [String] {
        var paths = provisioners.compactMap(\.hostFile)
        if case .local(let url, _) = source { paths.append(url.path) }
        return paths.filter { !FileManager.default.fileExists(atPath: resolve($0).path) }
    }

    public func checkFilesExist() throws {
        let missing = missingFiles()
        if !missing.isEmpty { throw RecipeError.missingFiles(missing) }
    }

    /// Host files the `[[provision]]` steps read that are outside the recipe's directory once `~`,
    /// `..` and symlinks are resolved, as written. A step copies its file into the guest, so a
    /// recipe someone else wrote could otherwise copy `~/.ssh` there. A folder's contents count too,
    /// as `path/inner`: scp copies it with `-r`, which follows the symlinks inside it.
    public func hostPathsOutsideDirectory() -> [String] {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var visited: Set<String> = []
        func outside(_ url: URL, as written: String) -> String? {
            let file = url.resolvingSymlinksInPath()
            if !file.pathComponents.starts(with: root) { return written }
            // `visited` ends a symlink loop, and a folder reached twice.
            guard visited.insert(file.path).inserted,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: file.path) else { return nil }
            for name in names.sorted() {
                let inner = written.hasSuffix("/") ? written + name : "\(written)/\(name)"
                if let found = outside(file.appending(path: name), as: inner) { return found }
            }
            return nil
        }
        return provisioners.compactMap(\.hostFile).compactMap { path in
            visited = []
            return outside(resolve(path), as: path)
        }
    }

    /// What `create` and `provision` check before they build or copy anything: the files exist and,
    /// unless the person passed `--allow-host-paths`, stay inside the recipe's directory. A recipe
    /// can't allow this itself, since the point is not to trust it.
    public func checkFiles(allowHostPaths: Bool) throws {
        try checkFilesExist()
        let outside = hostPathsOutsideDirectory()
        if !allowHostPaths, !outside.isEmpty { throw RecipeError.hostPathsOutside(outside) }
    }

    private static func source(from raw: RawRecipe.RawSource, directory: URL) throws -> (VMConfig.OS, Source) {
        let given: [(VMConfig.OS, String?)] = [
            (.macOS, raw.ipsw), (.linux, raw.image), (.windows, raw.iso), (.iOS, raw.simulator), (.android, raw.android),
        ]
        let sources = given.compactMap { os, location in location.map { (os, $0) } }
        guard sources.count == 1, let (os, location) = sources.first else { throw RecipeError.sourceKind }
        if raw.variant != nil, os != .android { throw RecipeError.variantNeedsAndroid }
        if os == .iOS {
            guard SimulatorCatalog.version(of: location) != nil else { throw RecipeError.invalidSimulator(location) }
            guard let device = raw.device, !device.isEmpty else { throw RecipeError.missingDevice }
            if raw.sha256 != nil { throw RecipeError.notForSimulator("sha256") }
            return (os, .simulator(runtime: location, device: device))
        }
        if os == .android {
            let variant = raw.variant ?? AndroidDevice.defaultVariant
            guard AndroidDevice.isAPILevel(location) else { throw RecipeError.invalidAndroid(location) }
            guard AndroidDevice.isVariant(variant) else { throw RecipeError.invalidVariant(variant) }
            guard let device = raw.device, !device.isEmpty else { throw RecipeError.missingAndroidDevice }
            if raw.sha256 != nil { throw RecipeError.notForEmulator("sha256") }
            return (os, .android(AndroidDevice(apiLevel: location, variant: variant, device: try AndroidDeviceType.named(device).name)))
        }
        if raw.device != nil { throw RecipeError.deviceNeedsSimulator }
        // Only Apple's API resolves a "latest"; there is none for Linux images or Windows ISOs.
        if os == .macOS && location == "latest" { return (os, .latest) }
        guard let sha = raw.sha256?.lowercased() else { throw RecipeError.missingSHA256(location) }
        guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else { throw RecipeError.invalidSHA256(sha) }
        if let url = URL(string: location), url.scheme == "https" || url.scheme == "http" {
            return (os, .remote(url, sha256: sha))
        }
        return (os, .local(resolveHostPath(location, relativeTo: directory), sha256: sha))
    }
}

public enum RecipeError: Error, Equatable, CustomStringConvertible {
    /// The path as given, so the message echoes what the user typed.
    case notFound(String)
    case invalidSize(String)
    case sourceKind
    case macOSOnly(String)
    case windowsOnly(String)
    case missingSHA256(String)
    case invalidSHA256(String)
    case invalidHardware(String)
    case invalidProvisioner(Int, String)
    case invalidGUITestingClient(String)
    case amfiNeedsSIPOff
    case missingFiles([String])
    /// Step files outside the recipe's directory, as written, without `--allow-host-paths`.
    case hostPathsOutside([String])
    /// A key or table an iOS simulator's recipe can't have.
    case notForSimulator(String)
    case invalidSimulator(String)
    case missingDevice
    case deviceNeedsSimulator
    /// A key or table an Android emulator's recipe can't have.
    case notForEmulator(String)
    case invalidAndroid(String)
    case invalidVariant(String)
    case missingAndroidDevice
    case variantNeedsAndroid

    public var description: String {
        switch self {
        case .notFound(let path):
            "no recipe at \(path)" + (path == Recipe.fileName ? " (run hobo init, or pass a recipe path)" : "")
        case .invalidSize(let value): "invalid size \"\(value)\" (expected e.g. \"512MB\" or \"8GB\")"
        case .sourceKind:
            "[source] needs exactly one of ipsw (a macOS guest), image (a Linux cloud image), iso (a Windows installer), simulator (an iOS simulator) or android (an Android emulator)"
        case .macOSOnly(let table): "\(table) is for macOS guests only; this recipe's [source] isn't an IPSW"
        case .windowsOnly(let table): "\(table) is for Windows guests only; this recipe's [source] isn't an ISO"
        case .missingSHA256(let source): "source \"\(source)\" needs a sha256 (only ipsw = \"latest\" may omit it)"
        case .invalidSHA256(let sha): "invalid sha256 \"\(sha)\" (expected 64 hex digits)"
        case .invalidHardware(let reason): reason
        case .invalidProvisioner(let index, let reason): "provision step \(index + 1): \(reason)"
        case .amfiNeedsSIPOff: "[security] amfi = false needs sip = false too"
        case .invalidGUITestingClient(let client):
            "[gui_testing] allow entry \"\(client)\": expected an absolute path or a bundle ID"
        case .missingFiles(let paths): "recipe refers to missing files: \(paths.joined(separator: ", "))"
        case .hostPathsOutside(let paths):
            "recipe refers to files outside its folder: \(paths.joined(separator: ", ")). A step copies its file into the guest, "
                + "so by default hobo reads only files in the recipe's folder; pass --allow-host-paths if you trust this recipe"
        case .notForSimulator(let key):
            "\(key) isn't available for an iOS simulator: its recipe has only [source] simulator and device"
                + (key == "[[provision]]" ? " (set up each run instead: hobo start <name> --ephemeral, then hobo app install and hobo exec in it)" : "")
        case .invalidSimulator(let name): "[source] simulator = \"\(name)\": expected an iOS runtime such as \"iOS 27.2\" (hobo images --os ios lists them)"
        case .missingDevice: "[source] simulator needs a device, e.g. device = \"iPhone 17\" (hobo images --os ios lists them)"
        case .deviceNeedsSimulator: "[source] device goes with simulator or android, for an iOS simulator or an Android emulator"
        case .notForEmulator(let key):
            "\(key) isn't available for an Android emulator"
                + (key == "[[provision]]" ? " (prepare it once instead: hobo start, hobo app install and hobo exec, hobo stop; its clones keep what they did)" : "")
        case .invalidAndroid(let level): "[source] android = \"\(level)\": expected an API level such as \"36\" (hobo images --os android lists them)"
        case .invalidVariant(let variant):
            "[source] variant = \"\(variant)\": expected a system image's kind: google_apis, google_apis_playstore or default"
        case .missingAndroidDevice: "[source] android needs a device, e.g. device = \"\(AndroidDeviceType.all[0].name)\" (hobo images --os android lists them)"
        case .variantNeedsAndroid: "[source] variant goes with android, for an Android emulator"
        }
    }
}

private struct RawRecipe: Decodable {
    struct RawSource: Decodable {
        var ipsw: String?
        var image: String?
        var iso: String?
        var sha256: String?
        var simulator: String?
        var device: String?
        var android: String?
        var variant: String?
    }

    struct GUITesting: Decodable {
        var enabled: Bool?
        var allow: [String]?
    }

    struct Security: Decodable {
        var sip: Bool?
        var amfi: Bool?
    }

    struct Windows: Decodable {
        var resizableDisplay: Bool?

        private enum CodingKeys: String, CodingKey {
            case resizableDisplay = "resizable_display"
        }
    }

    var cpus: Int?
    var memory: ByteSize?
    var disk: ByteSize?
    var source: RawSource
    var guiTesting: GUITesting?
    var security: Security?
    var windows: Windows?
    var provision: [Provisioner]?

    private enum CodingKeys: String, CodingKey {
        case cpus, memory, disk, source, provision, security, windows
        case guiTesting = "gui_testing"
    }
}
