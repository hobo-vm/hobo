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
            "[[provision]] isn't available for an iOS simulator: its recipe has only [source] simulator and device (prepare it with hobo app install and hobo exec, then clone it)"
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
        ("ipsw = \"latest\"\ndevice = \"iPhone 17\"\n", "[source] device goes with simulator, for an iOS simulator"),
        (
            "ipsw = \"latest\"\nsimulator = \"iOS 27.2\"\ndevice = \"iPhone 17\"\n",
            "[source] needs exactly one of ipsw (a macOS guest), image (a Linux cloud image), iso (a Windows installer) or simulator (an iOS simulator)"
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

    @Test func cloneGoesIntoTheOtherBundlesSetAndReturnsTheNewUDID() throws {
        defer { cleanUp() }
        let destination = set.appending(path: "clone/devices")
        fake.answer.withLock { $0 = { _ in FakeSimctl.text("11111111-2222-3333-4444-555555555555\n") } }
        #expect(try fake.simctl.clone(udid, from: set, to: destination, name: "iPhone 17") == "11111111-2222-3333-4444-555555555555")
        #expect(FileManager.default.fileExists(atPath: destination.path))
        #expect(fake.calls.withLock { $0 } == [["--set", set.path, "clone", udid, "iPhone 17", destination.path]])
    }

    @Test func aFailureCarriesSimctlsOwnMessage() {
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 164, stderr: "Invalid device: nope\n") } }
        #expect { try fake.simctl.boot("nope", in: set) } throws: {
            "\($0)" == "booting the simulator failed (simctl exited 164): Invalid device: nope"
        }
        fake.answer.withLock { $0 = { _ in FakeSimctl.text("not a UDID") } }
        #expect(throws: SimulatorError.self) { try fake.simctl.create(in: set, name: "n", deviceType: "t", runtime: "r") }
        cleanUp()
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

    @Test func makingASimulatorBootsItOnceAndRecordsWhatItIs() throws {
        defer { cleanUp() }
        fake.answer.withLock { $0 = { [udid, listing] command in
            switch command.first {
            case "list": command.contains("runtimes") ? Simctl.Output(status: 0, stdout: runtimesJSON) : listing("Shutdown")
            case "create": FakeSimctl.text(udid)
            default: Simctl.Output(status: 0)
            }
        } }
        let logged = Mutex<[String]>([])
        let config = try fake.simctl.makeSimulator(
            runtime: "iOS 27.2", device: "iphone 17", in: set, recipeSHA256: "abc", log: { line in logged.withLock { $0.append(line) } }
        )
        #expect(fake.commands == [
            ["list", "runtimes", "-j"],
            ["create", "iPhone 17", "com.apple.CoreSimulator.SimDeviceType.iPhone-17", "com.apple.CoreSimulator.SimRuntime.iOS-27-2"],
            ["bootstatus", udid, "-b"],
            ["shutdown", udid],
        ])
        #expect(fake.calls.withLock { $0[1] }.prefix(2) == ["--set", set.appending(path: "devices", directoryHint: .isDirectory).path])
        #expect(config.os == .iOS && config.guestOSVersion == "27.2 (24B8117)" && config.recipeSHA256 == "abc")
        #expect(config.cpus == 0 && config.memory == 0 && config.disk == 0 && config.macAddress.isEmpty && config.sourceSHA256.isEmpty)
        #expect(config.simulator == SimulatorDevice(
            udid: udid, device: "iPhone 17", deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
        ))
        #expect(config.osDescription == "iOS 27.2 (24B8117), iPhone 17")
        #expect(logged.withLock { $0.first } == "Making an iPhone 17 simulator on iOS 27.2 (24B8117)")
    }

    @Test func aRuntimeOrDeviceXcodeLacksStopsTheBuildBeforeAnythingIsMade() {
        fake.answer.withLock { $0 = { _ in Simctl.Output(status: 0, stdout: runtimesJSON) } }
        #expect(throws: SimulatorError.self) { try fake.simctl.makeSimulator(runtime: "iOS 28.0", device: "iPhone 17", in: set, recipeSHA256: "", log: { _ in }) }
        #expect(throws: SimulatorError.self) { try fake.simctl.makeSimulator(runtime: "iOS 27.2", device: "iPhone 3G", in: set, recipeSHA256: "", log: { _ in }) }
        #expect(fake.commands.allSatisfy { $0 == ["list", "runtimes", "-j"] })
        #expect(!FileManager.default.fileExists(atPath: set.path))
    }
}

@Suite struct SimulatorAppTests {
    @Test(arguments: ["com.example.MyApp", "app.hobo-probe.x1"])
    func acceptsABundleID(id: String) throws { try SimulatorApp.validate(bundleID: id) }

    @Test(arguments: ["", "../escape", "com example", ".hidden", "com/example"])
    func refusesWhatIsntABundleID(id: String) {
        #expect { try SimulatorApp.validate(bundleID: id) } throws: { $0 as? SimulatorAppError == .invalidBundleID(id) }
    }

    @Test func parsesEnvironmentAssignments() throws {
        #expect(try SimulatorApp.environment(parsing: ["A=1", "URL=http://127.0.0.1:8080/?a=b", "EMPTY="]) == ["A": "1", "URL": "http://127.0.0.1:8080/?a=b", "EMPTY": ""])
        for bad in ["NOVALUE", "=value"] {
            #expect { try SimulatorApp.environment(parsing: [bad]) } throws: { "\($0)" == "--env takes KEY=value, not \"\(bad)\"" }
        }
    }

    @Test func installTakesAnAppBundleAndMakesItsPathAbsolute() throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "hobo-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work.appending(path: "Build/My.app"), withIntermediateDirectories: true)
        try Data().write(to: work.appending(path: "Build/My.app/Info.plist"))
        try FileManager.default.createDirectory(at: work.appending(path: "Empty.app"), withIntermediateDirectories: true)
        #expect(try SimulatorApp.install("Build/My.app", currentDirectory: work) == .install(path: work.appending(path: "Build/My.app").path))
        for bad in ["Empty.app", "Build", "Missing.app"] {
            #expect { try SimulatorApp.install(bad, currentDirectory: work) } throws: { $0 as? SimulatorAppError == .notAnApp(bad) }
        }
    }

    @Test func aLaunchsOutputIsInTheDevicesOwnFilesystem() {
        let device = SimulatorDevice(udid: "UDID", device: "iPhone 17", deviceType: "t", runtime: "r")
        let output = SimulatorApp.Output(bundleID: "com.example.App", device: device, deviceSet: URL(filePath: "/vms/a.hobovm/devices"))
        #expect(output.stdoutInDevice == "/tmp/hobo-app/com.example.App.stdout")
        #expect(output.stderr.path == "/vms/a.hobovm/devices/UDID/data/tmp/hobo-app/com.example.App.stderr")
    }
}

@Suite struct GuestKindTests {
    let simulator = VMConfig(
        os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: "27.2 (24B8117)", created: Date(timeIntervalSince1970: 1_800_000_000),
        recipeSHA256: "a", sourceSHA256: "", simulator: SimulatorDevice(udid: "U", device: "iPhone 17", deviceType: "t", runtime: "r")
    )
    let vm = VMConfig(
        os: .linux, cpus: 4, memory: 4 << 30, disk: 32 << 30, macAddress: "5a:00:00:00:00:01", guestOSVersion: "Ubuntu 26.04",
        created: Date(timeIntervalSince1970: 1_800_000_000), recipeSHA256: "a", sourceSHA256: "b"
    )

    @Test func aVMOnlyCommandRefusesASimulatorWithOneError() throws {
        try vm.requireVM(for: .suspend, name: "dev")
        #expect { try simulator.requireVM(for: .window, name: "iphone") } throws: {
            "\($0)" == "A window (hobo view, start --gui) isn't available for an iOS simulator, which iphone is"
        }
        #expect { try simulator.requireVM(for: .ip, name: "iphone") } throws: {
            "\($0)" == "hobo ip isn't available for an iOS simulator, which iphone is (it shares this Mac's network, so it reaches a server on 127.0.0.1 as it is)"
        }
        #expect { try simulator.requireVM(for: .ui, name: "iphone") } throws: {
            "\($0)" == "hobo ui isn't available for an iOS simulator, which iphone is (hobo-vm/hobo#61 tracks it)"
        }
    }

    @Test func aSimulatorOnlyCommandRefusesAVM() throws {
        #expect(try simulator.requireSimulator(for: "hobo app", name: "iphone").udid == "U")
        #expect { try vm.requireSimulator(for: "hobo app", name: "dev") } throws: {
            "\($0)" == "hobo app is for iOS simulators, and dev is a linux VM (hobo cp and hobo exec install and run apps there)"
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

/// The store's part in a simulator's life: its bundle holds a device set, which `simctl` must be
/// told about before the bundle goes.
@Suite struct SimulatorStoreTests {
    let launchctl = FakeLaunchctl()
    let fake = FakeSimctl()
    let store: VMStore
    let config = VMConfig(
        os: .iOS, cpus: 0, memory: 0, disk: 0, macAddress: "", guestOSVersion: "27.2 (24B8117)", created: Date(timeIntervalSince1970: 1_800_000_000),
        recipeSHA256: String(repeating: "a", count: 64), sourceSHA256: "",
        simulator: SimulatorDevice(udid: "77B51B48-E89F-44EA-A7BE-DA2A443CE355", device: "iPhone 17", deviceType: "t", runtime: "r")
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

    /// A finished simulator called `name`, with its device's directory in its device set.
    private func made(_ name: String, ephemeral: Bool = false) throws -> VMStore.VM {
        let bundle = try store.beginCreate(name)
        let device = bundle.appending(path: "devices/\(config.simulator!.udid)")
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: true)
        var config = config
        config.ephemeral = ephemeral
        try store.finishCreate(name, config: config, recipe: Data())
        return try store.find(name)
    }

    @Test func aSimulatorIsListedLikeAVMWithItsDeviceSetInItsBundle() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        #expect(vm.config == config)
        #expect(vm.simulatorDevices.path == vm.bundle.appending(path: "devices").path)
        #expect(throws: GuestKindError.notForSimulator(.suspend, name: "iphone")) { try vm.requireVM(for: .suspend) }
    }

    @Test func aCloneTakesTheUDIDItsCopyGivesItAndNoMAC() throws {
        defer { cleanUp() }
        _ = try made("iphone")
        let clone = try store.clone("iphone", to: "run", ephemeral: true, macAddress: "5a:00:00:00:00:02", log: { _ in }) { _, _, config in
            config.simulator?.udid = "NEW"
        }
        #expect(clone.config?.simulator?.udid == "NEW" && clone.config?.simulator?.device == "iPhone 17")
        #expect(clone.config?.macAddress == "" && clone.config?.ephemeral == true)
        #expect(try store.find("iphone").config?.simulator?.udid == config.simulator?.udid)
    }

    /// A simulator whose process was killed may still be booted, which neither a move nor `simctl clone` survives.
    @Test func renamingOrCloningASimulatorShutsItsDeviceDownFirst() throws {
        defer { cleanUp() }
        _ = try made("iphone")
        _ = try store.clone("iphone", to: "copy", ephemeral: false, macAddress: "", log: { _ in }) { _, _, _ in }
        #expect(fake.commands == [["shutdown", "all"]])
        try store.rename("iphone", to: "phone")
        #expect(fake.commands == [["shutdown", "all"], ["shutdown", "all"]])
        #expect(try store.find("phone").config?.simulator == config.simulator)
    }

    @Test func deletingASimulatorShutsItsDeviceDownFirst() throws {
        defer { cleanUp() }
        let vm = try made("iphone")
        try store.delete("iphone")
        #expect(fake.calls.withLock { $0 } == [["--set", vm.simulatorDevices.path, "shutdown", "all"]])
        #expect(!FileManager.default.fileExists(atPath: vm.bundle.path))
    }

    /// Its process was killed, so the device may still be booted when the store finds it gone.
    @Test func anEphemeralSimulatorWithoutAProcessIsShutDownAndDeleted() throws {
        defer { cleanUp() }
        let vm = try made("run", ephemeral: true)
        try Data().write(to: vm.bundle.appending(path: VMStore.startedMarker))
        #expect(throws: VMStoreError.notFound("run")) { try store.find("run") }
        #expect(fake.commands == [["shutdown", "all"]])
        #expect(!FileManager.default.fileExists(atPath: vm.bundle.path))
    }

    @Test func anAbandonedBuildShutsDownWhatItBooted() throws {
        defer { cleanUp() }
        let bundle = try store.beginCreate("half")
        try FileManager.default.createDirectory(at: bundle.appending(path: "devices"), withIntermediateDirectories: true)
        try store.abandonCreate("half")
        #expect(fake.commands == [["shutdown", "all"]])
    }
}
