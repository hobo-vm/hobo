import CryptoKit
import Foundation

/// The VMs on this host: one visible bundle per VM, `<directory>/<name>.hobovm`, in `~/Hobo`
/// (`HOBO_VMS` overrides it). A bundle being built holds a `building` marker with the creating
/// process's PID, and a second line, `ephemeral`, for an ephemeral clone; `config.json` is written
/// only once the build succeeds. A VM runs as a launchd job (see `VMJob`), and launchd's job table
/// says whether it is running.
public struct VMStore: Sendable {
    public static let bundleExtension = "hobovm"
    public static let configFile = "config.json"
    public static let recipeFile = "recipe.toml"
    public static let buildingMarker = "building"
    /// The building marker's second line for an ephemeral clone: until its config is written, all
    /// that says a build that died was one, and so is deleted (`removeIfEphemeral`).
    static let ephemeralBuild = "ephemeral"
    /// Written by an ephemeral VM's process as it boots. From then on the VM is deleted as soon as
    /// it has neither a process nor saved state (`removeIfEphemeral`); until then, a clone made
    /// with `clone --ephemeral` stays, stopped, waiting for its first start.
    public static let startedMarker = "started"
    /// Where the simulators' device sets live, each with its one device (decision 28): what a VM's
    /// disk is to it. Beside the bundles rather than in them, since a device writes to the path it
    /// was booted at for as long as it lives, and a rename moves a bundle. Hidden, so only
    /// `.hobovm` bundles are VMs.
    public static let simulatorSets = ".simulators"

    public var directory: URL
    /// Where the VM processes' sockets, logs and plists live.
    public var home: HoboHome
    public var launchd: Launchd
    /// For the simulators among the VMs.
    public var simctl: Simctl

    public init(directory: URL, home: HoboHome = .standard(), launchd: Launchd = .system, simctl: Simctl = .system) {
        self.directory = directory
        self.home = home
        self.launchd = launchd
        self.simctl = simctl
    }

    public static func standard() -> VMStore {
        if let override = ProcessInfo.processInfo.environment["HOBO_VMS"], !override.isEmpty {
            return VMStore(directory: URL(filePath: override, directoryHint: .isDirectory))
        }
        return VMStore(directory: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Hobo"))
    }

    public enum Status: Equatable, Sendable {
        case stopped(VMConfig)
        /// Its VM process (`hobo _vm-run`) is running under launchd.
        case running(VMConfig, pid: Int32)
        /// Not running, with saved state that `start` resumes (`hobo suspend`).
        case suspended(VMConfig, SavedState)
        /// Its VM process last exited with a nonzero status; cleared by the next `start` or `stop`.
        case crashed(VMConfig, exitStatus: Int32)
        /// Being built by a live process.
        case building(pid: Int32)
        /// Its build process died without finishing or cleaning up.
        case failed
        /// Neither a `config.json` that decodes nor a `building` marker.
        case broken
    }

    public struct VM: Sendable {
        public var name: String
        public var bundle: URL
        public var status: Status
        /// Bytes the VM's own files occupy on the host (`ownFiles`): its bundle without its
        /// snapshots, which `diskUsage()` measures. Blocks shared with a clone count in full.
        public var allocatedBytes: UInt64
        /// The VM's launchd job, if it is loaded.
        public var job: Launchd.Job?

        /// `hobo stop <name>`, for an error that offers a stop as the way to do something to a
        /// running VM. A stop deletes an ephemeral VM, the very VM the user meant to change, so an
        /// ephemeral VM's hint says that instead, and how to keep it. `kept` is words to follow the
        /// command for a VM that a stop leaves in place, such as `first`.
        public func stopHint(kept: String? = nil) -> String {
            if case .running(let config, _) = status, config.ephemeral {
                return "hobo stop \(name) deletes it, since it is ephemeral, unless hobo set \(name) --keep comes first"
            }
            return "hobo stop \(name)" + (kept.map { " \($0)" } ?? "")
        }
    }

    public func bundle(for name: String) -> URL {
        directory.appending(path: "\(name).\(Self.bundleExtension)", directoryHint: .isDirectory)
    }

    /// Every VM, sorted by name. Anything in `directory` that isn't a `.hobovm` is ignored. An
    /// ephemeral VM that has stopped is deleted rather than listed (`removeIfEphemeral`).
    public func list() -> [VM] {
        let jobs = launchd.jobs()
        return names().sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { vm(named: $0, jobs: jobs) }
    }

    /// The VM called `name`, matched case-insensitively. An ephemeral VM that has stopped is
    /// deleted, and so not found (`removeIfEphemeral`).
    public func find(_ name: String) throws -> VM {
        guard let existing = existingName(matching: name), let vm = vm(named: existing, jobs: launchd.jobs()) else {
            throw VMStoreError.notFound(name)
        }
        return vm
    }

    /// `name` as its VM spells it, which may differ in case; unchanged if there is no such VM.
    public func storedName(matching name: String) -> String {
        existingName(matching: name) ?? name
    }

    /// The launchd job and files of the VM process for `name`. They are keyed by this store's
    /// directory as well as the name, so two stores (`HOBO_VMS`) can each run a VM called `dev`.
    public func job(for name: String) -> VMJob {
        // realpath, not resolvingSymlinksInPath, which strips /private and so isn't canonical.
        let path = realpath(directory.path, nil).map { resolved in
            defer { free(resolved) }
            return String(cString: resolved)
        } ?? directory.standardizedFileURL.path
        let key = "\(Self.sha256(Data(path.utf8)).prefix(8)).\(name)"
        return VMJob(
            label: Launchd.labelPrefix + key,
            socket: home.root.appending(path: "\(key).sock"),
            log: home.root.appending(path: "\(key).log"),
            plist: home.root.appending(path: "launchd/\(key).plist"),
            uiState: home.root.appending(path: "\(key).ui")
        )
    }

    /// Unloads a VM's leftover job (one that has exited) and removes its files, for a VM that is
    /// going away or changing name.
    public func forgetJob(of name: String) {
        let job = job(for: name)
        launchd.bootout(job.label)
        for file in [job.plist, job.socket, job.log, job.uiState] { try? FileManager.default.removeItem(at: file) }
    }

    /// Starts a build: checks the name is valid and free, creates the bundle and marks it as
    /// being built by this process, and as an ephemeral clone if it is one. Pair with `finishCreate`
    /// or `abandonCreate`.
    public func beginCreate(_ name: String, ephemeral: Bool = false) throws -> URL {
        try Self.validate(name)
        if let existing = existingName(matching: name) { throw VMStoreError.exists(existing) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bundle = bundle(for: name)
        // Not intermediate: fails if a racing create made the bundle first.
        do {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            throw VMStoreError.exists(name)
        }
        do {
            let marker = "\(getpid())\n" + (ephemeral ? "\(Self.ephemeralBuild)\n" : "")
            try marker.write(to: bundle.appending(path: Self.buildingMarker), atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: bundle)
            throw error
        }
        return bundle
    }

    /// Records the finished VM: its recipe, its config, and then clears the building marker. A
    /// simulator's config now names its device set, so the sets no bundle names can go.
    public func finishCreate(_ name: String, config: VMConfig, recipe: Data) throws {
        let bundle = bundle(for: name)
        try recipe.write(to: bundle.appending(path: Self.recipeFile), options: .atomic)
        try config.write(to: bundle.appending(path: Self.configFile))
        try FileManager.default.removeItem(at: bundle.appending(path: Self.buildingMarker))
        if config.os == .iOS { sweepSimulatorSets() }
    }

    /// The device set called `id` in the store at `directory`.
    public static func simulatorSet(_ id: String, in directory: URL) -> URL {
        directory.appending(path: "\(simulatorSets)/\(id)", directoryHint: .isDirectory)
    }

    public func simulatorSet(_ id: String) -> URL { Self.simulatorSet(id, in: directory) }

    /// Makes an empty device set for a new simulator and returns its id: 8 random hex digits, drawn
    /// again if a set has them. Until a config names it, the sweep leaves it alone only while some
    /// bundle is being built, so a caller makes it after `beginCreate`.
    public func makeSimulatorSet() throws -> String {
        try FileManager.default.createDirectory(at: directory.appending(path: Self.simulatorSets), withIntermediateDirectories: true)
        for _ in 0..<100 {
            let id = String(format: "%08x", UInt32.random(in: .min ... .max))
            do {
                // Not intermediate: fails if the set exists, which another simulator may be using.
                try FileManager.default.createDirectory(at: simulatorSet(id), withIntermediateDirectories: false)
                return id
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw VMStoreError.exists("\(Self.simulatorSets)/*")
    }

    /// Deletes a simulator's device set, shutting down its device first if it is still booted: one
    /// left running would go on with its files gone (`Simctl.retire`).
    public func removeSimulatorSet(_ id: String) {
        let set = simulatorSet(id)
        simctl.retire(deviceSet: set)
        try? FileManager.default.removeItem(at: set)
    }

    /// Deletes the device sets no bundle names: a `create` or `clone` killed before it wrote its
    /// config, or a bundle deleted from Finder. Does nothing while any bundle is being built, since
    /// that build's set isn't named yet, or while any bundle has a config it can't read. Reads the
    /// bundles without `list`, which would delete a stopped ephemeral simulator and so sweep again
    /// from inside this one.
    public func sweepSimulatorSets() {
        let sets = directory.appending(path: Self.simulatorSets)
        guard let ids = try? FileManager.default.contentsOfDirectory(atPath: sets.path), !ids.isEmpty else { return }
        var named: Set<String> = []
        for name in names() {
            let bundle = bundle(for: name)
            // Gone since it was listed: renamed, maybe, so its set is named under a name not read.
            guard FileManager.default.fileExists(atPath: bundle.path) else { return }
            if FileManager.default.fileExists(atPath: bundle.appending(path: Self.buildingMarker).path) {
                // A build that died is no longer making anything, so its set can go.
                guard case .failed = status(of: bundle, job: nil) else { return }
                continue
            }
            let configFile = bundle.appending(path: Self.configFile)
            guard FileManager.default.fileExists(atPath: configFile.path) else { continue }
            // A config that can't be read may still name a set, maybe of a running simulator, so
            // nothing is deleted until it can be.
            guard let config = try? VMConfig.load(from: configFile) else { return }
            if let id = config.simulator?.set { named.insert(id) }
        }
        for id in ids where !named.contains(id) && !id.hasPrefix(".") { removeSimulatorSet(id) }
    }

    /// Deletes a failed or interrupted build's bundle.
    public func abandonCreate(_ name: String) throws {
        try removeBundle(bundle(for: name))
    }

    /// Deletes a bundle, and a simulator's device set with it (`removeSimulatorSet`). A bundle with
    /// no config yet (an abandoned build) names no set, so the sweep finds the one it made. An
    /// Android emulator still running from it, its process having been killed, is ended first.
    private func removeBundle(_ bundle: URL) throws {
        AndroidAVD(in: bundle)?.end(gently: false)
        let set = (try? VMConfig.load(from: bundle.appending(path: Self.configFile)))?.simulator?.set
        if let set { removeSimulatorSet(set) }
        try FileManager.default.removeItem(at: bundle)
        sweepSimulatorSets()
    }

    /// Shuts down a stopped simulator's device or Android emulator that is still booted, as one is
    /// after its process was killed, with nothing left to shut it down. Does nothing for a VM.
    public func shutDownOrphanedDevice(of vm: VM) {
        AndroidAVD(in: vm.bundle)?.end(gently: true)
        if let set = vm.simulatorSet { simctl.retire(deviceSet: set, keepingLogs: true) }
    }

    /// Throws if `vm` is being built, running (unless `allowRunning`), or holding saved state
    /// (unless `allowSuspended`).
    /// Saved state fits only the disk, configuration and platform identity it was saved with, so
    /// anything that changes those must refuse a suspended VM. Only operations that move or remove
    /// the bundle as a unit (delete, rename, discard) pass `allowSuspended`. `allowRunning` is for a
    /// caller about to power the VM off (`delete --force`). A running VM's error says to stop it
    /// (`VM.stopHint`), after `runningAlternative`, a sentence on another way past it, if there is one.
    public func checkStopped(
        _ vm: VM, allowSuspended: Bool = false, allowRunning: Bool = false, runningAlternative: String? = nil
    ) throws {
        if case .building = vm.status { throw VMStoreError.busy(vm.name, reason: "being built") }
        // The job, not the status: a running VM whose config.json has gone bad still runs.
        if !allowRunning, vm.job?.pid != nil {
            // The alternative is a sentence, and a bare command after it would read as a fragment,
            // so there the stop says what it does to a VM it leaves in place too.
            let hint = if let runningAlternative {
                "\(runningAlternative); " + vm.stopHint(kept: "shuts it down")
            } else {
                vm.stopHint()
            }
            throw VMStoreError.busy(vm.name, reason: "running (\(hint))")
        }
        if !allowSuspended, case .suspended = vm.status {
            throw VMStoreError.busy(vm.name, reason: "suspended (hobo discard \(vm.name) throws its saved state away)")
        }
    }

    /// `hobo discard`: deletes a suspended VM's saved state, leaving it stopped. Returns false if
    /// it had none. `starting` is for a caller about to boot the VM (`start --cold`): an ephemeral
    /// one then waits for that boot as a new clone does for its first, rather than being deleted by
    /// whatever reads it before its process is there (`removeIfEphemeral`).
    @discardableResult
    public func discard(_ name: String, starting: Bool = false) throws -> Bool {
        let vm = try find(name)
        try checkStopped(vm, allowSuspended: true)
        guard case .suspended = vm.status else { return false }
        // Before the state goes, so that the VM is never without both.
        let started = vm.bundle.appending(path: Self.startedMarker)
        if starting, FileManager.default.fileExists(atPath: started.path) { try FileManager.default.removeItem(at: started) }
        try FileManager.default.removeItem(at: SavedState.directory(in: vm.bundle))
        return true
    }

    public func delete(_ name: String) throws {
        let vm = try find(name)
        try checkStopped(vm, allowSuspended: true)
        forgetJob(of: vm.name)
        try removeBundle(vm.bundle)
    }

    public func rename(_ old: String, to new: String) throws {
        let vm = try find(old)
        try Self.validate(new)
        // A case-only rename matches the VM itself, which is fine.
        if let existing = existingName(matching: new), existing != vm.name { throw VMStoreError.exists(existing) }
        // Only the process stands in the way, so a suspend, which keeps the guest's memory, is enough.
        try checkStopped(
            vm, allowSuspended: true, runningAlternative: "hobo suspend \(vm.name) keeps what it is doing through a rename"
        )
        // An emulator with no process of hobo's left would go on writing to files that have moved. A
        // simulator's device set stays where it is, so one still booted can be left alone.
        AndroidAVD(in: vm.bundle)?.end(gently: true)
        try FileManager.default.moveItem(at: vm.bundle, to: bundle(for: new))
        forgetJob(of: vm.name)
    }

    /// `hobo clone` (decision 12): a new VM `destination` from the stopped VM `source`, with its
    /// recipe and `config.json` but a new MAC (`macAddress`), and `ephemeral` as asked. `copy`
    /// copies the platform files from the source bundle to the new one and gives the new one its
    /// own machine identifier, changing the clone's config where that is recorded; it is HoboVM's,
    /// which knows each guest OS's files. A simulator's `copy` copies nothing: it makes a new device
    /// of the source's type and runtime, recording its UDID and set, so its source may be running
    /// (decision 28). An Android emulator's copies its device's files, as a VM's does its disk
    /// (decision 29). The new bundle is marked as being built until it is complete, and deleted if
    /// anything fails. `source` is found in `sourceStore`, this store by default: the integration
    /// tests clone a kept VM from the real store into their own.
    public func clone(
        _ source: String, from sourceStore: VMStore? = nil, to destination: String, ephemeral: Bool, macAddress: String,
        log: (String) -> Void, copy: (_ from: URL, _ to: URL, inout VMConfig) throws -> Void
    ) throws -> VM {
        let vm = try (sourceStore ?? self).find(source)
        // A simulator's clone reads nothing of its source's but its config.
        try checkStopped(vm, allowRunning: vm.config?.os == .iOS)
        let config: VMConfig
        switch vm.status {
        case .stopped(let stored), .crashed(let stored, _): config = stored
        case .running(let stored, _) where stored.os == .iOS: config = stored
        case .running, .building, .suspended: preconditionFailure("checkStopped refuses a running, building or suspended VM")
        case .failed: throw VMStoreError.notClonable(vm.name, "its build failed (hobo delete \(vm.name))")
        case .broken: throw VMStoreError.notClonable(vm.name, "its bundle has no valid \(Self.configFile)")
        }
        if config.os == .linux, !config.nicMatchedByDriver {
            throw VMStoreError.notClonable(
                vm.name, "its guest finds its network card by MAC, so a clone would have no network; create it again to clone it"
            )
        }
        let recipe = try Data(contentsOf: vm.bundle.appending(path: Self.recipeFile))
        let bundle = try beginCreate(destination, ephemeral: ephemeral)
        do {
            // Its disks would change while they were copied, with no process of hobo's to say it runs.
            if config.os == .android { (sourceStore ?? self).shutDownOrphanedDevice(of: vm) }
            if config.os != .iOS, !Self.sameVolume(vm.bundle, directory) {
                log("warning: \(vm.name)'s bundle is on another volume, so cloning it is a full copy of its disk")
            }
            var cloned = config
            try copy(vm.bundle, bundle, &cloned)
            // A simulator has no network card of its own, and an emulator's is the emulator's affair.
            if cloned.os.isVM { cloned.macAddress = macAddress }
            cloned.created = .now
            cloned.ephemeral = ephemeral
            try finishCreate(destination, config: cloned, recipe: recipe)
        } catch {
            try? abandonCreate(destination)
            throw error
        }
        return try find(destination)
    }

    /// The length of what `ephemeralName` adds to the source's name, `-` and 4 hex digits: all that
    /// tells clones of one source apart.
    public static let ephemeralSuffixLength = 5

    /// A free name for an ephemeral clone of `source`: `<source>-<4 hex digits>`, the source's name
    /// shortened if need be to stay within a name's 63 characters.
    public func ephemeralName(for source: String) throws -> String {
        let base = String(source.prefix(63 - Self.ephemeralSuffixLength))
        for _ in 0..<100 {
            let name = "\(base)-\(String(format: "%04x", UInt16.random(in: .min ... .max)))"
            if existingName(matching: name) == nil { return name }
        }
        throw VMStoreError.exists("\(base)-*")
    }

    /// The one place an ephemeral VM is deleted (decision 12): once it has booted (`startedMarker`),
    /// whenever it has no saved state and no process; and an ephemeral clone whose build died
    /// (killed while it was made, so `abandonCreate` never ran), since nothing would ever start it.
    /// Its VM process calls this as it exits, and the store as it reads a VM (`find`, `list`), so a
    /// VM whose process was killed, crashed, or went with a host reboot, or whose saved state was
    /// discarded, goes the next time anything looks at it. Deletes the bundle and the job's plist
    /// and socket, unless it is suspended or no longer ephemeral (`hobo set --keep`). With `keepLog`
    /// (a failed run), the job's log stays so a start that failed can still show why; an auto-named
    /// clone's name never comes back, so a clean run's log would otherwise pile up. The job stays
    /// loaded, as an exited one does, until the next start (or a stop) unloads it. Returns whether
    /// it deleted anything.
    ///
    /// Whether it has a process is asked of launchd here, after the bundle was read: a caller's
    /// older job table can lack a VM that another command has started since. With `exiting`, the
    /// caller is the VM's own process, which launchd still lists, and launchd isn't asked.
    @discardableResult
    public func removeIfEphemeral(_ name: String, keepLog: Bool, exiting: Bool = false) -> Bool {
        if case .removed = removeEphemeral(name, keepLog: keepLog, exiting: exiting) { true } else { false }
    }

    private enum Removal {
        case removed
        case kept
        /// Kept because it has a process: its job as launchd has it now.
        case running(Launchd.Job)
    }

    private func removeEphemeral(_ name: String, keepLog: Bool, exiting: Bool) -> Removal {
        let bundle = bundle(for: name)
        let markerFile = bundle.appending(path: Self.buildingMarker)
        if let marker = Self.readBuildingMarker(markerFile) {
            // The marker still there once its builder is known gone means the build died: a build
            // that finished removed it before its process could exit. A kept VM's failed build
            // stays for its owner to look at, until `hobo delete`.
            guard marker.ephemeral, !Self.isBuilder(marker.pid, markerWritten: marker.written),
                  FileManager.default.fileExists(atPath: markerFile.path)
            else { return .kept }
        } else {
            guard Self.isSpentEphemeral(bundle) else { return .kept }
            if !exiting {
                // With no answer from launchd, it may be running: the next look can delete it.
                guard let jobs = try? launchd.loadedJobs() else { return .kept }
                if let current = jobs[job(for: name).label], current.pid != nil { return .running(current) }
                // Before its process exited, it may have been suspended, or kept (`hobo set --keep`),
                // since the bundle was read above.
                guard Self.isSpentEphemeral(bundle) else { return .kept }
            }
        }
        let job = job(for: name)
        try? removeBundle(bundle)
        for file in [job.plist, job.socket] + (keepLog ? [] : [job.log]) { try? FileManager.default.removeItem(at: file) }
        return .removed
    }

    /// Whether the bundle is of an ephemeral VM that has booted and has no saved state, and so goes
    /// once it has no process.
    private static func isSpentEphemeral(_ bundle: URL) -> Bool {
        guard let config = try? VMConfig.load(from: bundle.appending(path: configFile)) else { return false }
        return config.ephemeral && FileManager.default.fileExists(atPath: bundle.appending(path: startedMarker).path)
            && SavedState.load(in: bundle) == nil
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        func volume(_ url: URL) -> (any NSObjectProtocol & NSCopying)? {
            try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        }
        guard let first = volume(a), let second = volume(b) else { return true }
        return first.isEqual(second)
    }

    /// A VM name is a filename, a launchd label suffix and a socket name, so it is kept plain.
    public static func validate(_ name: String) throws {
        guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,62}/) != nil else {
            throw VMStoreError.invalidName(name)
        }
    }

    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).hexString }

    private func names() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let suffix = ".\(Self.bundleExtension)"
        return entries.filter { $0.hasSuffix(suffix) && $0.count > suffix.count }.map { String($0.dropLast(suffix.count)) }
    }

    /// Names collide case-insensitively, as on the default APFS, even on a case-sensitive volume.
    private func existingName(matching name: String) -> String? {
        names().first { $0.lowercased() == name.lowercased() }
    }

    /// Nil for an ephemeral VM that has stopped, which this deletes.
    private func vm(named name: String, jobs: [String: Launchd.Job]) -> VM? {
        let bundle = bundle(for: name)
        var job = jobs[job(for: name).label]
        var status = status(of: bundle, job: job)
        // Stopped or crashed means no process and no saved state, so an ephemeral VM that has booted
        // is deleted here, keeping a crash's log as its process would have; failed, an ephemeral
        // clone whose build died, which never ran and so has no log.
        let keepLog: Bool? = switch status {
        case .stopped, .failed: false
        case .crashed: true
        default: nil
        }
        if let keepLog {
            switch removeEphemeral(name, keepLog: keepLog, exiting: false) {
            case .removed: return nil
            case .kept:
                // Maybe because it was suspended or kept since its status was read.
                status = self.status(of: bundle, job: job)
            case .running(let current):
                // Started since `jobs` was read.
                job = current
                status = self.status(of: bundle, job: current)
            }
        }
        var vm = VM(name: name, bundle: bundle, status: status, allocatedBytes: 0, job: job)
        vm.allocatedBytes = Self.ownFiles(of: vm).reduce(0) { $0 + Self.allocatedBytes(ofFile: $1) }
        return vm
    }

    private func status(of bundle: URL, job: Launchd.Job?) -> Status {
        let markerFile = bundle.appending(path: Self.buildingMarker)
        if FileManager.default.fileExists(atPath: markerFile.path) {
            guard let marker = Self.readBuildingMarker(markerFile), Self.isBuilder(marker.pid, markerWritten: marker.written)
            else { return .failed }
            return .building(pid: marker.pid)
        }
        guard let config = try? VMConfig.load(from: bundle.appending(path: Self.configFile)) else { return .broken }
        if let pid = job?.pid { return .running(config, pid: pid) }
        // Ahead of crashed: a VM process that failed to resume leaves the state for another try.
        if let saved = SavedState.load(in: bundle) { return .suspended(config, saved) }
        if let job, job.lastExitStatus != 0 { return .crashed(config, exitStatus: job.lastExitStatus) }
        return .stopped(config)
    }

    /// A `building` marker's contents (`beginCreate`), nil if it is missing or unreadable.
    private static func readBuildingMarker(_ file: URL) -> (pid: Int32, ephemeral: Bool, written: Date)? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, let pid = Int32(first) else { return nil }
        return (pid, lines.dropFirst().contains(ephemeralBuild), written)
    }

    /// Whether `pid` is still the process that wrote the marker. A PID can be reused (after a reboot,
    /// say) by a process that started after the marker was written, which must not keep the VM busy.
    private static func isBuilder(_ pid: Int32, markerWritten: Date) -> Bool {
        guard pid > 0 else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        let start = info.kp_proc.p_starttime
        let started = Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
        // Not `<=`: Xcode 27.2's SDK weak-links Date's `<=` and `>=`, which Foundation before
        // 27.2's release doesn't have, so calling either crashes there. `<` and `>` are in all.
        return !(started > markerWritten)
    }

    /// Bytes `directory` occupies on the host.
    static func allocatedBytes(of directory: URL) -> UInt64 {
        files(in: directory).reduce(0) { $0 + allocatedBytes(ofFile: $1) }
    }

    static func allocatedBytes(ofFile file: URL) -> UInt64 {
        UInt64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }

    /// A VM's own files: its bundle without its snapshots, and a simulator's device set, which lies
    /// outside it.
    static func ownFiles(of vm: VM) -> [URL] {
        files(in: vm.bundle, excluding: Snapshot.directoryName) + (vm.simulatorSet.map { files(in: $0) } ?? [])
    }

    /// Everything under `directory`, leaving out any top-level entry named `excluded`.
    static func files(in directory: URL, excluding excluded: String? = nil) -> [URL] {
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
        var found: [URL] = []
        for case let file as URL in files {
            if files.level == 1, file.lastPathComponent == excluded {
                files.skipDescendants()
            } else {
                found.append(file)
            }
        }
        return found
    }
}

/// A VM process's launchd job and the files in `~/.hobo` that go with it.
public struct VMJob: Equatable, Sendable {
    public var label: String
    /// The control socket the VM process serves (see `HoboControl`).
    public var socket: URL
    /// The VM process's stdout and stderr.
    public var log: URL
    public var plist: URL
    /// `hobo ui`'s refs for a Linux or Windows guest, kept for its boot (a resume included), as a
    /// macOS guest keeps its own in the agent's run directory.
    public var uiState: URL
}

public enum VMStoreError: Error, Equatable, CustomStringConvertible {
    case invalidName(String)
    case exists(String)
    case notFound(String)
    case busy(String, reason: String)
    case notClonable(String, String)

    public var description: String {
        switch self {
        case .invalidName(let name):
            "invalid VM name \"\(name)\" (letters, digits, '.', '_' and '-', starting with a letter or digit, at most 63)"
        case .exists(let name): "a VM named \"\(name)\" already exists (hobo delete \(name) to replace it)"
        case .notFound(let name): "no VM named \"\(name)\""
        case .busy(let name, let reason): "VM \"\(name)\" is \(reason)"
        case .notClonable(let name, let reason): "can't clone \(name): \(reason)"
        }
    }
}
