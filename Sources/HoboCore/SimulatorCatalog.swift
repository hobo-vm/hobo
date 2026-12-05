import Foundation

/// The iOS simulator runtimes Xcode has installed, and the device types each can run: what
/// `hobo images --os ios` lists, and what a recipe's `[source] simulator` and `device` are looked
/// up in. There is nothing to download or hash: a runtime belongs to Xcode, which installs and
/// updates it, so a recipe names one by version and `config.json` records the build it got.
public struct SimulatorCatalog: Equatable, Sendable {
    public struct DeviceType: Codable, Equatable, Sendable {
        /// e.g. `iPhone 17`, as a recipe's `device` gives it.
        public var name: String
        public var identifier: String
        /// `iPhone` or `iPad`.
        public var productFamily: String

        public init(name: String, identifier: String, productFamily: String) {
            self.name = name
            self.identifier = identifier
            self.productFamily = productFamily
        }
    }

    public struct Runtime: Encodable, Equatable, Sendable {
        /// e.g. `iOS 27.2`, as a recipe's `simulator` gives it.
        public var name: String
        public var version: String
        public var build: String
        public var identifier: String
        /// Newest first, as `simctl` lists them.
        public var deviceTypes: [DeviceType]

        public init(name: String, version: String, build: String, identifier: String, deviceTypes: [DeviceType]) {
            self.name = name
            self.version = version
            self.build = build
            self.identifier = identifier
            self.deviceTypes = deviceTypes
        }

        /// `27.2 (24B8117)`, a simulator's `guestOSVersion`.
        public var versionAndBuild: String { "\(version) (\(build))" }

        /// The device type called `name`, whatever its case.
        public func deviceType(named name: String) throws -> DeviceType {
            guard let type = deviceTypes.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw SimulatorError.unknownDevice(name, runtime: self.name, known: Array(deviceTypes.prefix(4).map(\.name)) + ["…"])
            }
            return type
        }

        /// What `hobo init --os ios` picks: the newest iPhone with no suffix (`iPhone 17`, not
        /// `iPhone 17 Pro` or `iPhone 17e`), the model most apps are tried on first; otherwise
        /// the first device type there is.
        public var defaultDeviceType: DeviceType? {
            deviceTypes.first { $0.name.wholeMatch(of: /iPhone \d+/) != nil } ?? deviceTypes.first
        }
    }

    /// The runtimes that can be used, newest first. Of two with one version, the general one comes
    /// before one built for a single device (`iOS-27-2` before `iOS-27-2-iPhone19-4`).
    public var runtimes: [Runtime]

    public init(runtimes: [Runtime]) {
        self.runtimes = runtimes
    }

    /// The runtime a recipe's `simulator = "iOS 27.2"` means (`27.2` alone does too, for
    /// `hobo init --os ios 27.2`): the first with that version.
    public func runtime(named name: String) throws -> Runtime {
        guard !runtimes.isEmpty else { throw SimulatorError.noRuntimes }
        let version = Self.version(of: name) ?? name
        guard let runtime = runtimes.first(where: { $0.version == version }) else {
            throw SimulatorError.unknownRuntime(name, installed: Self.names(of: runtimes))
        }
        return runtime
    }

    /// The newest runtime.
    public func newest() throws -> Runtime {
        guard let runtime = runtimes.first else { throw SimulatorError.noRuntimes }
        return runtime
    }

    /// One runtime per version, as `hobo images --os ios` lists them.
    public var perVersion: [Runtime] {
        var seen: Set<String> = []
        return runtimes.filter { seen.insert($0.version).inserted }
    }

    /// `27.2` of `iOS 27.2`; nil for anything else.
    public static func version(of name: String) -> String? {
        name.wholeMatch(of: /iOS (\d+(?:\.\d+)*)/).map { String($0.1) }
    }

    private static func names(of runtimes: [Runtime]) -> [String] {
        var seen: Set<String> = []
        return runtimes.map(\.name).filter { seen.insert($0).inserted }
    }

    /// Parses `simctl list runtimes -j`.
    public static func parse(_ json: Data) throws -> SimulatorCatalog {
        struct Listing: Decodable {
            struct Runtime: Decodable {
                var name: String
                var version: String
                var buildversion: String
                var identifier: String
                var platform: String?
                var isAvailable: Bool
                var supportedDeviceTypes: [DeviceType]?
            }

            var runtimes: [Runtime]
        }
        let listing = try JSONDecoder().decode(Listing.self, from: json)
        let runtimes = listing.runtimes.filter { $0.isAvailable && $0.platform == "iOS" }.map {
            Runtime(name: $0.name, version: $0.version, build: $0.buildversion, identifier: $0.identifier, deviceTypes: $0.supportedDeviceTypes ?? [])
        }
        return SimulatorCatalog(runtimes: runtimes.sorted { first, second in
            let order = first.version.compare(second.version, options: .numeric)
            if order != .orderedSame { return order == .orderedDescending }
            return first.identifier.count < second.identifier.count
        })
    }
}
