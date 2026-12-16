import Foundation

/// The Android SDK on this Mac, which hobo runs emulators from and never installs or changes
/// (decision 29): its packages come under licences that are the user's to accept.
public struct AndroidSDK: Equatable, Sendable {
    public var root: URL

    public init(root: URL) { self.root = root }

    private static let variables = ["ANDROID_HOME", "ANDROID_SDK_ROOT"]

    /// What this process's environment says of the SDK and of the user's adb key, for a launchd job,
    /// which would otherwise not know.
    public static func passedOn(from environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        environment.filter { (variables + ["ANDROID_USER_HOME"]).contains($0.key) && !$0.value.isEmpty }
    }

    /// Where an SDK is looked for: where the environment says, then where Android Studio puts it,
    /// then where Homebrew's android-commandlinetools does.
    static func candidates(environment: [String: String], home: URL) -> [URL] {
        variables.compactMap { environment[$0] }.filter { !$0.isEmpty }.map { URL(filePath: $0, directoryHint: .isDirectory) } + [
            home.appending(path: "Library/Android/sdk", directoryHint: .isDirectory),
            URL(filePath: "/opt/homebrew/share/android-commandlinetools", directoryHint: .isDirectory),
        ]
    }

    /// The first SDK there is.
    public static func find(
        environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> AndroidSDK {
        let candidates = candidates(environment: environment, home: home)
        guard let root = candidates.first(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) else {
            throw AndroidError.noSDK(candidates.map(\.path))
        }
        return AndroidSDK(root: root)
    }

    public var emulator: URL { root.appending(path: "emulator/emulator") }
    public var adb: URL { root.appending(path: "platform-tools/adb") }

    /// A system image for Apple silicon, as the SDK has it installed.
    public struct Image: Equatable, Sendable, Encodable {
        public var apiLevel: String
        public var variant: String
        /// The Android version people know it by, e.g. `16`; nil if the image doesn't say.
        public var version: String?

        /// The version with the API level beside it, an emulator's `guestOSVersion`: `16 (API 36)`.
        public var versionAndLevel: String { version.map { "\($0) (API \(apiLevel))" } ?? "API \(apiLevel)" }

        /// As an error lists it: `36 google_apis`.
        var name: String { "\(apiLevel) \(variant)" }

        /// `sdkmanager`'s name for it.
        var package: String { Self.package(apiLevel: apiLevel, variant: variant) }

        static func package(apiLevel: String, variant: String) -> String { "system-images;android-\(apiLevel);\(variant);\(AndroidSDK.abi)" }
    }

    /// The one kind of image Apple silicon runs.
    static let abi = "arm64-v8a"

    /// The image's directory, from the SDK's root: what a device's `config.ini` names it by.
    static func imagePath(apiLevel: String, variant: String) -> String { "system-images/android-\(apiLevel)/\(variant)/\(abi)" }

    /// The installed images, the newest API level first, and within one the variants a recipe is
    /// likeliest to want first.
    public func images() -> [Image] {
        let files = FileManager.default
        let images = root.appending(path: "system-images")
        func entries(_ directory: URL) -> [String] { ((try? files.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") } }
        let found = entries(images).flatMap { platform -> [Image] in
            let level = String(platform.dropFirst("android-".count))
            guard platform.hasPrefix("android-"), AndroidDevice.isAPILevel(level) else { return [] }
            return entries(images.appending(path: platform)).filter(AndroidDevice.isVariant).compactMap { installedImage(apiLevel: level, variant: $0) }
        }
        let preferred = [AndroidDevice.defaultVariant, "default", "google_apis_playstore"]
        func rank(_ image: Image) -> Int { preferred.firstIndex(of: image.variant) ?? preferred.count }
        return found.sorted { a, b in
            if a.apiLevel != b.apiLevel { return a.apiLevel.compare(b.apiLevel, options: .numeric) == .orderedDescending }
            return (rank(a), a.variant) < (rank(b), b.variant)
        }
    }

    /// The installed images of one API level; throws if it has none.
    public func images(apiLevel: String) throws -> [Image] {
        let installed = images()
        if installed.isEmpty { throw AndroidError.noImages(sdk: root.path) }
        let matches = installed.filter { $0.apiLevel == apiLevel }
        if matches.isEmpty { throw AndroidError.unknownImage("API level \(apiLevel)", installed: installed.map(\.name)) }
        return matches
    }

    /// The installed image for a new recipe: of `apiLevel`, or else the newest, and of `variant`, or
    /// else the first there is in the order of `images`.
    public func image(apiLevel: String?, variant: String?) throws -> Image {
        let installed = images()
        guard let newest = installed.first else { throw AndroidError.noImages(sdk: root.path) }
        let ofLevel = try apiLevel.map { try images(apiLevel: $0) } ?? installed
        guard let variant else { return ofLevel.first ?? newest }
        guard let image = ofLevel.first(where: { $0.variant == variant }) else {
            throw AndroidError.unknownImage((apiLevel.map { "API level \($0) " } ?? "") + variant, installed: installed.map(\.name))
        }
        return image
    }

    private func installedImage(apiLevel: String, variant: String) -> Image? {
        let directory = root.appending(path: Self.imagePath(apiLevel: apiLevel, variant: variant))
        guard FileManager.default.fileExists(atPath: directory.appending(path: "system.img").path) else { return nil }
        let properties = (try? String(contentsOf: directory.appending(path: "build.prop"), encoding: .utf8)) ?? ""
        let key = "ro.system.build.version.release="
        let version = properties.split(whereSeparator: \.isNewline).first { $0.hasPrefix(key) }.map { String($0.dropFirst(key.count)) }
        return Image(apiLevel: apiLevel, variant: variant, version: version)
    }

    /// The image `device` runs, having checked that all it takes to run it is installed. Throws
    /// naming every package that isn't, with the command that installs them.
    @discardableResult
    public func requirePackages(for device: AndroidDevice) throws -> Image {
        let image = installedImage(apiLevel: device.apiLevel, variant: device.variant)
        var missing: [String] = []
        if !FileManager.default.isExecutableFile(atPath: emulator.path) { missing.append("emulator") }
        if !FileManager.default.isExecutableFile(atPath: adb.path) { missing.append("platform-tools") }
        if image == nil { missing.append(Image.package(apiLevel: device.apiLevel, variant: device.variant)) }
        guard let image, missing.isEmpty else { throw AndroidError.missingPackages(missing, sdk: root.path) }
        return image
    }
}

/// An error a guest's own tool reports (`simctl`, `adb`): the request's failure, not hobo's.
public protocol GuestToolError: Error {}

extension SimulatorError: GuestToolError {}

public enum AndroidError: GuestToolError, Equatable, CustomStringConvertible {
    case noSDK([String])
    case noImages(sdk: String)
    case missingPackages([String], sdk: String)
    case unknownImage(String, installed: [String])
    case unknownDevice(String)
    /// The emulator's process ended by itself while booting, with this status, having printed this last.
    case exited(Int32, String)
    case bootTimedOut(seconds: Int)
    case noPorts
    /// An `adb` command failed: what it was for, its status, and what it said.
    case failed(String, Int32, String)
    case noLauncher(String)

    static let toolsHint = "brew install --cask android-commandlinetools has sdkmanager, and Android Studio installs them from its SDK Manager"

    static func install(_ packages: [String], sdk: String) -> String {
        shellCommandLine(["sdkmanager", "--sdk_root=\(sdk)"] + packages)
    }

    public var description: String {
        switch self {
        case .noSDK(let places):
            "there is no Android SDK at \(places.joined(separator: " or ")); Android emulators need one, with the packages emulator, platform-tools and a system image (\(Self.toolsHint)), and ANDROID_HOME says where it is if it's elsewhere"
        case .noImages(let sdk):
            "the Android SDK at \(sdk) has no system image for Apple silicon; \(Self.install([AndroidSDK.Image.package(apiLevel: "36", variant: AndroidDevice.defaultVariant)], sdk: sdk)) installs Android 16's (\(Self.toolsHint))"
        case .missingPackages(let packages, let sdk):
            "the Android SDK at \(sdk) hasn't got \(packages.joined(separator: ", ")); install with: \(Self.install(packages, sdk: sdk)) (\(Self.toolsHint))"
        case .unknownImage(let level, let installed):
            "no system image for \(level) is installed; the Android SDK has \(installed.joined(separator: ", ")) (hobo images --os android)"
        case .unknownDevice(let name): "hobo has no Android device type \"\(name)\"; it has \(AndroidDeviceType.all.map(\.name).joined(separator: ", "))"
        case .exited(let status, let log): "the emulator exited with status \(status) before Android had booted" + (log.isEmpty ? "" : ":\n\(log)")
        case .bootTimedOut(let seconds): "Android hadn't booted after \(seconds) seconds"
        case .noPorts: "no ports are free for another Android emulator"
        case .failed(let what, let status, let said):
            "\(what) failed" + (status == 0 ? "" : " (status \(status))") + (said.isEmpty ? "" : ": " + said)
        case .noLauncher(let package): "\(package) isn't installed, or has no screen to open (hobo exec <name> -- pm list packages -3 lists the apps installed)"
        }
    }
}
