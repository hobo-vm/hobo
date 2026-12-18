import Foundation
import HoboControl
import HoboCore
import Synchronization

/// The host's end of a copy into a guest: its sources as a tar stream.
struct HostArchive {
    let tar: HostTar
    /// What is in it, each at its top under its own name.
    let sources: [GuestCopy.Entry]

    /// An archive of those of `paths` that can be copied, or nil if none can, and whether any was
    /// left out, each of which is reported as `scp` would.
    static func of(_ paths: [String], onOutput: (GuestStream, Data) -> Void) -> (archive: HostArchive?, skipped: Bool) {
        var operands: [String] = []
        var sources: [GuestCopy.Entry] = []
        for path in paths {
            let url = URL(filePath: path).standardizedFileURL
            if !FileManager.default.fileExists(atPath: path) {
                onOutput(.stderr, Data("\(path): no such file or directory\n".utf8))
            } else if url.path == "/" {
                // It has no name to copy it under, and holds /dev, whose files never end.
                onOutput(.stderr, Data("\(path): is the filesystem root (copy a directory in it)\n".utf8))
            } else {
                // `./` keeps a name starting with `-` from reading as an option.
                operands += ["-C", url.deletingLastPathComponent().path, "./" + url.lastPathComponent]
                // tar sends a link as a link.
                let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                sources.append(GuestCopy.Entry(name: url.lastPathComponent, isDirectory: type == .typeDirectory))
            }
        }
        let skipped = sources.count < paths.count
        guard !sources.isEmpty else { return (nil, skipped) }
        let tar = HostTar(arguments: ["-c", "-f", "-", "--no-xattrs", "--no-mac-metadata"] + operands)
        return (HostArchive(tar: tar, sources: sources), skipped)
    }
}

/// The host's end of a copy out of a guest.
enum HostLanding {
    /// Puts what a copy brings out of the guest in place, as `scp` would: into a directory that
    /// exists, or a single source as the destination itself, which a single directory also is when
    /// the destination is a directory of its own name. The directories above a destination that
    /// isn't there are made, as the agent's `putTar` makes them in the guest, and removed again by a
    /// copy that brings nothing. The sources arrive in a staging directory and are moved into place
    /// once they all have, so where each source lands is decided by the name and kind it arrived as:
    /// one never lands on something of the other kind, and with `replace` what it lands on is
    /// removed first. No link inside the destination is followed, whether it was there or arrived:
    /// it is a file to the landing, so what comes from the guest stays in the destination. The
    /// destination itself, which the user named, is followed. A link that arrives pointing outside
    /// the destination lands as it is, with a warning naming it.
    ///
    /// `fill` puts the sources in the staging directory, each under its own name, and gives the copy's
    /// exit status, or nil if what arrived is not to be used.
    static func receive(
        _ copy: GuestCopy, onOutput: @escaping @Sendable (GuestStream, Data) -> Void, fill: (URL) async throws -> Int32?
    ) async throws -> Int32 {
        var destination = URL(filePath: copy.destination)
        var isDirectory: ObjCBool = false
        let intoDirectory = FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory) && isDirectory.boolValue
        // A destination directory the user named is followed when it is a link, here once, since
        // landing follows none.
        if intoDirectory { destination = Self.followed(destination) }
        if !intoDirectory {
            if copy.destination.hasSuffix("/") {
                onOutput(.stderr, Data("\(copy.destination): no such directory\n".utf8))
                return 1
            }
            if copy.sources.count > 1 {
                onOutput(.stderr, Data("\(copy.destination): not a directory\n".utf8))
                return 1
            }
        }
        // Staged inside a destination directory, or beside a destination that is to be made, so
        // that moving into place is a rename.
        let stagingParent = intoDirectory ? destination : destination.deletingLastPathComponent()
        let staging = stagingParent.appending(path: ".hobo-cp-\(UUID().uuidString)")
        // The directories this copy makes above the destination, deepest first.
        var made: [URL] = []
        var missing = stagingParent
        while !FileManager.default.fileExists(atPath: missing.path) {
            made.append(missing)
            missing = missing.deletingLastPathComponent()
        }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: staging)
            // rmdir leaves one that holds something, which is every one of them once the copy has landed.
            for directory in made where rmdir(directory.path) != 0 { break }
        }

        guard let status = try await fill(staging) else { return 1 }
        let arrived = try FileManager.default.contentsOfDirectory(atPath: staging.path).map { staging.appending(path: $0) }
        // `base` is where each lands inside the destination, for the links it brings.
        let landings: [(from: URL, to: URL, base: [String])]
        if !intoDirectory {
            landings = arrived.first.map { [($0, destination, [])] } ?? []
        } else if copy.sources.count == 1, !copy.destination.hasSuffix("/"), arrived.count == 1,
            arrived[0].lastPathComponent == URL(filePath: copy.destination).lastPathComponent, Self.kind(at: arrived[0]) == .directory {
            // A single directory onto a directory of its own name is that directory, as the
            // agent's putTar takes it. The name is the one the user gave, not where a link points.
            landings = [(arrived[0], destination, [])]
        } else {
            landings = arrived.map { ($0, destination.appending(path: $0.lastPathComponent), [$0.lastPathComponent]) }
        }
        // Checked before anything moves, so a refused copy changes nothing.
        let refusals = landings.compactMap { landing -> String? in
            guard let there = Self.kind(at: landing.to), let arrived = Self.kind(at: landing.from), there != arrived else { return nil }
            let source = landing.from.lastPathComponent
            return there == .directory ? "\(landing.to.path): is a directory, and \(source) is not" : "\(landing.to.path): is not a directory, and \(source) is"
        }
        if !refusals.isEmpty {
            for refusal in refusals { onOutput(.stderr, Data((refusal + "\n").utf8)) }
            return 1
        }
        // Found before landing, while each is still where it arrived, and said once all have landed.
        // Each named under the destination as the user gave it, not where a link to it points.
        let named = URL(filePath: copy.destination)
        let outward = landings.flatMap { landing in
            Self.outwardLinks(in: landing.from, landingAt: landing.base.reduce(named) { $0.appending(path: $1) }, base: landing.base)
        }
        for landing in landings { try Self.land(landing.from, on: landing.to, replace: copy.replace) }
        for link in outward {
            onOutput(.stderr, Data("warning: \(link.path) is a link to \(link.target), outside \(copy.destination)\n".utf8))
        }
        return status
    }

    enum Kind { case directory, other }

    /// `url` with every link in it followed, to the end. Not `resolvingSymlinksInPath`, which
    /// gives `/tmp`, `/var` and `/etc` back as the links they are, for landing to replace.
    static func followed(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved))
    }

    /// What is at `url`, or nil when nothing is. A link is never followed: it is `.other`, as a
    /// file is, so a copy neither merges nor moves anything through one.
    static func kind(at url: URL) -> Kind? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT == S_IFDIR ? .directory : .other
    }

    /// The links in what arrived at `from` that point outside the destination: an absolute target,
    /// or a relative one whose `..` climbs above it. `base` is where `from` lands inside the
    /// destination, as path components: empty when it is the destination itself. Each link is given
    /// by the path it lands at, under `to`.
    static func outwardLinks(in from: URL, landingAt to: URL, base: [String]) -> [(path: String, target: String)] {
        var found: [(path: String, target: String)] = []
        func walk(_ url: URL, _ inner: [String]) {
            switch kind(at: url) {
            case .directory:
                for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
                    walk(url.appending(path: name), inner + [name])
                }
            case .other:
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return }
                // How deep the link's own directory is in the destination.
                var depth = max(0, base.count + inner.count - 1)
                let escapes =
                    target.hasPrefix("/")
                    || target.split(separator: "/").contains { component in
                        depth += component == ".." ? -1 : component == "." ? 0 : 1
                        return depth < 0
                    }
                if escapes { found.append((inner.reduce(to) { $0.appending(path: $1) }.path, target)) }
            case nil:
                return
            }
        }
        walk(from, [])
        return found
    }

    /// Moves `from` onto `to`, which is of the same kind if it is there: a file replaces a file,
    /// and a directory is merged into one, or with `replace` takes its place.
    static func land(_ from: URL, on to: URL, replace: Bool) throws {
        let fileManager = FileManager.default
        switch kind(at: to) {
        case nil:
            try fileManager.moveItem(at: from, to: to)
        case .directory where kind(at: from) == .directory && !replace:
            // Merged as tar merges: what is inside lands the same way, replacing whatever it meets.
            for name in try fileManager.contentsOfDirectory(atPath: from.path) {
                let inner = to.appending(path: name)
                if kind(at: inner) != .directory || kind(at: from.appending(path: name)) != .directory {
                    try? fileManager.removeItem(at: inner)
                }
                try land(from.appending(path: name), on: inner, replace: false)
            }
        default:
            // A directory replacing the one it was staged in moves out of it first.
            var from = from
            if from.path.hasPrefix(to.path + "/") {
                let beside = to.deletingLastPathComponent().appending(path: ".hobo-cp-\(UUID().uuidString)")
                try fileManager.moveItem(at: from, to: beside)
                from = beside
            }
            // Gone once it has moved into place; left only by a move that failed.
            defer { if from != to { try? fileManager.removeItem(at: from) } }
            try fileManager.removeItem(at: to)
            try fileManager.moveItem(at: from, to: to)
        }
    }
}

/// The host's `tar` (bsdtar), making or extracting a copy's stream. AppleDouble files and extended
/// attributes stay out of what goes to the guest; bsdtar refuses `..` and absolute entry names in
/// what comes back.
final class HostTar: Sendable {
    private let process = Mutex(Process())
    private let errors = Mutex(Data())
    /// Signalled once `startWriting`'s tar has closed its stderr; `finish` waits for it.
    private let finishing = Mutex<DispatchSemaphore?>(nil)
    /// Signalled when tar exits. `get` launches tar, awaits the copy, then waits for tar on
    /// whatever thread it resumed on, and `waitUntilExit` on a thread other than the launching one
    /// can miss the exit and block in its run loop for good. So the exit is awaited through this.
    private let exited = DispatchSemaphore(value: 0)

    init(arguments: [String]) {
        process.withLock { process in
            process.executableURL = URL(filePath: "/usr/bin/tar")
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["COPYFILE_DISABLE"] = "1"
            process.environment = environment
            process.terminationHandler = { [exited] _ in exited.signal() }
        }
    }

    /// What went wrong, from tar's messages or exit status, once it has finished.
    var problem: String? {
        guard let status = process.withLock({ $0.isRunning ? nil : $0.terminationStatus }), status != 0 else { return nil }
        let message = String(decoding: errors.withLock { $0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "exited with status \(status)" : message
    }

    /// Runs tar to completion, passing its stdout to `chunk` as it arrives.
    func run(reading chunk: (Data) throws -> Void) throws {
        let output = Pipe(), errorPipe = Pipe()
        try process.withLock { process in
            process.standardOutput = output
            process.standardError = errorPipe
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }
        let collectErrors = collect(errorPipe)
        defer {
            collectErrors.wait()
            exited.wait()
        }
        let handle = output.fileHandleForReading
        while case let data = handle.readData(ofLength: 256 << 10), !data.isEmpty {
            do {
                try chunk(data)
            } catch {
                process.withLock { $0.terminate() }
                throw error
            }
        }
    }

    /// Starts tar reading what is written to the handle returned; `finish` waits for it.
    func startWriting() throws -> FileHandle {
        let input = Pipe(), errorPipe = Pipe()
        try process.withLock { process in
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errorPipe
            try process.run()
        }
        finishing.withLock { $0 = collect(errorPipe) }
        // A tar that has given up makes writes fail rather than kill the process.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        return input.fileHandleForWriting
    }

    /// Waits for `startWriting`'s tar to exit. Call it once.
    func finish() {
        guard let finishing = finishing.withLock({ $0 }) else { return }
        finishing.wait()
        exited.wait()
    }

    private func collect(_ pipe: Pipe) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            errors.withLock { $0.append(data) }
            done.signal()
        }
        return done
    }
}
