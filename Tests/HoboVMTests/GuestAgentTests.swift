import CryptoKit
import Foundation
import HoboControl
import HoboCore
import Synchronization
import Testing
@testable import HoboVM

/// The host's side of hobo-agent, against a stand-in agent on the other end of a socket pair: the
/// request line, the frames both ways, and the host's half of a copy. Needs no VM.
@Suite struct GuestAgentTests {
    /// A `GuestAgent` whose every connection is answered by `agent`, run on a thread of its own with
    /// the request's JSON line and the agent's end of the connection.
    func guestAgent(_ agent: @escaping @Sendable ([String: Any], AgentSocket) throws -> Void) -> GuestAgent {
        GuestAgent(connect: {
            var fds: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw AgentError.unreachable("socketpair") }
            let theirs = AgentSocket(fd: fds[1])
            Thread.detachNewThread {
                defer { theirs.close() }
                guard let line = try? theirs.readLine(),
                    let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                else { return }
                try? agent(request, theirs)
            }
            return AgentSocket(fd: fds[0])
        })
    }

    func sendExit(_ status: Int32, on socket: AgentSocket) throws {
        try socket.writeFrame(.exit, withUnsafeBytes(of: status.bigEndian) { Data($0) })
    }

    /// Everything the host sends in data frames, up to the empty one that ends it.
    func receiveData(_ socket: AgentSocket) throws -> Data {
        var data = Data()
        while let (kind, payload) = try socket.readFrame(), kind == .data, !payload.isEmpty { data += payload }
        return data
    }

    final class Output: Sendable {
        let collected = Mutex<[GuestStream: Data]>([:])
        func append(_ stream: GuestStream, _ data: Data) { collected.withLock { $0[stream, default: Data()] += data } }
        func text(_ stream: GuestStream) -> String { String(decoding: collected.withLock { $0[stream] ?? Data() }, as: UTF8.self) }
    }

    /// The request line the stand-in agent was sent, its values as text.
    final class Seen: Sendable {
        private let request = Mutex<[String: String]>([:])
        func record(_ fields: [String: Any]) { request.withLock { $0 = fields.mapValues { "\($0)" } } }
        var fields: [String: String] { request.withLock { $0 } }
        func field(_ name: String) -> String? { fields[name] }
    }

    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "hobo-agent-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func tar(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = arguments
        process.environment = ["COPYFILE_DISABLE": "1"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }

    // MARK: Requests

    @Test func execSendsTheRequestAndRoutesEachStream() async throws {
        let seen = Seen()
        let agent = guestAgent { request, socket in
            seen.record(request)
            try socket.writeFrame(.stdout, Data("out".utf8))
            try socket.writeFrame(.stderr, Data("err".utf8))
            try sendExit(-3, on: socket)
        }
        let output = Output()
        let status = try await agent.stream("echo hi", onOutput: output.append)
        // A negative status is an Int32's bits, not a large UInt32.
        #expect(status == -3)
        #expect(output.text(.stdout) == "out")
        #expect(output.text(.stderr) == "err")
        #expect(seen.fields == ["version": "2", "op": "exec", "command": "echo hi", "user": Conventions.username])
    }

    // `hobo ui` names its tool, which the agent fetches (Agent/tool.go) by `ui-<GOOS>-<GOARCH>`.
    @Test func execNamesTheToolItNeedsAndTheHostServesIt() async throws {
        let seen = Seen()
        let agent = guestAgent { request, socket in
            seen.record(request)
            try sendExit(0, on: socket)
        }
        _ = try await agent.exec(["true"], gui: true, platform: MacVMBundle.self, tool: "ui") { _, _ in }
        #expect(seen.fields["tool"] == "ui")
        // So an agent that fetched hobo-ui before hobo was updated fetches it again.
        let served = try #require(try AgentFetchServer.binary(for: "ui-darwin-arm64"))
        #expect(seen.fields["toolDigest"] == SHA256.hash(data: served).map { String(format: "%02x", $0) }.joined())
        #expect(seen.fields["desktop"] == nil)
        #expect(try AgentFetchServer.binary(for: "ui-darwin-arm64")?.isEmpty == false)
        #expect(try AgentFetchServer.binary(for: "ui-linux-arm64")?.isEmpty == false)
        #expect(try AgentFetchServer.binary(for: "ui-freebsd-arm64") == nil)
    }

    // A Windows agent starts a program itself from the argv (Agent/exec_windows.go), and runs the
    // PowerShell line for anything else; other agents have only the line.
    @Test(arguments: [
        (WindowsVMBundle.self as any VMBundle.Type, true), (MacVMBundle.self, false), (LinuxVMBundle.self, false),
    ])
    func execSendsTheArgvOnlyToAWindowsAgent(platform: any VMBundle.Type, carriesArgv: Bool) async throws {
        let argv = Mutex<[String]?>(nil)
        let command = Mutex<String?>(nil)
        let agent = guestAgent { request, socket in
            argv.withLock { $0 = request["argv"] as? [String] }
            command.withLock { $0 = request["command"] as? String }
            try sendExit(0, on: socket)
        }
        _ = try await agent.exec(["cmd", "/c", "exit 0"], gui: false, platform: platform) { _, _ in }
        #expect(argv.withLock { $0 } == (carriesArgv ? ["cmd", "/c", "exit 0"] : nil))
        #expect(command.withLock { $0 } == platform.agentCommand(["cmd", "/c", "exit 0"], gui: false))
    }

    @Test func anErrorFrameIsARefusal() async throws {
        let agent = guestAgent { _, socket in try socket.writeFrame(.error, Data("unknown request".utf8)) }
        await #expect(throws: AgentError.refused("unknown request")) {
            try await agent.stream("true") { _, _ in }
        }
    }

    @Test func aHangUpBeforeTheExitFrameIsADisconnect() async throws {
        let agent = guestAgent { _, socket in try socket.writeFrame(.stdout, Data("partial".utf8)) }
        await #expect(throws: AgentError.disconnected) {
            try await agent.stream("true") { _, _ in }
        }
    }

    @Test func aDataFrameForACommandIsUnexpected() async throws {
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, Data("x".utf8))
            try sendExit(0, on: socket)
        }
        await #expect(throws: AgentError.unexpectedFrame(.data)) {
            try await agent.stream("true") { _, _ in }
        }
    }

    @Test func reachableOnlyWhenThePingSucceeds() async {
        #expect(await guestAgent { _, socket in try sendExit(0, on: socket) }.isReachable())
        #expect(await !guestAgent { _, socket in try sendExit(1, on: socket) }.isReachable())
        #expect(await !GuestAgent(connect: { throw AgentError.unreachable("booting") }).isReachable())
    }

    /// Whatever a ping is stuck on: an agent that takes it and never answers, or a connection that
    /// never completes, which ignores its task's cancellation as VZ's does (#18).
    enum StuckOn: CaseIterable { case answer, connection }

    /// An agent that loses its first `lost` pings and answers the rest.
    func agentLosing(_ lost: Int, on stuck: StuckOn) -> (agent: GuestAgent, pings: @Sendable () -> Int) {
        let pings = Counter()
        let answering = guestAgent { _, socket in
            if stuck == .answer, pings.value <= lost {
                // Holds the connection open until the host gives up on it.
                _ = try socket.readFrame()
                return
            }
            try sendExit(0, on: socket)
        }
        let agent = GuestAgent(connect: {
            let ping = pings.increment()
            if stuck == .connection, ping <= lost {
                await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            }
            return try await answering.connect()
        })
        return (agent, { pings.value })
    }

    final class Counter: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func increment() -> Int { count.withLock { $0 += 1; return $0 } }
    }

    @Test(.timeLimit(.minutes(1)), arguments: StuckOn.allCases)
    func aLostPingIsGivenUpOnAndTheNextOneGetsThrough(stuck: StuckOn) async throws {
        let (agent, pings) = agentLosing(1, on: stuck)
        try await agent.waitUntilReachable(timeout: .seconds(30), pingLimit: .milliseconds(200))
        #expect(pings() == 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: StuckOn.allCases)
    func waitingForAnAgentThatNeverAnswersEndsAtTheTimeout(stuck: StuckOn) async throws {
        let (agent, _) = agentLosing(.max, on: stuck)
        // The ping's own limit is past the timeout, which cuts it short.
        let error = await #expect(throws: VMError.self) {
            try await agent.waitUntilReachable(timeout: .milliseconds(300), pingLimit: .seconds(600))
        }
        #expect(error.map { "\($0)" } == "timed out waiting for hobo-agent in the guest")
    }

    @Test(.timeLimit(.minutes(1))) func aTimeLimitPassesOnWhatItsBodyReturnsOrThrows() async throws {
        #expect(try await withTimeLimit(.seconds(600), "x") { 7 } == 7)
        await #expect(throws: AgentError.disconnected) {
            try await withTimeLimit(.seconds(600), "x") { throw AgentError.disconnected }
        }
    }

    /// The command must not run on in a guest hobo has given up on.
    @Test(.timeLimit(.minutes(1))) func aCommandPastItsTimeLimitIsHungUpOn() async throws {
        let (hungUp, hangUp) = AsyncStream<Void>.makeStream()
        let agent = guestAgent { _, socket in
            _ = try? socket.readFrame()
            hangUp.yield()
        }
        await #expect(throws: VMError.self) {
            try await withTimeLimit(.milliseconds(200), "x") { try await agent.run("sleep 600", quiet: true) }
        }
        for await _ in hungUp { break }
    }

    /// As Ctrl-C does to a `hobo create` stuck on its guest.
    @Test(.timeLimit(.minutes(1))) func cancellingTheCallerEndsATimeLimitWhoseBodyIgnoresIt() async {
        let (started, start) = AsyncStream<Void>.makeStream()
        let caller = Task {
            try await withTimeLimit(.seconds(600), "x") {
                start.yield()
                await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            }
        }
        for await _ in started { break }
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
    }

    /// The guest must not be sent a command hobo has already reported as timed out.
    @Test(.timeLimit(.minutes(1))) func aConnectionThatCompletesPastTheTimeLimitIsClosedUnused() async throws {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let ours = AgentSocket(fd: fds[0]), theirs = AgentSocket(fd: fds[1])
        defer { theirs.close() }
        let (limitPassed, passLimit) = AsyncStream<Void>.makeStream()
        let agent = GuestAgent(connect: {
            // A task of its own, so that the limit's cancellation doesn't end the wait.
            await Task { for await _ in limitPassed { break } }.value
            return ours
        })
        await #expect(throws: VMError.self) {
            try await withTimeLimit(.milliseconds(100), "x") { try await agent.run("true", quiet: true) }
        }
        passLimit.yield()
        let received = await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: try? theirs.readLine()) }
        }
        #expect(received == nil)
    }

    /// A request of each kind, made whole on `agent`.
    enum Request: CaseIterable, Sendable { case exec, copyToGuest, copyFromGuest, session, clipboard }

    func make(_ request: Request, on agent: GuestAgent) async throws -> Int32 {
        switch request {
        case .exec:
            return try await agent.exec(["true"], gui: false, platform: LinuxVMBundle.self) { _, _ in }
        case .copyToGuest, .copyFromGuest:
            let dir = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appending(path: "file").path
            try Data("f".utf8).write(to: URL(filePath: file))
            let copy = request == .copyToGuest
                ? GuestCopy(direction: .toGuest, sources: [file], destination: "d")
                : GuestCopy(direction: .fromGuest, sources: ["file"], destination: dir.appending(path: "landed").path)
            return try await agent.copy(copy) { _, _ in }
        case .session:
            return try await agent.session(["backend"], gui: false, platform: LinuxVMBundle.self).close()
        case .clipboard:
            return try await agent.clipboard(outgoing: AsyncStream { _ in }) { _ in }
        }
    }

    /// VZ's connection may never complete, and ignores its task's cancellation (#18).
    @Test(.timeLimit(.minutes(1)), arguments: Request.allCases)
    func aConnectionThatNeverOpensFailsTheRequest(request: Request) async {
        let agent = GuestAgent(connectionLimit: .milliseconds(100), connect: {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            throw AgentError.disconnected
        })
        await #expect(throws: AgentError.unreachable("the guest didn't accept the connection within 0.1 seconds")) {
            try await make(request, on: agent)
        }
    }

    /// An agent whose connection opens only at `open`, whatever becomes of the task waiting for it,
    /// and what the guest's end of it receives.
    func agentConnectingLate(limit: Duration) throws -> (agent: GuestAgent, connecting: AsyncStream<Void>, open: () -> Void, received: () async -> Data?) {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let ours = fds[0], theirs = AgentSocket(fd: fds[1])
        let (connecting, connect) = AsyncStream<Void>.makeStream()
        let (opened, open) = AsyncStream<Void>.makeStream()
        let agent = GuestAgent(connectionLimit: limit, connect: {
            connect.yield()
            await Task { for await _ in opened { break } }.value
            // Made here, so nothing in the test keeps it open.
            return AgentSocket(fd: ours)
        })
        return (agent, connecting, { open.yield() }, {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: try? theirs.read(exactly: 1)) }
            }
        })
    }

    @Test(.timeLimit(.minutes(1)), arguments: Request.allCases)
    func aConnectionThatOpensPastItsLimitIsClosedUnused(request: Request) async throws {
        let late = try agentConnectingLate(limit: .milliseconds(100))
        await #expect(throws: AgentError.self) { try await make(request, on: late.agent) }
        late.open()
        // Ends only once the host's end is closed.
        #expect(await late.received() == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Request.allCases)
    func aConnectionThatOpensAfterItsCallerIsCancelledIsClosedUnused(request: Request) async throws {
        let late = try agentConnectingLate(limit: .seconds(600))
        let agent = late.agent
        let caller = Task { try await make(request, on: agent) }
        for await _ in late.connecting { break }
        caller.cancel()
        // At once, though the connection is still opening.
        await #expect(throws: CancellationError.self) { try await caller.value }
        late.open()
        #expect(await late.received() == nil)
    }

    /// Above all a disk resize, which must not be cut short.
    @Test(.timeLimit(.minutes(1)), arguments: Request.allCases)
    func aRequestOnceConnectedOutlastsTheConnectionLimit(request: Request) async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("f".utf8).write(to: dir.appending(path: "file"))
        let archive = try tar(["-c", "-f", "-", "-C", dir.path, "file"])
        let answering = guestAgent { _, socket in
            if request == .copyToGuest { _ = try receiveData(socket) }
            Thread.sleep(forTimeInterval: 1.5)
            if request == .copyFromGuest {
                try socket.writeFrame(.data, archive)
                try socket.writeFrame(.data, Data())
            }
            try sendExit(0, on: socket)
        }
        let agent = GuestAgent(connectionLimit: .milliseconds(500), connect: answering.connect)
        #expect(try await make(request, on: agent) == 0)
    }

    /// As a provision's next step during a snapshot save, which can take longer than the limit.
    @Test(.timeLimit(.minutes(1))) func theConnectionLimitDoesntCountTheTimeTheVMIsPaused() async throws {
        let paused = Mutex(true)
        let answering = guestAgent { _, socket in try sendExit(0, on: socket) }
        let agent = GuestAgent(connectionLimit: .milliseconds(200), isPaused: { paused.withLock { $0 } }, connect: {
            try await Task.sleep(for: .seconds(1))
            return try await answering.connect()
        })
        #expect(try await agent.run("true", quiet: true) == 0)
        // Once the guest runs on, the limit does count.
        let stuck = GuestAgent(connectionLimit: .milliseconds(100), isPaused: { paused.withLock { $0 } }, connect: {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            throw AgentError.disconnected
        })
        let request = Task { try await stuck.run("true", quiet: true) }
        try await Task.sleep(for: .milliseconds(300))
        paused.withLock { $0 = false }
        await #expect(throws: AgentError.self) { try await request.value }
    }

    /// A frame longer than the agent's limit goes as several, which read back as the whole.
    @Test func aLongPayloadIsSplitIntoFramesTheAgentAccepts() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let writer = AgentSocket(fd: fds[0]), reader = AgentSocket(fd: fds[1])
        let payload = Data((0..<(AgentFrame.maxPayload + 10)).map { UInt8(truncatingIfNeeded: $0) })
        Thread.detachNewThread {
            try? writer.writeFrame(.stdout, payload)
            writer.close()
        }
        var lengths: [Int] = []
        var received = Data()
        while let (kind, chunk) = try reader.readFrame() {
            #expect(kind == .stdout)
            lengths.append(chunk.count)
            received += chunk
        }
        #expect(lengths == [AgentFrame.maxPayload, 10])
        #expect(received == payload)
    }

    // MARK: Copies

    @Test func putSendsEachSourceUnderItsOwnName() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appending(path: "tree/sub"), withIntermediateDirectories: true)
        try Data("b".utf8).write(to: dir.appending(path: "tree/sub/b.txt"))
        try Data("one".utf8).write(to: dir.appending(path: "one.txt"))
        let archive = dir.appending(path: "sent.tar")
        let seen = Seen()
        let agent = guestAgent { request, socket in
            seen.record(request)
            try receiveData(socket).write(to: archive)
            try sendExit(0, on: socket)
        }
        let copy = GuestCopy(direction: .toGuest, sources: [dir.appending(path: "tree").path, dir.appending(path: "one.txt").path], destination: "dest")
        #expect(try await agent.copy(copy) { _, _ in } == 0)
        #expect(seen.field("op") == "put")
        #expect(seen.field("destination") == "dest")
        #expect(seen.field("single") == "0")
        #expect(seen.field("replace") == "0")
        let names = String(decoding: try tar(["-t", "-f", archive.path]), as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(Set(names).isSuperset(of: ["./tree/sub/b.txt", "./one.txt"]))
    }

    /// As scp does, a source it can't send is reported and fails the copy, though the rest went.
    @Test func putFailsForASkippedSourceEvenWhenTheAgentSucceeds() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("f".utf8).write(to: dir.appending(path: "file"))
        let agent = guestAgent { _, socket in
            _ = try receiveData(socket)
            try sendExit(0, on: socket)
        }
        let output = Output()
        let missing = dir.appending(path: "missing").path
        let copy = GuestCopy(direction: .toGuest, sources: [missing, dir.appending(path: "file").path], destination: "d")
        #expect(try await agent.copy(copy, onOutput: output.append) == 1)
        #expect(output.text(.stderr).contains("\(missing): no such file or directory"))
    }

    @Test func putRefusesTheFilesystemRoot() async throws {
        let agent = GuestAgent(connect: { Issue.record("connected"); throw AgentError.unreachable("") })
        let output = Output()
        let copy = GuestCopy(direction: .toGuest, sources: ["/"], destination: "d")
        #expect(try await agent.copy(copy, onOutput: output.append) == 1)
        #expect(output.text(.stderr).contains("/: is the filesystem root"))
    }

    @Test func putWithNothingToSendNeverConnects() async throws {
        let agent = GuestAgent(connect: { Issue.record("connected"); throw AgentError.unreachable("") })
        let copy = GuestCopy(direction: .toGuest, sources: ["/nonexistent-\(UUID().uuidString)"], destination: "d")
        #expect(try await agent.copy(copy) { _, _ in } == 1)
    }

    /// `hobo cp vm:tree renamed`: a single source becomes the destination itself, and the
    /// staging directory it was extracted into is gone.
    @Test func getOfASingleSourceBecomesTheDestination() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest.appending(path: "tree"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: guest.appending(path: "tree/a.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", guest.path, "tree"])
        let host = dir.appending(path: "host")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        let seen = Seen()
        let agent = guestAgent { request, socket in
            seen.record(request)
            try socket.writeFrame(.data, stream)
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let copy = GuestCopy(direction: .fromGuest, sources: ["tree"], destination: host.appending(path: "renamed").path)
        #expect(try await agent.copy(copy) { _, _ in } == 0)
        #expect(seen.field("op") == "get")
        #expect(try String(contentsOf: host.appending(path: "renamed/a.txt"), encoding: .utf8) == "a")
        #expect(try FileManager.default.contentsOfDirectory(atPath: host.path) == ["renamed"])
    }

    /// `hobo cp vm:a.txt out/logs/a.txt` makes `out/logs`, as a copy into the guest makes the
    /// directories above its destination; a copy that brings nothing leaves none behind.
    @Test func getMakesTheDirectoriesAboveADestinationThatIsntThere() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a".utf8).write(to: dir.appending(path: "a.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", dir.path, "a.txt"])
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, stream)
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let destination = dir.appending(path: "out/logs/a.txt")
        #expect(try await agent.copy(GuestCopy(direction: .fromGuest, sources: ["a.txt"], destination: destination.path)) { _, _ in } == 0)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "a")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == ["a.txt"])

        let empty = try tar(["-c", "-f", "-", "-T", "/dev/null"])
        let nothing = guestAgent { _, socket in
            try socket.writeFrame(.data, empty)
            try socket.writeFrame(.data, Data())
            try sendExit(1, on: socket)
        }
        let missing = GuestCopy(direction: .fromGuest, sources: ["gone"], destination: dir.appending(path: "other/deep/gone").path)
        #expect(try await nothing.copy(missing) { _, _ in } == 1)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "other").path))
    }

    /// `hobo cp --replace vm:tree out/`: the tree that was in `out` goes, its neighbours stay, and
    /// no staging directory is left.
    @Test func getWithReplaceRemovesWhatASourceLandsOn() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest.appending(path: "tree"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: guest.appending(path: "tree/new.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", guest.path, "tree"])
        let host = dir.appending(path: "host")
        try FileManager.default.createDirectory(at: host.appending(path: "tree"), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: host.appending(path: "tree/stale.txt"))
        try Data("other".utf8).write(to: host.appending(path: "other.txt"))
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, stream)
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let merge = GuestCopy(direction: .fromGuest, sources: ["tree"], destination: host.path)
        #expect(try await agent.copy(merge) { _, _ in } == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: host.appending(path: "tree").path).sorted() == ["new.txt", "stale.txt"])
        let replace = GuestCopy(direction: .fromGuest, sources: ["tree"], destination: host.path, replace: true)
        #expect(try await agent.copy(replace) { _, _ in } == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: host.appending(path: "tree").path) == ["new.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: host.path).sorted() == ["other.txt", "tree"])
    }

    /// `hobo cp --replace vm:C:\x\tree out/tree`: a source onto a directory of its own name is that
    /// directory, not a second `tree` inside it, as `putTar` takes it in the guest.
    @Test func getOntoADirectoryOfItsOwnNameIsThatDirectory() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest.appending(path: "tree"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: guest.appending(path: "tree/new.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", guest.path, "tree"])
        let tree = dir.appending(path: "host/tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: tree.appending(path: "stale.txt"))
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, stream)
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let merge = GuestCopy(direction: .fromGuest, sources: [#"C:\x\tree"#], destination: tree.path)
        #expect(try await agent.copy(merge) { _, _ in } == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.path).sorted() == ["new.txt", "stale.txt"])
        let replace = GuestCopy(direction: .fromGuest, sources: ["x/tree"], destination: tree.path, replace: true)
        #expect(try await agent.copy(replace) { _, _ in } == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.path) == ["new.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.deletingLastPathComponent().path) == ["tree"])
        // A trailing slash still copies into it.
        let into = GuestCopy(direction: .fromGuest, sources: ["x/tree"], destination: tree.path + "/")
        #expect(try await agent.copy(into) { _, _ in } == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.path).sorted() == ["new.txt", "tree"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.appending(path: "tree").path) == ["new.txt"])
    }

    /// The host matches a guest source to a destination of its own name by the name the source
    /// arrives under, so a `~` or `.` source, named only in the guest, lands on a directory of its
    /// own name too, with the stream arriving in small frames.
    @Test func getOfAHomeOrDotSourceOntoADirectoryOfItsOwnNameIsThatDirectory() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest.appending(path: "hobo"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: guest.appending(path: "hobo/new.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", guest.path, "hobo"])
        let home = dir.appending(path: "host/hobo")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let agent = guestAgent { _, socket in
            var rest = stream[...]
            while !rest.isEmpty {
                try socket.writeFrame(.data, Data(rest.prefix(100)))
                rest = rest.dropFirst(100)
            }
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        for source in ["~", "."] {
            #expect(try await agent.copy(GuestCopy(direction: .fromGuest, sources: [source], destination: home.path)) { _, _ in } == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == ["new.txt"], "\(source)")
        }
    }

    /// The host's tar stops reading at the end-of-archive blocks, so what a stream has after them
    /// (a tar's padding to its record size) can find it gone. The copy still lands, with no error.
    @Test func getLandsWhenTheHostsTarExitsBeforeTheStreamEnds() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: guest.appending(path: "new.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", guest.path, "new.txt"])
        let host = dir.appending(path: "host")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, stream)
            // Far more than a pipe holds, so writing it fails once tar has exited.
            for _ in 0..<64 { try socket.writeFrame(.data, Data(count: 64 << 10)) }
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        #expect(try await agent.copy(GuestCopy(direction: .fromGuest, sources: ["new.txt"], destination: host.path)) { _, _ in } == 0)
        #expect(try Data(contentsOf: host.appending(path: "new.txt")) == Data("new".utf8))
    }

    /// A tar that fails partway still fails the copy, though its pipe breaks the same way.
    @Test func getFailsWhenTheHostsTarFailsPartway() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = dir.appending(path: "host")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        let agent = guestAgent { _, socket in
            for _ in 0..<64 { try socket.writeFrame(.data, Data(repeating: 0x41, count: 64 << 10)) }
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let output = Output()
        #expect(try await agent.copy(GuestCopy(direction: .fromGuest, sources: ["x"], destination: host.path), onOutput: output.append) == 1)
        #expect(output.text(.stderr).hasPrefix("tar: "))
        #expect(try FileManager.default.contentsOfDirectory(atPath: host.path).isEmpty)
    }

    /// A source never lands on something of the other kind, with or without `--replace`: the copy
    /// fails, nothing moves, and what was there stays, as the agent's putTar refuses it.
    @Test func getRefusesToSwapAFileAndADirectory() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest.appending(path: "tree"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: guest.appending(path: "tree/new.txt"))
        try Data("new".utf8).write(to: guest.appending(path: "notes"))
        let host = dir.appending(path: "host")
        try FileManager.default.createDirectory(at: host.appending(path: "notes"), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: host.appending(path: "notes/kept.txt"))
        try Data("plain".utf8).write(to: host.appending(path: "plain"))
        try Data("tree".utf8).write(to: host.appending(path: "tree"))
        let before = try FileManager.default.subpathsOfDirectory(atPath: host.path).sorted()
        for replace in [false, true] {
            for (source, destination) in [("tree", "plain"), ("tree", ""), ("notes", "")] {
                let stream = try tar(["-c", "-f", "-", "-C", guest.path, source])
                let agent = guestAgent { _, socket in
                    try socket.writeFrame(.data, stream)
                    try socket.writeFrame(.data, Data())
                    try sendExit(0, on: socket)
                }
                let output = Output()
                let copy = GuestCopy(direction: .fromGuest, sources: [source], destination: host.appending(path: destination).path, replace: replace)
                #expect(try await agent.copy(copy, onOutput: output.append) == 1, "\(source) onto \(destination)")
                #expect(output.text(.stderr).contains("directory"), "\(output.text(.stderr))")
                #expect(try FileManager.default.subpathsOfDirectory(atPath: host.path).sorted() == before)
            }
        }
    }

    /// A file onto a directory of its own name goes inside it, as scp puts it: only a directory is
    /// that directory.
    @Test func getOfAFileOntoADirectoryOfItsOwnNameGoesInside() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let guest = dir.appending(path: "guest")
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: guest.appending(path: "notes"))
        let stream = try tar(["-c", "-f", "-", "-C", guest.path, "notes"])
        let notes = dir.appending(path: "host/notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: notes.appending(path: "kept.txt"))
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, stream)
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        for replace in [false, true] {
            let copy = GuestCopy(direction: .fromGuest, sources: ["notes"], destination: notes.path, replace: replace)
            #expect(try await agent.copy(copy) { _, _ in } == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: notes.path).sorted() == ["kept.txt", "notes"])
        }
    }

    /// A guest that has nothing to send (its source is missing) fails the copy, and what `--replace`
    /// would have removed is still there.
    @Test func getWithReplaceKeepsTheDestinationWhenNothingArrives() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appending(path: "tree"), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: dir.appending(path: "tree/stale.txt"))
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, Data())
            try sendExit(1, on: socket)
        }
        let copy = GuestCopy(direction: .fromGuest, sources: ["tree"], destination: dir.path, replace: true)
        #expect(try await agent.copy(copy) { _, _ in } == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["tree"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "tree").path) == ["stale.txt"])
    }

    @Test func putAsksTheAgentToReplace() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: dir.appending(path: "one.txt"))
        let seen = Seen()
        let agent = guestAgent { request, socket in
            seen.record(request)
            _ = try receiveData(socket)
            try sendExit(0, on: socket)
        }
        let copy = GuestCopy(direction: .toGuest, sources: [dir.appending(path: "one.txt").path], destination: "dest", replace: true)
        #expect(try await agent.copy(copy) { _, _ in } == 0)
        #expect(seen.field("replace") == "1")
        #expect(seen.field("single") == "1")
    }

    @Test func getIntoAnExistingDirectoryKeepsTheSourcesNames() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: dir.appending(path: "one.txt"))
        let stream = try tar(["-c", "-f", "-", "-C", dir.path, "one.txt"])
        let host = dir.appending(path: "host")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, stream)
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let copy = GuestCopy(direction: .fromGuest, sources: ["one.txt", "two.txt"], destination: host.path)
        #expect(try await agent.copy(copy) { _, _ in } == 0)
        #expect(try String(contentsOf: host.appending(path: "one.txt"), encoding: .utf8) == "one")
    }

    /// Like scp, a destination that has to be a directory and isn't fails before anything is asked of the guest.
    @Test func getRefusesADestinationThatIsntTheDirectoryItMustBe() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let agent = GuestAgent(connect: { Issue.record("connected"); throw AgentError.unreachable("") })
        let output = Output()
        let slashed = GuestCopy(direction: .fromGuest, sources: ["a"], destination: dir.appending(path: "missing").path + "/")
        #expect(try await agent.copy(slashed, onOutput: output.append) == 1)
        #expect(output.text(.stderr).contains("no such directory"))
        let several = GuestCopy(direction: .fromGuest, sources: ["a", "b"], destination: dir.appending(path: "file").path)
        #expect(try await agent.copy(several, onOutput: output.append) == 1)
        #expect(output.text(.stderr).contains("not a directory"))
    }

    /// A stream tar can't extract fails the copy, and leaves no staging directory behind.
    @Test func getFailsWhenTheHostsTarDoes() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let agent = guestAgent { _, socket in
            try socket.writeFrame(.data, Data(repeating: 0x41, count: 4096))
            try socket.writeFrame(.data, Data())
            try sendExit(0, on: socket)
        }
        let output = Output()
        let copy = GuestCopy(direction: .fromGuest, sources: ["a"], destination: dir.appending(path: "out").path)
        #expect(try await agent.copy(copy, onOutput: output.append) == 1)
        #expect(output.text(.stderr).hasPrefix("tar: "))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    // MARK: Links on the host

    /// Lands what `fill` makes in the staging directory, as a copy out of a guest would.
    func land(_ copy: GuestCopy, output: Output = Output(), fill: @escaping (URL) throws -> Void) async throws -> Int32 {
        try await HostLanding.receive(copy, onOutput: output.append) { staging in
            try fill(staging)
            return 0
        }
    }

    func link(_ url: URL, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// A link inside the destination where a directory arrives is replaced, as a file there would
    /// be, and nothing lands where it pointed, with or without `--replace` on the outer directory.
    @Test func getReplacesALinkInsideTheDestinationAndNeverMergesThroughIt() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let elsewhere = dir.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: elsewhere.appending(path: "tool"))
        let results = dir.appending(path: "results")
        try FileManager.default.createDirectory(at: results.appending(path: "out"), withIntermediateDirectories: true)
        try link(results.appending(path: "out/logs"), to: elsewhere.path)
        let copy = GuestCopy(direction: .fromGuest, sources: ["out"], destination: results.path)
        #expect(
            try await land(copy) { staging in
                try FileManager.default.createDirectory(at: staging.appending(path: "out/logs"), withIntermediateDirectories: true)
                try Data("new".utf8).write(to: staging.appending(path: "out/logs/tool"))
            } == 0)
        #expect(try String(contentsOf: elsewhere.appending(path: "tool"), encoding: .utf8) == "kept")
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path) == ["tool"])
        #expect(!isLink(results.appending(path: "out/logs")))
        #expect(try String(contentsOf: results.appending(path: "out/logs/tool"), encoding: .utf8) == "new")
    }

    /// A copy's top-level entry and what is there of its name meet as file and directory when
    /// either is a link: the copy is refused, and nothing moves out of or into where a link points.
    @Test func getRefusesATopLevelLinkMeetingADirectory() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let elsewhere = dir.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: elsewhere.appending(path: "tool"))
        let results = dir.appending(path: "results")
        try FileManager.default.createDirectory(at: results.appending(path: "tools"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: results.appending(path: "tools/mine"))
        try link(results.appending(path: "out"), to: elsewhere.path)
        let before = try FileManager.default.subpathsOfDirectory(atPath: dir.path).sorted()
        for replace in [false, true] {
            // A link arriving where a directory of its name is.
            let arrivingLink = GuestCopy(direction: .fromGuest, sources: ["tools"], destination: results.path, replace: replace)
            #expect(try await land(arrivingLink) { try self.link($0.appending(path: "tools"), to: elsewhere.path) } == 1)
            // A directory arriving where a link of its name is.
            let arrivingDirectory = GuestCopy(direction: .fromGuest, sources: ["out"], destination: results.path, replace: replace)
            #expect(
                try await land(arrivingDirectory) { staging in
                    try FileManager.default.createDirectory(at: staging.appending(path: "out"), withIntermediateDirectories: true)
                    try Data("new".utf8).write(to: staging.appending(path: "out/tool"))
                } == 1)
            #expect(try FileManager.default.subpathsOfDirectory(atPath: dir.path).sorted() == before)
            #expect(try String(contentsOf: elsewhere.appending(path: "tool"), encoding: .utf8) == "kept")
        }
    }

    /// The destination named on the command line is followed when it is a link: a copy into it, or
    /// onto it as a directory of its own name, lands where it points, and the link stays.
    @Test func getFollowsADestinationThatIsALink() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Named apart from the link, so a copy onto the link goes by the link's name.
        let real = dir.appending(path: "real/target")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: real.appending(path: "stale.txt"))
        try FileManager.default.createDirectory(at: dir.appending(path: "links"), withIntermediateDirectories: true)
        let tree = dir.appending(path: "links/tree")
        try link(tree, to: real.path)
        func arriving(_ name: String) -> (URL) throws -> Void {
            { staging in
                try FileManager.default.createDirectory(at: staging.appending(path: name), withIntermediateDirectories: true)
                try Data("new".utf8).write(to: staging.appending(path: "\(name)/new.txt"))
            }
        }
        #expect(try await land(GuestCopy(direction: .fromGuest, sources: ["other"], destination: tree.path), fill: arriving("other")) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.appending(path: "other").path) == ["new.txt"])
        let replace = GuestCopy(direction: .fromGuest, sources: ["tree"], destination: tree.path, replace: true)
        #expect(try await land(replace, fill: arriving("tree")) == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path) == ["new.txt"])
        #expect(isLink(tree))
    }

    /// A destination that is a link is followed to the end, `/tmp` included, whose usual resolving
    /// leaves it a link that a copy onto it as a directory of its own name would replace.
    @Test func aFollowedDestinationIsNeverALink() throws {
        let tmp = HostLanding.followed(URL(filePath: "/tmp"))
        #expect(!isLink(tmp))
        #expect(HostLanding.kind(at: tmp) == .directory)
    }

    /// Links that arrive pointing outside the destination land as links, each named in a warning;
    /// one that stays inside it lands with none.
    @Test func getWarnsOfEachLinkThatPointsOutsideTheDestination() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let results = dir.appending(path: "results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let output = Output()
        let copy = GuestCopy(direction: .fromGuest, sources: ["out"], destination: results.path)
        let status = try await land(copy, output: output) { staging in
            let out = staging.appending(path: "out")
            try FileManager.default.createDirectory(at: out.appending(path: "venv/bin"), withIntermediateDirectories: true)
            try self.link(out.appending(path: "venv/bin/python"), to: "/usr/bin/python3")
            try self.link(out.appending(path: "up"), to: "../../x")
            try self.link(out.appending(path: "sibling"), to: "../neighbour")
            try self.link(out.appending(path: "venv/bin/inside"), to: "../../up")
        }
        #expect(status == 0)
        let landed = results.resolvingSymlinksInPath().appending(path: "out")
        let warnings = output.text(.stderr).split(separator: "\n").map(String.init).sorted()
        #expect(
            warnings == [
                "warning: \(landed.appending(path: "up").path) is a link to ../../x, outside \(results.path)",
                "warning: \(landed.appending(path: "venv/bin/python").path) is a link to /usr/bin/python3, outside \(results.path)",
            ])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: results.appending(path: "out/venv/bin/python").path) == "/usr/bin/python3")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: results.appending(path: "out/up").path) == "../../x")
    }

    /// A directory that lands as the destination itself, whether a new name or a linked directory
    /// of its own name, warns of a link directly in it that climbs out, named by the path the user gave.
    @Test func getWarnsOfALinkClimbingOutOfADirectoryLandingAsTheDestination() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appending(path: "real/tree")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appending(path: "links"), withIntermediateDirectories: true)
        let tree = dir.appending(path: "links/tree")
        try link(tree, to: real.path)
        for destination in [tree, dir.appending(path: "fresh")] {
            let output = Output()
            let copy = GuestCopy(direction: .fromGuest, sources: ["tree"], destination: destination.path)
            let status = try await land(copy, output: output) { staging in
                let arrived = staging.appending(path: "tree")
                try FileManager.default.createDirectory(at: arrived, withIntermediateDirectories: true)
                try self.link(arrived.appending(path: "up"), to: "../x")
                try self.link(arrived.appending(path: "inside"), to: "x")
            }
            #expect(status == 0)
            #expect(
                output.text(.stderr)
                    == "warning: \(destination.appending(path: "up").path) is a link to ../x, outside \(destination.path)\n")
        }
    }

    // MARK: Clipboard

    /// Every clipboard text the host sends, until it hangs up.
    func receiveTexts(_ socket: AgentSocket, count: Int) throws -> [String] {
        var texts: [String] = []
        var text = Data()
        while texts.count < count, let (kind, payload) = try socket.readFrame() {
            guard kind == .text else { throw AgentError.unexpectedFrame(kind) }
            if payload.isEmpty { texts.append(String(decoding: text, as: UTF8.self)); text = Data() } else { text += payload }
        }
        return texts
    }

    func sendText(_ text: String, on socket: AgentSocket) throws {
        try socket.writeFrame(.text, Data(text.utf8))
        try socket.writeFrame(.text, Data())
    }

    @Test func clipboardSendsAndReceivesTextsWholeAcrossFrames() async throws {
        let seen = Seen()
        let fromHost = Mutex<[String]>([])
        let big = String(repeating: "é", count: AgentFrame.maxPayload) // Two frames' worth of UTF-8.
        let agent = guestAgent { request, socket in
            seen.record(request)
            let texts = try receiveTexts(socket, count: 2)
            fromHost.withLock { $0 = texts }
            try sendText(big, on: socket)
            // Over the limit: dropped whole, and the next still arrives.
            try sendText(String(repeating: "x", count: ClipboardSync.maxText + 1), on: socket)
            try sendText("after", on: socket)
            try sendExit(0, on: socket)
        }
        let (outgoing, continuation) = AsyncStream.makeStream(of: String.self)
        continuation.yield("one")
        continuation.yield("two\nlines")
        let received = Mutex<[String]>([])
        let status = try await agent.clipboard(outgoing: outgoing) { text in received.withLock { $0.append(text) } }
        #expect(status == 0)
        #expect(seen.fields == ["version": "2", "op": "clipboard", "user": Conventions.username])
        #expect(fromHost.withLock { $0 } == ["one", "two\nlines"])
        #expect(received.withLock { $0 } == [big, "after"])
    }

    // MARK: Sessions

    /// The host's stdin frames up to the next newline, or nil at the empty one that closes its input.
    func receiveStdinLine(_ socket: AgentSocket) throws -> String? {
        var line = Data()
        while let (kind, payload) = try socket.readFrame(), kind == .stdin {
            if payload.isEmpty { return nil }
            line += payload
            if line.last == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
        }
        return nil
    }

    @Test func aSessionAnswersEachLineWithTheNextItPrintsAndCloseEndsItsInput() async throws {
        let seen = Seen()
        let closed = Mutex(false)
        let agent = guestAgent { request, socket in
            seen.record(request)
            while let line = try receiveStdinLine(socket) {
                // An answer split across frames, with stderr between, is still one line.
                let answer = "got " + line.dropLast()
                try socket.writeFrame(.stdout, Data(answer.prefix(3).utf8))
                try socket.writeFrame(.stderr, Data("noise\n".utf8))
                try socket.writeFrame(.stdout, Data((answer.dropFirst(3) + "\n").utf8))
            }
            closed.withLock { $0 = true }
            try sendExit(0, on: socket)
        }
        let session = try await agent.session(["backend"], gui: false, platform: LinuxVMBundle.self)
        #expect(try session.send(Data("one".utf8)) == Data("got one".utf8))
        #expect(try session.send(Data("two".utf8)) == Data("got two".utf8))
        #expect(try session.close() == 0)
        #expect(closed.withLock { $0 })
        #expect(seen.fields["op"] == "exec")
        #expect(seen.fields["stdin"] == "1")
    }

    @Test func aSessionWhoseCommandExitsSaysSoWithWhatItPrintedToStderr() async throws {
        let agent = guestAgent { _, socket in
            _ = try receiveStdinLine(socket)
            try socket.writeFrame(.stderr, Data("Traceback: no AT-SPI bus\n".utf8))
            try sendExit(2, on: socket)
        }
        let session = try await agent.session(["backend"], gui: false, platform: LinuxVMBundle.self)
        #expect(throws: AgentError.refused("the command exited with status 2: Traceback: no AT-SPI bus")) {
            try session.send(Data("hello".utf8))
        }
        // Already exited: close sends nothing more and gives its status.
        #expect(try session.close() == 2)
    }

    @Test func cancellingTheClipboardHangsUp() async throws {
        let hungUp = Mutex(false)
        let agent = guestAgent { _, socket in
            // Waits for the host to hang up, as the agent's relay does.
            while (try? socket.readFrame()) != nil {}
            hungUp.withLock { $0 = true }
        }
        let (outgoing, _) = AsyncStream.makeStream(of: String.self)
        let task = Task { try await agent.clipboard(outgoing: outgoing) { _ in } }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        try await Task.sleep(for: .milliseconds(50))
        #expect(hungUp.withLock { $0 })
    }
}
