import ArgumentParser
import Testing
@testable import hobo

/// `hobo app`'s command lines, and `init`'s for a simulator.
struct AppCommandTests {
    @Test func launchTakesEnvironmentAWaitAndTheAppsOwnArguments() throws {
        let launch = try AppLaunchCommand.parse(["iphone", "com.example.App", "--env", "A=1", "--env", "URL=http://127.0.0.1:80/?x=y", "--wait", "--", "--port", "8080"])
        #expect(launch.name == "iphone" && launch.bundleID == "com.example.App" && launch.wait)
        #expect(launch.environment == ["A=1", "URL=http://127.0.0.1:80/?x=y"])
        #expect(launch.arguments == ["--port", "8080"])
    }

    @Test func launchRefusesABadEnvironmentBeforeAskingTheSimulator() {
        #expect(throws: (any Error).self) { try AppLaunchCommand.parse(["iphone", "com.example.App", "--env", "NOVALUE"]) }
    }

    @Test func theOtherStepsTakeASimulatorAndAnApp() throws {
        #expect(try AppInstall.parse(["iphone", "Build/My.app"]).path == "Build/My.app")
        #expect(try AppTerminate.parse(["iphone", "com.example.App"]).bundleID == "com.example.App")
        #expect(try AppUninstall.parse(["iphone", "com.example.App", "--json"]).json)
    }

    @Test func initsVariantIsForAnEmulatorAndItsDeviceForEither() throws {
        let android = try Init.parse(["--os", "android", "36", "--device", "Pixel 9", "--variant", "default"])
        #expect(android.pin == "36" && android.device == "Pixel 9" && android.variant == "default")
        #expect(throws: (any Error).self) { try Init.parse(["--os", "ios", "--variant", "default"]) }
        #expect(throws: (any Error).self) { try Init.parse(["--os", "linux", "--device", "Pixel 9"]) }
    }

    @Test func initsDeviceIsForASimulator() throws {
        #expect(try Init.parse(["--os", "ios", "27.2", "--device", "iPhone 17 Pro"]).device == "iPhone 17 Pro")
        #expect(throws: (any Error).self) { try Init.parse(["--device", "iPhone 17"]) }
        #expect(throws: (any Error).self) { try Init.parse(["--os", "ios", "--server"]) }
    }
}
