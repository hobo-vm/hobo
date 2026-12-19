import Foundation
import Synchronization
import Testing
@testable import HoboCore

/// Stands in for `xcrun simctl`: records each call and answers from `answer`, which sees the
/// arguments without `--set <path>`.
final class FakeSimctl: Sendable {
    let calls: Mutex<[[String]]> = Mutex([])
    let environments: Mutex<[[String: String]]> = Mutex([])
    let answer: Mutex<@Sendable ([String]) -> Simctl.Output> = Mutex({ _ in Simctl.Output(status: 0) })

    var simctl: Simctl {
        Simctl { arguments, environment in
            self.calls.withLock { $0.append(arguments) }
            self.environments.withLock { $0.append(environment) }
            let command = arguments.first == "--set" ? Array(arguments.dropFirst(2)) : arguments
            return self.answer.withLock { $0 }(command)
        }
    }

    /// The calls made, each without its `--set <path>`.
    var commands: [[String]] { calls.withLock { $0.map { $0.first == "--set" ? Array($0.dropFirst(2)) : $0 } } }

    static func text(_ text: String) -> Simctl.Output { Simctl.Output(status: 0, stdout: Data(text.utf8)) }
}

/// `simctl list runtimes -j`, cut down to what hobo reads: two builds of iOS 27.2, an older iOS,
/// one that can't be used, and another platform's.
let runtimesJSON = Data("""
    {"runtimes": [
      {"name": "iOS 26.4", "version": "26.4", "buildversion": "23E100", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-4",
       "platform": "iOS", "isAvailable": true, "supportedDeviceTypes": [
         {"name": "iPhone 16", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16", "productFamily": "iPhone"}]},
      {"name": "iOS 27.2", "version": "27.2", "buildversion": "24B91016s", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4",
       "platform": "iOS", "isAvailable": true, "supportedDeviceTypes": []},
      {"name": "iOS 27.2", "version": "27.2", "buildversion": "24B8117", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
       "platform": "iOS", "isAvailable": true, "supportedDeviceTypes": [
         {"name": "iPhone 18 Pro", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "productFamily": "iPhone"},
         {"name": "iPhone 17e", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17e", "productFamily": "iPhone"},
         {"name": "iPhone 17", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17", "productFamily": "iPhone"},
         {"name": "iPhone 16", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16", "productFamily": "iPhone"},
         {"name": "iPad mini (A20 Pro)", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-mini-A20-Pro", "productFamily": "iPad"}]},
      {"name": "iOS 27.9", "version": "27.9", "buildversion": "24X1", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-9",
       "platform": "iOS", "isAvailable": false},
      {"name": "watchOS 13.2", "version": "13.2", "buildversion": "24S1", "identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-13-2",
       "platform": "watchOS", "isAvailable": true}
    ]}
    """.utf8)

@Suite struct SimulatorRecipeTests {
    let directory = URL(filePath: "/recipes")

    @Test func aSimulatorSourceMakesAnIOSRecipeWithNoHardware() throws {
        let recipe = try Recipe.parse("[source]\nsimulator = \"iOS 27.2\"\ndevice = \"iPhone 17\"\n", directory: directory)
        #expect(recipe.os == .iOS)
        #expect(recipe.source == .simulator(runtime: "iOS 27.2", device: "iPhone 17"))
        #expect(recipe.source.isPinned)
        #expect(recipe.cpus == 0 && recipe.memory.bytes == 0 && recipe.disk.bytes == 0)
        #expect(recipe.provisioners.isEmpty && recipe.missingFiles().isEmpty)
        #expect(RecipeSummary(recipe, path: "Hobo.toml").source == "iOS 27.2, iPhone 17")
    }

    @Test(arguments: [
        ("cpus = 2\n", "", "cpus isn't available for an iOS simulator: its recipe has only [source] simulator and device"),
        ("memory = \"4GB\"\n", "", "memory isn't available for an iOS simulator: its recipe has only [source] simulator and device"),
        ("disk = \"32GB\"\n", "", "disk isn't available for an iOS simulator: its recipe has only [source] simulator and device"),
        ("", "sha256 = \"\(String(repeating: "a", count: 64))\"\n", "sha256 isn't available for an iOS simulator: its recipe has only [source] simulator and device"),
        (
            "", "[[provision]]\ntype = \"shell\"\ninline = \"true\"\n",
            "[[provision]] isn't available for an iOS simulator: its recipe has only [source] simulator and device (set up each run instead: hobo start <name> --ephemeral, then hobo app install and hobo exec in it)"
        ),
        ("", "[security]\nsip = false\n", "[security] is for macOS guests only; this recipe's [source] isn't an IPSW"),
        ("", "[gui_testing]\nenabled = true\n", "[gui_testing] is for macOS guests only; this recipe's [source] isn't an IPSW"),
        ("", "[windows]\nresizable_display = true\n", "[windows] is for Windows guests only; this recipe's [source] isn't an ISO"),
    ])
    func aSimulatorRecipeHasOnlyItsSource(before: String, after: String, message: String) {
        let toml = "\(before)[source]\nsimulator = \"iOS 27.2\"\ndevice = \"iPhone 17\"\n\(after)"
        #expect { try Recipe.parse(toml, directory: directory) } throws: { "\($0)" == message }
    }

    @Test(arguments: [
        ("simulator = \"iOS 27.2\"\n", "[source] simulator needs a device, e.g. device = \"iPhone 17\" (hobo images --os ios lists them)"),
        ("simulator = \"iOS 27.2\"\ndevice = \"\"\n", "[source] simulator needs a device, e.g. device = \"iPhone 17\" (hobo images --os ios lists them)"),
        (
            "simulator = \"27.2\"\ndevice = \"iPhone 17\"\n",
            "[source] simulator = \"27.2\": expected an iOS runtime such as \"iOS 27.2\" (hobo images --os ios lists them)"
        ),
        (
            "simulator = \"watchOS 13.2\"\ndevice = \"Apple Watch\"\n",
            "[source] simulator = \"watchOS 13.2\": expected an iOS runtime such as \"iOS 27.2\" (hobo images --os ios lists them)"
        ),
        ("ipsw = \"latest\"\ndevice = \"iPhone 17\"\n", "[source] device goes with simulator or android, for an iOS simulator or an Android emulator"),
        (
            "ipsw = \"latest\"\nsimulator = \"iOS 27.2\"\ndevice = \"iPhone 17\"\n",
            "[source] needs exactly one of ipsw (a macOS guest), image (a Linux cloud image), iso (a Windows installer), simulator (an iOS simulator) or android (an Android emulator)"
        ),
    ])
    func aBadSimulatorSourceIsRefused(source: String, message: String) {
        #expect { try Recipe.parse("[source]\n\(source)", directory: directory) } throws: { "\($0)" == message }
    }

    @Test func initsRecipeParsesBackToWhatItWasGiven() throws {
        let text = RecipeDraft(source: .simulator(runtime: "iOS 27.2", device: "iPad mini (A20 Pro)")).text()
        #expect(try Recipe.parse(text, directory: directory).source == .simulator(runtime: "iOS 27.2", device: "iPad mini (A20 Pro)"))
    }
}

@Suite struct SimulatorCatalogTests {
    let catalog: SimulatorCatalog

    init() throws { catalog = try SimulatorCatalog.parse(runtimesJSON) }

    @Test func listsUsableIOSRuntimesNewestFirstTheGeneralBuildAhead() {
        #expect(catalog.runtimes.map(\.identifier) == [
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4",
            "com.apple.CoreSimulator.SimRuntime.iOS-26-4",
        ])
        #expect(catalog.perVersion.map(\.build) == ["24B8117", "23E100"])
    }

    @Test func ordersVersionsByNumberNotText() throws {
        let json = Data("""
            {"runtimes": [
              {"name": "iOS 27.2", "version": "27.2", "buildversion": "a", "identifier": "i-27-2", "platform": "iOS", "isAvailable": true},
              {"name": "iOS 27.10", "version": "27.10", "buildversion": "b", "identifier": "i-27-10", "platform": "iOS", "isAvailable": true}
            ]}
            """.utf8)
        #expect(try SimulatorCatalog.parse(json).newest().version == "27.10")
    }

    @Test func aRecipesRuntimeIsFoundByNameOrVersion() throws {
        #expect(try catalog.runtime(named: "iOS 27.2").build == "24B8117")
        #expect(try catalog.runtime(named: "26.4").name == "iOS 26.4")
        #expect(try catalog.newest().versionAndBuild == "27.2 (24B8117)")
    }

    @Test func aRuntimeThatIsntInstalledSaysWhatIsAndHowToGetIt() {
        #expect { try catalog.runtime(named: "iOS 28.0") } throws: {
            "\($0)" == "no iOS simulator runtime \"iOS 28.0\" is installed; Xcode has iOS 27.2, iOS 26.4 "
                + "(xcodebuild -downloadPlatform iOS installs the newest, and Xcode's Settings > Components has the others)"
        }
        #expect { try SimulatorCatalog(runtimes: []).runtime(named: "iOS 27.2") } throws: { $0 as? SimulatorError == .noRuntimes }
        #expect { try SimulatorCatalog(runtimes: []).newest() } throws: { $0 as? SimulatorError == .noRuntimes }
    }

    @Test func aDeviceTypeIsFoundWhateverItsCase() throws {
        let runtime = try catalog.newest()
        #expect(try runtime.deviceType(named: "iphone 17").identifier == "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
        #expect { try runtime.deviceType(named: "iPhone 3G") } throws: {
            "\($0)" == "iOS 27.2 has no device type \"iPhone 3G\"; it has iPhone 18 Pro, iPhone 17e, iPhone 17, iPhone 16, … (hobo images --os ios lists them all)"
        }
    }

    @Test func theDefaultDeviceIsTheNewestPlainIPhone() throws {
        #expect(try catalog.newest().defaultDeviceType?.name == "iPhone 17")
        let pads = SimulatorCatalog.Runtime(name: "iOS 27.2", version: "27.2", build: "x", identifier: "i", deviceTypes: [
            .init(name: "iPad mini (A20 Pro)", identifier: "pad", productFamily: "iPad"),
        ])
        #expect(pads.defaultDeviceType?.name == "iPad mini (A20 Pro)")
        #expect(catalog.runtimes[1].defaultDeviceType == nil)
    }
}

@Suite struct SimctlTests {
    let fake = FakeSimctl()
    let set = FileManager.default.temporaryDirectory.appending(path: "hobo-set-\(UUID().uuidString)", directoryHint: .isDirectory)
    let udid = "77B51B48-E89F-44EA-A7BE-DA2A443CE355"

    private func cleanUp() { try? FileManager.default.removeItem(at: set) }

    @Test func everyDeviceCommandNamesTheDeviceSet() throws {
        defer { cleanUp() }
        try fake.simctl.boot(udid, in: set)
        #expect(fake.calls.withLock { $0 } == [["--set", set.path, "bootstatus", udid, "-b"]])
        #expect(Simctl.arguments(set: set, ["spawn", udid, "log"]) == ["simctl", "--set", set.path, "spawn", udid, "log"])
    }

    @Test func createMakesTheSetAndReturnsTheNewDevicesUDID() throws {
        defer { cleanUp() }
        fake.answer.withLock { $0 = { [udid] _ in FakeSimctl.text("\(udid)\n") } }
        #expect(try fake.simctl.create(in: set, name: "iPhone 17", deviceType: "type", runtime: "runtime") == udid)
        #expect(FileManager.default.fileExists(atPath: set.path))
        #expect(fake.commands == [["create", "iPhone 17", "type", "runtime"]])
    }

    @Test func aFailureCarriesSimctlsOwnMessage() {
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 164, stderr: "Unable to boot device\n") } }
        #expect { try fake.simctl.boot(udid, in: set) } throws: {
            "\($0)" == "booting the simulator failed (simctl exited 164): Unable to boot device"
        }
        fake.answer.withLock { $0 = { _ in FakeSimctl.text("not a UDID") } }
        #expect(throws: SimulatorError.self) { try fake.simctl.create(in: set, name: "n", deviceType: "t", runtime: "r") }
        cleanUp()
    }

    @Test func aDeviceTheSetLacksSaysSoInHobosWords() {
        fake.answer.withLock { $0 = { [udid] _ in Simctl.Output(status: 148, stderr: "Invalid device: \(udid)\n") } }
        let missing = SimulatorError.missingDevice(udid, set: set.path)
        #expect(throws: missing) { try fake.simctl.boot(udid, in: set) }
        #expect(throws: missing) { try fake.simctl.shutdown(udid, in: set) }
        #expect(throws: missing) { try fake.simctl.install(URL(filePath: "/a/App.app"), on: udid, in: set) }
        #expect(throws: missing) { try fake.simctl.terminate("com.example.App", on: udid, in: set) }
        #expect("\(missing)" == "the simulator's device \(udid) is missing from \(set.path); delete the simulator and create it again")
        // The shutdown asks for no state of a device that isn't there.
        #expect(!fake.commands.contains { $0.first == "list" })
    }

    @Test func anInvalidDeviceThatIsntTheOneNamedIsAnOrdinaryFailure() {
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 148, stderr: "Invalid device: 00000000-0000-0000-0000-000000000000\n") } }
        #expect { try fake.simctl.boot(udid, in: set) } throws: {
            if case .failed = $0 as? SimulatorError { true } else { false }
        }
    }

    private func listing(_ state: String) -> Simctl.Output {
        FakeSimctl.text(#"{"devices": {"runtime": [{"udid": "\#(udid)", "state": "\#(state)", "name": "iPhone 17"}], "other": []}}"#)
    }

    @Test func readsADevicesState() throws {
        for (text, state) in [("Booted", Simctl.State.booted), ("Shutdown", .shutdown), ("Shutting Down", .shuttingDown), ("Creating", .other)] {
            fake.answer.withLock { $0 = { [listing] _ in listing(text) } }
            #expect(try fake.simctl.state(of: udid, in: set) == state)
        }
        #expect(try fake.simctl.state(of: "another", in: set) == nil)
    }

    @Test func shuttingDownADeviceThatIsOffIsFine() throws {
        fake.answer.withLock { $0 = { [listing] command in
            command.first == "shutdown" ? Simctl.Output(status: 149, stderr: "Unable to shutdown device in current state: Shutdown") : listing("Shutdown")
        } }
        try fake.simctl.shutdown(udid, in: set)
        fake.answer.withLock { $0 = { [listing] command in
            command.first == "shutdown" ? Simctl.Output(status: 1, stderr: "the service is gone") : listing("Booted")
        } }
        #expect { try fake.simctl.shutdown(udid, in: set) } throws: {
            "\($0)" == "shutting the simulator down failed (simctl exited 1): the service is gone"
        }
    }

    @Test func launchSetsTheAppsEnvironmentAndReadsItsProcessID() throws {
        fake.answer.withLock { $0 = { _ in FakeSimctl.text("com.example.App: 4242\n") } }
        let pid = try fake.simctl.launch(
            "com.example.App", arguments: ["--flag", "x"], environment: ["GREETING": "hi"], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set
        )
        #expect(pid == 4242)
        #expect(fake.commands == [["launch", "--terminate-running-process", "--stdout=/tmp/o", "--stderr=/tmp/e", udid, "com.example.App", "--flag", "x"]])
        #expect(fake.environments.withLock { $0 } == [["SIMCTL_CHILD_GREETING": "hi"]])
        fake.answer.withLock { $0 = { _ in FakeSimctl.text("no pid here") } }
        #expect(throws: SimulatorError.self) {
            try fake.simctl.launch("com.example.App", arguments: [], environment: [:], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set)
        }
    }

    /// The first launch after an app's first install on a device finds no process; one a moment
    /// later works. Any other failure is the launch's own, at once.
    @Test func launchRetriesAnAppThatIsntLaunchableYet() throws {
        let notYet = Simctl.Output(
            status: 3, stderr: "Application launch for 'com.example.App' did not return a process handle nor launch error.\nNo such process"
        )
        let tries = Mutex(0)
        fake.answer.withLock { $0 = { _ in tries.withLock { $0 += 1; return $0 } < 3 ? notYet : FakeSimctl.text("com.example.App: 4242\n") } }
        #expect(try fake.simctl.launch("com.example.App", arguments: [], environment: [:], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set) == 4242)
        #expect(tries.withLock { $0 } == 3)
        // An app that exits at once can fail this way having run, so each try starts its output afresh.
        tries.withLock { $0 = 0 }
        var cleared: [Int] = []
        _ = try fake.simctl.launch("com.example.App", arguments: [], environment: [:], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set) {
            cleared.append(tries.withLock { $0 })
        }
        #expect(cleared == [0, 1, 2], "before every try")
        fake.calls.withLock { $0 = [] }
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 4, stderr: "The request to open \"com.example.App\" failed.") } }
        #expect(throws: SimulatorError.self) {
            try fake.simctl.launch("com.example.App", arguments: [], environment: [:], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set)
        }
        #expect(fake.calls.withLock { $0.count } == 1)
    }

    /// An app that exits at once can be gone before `simctl` reports its launch, which it then
    /// calls a failure (#118). It ran, so it isn't launched again.
    @Test func launchTellsAnAppThatAlreadyEndedFromAFailure() {
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 3, stderr: """
            An error was encountered processing the command (domain=FBSOpenApplicationServiceErrorDomain, code=3):
            Simulator device failed to launch com.example.App.
            The process did launch, but has since exited or crashed.
            """) } }
        #expect(throws: SimulatorError.endedAtLaunch("com.example.App")) {
            try fake.simctl.launch("com.example.App", arguments: [], environment: [:], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set)
        }
        #expect(fake.calls.withLock { $0.count } == 1)
        // The same end reported as a failed launch, which is also what an app that can't run gets:
        // only output shows that it ran.
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 3, stderr: "Underlying error:\n\tProcess failed to launch.") } }
        for ran in [true, false] {
            #expect {
                try fake.simctl.launch(
                    "com.example.App", arguments: [], environment: [:], stdout: "/tmp/o", stderr: "/tmp/e", on: udid, in: set, hasOutput: { ran }
                )
            } throws: {
                ($0 as? SimulatorError == .endedAtLaunch("com.example.App")) == ran
            }
        }
    }

    @Test func terminateTellsAnAppThatWasntRunningFromAFailure() throws {
        #expect(try fake.simctl.terminate("com.example.App", on: udid, in: set))
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 3, stderr: "failed to terminate com.example.App.\nfound nothing to terminate") } }
        #expect(try !fake.simctl.terminate("com.example.App", on: udid, in: set))
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 1, stderr: "Invalid device") } }
        #expect(throws: SimulatorError.self) { try fake.simctl.terminate("com.example.App", on: udid, in: set) }
    }

    @Test func retiringADeviceSetShutsDownWhatIsBootedAndLeavesAVMsBundleAlone() throws {
        defer { cleanUp() }
        fake.simctl.retire(deviceSet: set)
        #expect(fake.calls.withLock { $0 }.isEmpty, "a bundle with no device set is a VM's")
        try FileManager.default.createDirectory(at: set.appending(path: udid), withIntermediateDirectories: true)
        fake.simctl.retire(deviceSet: set)
        #expect(fake.calls.withLock { $0 } == [["--set", set.path, "shutdown", "all"]])
    }
}

@Suite struct SimulatorAppTests {
    @Test(arguments: ["com.example.MyApp", "app.hobo-probe.x1"])
    func acceptsABundleID(id: String) throws { try GuestApp.validate(bundleID: id, for: .iOS) }

    @Test(arguments: ["", "../escape", "com example", ".hidden", "com/example"])
    func refusesWhatIsntABundleID(id: String) {
        #expect { try GuestApp.validate(bundleID: id, for: .iOS) } throws: { $0 as? GuestAppError == .invalidBundleID(id) }
    }

    @Test func parsesEnvironmentAssignments() throws {
        #expect(try GuestApp.environment(parsing: ["A=1", "URL=http://127.0.0.1:8080/?a=b", "EMPTY="]) == ["A": "1", "URL": "http://127.0.0.1:8080/?a=b", "EMPTY": ""])
        for bad in ["NOVALUE", "=value"] {
            #expect { try GuestApp.environment(parsing: [bad]) } throws: { "\($0)" == "--env takes KEY=value, not \"\(bad)\"" }
        }
    }

    @Test func installTakesAnAppBundleAndMakesItsPathAbsolute() throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work.appending(path: "Build/My.app"), withIntermediateDirectories: true)
        try Data().write(to: work.appending(path: "Build/My.app/Info.plist"))
        try FileManager.default.createDirectory(at: work.appending(path: "Empty.app"), withIntermediateDirectories: true)
        #expect(try GuestApp.install("Build/My.app", for: .iOS, currentDirectory: work) == .install(path: work.appending(path: "Build/My.app").path))
        for bad in ["Empty.app", "Build", "Missing.app"] {
            #expect { try GuestApp.install(bad, for: .iOS, currentDirectory: work) } throws: { $0 as? GuestAppError == .notAnApp(bad) }
        }
    }

    @Test func aLaunchsOutputIsInTheDevicesOwnFilesystem() {
        let device = SimulatorDevice(udid: "UDID", set: "0000abcd", device: "iPhone 17", deviceType: "t", runtime: "r")
        let output = GuestApp.Output(bundleID: "com.example.App", device: device, deviceSet: URL(filePath: "/vms/a.hobovm/devices"))
        #expect(output.stdoutInDevice == "/tmp/hobo-app/com.example.App.stdout")
        #expect(output.stderr.path == "/vms/a.hobovm/devices/UDID/data/tmp/hobo-app/com.example.App.stderr")
    }
}

@Suite struct GuestKindTests {
    let simulator = VMConfig(
        os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: "27.2 (24B8117)", created: Date(timeIntervalSince1970: 1_800_000_000),
        recipeSHA256: "a", sourceSHA256: "", simulator: SimulatorDevice(udid: "U", set: "0000abcd", device: "iPhone 17", deviceType: "t", runtime: "r")
    )
    let vm = VMConfig(
        os: .linux, cpus: 4, memory: 4 << 30, disk: 32 << 30, macAddress: "5a:00:00:00:00:01", guestOSVersion: "Ubuntu 26.04",
        created: Date(timeIntervalSince1970: 1_800_000_000), recipeSHA256: "a", sourceSHA256: "b"
    )

    @Test func aVMOnlyCommandRefusesASimulatorWithOneError() throws {
        try vm.require(.suspend, name: "dev")
        #expect { try simulator.require(.snapshots, name: "iphone") } throws: {
            "\($0)" == "hobo snapshot isn't available for an iOS simulator, which iphone is"
        }
        #expect { try simulator.require(.ip, name: "iphone") } throws: {
            "\($0)" == "hobo ip isn't available for an iOS simulator, which iphone is (it shares this Mac's network, so it reaches a server on 127.0.0.1 as it is)"
        }
    }

    @Test func aSimulatorOnlyCommandRefusesAVM() throws {
        try simulator.require(.apps, name: "iphone")
        #expect { try vm.require(.apps, name: "dev") } throws: {
            "\($0)" == "hobo app is for iOS simulators and Android emulators, and dev is a linux VM (hobo cp and hobo exec install and run apps there)"
        }
    }

    @Test func aSimulatorsConfigKeepsItsDeviceAndAVMsHasNone() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "hobo-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try simulator.write(to: file)
        #expect(try VMConfig.load(from: file) == simulator)
        try vm.write(to: file)
        let loaded = try VMConfig.load(from: file)
        #expect(loaded.simulator == nil && loaded.osDescription == "Ubuntu 26.04")
    }
}

/// The store's part in a simulator's life: its device set lives beside the bundles and never
/// moves, and goes with its bundle, shut down first.
@Suite struct SimulatorStoreTests {
    let launchctl = FakeLaunchctl()
    let fake = FakeSimctl()
    let store: VMStore
    let udid = "77B51B48-E89F-44EA-A7BE-DA2A443CE355"
    let config = VMConfig(
        os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: "27.2 (24B8117)", created: Date(timeIntervalSince1970: 1_800_000_000),
        recipeSHA256: String(repeating: "a", count: 64), sourceSHA256: "",
        simulator: SimulatorDevice(udid: "77B51B48-E89F-44EA-A7BE-DA2A443CE355", set: "", device: "iPhone 17", deviceType: "t", runtime: "r")
    )

    init() {
        let temp = FileManager.default.temporaryDirectory
        store = VMStore(
            directory: temp.appending(path: "hobo-vms-\(UUID().uuidString)"),
            home: HoboHome(root: temp.appending(path: "hobo-home-\(UUID().uuidString)")),
            launchd: launchctl.launchd, simctl: fake.simctl
        )
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: store.home.root)
    }

    /// A device set with a device's directory in it, as `simctl create` leaves one.
    private func deviceSet() throws -> String {
        let id = try store.makeSimulatorSet()
        try FileManager.default.createDirectory(at: store.simulatorSet(id).appending(path: udid), withIntermediateDirectories: true)
        return id
    }

    /// A finished simulator called `name`, with its device set.
    private func made(_ name: String, ephemeral: Bool = false) throws -> VMStore.VM {
        _ = try store.beginCreate(name)
        var config = config
        config.simulator?.set = try deviceSet()
        config.ephemeral = ephemeral
        try store.finishCreate(name, config: config, recipe: Data())
        return try store.find(name)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aSimulatorsDeviceSetLivesBesideTheBundlesAndIsntAVM() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        let set = try #require(vm.config?.simulator?.set)
        #expect(set.wholeMatch(of: /[0-9a-f]{8}/) != nil)
        #expect(vm.simulatorSet?.path == store.directory.appending(path: ".simulators/\(set)").path)
        #expect(store.list().map(\.name) == ["iphone"])
        #expect(throws: GuestKindError.unavailable(.suspend, name: "iphone", os: .iOS)) { try vm.require(.suspend) }
    }

    @Test func eachDeviceSetGetsItsOwnDirectory() throws {
        defer { cleanUp() }
        let ids = try (0..<20).map { _ in try store.makeSimulatorSet() }
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { exists(store.simulatorSet($0)) })
    }

    @Test func aSimulatorsDiskUseCountsItsDeviceSet() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        let empty = vm.allocatedBytes
        try Data(count: 1 << 20).write(to: try #require(vm.simulatorSet).appending(path: "\(udid)/disk"))
        #expect(try store.find("iphone").allocatedBytes >= empty + (1 << 20))
    }

    /// A device writes to the path it was booted at on every boot, so a rename moves only the bundle.
    @Test func renamingASimulatorLeavesItsDeviceSetWhereItIs() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        try store.rename("iphone", to: "phone")
        let renamed = try store.find("phone")
        #expect(renamed.simulatorSet == vm.simulatorSet)
        #expect(exists(try #require(renamed.simulatorSet).appending(path: udid)))
        #expect(fake.commands.isEmpty)
    }

    @Test func aClonesCopyRecordsTheNewDeviceAndNoMAC() throws {
        defer { cleanUp() }
        let source = try made("iphone")
        var made = config.simulator!
        let clone = try store.clone("iphone", to: "run", ephemeral: true, macAddress: "5a:00:00:00:00:02", log: { _ in }) { _, _, config in
            made.udid = "NEW"
            made.set = try deviceSet()
            config.simulator = made
        }
        #expect(clone.config?.simulator == made && clone.simulatorSet != source.simulatorSet)
        #expect(clone.config?.macAddress == "" && clone.config?.ephemeral == true)
        #expect(try store.find("iphone").config?.simulator == source.config?.simulator)
        #expect(fake.commands.isEmpty, "the source's device is left alone")
    }

    /// A simulator's clone takes nothing from it, so it needn't stop first; a VM's still must.
    @Test func aRunningSimulatorCanBeCloned() throws {
        defer { cleanUp() }
        _ = try made("iphone")
        launchctl.list = "PID\tStatus\tLabel\n4242\t0\t\(store.job(for: "iphone").label)\n"
        let clone = try store.clone("iphone", to: "run", ephemeral: false, macAddress: "", log: { _ in }) { _, _, config in
            config.simulator?.set = try deviceSet()
        }
        #expect(clone.config?.os == .iOS)
    }

    @Test func deletingASimulatorShutsDownAndDeletesItsDeviceSet() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        let set = try #require(vm.simulatorSet)
        try store.delete("iphone")
        #expect(fake.calls.withLock { $0 } == [["--set", set.path, "shutdown", "all"]])
        #expect(!exists(vm.bundle) && !exists(set))
    }

    /// Its process was killed, so the device may still be booted when the store finds it gone.
    @Test func anEphemeralSimulatorWithoutAProcessIsShutDownAndDeleted() throws {
        defer { cleanUp() }
        let vm = try made("run", ephemeral: true)
        let set = try #require(vm.simulatorSet)
        try Data().write(to: vm.bundle.appending(path: VMStore.startedMarker))
        #expect(throws: VMStoreError.notFound("run")) { try store.find("run") }
        #expect(fake.commands == [["shutdown", "all"]])
        #expect(!exists(vm.bundle) && !exists(set))
    }

    /// A build that stops before its config names its set: the set is found by being no one's.
    @Test func anAbandonedBuildShutsDownAndDeletesTheSetItMade() throws {
        defer { cleanUp() }
        _ = try store.beginCreate("half")
        let set = try deviceSet()
        try store.abandonCreate("half")
        #expect(fake.commands == [["shutdown", "all"]])
        #expect(!exists(store.simulatorSet(set)))
    }

    @Test func theSweepDeletesOnlyTheSetsNoBundleNames() throws {
        defer { cleanUp() }
        let kept = try made("iphone")
        let orphan = try deviceSet()
        store.sweepSimulatorSets()
        #expect(!exists(store.simulatorSet(orphan)))
        #expect(exists(try #require(kept.simulatorSet)))
        #expect(fake.calls.withLock { $0 } == [["--set", store.simulatorSet(orphan).path, "shutdown", "all"]])
    }

    /// A config hobo can't read may name a set, which must outlive it until it can be read.
    @Test func theSweepDeletesNothingWhileABundlesConfigIsUnreadable() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        let set = try #require(vm.simulatorSet)
        let orphan = try deviceSet()
        try Data("{".utf8).write(to: vm.bundle.appending(path: VMStore.configFile))
        store.sweepSimulatorSets()
        #expect(exists(store.simulatorSet(orphan)) && exists(set))
        #expect(fake.commands.isEmpty)
    }

    /// A build in progress has a set its config doesn't name yet; one whose builder died doesn't.
    @Test func theSweepWaitsForBuildsInProgress() throws {
        defer { cleanUp() }
        _ = try store.beginCreate("building")
        let set = try deviceSet()
        store.sweepSimulatorSets()
        #expect(exists(store.simulatorSet(set)))
        try "999999".write(to: store.bundle(for: "building").appending(path: VMStore.buildingMarker), atomically: true, encoding: .utf8)
        store.sweepSimulatorSets()
        #expect(!exists(store.simulatorSet(set)))
    }

    @Test func makingASimulatorBootsItOnceInASetOfItsOwnAndRecordsWhatItIs() throws {
        defer { cleanUp() }
        fake.answer.withLock { $0 = { [udid] command in
            switch command.first {
            case "list": Simctl.Output(status: 0, stdout: runtimesJSON)
            case "create": FakeSimctl.text(udid)
            default: Simctl.Output(status: 0)
            }
        } }
        let logged = Mutex<[String]>([])
        _ = try store.beginCreate("iphone")
        let config = try store.makeSimulator(
            runtime: "iOS 27.2", device: "iphone 17", recipeSHA256: "abc", log: { line in logged.withLock { $0.append(line) } }
        )
        #expect(fake.commands == [
            ["list", "runtimes", "-j"],
            ["create", "iPhone 17", "com.apple.CoreSimulator.SimDeviceType.iPhone-17", "com.apple.CoreSimulator.SimRuntime.iOS-27-2"],
            ["bootstatus", udid, "-b"],
            ["shutdown", udid],
        ])
        let device = try #require(config.simulator)
        #expect(fake.calls.withLock { $0[1] }.prefix(2) == ["--set", store.simulatorSet(device.set).path])
        #expect(config.os == .iOS && config.guestOSVersion == "27.2 (24B8117)" && config.recipeSHA256 == "abc")
        #expect(config.cpus == 0 && config.memory == 0 && config.disk == 0 && config.macAddress.isEmpty && config.sourceSHA256.isEmpty)
        #expect(device == SimulatorDevice(
            udid: udid, set: device.set, device: "iPhone 17", deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
        ))
        #expect(config.osDescription == "iOS 27.2 (24B8117), iPhone 17")
        #expect(logged.withLock { $0.first } == "Making an iPhone 17 simulator on iOS 27.2 (24B8117)")
    }

    /// An ephemeral clone pays its first boot's setup as it starts, rather than booting twice.
    @Test func aDeviceMadeWithoutItsFirstBootIsOnlyCreated() throws {
        defer { cleanUp() }
        fake.answer.withLock { $0 = { [udid] command in command.first == "create" ? FakeSimctl.text(udid) : Simctl.Output(status: 0) } }
        let device = try store.makeSimulatorDevice(deviceType: "t", name: "iPhone 17", runtime: "r", bootOnce: false, log: { _ in })
        #expect(fake.commands == [["create", "iPhone 17", "t", "r"]])
        #expect(device == SimulatorDevice(udid: udid, set: device.set, device: "iPhone 17", deviceType: "t", runtime: "r"))
    }

    @Test func aDeviceThatFailsToBeMadeTakesItsSetWithIt() throws {
        defer { cleanUp() }
        fake.answer.withLock { $0 = { [udid] command in
            switch command.first {
            case "create": FakeSimctl.text(udid)
            case "bootstatus": Simctl.Output(status: 1, stderr: "boot failed")
            default: Simctl.Output(status: 0)
            }
        } }
        #expect(throws: SimulatorError.self) {
            try store.makeSimulatorDevice(deviceType: "t", name: "iPhone 17", runtime: "r", bootOnce: true, log: { _ in })
        }
        let sets = try FileManager.default.contentsOfDirectory(atPath: store.directory.appending(path: VMStore.simulatorSets).path)
        #expect(sets.isEmpty)
    }

    @Test func aRuntimeOrDeviceXcodeLacksStopsTheBuildBeforeAnythingIsMade() throws {
        defer { cleanUp() }
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 0, stdout: runtimesJSON) } }
        #expect(throws: SimulatorError.self) { try store.makeSimulator(runtime: "iOS 28.0", device: "iPhone 17", recipeSHA256: "", log: { _ in }) }
        #expect(throws: SimulatorError.self) { try store.makeSimulator(runtime: "iOS 27.2", device: "iPhone 3G", recipeSHA256: "", log: { _ in }) }
        #expect(fake.commands.allSatisfy { $0 == ["list", "runtimes", "-j"] })
        #expect(!exists(store.directory.appending(path: VMStore.simulatorSets)))
    }
}
