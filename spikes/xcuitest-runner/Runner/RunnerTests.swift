import XCTest

// One "test" that never ends: it listens on 127.0.0.1:$HOBO_RUNNER_PORT (default 22087) and
// serves line-delimited JSON requests, one response line each. The simulator shares the host's
// network, so the host connects to the same address. Everything runs on the main thread, as
// XCUITest wants: accept and read block it, and each XCUITest call spins it as needed.
final class RunnerTests: XCTestCase {
    @MainActor
    func testServe() throws {
        continueAfterFailure = true
        let port = UInt16(ProcessInfo.processInfo.environment["HOBO_RUNNER_PORT"] ?? "") ?? 22087
        let server = try Listener(port: port)
        NSLog("hobo-runner: listening on \(port)")
        while true {
            let conn = server.accept()
            var reader = LineReader(fd: conn)
            while let line = reader.next() {
                let started = Date()
                var reply: [String: Any]
                lastIssue = nil
                do {
                    let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] ?? [:]
                    if request["cmd"] as? String == "quit" { close(conn); return }
                    reply = try handle(request)
                    reply["ok"] = true
                } catch {
                    reply = ["ok": false, "error": "\(error)"]
                }
                if let lastIssue { reply["ok"] = false; reply["error"] = lastIssue }
                reply["ms"] = Int(Date().timeIntervalSince(started) * 1000)
                var data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{\"ok\":false}".utf8)
                data.append(0x0A)
                _ = data.withUnsafeBytes { write(conn, $0.baseAddress, $0.count) }
            }
            close(conn)
        }
    }

    // XCTest reports every failure here. A failed UI action (an element gone between the
    // query and the tap) is unrecoverable: recorded, it ends the test, which is the server.
    // So the issue is kept for the reply and not passed on.
    var lastIssue: String?
    override func record(_ issue: XCTIssue) {
        NSLog("hobo-runner: issue: \(issue.compactDescription)")
        lastIssue = issue.compactDescription
    }

    struct Failure: Error, CustomStringConvertible { var description: String }

    @MainActor
    func handle(_ r: [String: Any]) throws -> [String: Any] {
        func str(_ k: String) throws -> String {
            guard let v = r[k] as? String else { throw Failure(description: "missing \(k)") }
            return v
        }
        func num(_ k: String, _ d: Double? = nil) throws -> Double {
            if let v = r[k] as? Double { return v }
            if let v = r[k] as? Int { return Double(v) }
            if let d { return d }
            throw Failure(description: "missing \(k)")
        }
        func app() throws -> XCUIApplication { XCUIApplication(bundleIdentifier: try str("app")) }
        // Querying an app that isn't running is a test failure, which ends the test (the
        // server), so everything but launch and state checks first.
        func running() throws -> XCUIApplication {
            let a = try app()
            guard a.state == .runningForeground || a.state == .runningBackground else {
                throw Failure(description: "\(try str("app")) is not running (state \(a.state.rawValue))")
            }
            return a
        }
        // Screen coordinates (points, portrait-up origin top left) through the springboard,
        // which spans the whole screen whatever app is in front.
        func point(_ x: Double, _ y: Double) -> XCUICoordinate {
            XCUIApplication(bundleIdentifier: "com.apple.springboard")
                .coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
        }
        switch try str("cmd") {
        case "ping":
            return [:]
        case "launch":
            let a = try app(); a.launch(); return ["state": a.state.rawValue]
        case "activate":
            let a = try app(); a.activate(); return ["state": a.state.rawValue]
        case "state":
            return ["state": try app().state.rawValue]
        case "snapshot":
            let snap = try running().snapshot()
            return ["tree": node(snap)]
        case "debug":
            return ["text": try running().debugDescription]
        case "tap":
            point(try num("x"), try num("y")).tap(); return [:]
        case "tapElement":
            let a = try running()
            let q = a.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR label == %@", try str("match"), try str("match")))
            let e = q.firstMatch
            guard e.waitForExistence(timeout: 2) else { throw Failure(description: "no element \(try str("match"))") }
            e.tap(); return ["frame": rect(e.frame)]
        case "type":
            // typeText goes to the element with keyboard focus; on the app element it needs one.
            try running().typeText(try str("text")); return [:]
        case "key":
            let mods = (r["mods"] as? [String] ?? []).reduce(into: XCUIElement.KeyModifierFlags()) { m, s in
                switch s {
                case "ctrl": m.insert(.control)
                case "shift": m.insert(.shift)
                case "cmd": m.insert(.command)
                case "alt": m.insert(.option)
                default: break
                }
            }
            let name = try str("key")
            let keys: [String: XCUIKeyboardKey] = [
                "escape": .escape, "tab": .tab, "return": .return, "delete": .delete,
                "up": .upArrow, "down": .downArrow, "left": .leftArrow, "right": .rightArrow,
                "space": .space,
            ]
            let key = keys[name].map { $0.rawValue } ?? name
            try running().typeKey(key, modifierFlags: mods); return [:]
        case "swipe":
            point(try num("x1"), try num("y1")).press(forDuration: 0.05, thenDragTo: point(try num("x2"), try num("y2")))
            return [:]
        case "longpress":
            point(try num("x"), try num("y")).press(forDuration: try num("seconds", 1.0)); return [:]
        case "rotate":
            let o: [String: UIDeviceOrientation] = ["portrait": .portrait, "left": .landscapeLeft, "right": .landscapeRight, "upsidedown": .portraitUpsideDown]
            guard let v = o[try str("to")] else { throw Failure(description: "bad orientation") }
            XCUIDevice.shared.orientation = v
            return ["orientation": XCUIDevice.shared.orientation.rawValue]
        case "keyboard":
            let a = try running()
            return ["shown": a.keyboards.count > 0, "frame": a.keyboards.count > 0 ? rect(a.keyboards.firstMatch.frame) : [:]]
        case "home":
            XCUIDevice.shared.press(.home); return [:]
        case "screenshot":
            let png = XCUIScreen.main.screenshot().pngRepresentation
            return ["bytes": png.count]
        default:
            throw Failure(description: "unknown cmd")
        }
    }

    nonisolated func rect(_ r: CGRect) -> [String: Double] {
        ["x": r.origin.x, "y": r.origin.y, "w": r.size.width, "h": r.size.height]
    }

    @MainActor func node(_ s: XCUIElementSnapshot) -> [String: Any] {
        var d: [String: Any] = ["type": s.elementType.rawValue, "frame": rect(s.frame)]
        if !s.identifier.isEmpty { d["id"] = s.identifier }
        if !s.label.isEmpty { d["label"] = s.label }
        if let v = s.value { d["value"] = "\(v)" }
        if let t = s.title as String?, !t.isEmpty { d["title"] = t }
        if !s.isEnabled { d["enabled"] = false }
        if s.hasFocus { d["focused"] = true }
        if s.isSelected { d["selected"] = true }
        let kids = s.children.map(node)
        if !kids.isEmpty { d["children"] = kids }
        return d
    }
}

struct Listener {
    let fd: Int32
    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0, listen(fd, 4) == 0 else { throw RunnerTests.Failure(description: "bind: \(errno)") }
    }
    func accept() -> Int32 { Darwin.accept(fd, nil, nil) }
}

struct LineReader {
    let fd: Int32
    var buffer = Data()
    init(fd: Int32) { self.fd = fd }
    mutating func next() -> String? {
        while true {
            if let i = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...i)
                return line
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}
