// swift-tools-version: 6.4
import PackageDescription

/// `hobo ui`'s commands and driver (`HoboUICore`), and the executable that runs them inside a macOS
/// guest (`hobo-ui`). A package of its own because `platforms` is for a whole package: hobo needs
/// macOS 27, and `hobo-ui` has to load in the oldest macOS guest hobo builds.
let package = Package(
    name: "HoboUI",
    // The oldest macOS guest (`IPSWCatalog.minimumGuestMajor`); a test holds the built binary to it.
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "hobo-ui", targets: ["hobo-ui"]),
        .library(name: "HoboUICore", targets: ["HoboUICore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.0"),
    ],
    targets: [
        .target(name: "HoboUICore", dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")]),
        .executableTarget(name: "hobo-ui", dependencies: ["HoboUICore"]),
    ]
)
