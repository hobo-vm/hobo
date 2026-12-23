import Foundation
import Synchronization
import Testing

@Suite struct OneGuestAtATimeTests {
    private struct Failure: Error {}

    /// Also when some of them throw, which must give the turn to the next.
    @Test(.timeLimit(.minutes(1))) func functionsThatShareATurnNeverOverlap() async {
        let turn = OneGuestAtATime.Turn()
        let counts = Mutex((running: 0, most: 0, ran: 0))
        await withTaskGroup(of: Void.self) { group in
            for index in 0 ..< 20 {
                group.addTask {
                    try? await turn.run {
                        counts.withLock {
                            $0.running += 1
                            $0.most = max($0.most, $0.running)
                            $0.ran += 1
                        }
                        try? await Task.sleep(for: .milliseconds(5))
                        counts.withLock { $0.running -= 1 }
                        if index.isMultiple(of: 3) { throw Failure() }
                    }
                }
            }
        }
        let (most, ran) = counts.withLock { ($0.most, $0.ran) }
        #expect(most == 1)
        #expect(ran == 20)
    }

    /// A suite that boots guests is one that runs only with HOBO_INTEGRATION, which its `@Suite` line
    /// asks for, by itself or through `KeptVM.enabled`.
    @Test func everySuiteThatBootsAGuestTakesItsTurn() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent()
        var suites = 0
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" && file.path != #filePath {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            where line.hasPrefix("@Suite") && (line.contains("integrationEnabled") || line.contains("KeptVM.enabled")) {
                suites += 1
                #expect(line.contains(".oneGuestAtATime"), "\(file.lastPathComponent): \(line)")
            }
        }
        #expect(suites > 1)
    }
}
