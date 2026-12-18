import Foundation
import Testing
@testable import HoboCore

/// A folder for one test, gone when it ends.
private func withFolder<T>(_ body: (URL) throws -> T) throws -> T {
    let folder = FileManager.default.temporaryDirectory.appending(path: "hobo-android-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try body(folder)
}

private func touch(_ file: URL, _ text: String = "", executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
    if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
}

private func androidConfig(cpus: Int = 4, memory: UInt64 = 4 << 30) -> VMConfig {
    VMConfig(
        os: .android, cpus: cpus, memory: memory, disk: 8 << 30, macAddress: "", guestOSVersion: "16 (API 36)",
        created: Date(timeIntervalSince1970: 1_800_000_000), recipeSHA256: "a", sourceSHA256: "",
        android: AndroidDevice(apiLevel: "36", variant: "default", device: "Pixel 9")
    )
}

@Suite struct AndroidRecipeTests {
    private func parse(_ toml: String) throws -> Recipe { try Recipe.parse(toml, directory: URL(filePath: "/recipes")) }

    @Test func anAndroidSourceMakesAnEmulatorWithHardware() throws {
        let recipe = try parse("cpus = 2\nmemory = \"3GB\"\n[source]\nandroid = \"36\"\nvariant = \"default\"\ndevice = \"pixel 9\"\n")
        #expect(recipe.os == .android && recipe.source.isPinned && recipe.missingFiles().isEmpty)
        #expect(recipe.source == .android(AndroidDevice(apiLevel: "36", variant: "default", device: "Pixel 9")))
        #expect(recipe.cpus == 2 && recipe.memory.bytes == 3 << 30 && recipe.disk.bytes == 8 << 30)
        #expect(RecipeSummary(recipe, path: "Hobo.toml").source == "android-36 default, Pixel 9")
    }

    @Test func hardwareAndVariantHaveDefaults() throws {
        let recipe = try parse("[source]\nandroid = \"36.1\"\ndevice = \"Pixel Tablet\"\n")
        #expect(recipe.source == .android(AndroidDevice(apiLevel: "36.1", variant: "google_apis", device: "Pixel Tablet")))
        #expect(recipe.cpus == Recipe.defaultCPUs && recipe.memory.bytes == 4 << 30)
    }

    @Test(arguments: [
        ("android = \"36\"\n", "[source] android needs a device, e.g. device = \"Pixel 9\" (hobo images --os android lists them)"),
        ("android = \"../36\"\ndevice = \"Pixel 9\"\n", "[source] android = \"../36\": expected an API level such as \"36\" (hobo images --os android lists them)"),
        ("android = \"36\"\nvariant = \"../x\"\ndevice = \"Pixel 9\"\n", "[source] variant = \"../x\": expected a system image's kind: google_apis, google_apis_playstore or default"),
        ("android = \"36\"\ndevice = \"Nexus\"\n", "hobo has no Android device type \"Nexus\"; it has Pixel 9, Pixel 9a, Pixel 9 Pro, Pixel 9 Pro XL, Pixel 9 Pro Fold, Pixel Tablet"),
        ("simulator = \"iOS 27.2\"\ndevice = \"iPhone 17\"\nvariant = \"default\"\n", "[source] variant goes with android, for an Android emulator"),
        ("ipsw = \"latest\"\ndevice = \"Pixel 9\"\n", "[source] device goes with simulator or android, for an iOS simulator or an Android emulator"),
        ("android = \"36\"\ndevice = \"Pixel 9\"\nsha256 = \"\(String(repeating: "a", count: 64))\"\n", "sha256 isn't available for an Android emulator"),
        (
            "android = \"36\"\ndevice = \"Pixel 9\"\n[[provision]]\ntype = \"shell\"\ninline = \"true\"\n",
            "[[provision]] isn't available for an Android emulator (prepare it once instead: hobo start, hobo app install and hobo exec, hobo stop; its clones keep what they did)"
        ),
    ])
    func refusesABadSource(source: String, message: String) {
        #expect { try parse("[source]\n" + source) } throws: { "\($0)" == message }
    }

    @Test func twoSourcesAreRefused() {
        #expect(throws: RecipeError.sourceKind) { try parse("[source]\nandroid = \"36\"\nsimulator = \"iOS 27.2\"\ndevice = \"Pixel 9\"\n") }
    }

    @Test func theStarterRecipeParsesToWhatItWasWrittenFor() throws {
        let android = AndroidDevice(apiLevel: "36", variant: "default", device: "Pixel 9 Pro Fold")
        let recipe = try parse(RecipeDraft(source: .android(android)).text())
        #expect(recipe.source == .android(android) && recipe.disk == Recipe.defaultDisk(for: .android))
    }

    @Test func aConfigKeepsItsDeviceAndSaysWhatItIs() throws {
        let config = androidConfig()
        #expect(config.osDescription == "Android 16 (API 36), Pixel 9")
        #expect(try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(config)).android == config.android)
    }
}

@Suite struct AndroidSDKTests {
    /// An SDK with these images (`36/default`), and with the tools if `tools`.
    private func sdk(in folder: URL, images: [String], tools: Bool = true) throws -> AndroidSDK {
        for image in images {
            let parts = image.split(separator: "/")
            let directory = folder.appending(path: "system-images/android-\(parts[0])/\(parts[1])/arm64-v8a")
            try touch(directory.appending(path: "system.img"))
            try touch(directory.appending(path: "build.prop"), "a=b\nro.system.build.version.release=16\n")
        }
        let sdk = AndroidSDK(root: folder)
        if tools { for tool in [sdk.emulator, sdk.adb] { try touch(tool, executable: true) } }
        return sdk
    }

    @Test func theEnvironmentsSDKComesBeforeTheUsualPlaces() throws {
        try withFolder { folder in
            let home = folder.appending(path: "home"), named = folder.appending(path: "named")
            let usual = home.appending(path: "Library/Android/sdk")
            try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
            #expect(try AndroidSDK.find(environment: [:], home: home).root.path == usual.path)
            // One that isn't there is passed over, as an empty variable is.
            #expect(try AndroidSDK.find(environment: ["ANDROID_HOME": named.path, "ANDROID_SDK_ROOT": ""], home: home).root.path == usual.path)
            try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true)
            #expect(try AndroidSDK.find(environment: ["ANDROID_HOME": named.path], home: home).root.path == named.path)
        }
    }

    @Test func aJobIsToldWhereTheSDKIsAndNothingElse() {
        #expect(AndroidSDK.passedOn(from: ["ANDROID_HOME": "/sdk", "ANDROID_USER_HOME": "/keys", "ANDROID_SDK_ROOT": "", "PATH": "/bin"])
            == ["ANDROID_HOME": "/sdk", "ANDROID_USER_HOME": "/keys"])
    }

    @Test func imagesAreListedNewestFirst() throws {
        try withFolder { folder in
            let sdk = try sdk(in: folder, images: ["9/default", "36/google_apis_playstore", "36/default", "36/google_apis", "36.1/default"])
            // Another architecture's, and one only half there.
            try touch(folder.appending(path: "system-images/android-35/default/x86_64/system.img"))
            try touch(folder.appending(path: "system-images/android-34/default/arm64-v8a/package.xml"))
            #expect(sdk.images().map(\.name) == ["36.1 default", "36 google_apis", "36 default", "36 google_apis_playstore", "9 default"])
            #expect(sdk.images()[0].versionAndLevel == "16 (API 36.1)")
            #expect(try sdk.image(apiLevel: nil, variant: nil).name == "36.1 default")
            #expect(try sdk.image(apiLevel: "36", variant: nil).name == "36 google_apis")
            #expect(try sdk.image(apiLevel: nil, variant: "google_apis_playstore").name == "36 google_apis_playstore")
            #expect(throws: AndroidError.self) { try sdk.image(apiLevel: "35", variant: nil) }
            #expect(throws: AndroidError.self) { try sdk.image(apiLevel: "9", variant: "google_apis") }
        }
    }

    @Test func whatIsMissingIsNamedWithTheCommandThatInstallsIt() throws {
        try withFolder { folder in
            let device = AndroidDevice(apiLevel: "36", variant: "default", device: "Pixel 9")
            let bare = AndroidSDK(root: folder)
            #expect(throws: AndroidError.missingPackages(["emulator", "platform-tools", "system-images;android-36;default;arm64-v8a"], sdk: folder.path)) {
                try bare.requirePackages(for: device)
            }
            #expect { try bare.requirePackages(for: device) } throws: {
                "\($0)".contains("install with: sdkmanager --sdk_root=\(folder.path) emulator platform-tools 'system-images;android-36;default;arm64-v8a' (")
            }
            #expect(throws: AndroidError.noImages(sdk: folder.path)) { try bare.image(apiLevel: "36", variant: nil) }
            let whole = try sdk(in: folder, images: ["36/default"])
            #expect(try whole.requirePackages(for: device).versionAndLevel == "16 (API 36)")
        }
    }
}

@Suite struct AndroidAVDTests {
    private func ini(_ file: URL) throws -> [String: String] {
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false) }
        return Dictionary(uniqueKeysWithValues: lines.map { (String($0[0]), String($0[1])) })
    }

    @Test func settingsComeFromTheConfigAndWhereTheBundleIs() throws {
        try withFolder { folder in
            let bundle = folder.appending(path: "a.hobovm"), moved = folder.appending(path: "b.hobovm")
            let made = try AndroidAVD.make(in: bundle)
            try FileManager.default.moveItem(at: bundle, to: moved)
            let avd = try #require(AndroidAVD(in: moved))
            #expect(avd.id == made.id)
            let config = androidConfig(cpus: 2, memory: 3 << 30)
            try avd.write(config, android: try #require(config.android))
            #expect(try ini(avd.settings)["path"] == avd.device.path && avd.device.path.hasPrefix(moved.path))
            let settings = try ini(avd.device.appending(path: "config.ini"))
            #expect(settings["hw.cpu.ncore"] == "2" && settings["hw.ramSize"] == "3072" && settings["disk.dataPartition.size"] == "8192M")
            #expect(settings["image.sysdir.1"] == "system-images/android-36/default/arm64-v8a/")
            #expect(settings["hw.lcd.width"] == "1080" && settings["hw.lcd.height"] == "2424" && settings["PlayStore.enabled"] == "no")
        }
    }

    @Test func aBundleWithNoDeviceHasNone() throws {
        try withFolder { #expect(AndroidAVD(in: $0) == nil) }
    }

    /// Two devices by one ID could not be told apart once running, and a lock left by the source
    /// would keep the copy from starting.
    @Test func aCopyHasTheDisksUnderAnIDOfItsOwnAndNoLeftovers() throws {
        try withFolder { folder in
            let source = try AndroidAVD.make(in: folder.appending(path: "a.hobovm"))
            for name in ["userdata-qemu.img.qcow2", "config.ini", "multiinstance.lock", "hardware-qemu.ini", "emu-launch-params.txt"] {
                try touch(source.device.appending(path: name), name)
            }
            let copy = try source.copy(to: folder.appending(path: "b.hobovm"))
            #expect(copy.id != source.id && AndroidAVD(in: folder.appending(path: "b.hobovm")) == copy)
            #expect(try FileManager.default.contentsOfDirectory(atPath: copy.device.path).sorted() == ["config.ini", "userdata-qemu.img.qcow2"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: source.device.path).count == 5)
        }
    }

    @Test func theEmulatorRunsHeadlessAndSendsNothing() throws {
        try withFolder { folder in
            let avd = try AndroidAVD.make(in: folder)
            let arguments = avd.emulatorArguments(ports: AndroidPorts(console: 5700))
            #expect(Array(arguments.prefix(4)) == ["-avd", avd.id, "-ports", "5700,5701"])
            for option in ["-no-window", "-no-audio", "-no-metrics", "-no-snapshot"] { #expect(arguments.contains(option)) }
            #expect(!arguments.contains("-grpc"), "it listens on every interface")
            let process = AndroidProcess(pid: 1, arguments: ["qemu"] + arguments)
            #expect(process.isEmulator(of: avd.id) && !process.isServer(of: avd.id) && process.ports == AndroidPorts(console: 5700))
            let server = AndroidProcess(pid: 2, arguments: ["adb"] + Adb.serverArguments(ports: AndroidPorts(console: 5700), id: avd.id))
            #expect(server.isServer(of: avd.id) && !server.isEmulator(of: avd.id) && !server.isServer(of: "hobo-other"))
        }
    }

    /// What a killed hobo process leaves running is found by the device's ID, and only that.
    @Test func endingADeviceEndsItsProcessesAndNoOthers() throws {
        let ids = ["hobo-test-\(UUID().uuidString)", "hobo-test-\(UUID().uuidString)"]
        let processes = try ids.map { id in
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", "while :; do sleep 0.1; done", "emulator", "-avd", id]
            try process.run()
            return process
        }
        defer { for process in processes where process.isRunning { process.terminate() } }
        // Until a child has exec'd, its arguments are still this process's.
        let deadline = Date.now.addingTimeInterval(5)
        while !processes.allSatisfy({ AndroidProcess.commandLine(of: $0.processIdentifier)?.last.map(ids.contains) == true }), Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(AndroidProcess.running(ids[0]).map(\.pid) == [processes[0].processIdentifier])
        AndroidProcess.end(ids[0], gently: false)
        #expect(AndroidProcess.running(ids[0]).isEmpty)
        #expect(AndroidProcess.running(ids[1]).count == 1)
    }

    /// A process that has exited, a zombie or reaped, is gone at once: `end` asks after each one it
    /// ended, and mustn't wait out the time a live one may keep its arguments unreadable.
    @Test func aProcessThatHasExitedIsGoneAtOnce() throws {
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { argv.forEach { free($0) } }
        try #require(posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, nil) == 0)
        // Wait for it to exit without reaping it, so it stays a zombie.
        var info = siginfo_t()
        try #require(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == 0)
        let zombie = ContinuousClock().measure { #expect(AndroidProcess.commandLine(of: pid) == nil) }
        var status: Int32 = 0
        try #require(waitpid(pid, &status, 0) == pid)
        let reaped = ContinuousClock().measure { #expect(AndroidProcess.commandLine(of: pid) == nil) }
        #expect(zombie < .seconds(AndroidProcess.unreadableTime / 2) && reaped < .seconds(AndroidProcess.unreadableTime / 2))
    }
}

@Suite struct AdbTests {
    private func adb(_ answer: @escaping @Sendable ([String]) -> HostTool.Output) -> Adb {
        Adb(executable: URL(filePath: "/sdk/adb"), ports: AndroidPorts(console: 5704)) { arguments, _ in answer(arguments) }
    }

    @Test func everyCommandNamesItsOwnServerAndEmulator() {
        let adb = adb { _ in HostTool.Output(status: 0) }
        #expect(adb.arguments(["push", "a", "b"]) == ["-H", "127.0.0.1", "-P", "5706", "-s", "emulator-5704", "push", "a", "b"])
        #expect(adb.shell("ls") == ["-H", "127.0.0.1", "-P", "5706", "-s", "emulator-5704", "shell", "-T", "-n", "ls"])
        #expect(!adb.shell("tar", input: true).contains("-n"))
        #expect(adb.ports.address == "127.0.0.1:5705")
    }

    @Test func aFailureSaysWhatAdbOrAndroidSaid() {
        let loud = adb { _ in HostTool.Output(status: 1, stdout: Data("Performing Streamed Install\n".utf8), stderr: "adb: no such file\n") }
        #expect(throws: AndroidError.failed("installing a", 1, "adb: no such file")) { try loud.command(["install", "a"], what: "installing a") }
        let quiet = adb { _ in HostTool.Output(status: 1, stdout: Data("Failure [NOPE]\n".utf8)) }
        #expect(throws: AndroidError.failed("removing a", 1, "Failure [NOPE]")) { try quiet.shell("pm uninstall a", what: "removing a") }
    }

    @Test func androidHasBootedOnceItSaysSo() {
        #expect(adb { _ in HostTool.Output(status: 0, stdout: Data("1\n".utf8)) }.hasBooted())
        #expect(!adb { _ in HostTool.Output(status: 0, stdout: Data("\n".utf8)) }.hasBooted())
        #expect(!adb { _ in HostTool.Output(status: 1, stderr: "no device") }.hasBooted())
    }

    /// Past 5585, where the user's own adb looks for emulators, and never the same ones twice.
    @Test func eachEmulatorHasPortsOfItsOwn() throws {
        let claims = try [AndroidPortClaim(), AndroidPortClaim()]
        let ports = claims.flatMap { [$0.ports.console, $0.ports.adb, $0.ports.server, $0.ports.claim] }
        #expect(Set(ports).count == 8 && ports.allSatisfy { $0 > 5585 })
    }

    @Test func aToolThatHangsIsEnded() throws {
        let started = Date.now
        #expect(try HostTool.run("/bin/sleep", ["30"], timeout: 0.3).status != 0)
        #expect(Date.now.timeIntervalSince(started) < 10)
    }
}

/// The scripts run in the guest, run here by this Mac's `sh` and `tar`, which take them the same.
@Suite struct AndroidFilesTests {
    @discardableResult
    private func sh(_ script: String, input: Data = Data()) throws -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", script]
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, out, String(decoding: err, as: UTF8.self))
    }

    private func tar(_ names: [String], in folder: URL) throws -> Data {
        try sh("tar -c -f - -C \(shellQuote(folder.path)) " + names.map { shellQuote("./" + $0) }.joined(separator: " ")).stdout
    }

    private func put(_ names: [String], from source: URL, to typed: String, single: Bool? = nil, replace: Bool = false) throws -> (status: Int32, stderr: String) {
        let entries = names.map { name in
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: source.appending(path: name).path, isDirectory: &isDirectory)
            return GuestCopy.Entry(name: name, isDirectory: isDirectory.boolValue)
        }
        let script = AndroidFiles.putScript(to: typed, sources: entries, single: single ?? (names.count == 1), replace: replace, id: "x")
        let result = try sh(script, input: tar(names, in: source))
        return (result.status, result.stderr)
    }

    private func tree(_ folder: URL) throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() }

    @Test(arguments: [
        ("a", "/data/local/tmp/a"), ("~/a", "/data/local/tmp/a"), ("~", "/data/local/tmp"), (".", "/data/local/tmp"),
        ("/sdcard//x/./y/../z/", "/sdcard/x/z"), ("../../..", "/"), ("/..", "/"), ("~a", "/data/local/tmp/~a"),
    ])
    func guestPathsAreFromTheHome(typed: String, path: String) { #expect(AndroidFiles.path(typed) == path) }

    /// As `scp` does, and as the other guests' agent does (`Agent/copy_test.go`).
    @Test func whatIsCopiedInLandsWhereScpWouldPutIt() throws {
        try withFolder { folder in
            let source = folder.appending(path: "source"), guest = folder.appending(path: "guest")
            try touch(source.appending(path: "it's a file"), "new")
            try touch(source.appending(path: "app/inner/b"), "new")
            try touch(guest.appending(path: "there/old"))

            // A file: into a directory, and as a new name with the directories above it made.
            #expect(try put(["it's a file"], from: source, to: guest.path + "/there") == (0, ""))
            #expect(try put(["it's a file"], from: source, to: guest.path + "/new/deep/name") == (0, ""))
            #expect(try put(["it's a file"], from: source, to: guest.path + "/new/deep/name") == (0, ""), "over a file")
            // A directory: as a new name, into one of another name, and onto one of its own.
            #expect(try put(["app"], from: source, to: guest.path + "/copy") == (0, ""))
            #expect(try put(["app"], from: source, to: guest.path + "/there") == (0, ""))
            try touch(guest.appending(path: "there/app/kept"))
            #expect(try put(["app"], from: source, to: guest.path + "/there/app") == (0, ""))
            #expect(try tree(guest) == [
                "copy", "copy/inner", "copy/inner/b", "new", "new/deep", "new/deep/name", "there", "there/app", "there/app/inner",
                "there/app/inner/b", "there/app/kept", "there/it's a file", "there/old",
            ])
            // Inside its own name if the destination ends in a slash.
            #expect(try put(["app"], from: source, to: guest.path + "/there/app/") == (0, ""))
            #expect(try tree(guest.appending(path: "there/app")).contains("app/inner/b"))
        }
    }

    @Test func replaceRemovesWhatASourceLandsOnAndNothingElse() throws {
        try withFolder { folder in
            let source = folder.appending(path: "source"), guest = folder.appending(path: "guest")
            try touch(source.appending(path: "app/b"))
            try touch(guest.appending(path: "app/stale"))
            try touch(guest.appending(path: "other"))
            #expect(try put(["app"], from: source, to: guest.path, replace: true) == (0, ""))
            #expect(try tree(guest) == ["app", "app/b", "other"])
        }
    }

    @Test func aRefusedCopyChangesNothing() throws {
        try withFolder { folder in
            let source = folder.appending(path: "source"), guest = folder.appending(path: "guest")
            try touch(source.appending(path: "app/b"))
            try touch(source.appending(path: "file"))
            try touch(guest.appending(path: "app"), "a file")
            try touch(guest.appending(path: "file/x"))
            let before = try tree(guest)
            for replace in [false, true] {
                #expect(try put(["app"], from: source, to: guest.path, replace: replace).stderr == "\(guest.path)/app: is not a directory, and app is\n")
                #expect(try put(["app"], from: source, to: guest.path + "/app", replace: replace).status == 1)
                #expect(try put(["file"], from: source, to: guest.path, replace: replace).stderr == "\(guest.path)/file: is a directory, and file is not\n")
                #expect(try put(["file"], from: source, to: guest.path + "/none/", replace: replace).stderr == "\(guest.path)/none/: no such directory\n")
                #expect(try put(["file", "app"], from: source, to: guest.path + "/none", replace: replace).stderr == "\(guest.path)/none: not a directory\n")
                // One of two sources, the other missing on the host, still isn't given the name.
                #expect(try put(["file"], from: source, to: guest.path + "/none", single: false, replace: replace).status == 1)
            }
            #expect(try tree(guest) == before)
        }
    }

    @Test func aSourceIsCopiedOutAsOneEntryThroughALink() throws {
        try withFolder { folder in
            try touch(folder.appending(path: "real dir/a"))
            try FileManager.default.createSymbolicLink(atPath: folder.path + "/link", withDestinationPath: "real dir")
            let archive = try sh(AndroidFiles.getScript(folder.path + "/link"))
            #expect(archive.status == 0)
            let listed = try sh("tar -t -f -", input: archive.stdout)
            #expect(Set(String(decoding: listed.stdout, as: UTF8.self).split(separator: "\n")) == ["./real dir/", "./real dir/a"])
            #expect(AndroidFiles.sourceName(folder.path + "/link/") == "link")
            #expect(try sh(AndroidFiles.getScript("/nope/x")).stderr == "/nope/x: no such file or directory\n")
            #expect(try sh(AndroidFiles.getScript("/")).stderr == "/: is the filesystem root (copy a directory in it)\n")
        }
    }

    @Test func removeTakesTheRestWhenOnePathIsntThere() throws {
        try withFolder { folder in
            try touch(folder.appending(path: "it's/a"))
            try touch(folder.appending(path: "b"))
            let paths = ["it's", "none", "b"].map { folder.path + "/" + $0 }
            let result = try sh(AndroidFiles.removeScript(paths, force: false))
            #expect(result.status == 1 && result.stderr == "\(folder.path)/none: no such file or directory\n")
            #expect(try tree(folder).isEmpty)
            #expect(try sh(AndroidFiles.removeScript(paths, force: true)).status == 0)
        }
    }

    @Test(arguments: ["", "/", "/..", "~", "/data/local/tmp/", "/data", "/data/local"])
    func removeRefusesTheRootTheHomeAndWhatHoldsIt(path: String) throws {
        let script = AndroidFiles.removeScript([path], force: true)
        #expect(!script.contains("rm "))
        #expect(try sh(script).status == 1)
    }

    @Test func aCommandKeepsItsArgumentsAndItsExitStatus() throws {
        let result = try sh(AndroidFiles.execScript(["/bin/sh", "-c", "printf '%s|' \"$@\"; exit 7", "sh", "a  b", "c'd", "$HOME;x"]))
        #expect(result.status == 7 && String(decoding: result.stdout, as: UTF8.self) == "a  b|c'd|$HOME;x|")
    }
}

@Suite struct AndroidKindTests {
    @Test func eachVerbWorksOnAnEmulatorOrSaysItDoesnt() throws {
        let config = androidConfig()
        for feature in [GuestFeature.hardware, .copy, .remove, .apps] { try config.require(feature, name: "droid") }
        for feature in [GuestFeature.ssh, .suspend, .discard, .coldStart, .shares, .snapshots, .diskSize, .ip, .provision, .guiExec, .window, .appEnvironment] {
            #expect(throws: GuestKindError.unavailable(feature, name: "droid", os: .android)) { try config.require(feature, name: "droid") }
        }
        #expect { try config.require(.window, name: "droid") } throws: {
            "\($0)" == "A window (hobo view, start --gui) isn't available for an Android emulator, which droid is (hobo screenshot shows its screen, and hobo ui drives it)"
        }
    }

    @Test func packageNamesAreChecked() throws {
        try GuestApp.validate(bundleID: "com.example.my_app2", for: .android)
        for bad in ["", "example", "com.example-app", "com..x", "com.example;rm", "com.example x", ".com.x"] {
            #expect(throws: GuestAppError.invalidPackage(bad)) { try GuestApp.validate(bundleID: bad, for: .android) }
        }
    }

    @Test func installTakesAnAPKFile() throws {
        try withFolder { folder in
            try touch(folder.appending(path: "app.apk"))
            try FileManager.default.createDirectory(at: folder.appending(path: "dir.apk"), withIntermediateDirectories: true)
            #expect(try GuestApp.install("app.apk", for: .android, currentDirectory: folder) == .install(path: folder.appending(path: "app.apk").path))
            for bad in ["none.apk", "dir.apk", "app.app"] {
                #expect(throws: GuestAppError.notAnAPK(bad)) { try GuestApp.install(bad, for: .android, currentDirectory: folder) }
            }
        }
    }
}
