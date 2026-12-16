import Foundation

/// An Android emulator's device, in `config.json` and `[source] android` (decision 29): the system
/// image it runs, which is the SDK's and stays there, and the phone or tablet it is.
public struct AndroidDevice: Codable, Equatable, Sendable {
    /// The API level as the SDK names it: `36`, or `36.1` for a release between two.
    public var apiLevel: String
    /// The kind of system image: `google_apis`, `google_apis_playstore`, `default` (AOSP's own).
    public var variant: String
    /// An `AndroidDeviceType`'s name.
    public var device: String

    public init(apiLevel: String, variant: String, device: String) {
        self.apiLevel = apiLevel
        self.variant = variant
        self.device = device
    }

    public static let defaultVariant = "google_apis"

    // Both name directories of the SDK, so nothing else gets through.
    static func isAPILevel(_ text: String) -> Bool { text.wholeMatch(of: /[0-9]{1,3}(\.[0-9]{1,2})?/) != nil }
    static func isVariant(_ text: String) -> Bool { text.wholeMatch(of: /[a-z][a-z0-9_-]*/) != nil }
}

/// The phones and tablets hobo makes emulators of. A device type is only a screen: Android runs the
/// same on each. They are hobo's own, since the SDK's are in its Java tools.
public struct AndroidDeviceType: Equatable, Sendable, Encodable {
    public var name: String
    /// The screen in pixels, the way up the device is made to be held: a tablet's is wider than tall.
    public var width: Int
    public var height: Int
    /// Dots per inch, of which 160 make a density-independent pixel a pixel.
    public var density: Int

    public static let all = [
        AndroidDeviceType(name: "Pixel 9", width: 1080, height: 2424, density: 420),
        AndroidDeviceType(name: "Pixel 9a", width: 1080, height: 2424, density: 420),
        AndroidDeviceType(name: "Pixel 9 Pro", width: 1280, height: 2856, density: 480),
        AndroidDeviceType(name: "Pixel 9 Pro XL", width: 1344, height: 2992, density: 480),
        AndroidDeviceType(name: "Pixel 9 Pro Fold", width: 2076, height: 2152, density: 390),
        AndroidDeviceType(name: "Pixel Tablet", width: 2560, height: 1600, density: 320),
    ]

    /// The type called `name`, in any case.
    public static func named(_ name: String) throws -> AndroidDeviceType {
        guard let type = all.first(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw AndroidError.unknownDevice(name)
        }
        return type
    }
}
