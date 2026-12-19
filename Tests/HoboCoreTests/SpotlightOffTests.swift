import Foundation
import Testing
@testable import HoboCore

/// `Conventions.spotlightOffScript`, run by the bash a macOS guest has, with a stand-in for mdutil
/// and a `sleep` that only moves bash's clock.
@Suite struct SpotlightOffTests {
    /// Spotlight being busy, as mdutil reports it (#117), is tried again rather than ending the create.
    @Test func spotlightOffIsTriedAgainWhileSpotlightIsBusy() throws {
        let result = try turnSpotlightOff(mdutil: """
            if [ "$1" = -a ]; then
              echo x >> "$TRIES"
              if [ $(wc -l < "$TRIES") -lt 3 ]; then echo 'Error: unable to perform operation.  (-402)'; return 1; fi
            fi
            echo 'Indexing disabled.'
            """)
        #expect(result.status == 0)
        #expect(result.output == "done\n")
        #expect(result.tries == 3)
    }

    /// mdutil's word that it worked isn't taken: each volume has to say that indexing is off.
    @Test func spotlightOffIsTriedAgainWhileAVolumeIsStillIndexed() throws {
        let result = try turnSpotlightOff(mdutil: """
            if [ "$1" = -a ]; then echo x >> "$TRIES"; return 0; fi
            if [ "$2" = /System/Volumes/Data ] && [ $(wc -l < "$TRIES") -lt 2 ]; then echo 'Indexing enabled.'; return 0; fi
            echo 'Indexing disabled.'
            """)
        #expect(result.status == 0)
        #expect(result.tries == 2)
    }

    /// When it never works, the script ends, saying what mdutil said on its stdout.
    @Test func spotlightOffFailsWithWhatMdutilSaid() throws {
        let result = try turnSpotlightOff(mdutil: """
            echo x >> "$TRIES"; echo 'Error: unable to perform operation.  (-402)'; return 1
            """)
        #expect(result.status == 1)
        #expect(result.output.contains("could not be turned off within 5 minutes"))
        #expect(result.output.contains("Error: unable to perform operation.  (-402)"))
        #expect(!result.output.contains("done"))
        #expect(result.tries > 10)
    }

    @Test func theConventionsTurnSpotlightOff() {
        #expect(Conventions.script.contains(Conventions.spotlightOffScript))
    }

    private func turnSpotlightOff(mdutil: String) throws -> (status: Int32, output: String, tries: Int) {
        let tries = FileManager.default.temporaryDirectory.appending(path: "hobo-mdutil-\(UUID().uuidString)")
        try Data().write(to: tries)
        defer { try? FileManager.default.removeItem(at: tries) }
        let bash = Process()
        bash.executableURL = URL(filePath: "/bin/bash")
        bash.arguments = ["-c", """
            set -eu
            TRIES='\(tries.path)'
            mdutil() {
            \(mdutil)
            }
            sleep() { SECONDS=$((SECONDS + $1)); }
            \(Conventions.spotlightOffScript)
            echo done
            """]
        let pipe = Pipe()
        bash.standardOutput = pipe
        bash.standardError = pipe
        try bash.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        bash.waitUntilExit()
        return (bash.terminationStatus, output, try String(contentsOf: tries, encoding: .utf8).split(separator: "\n").count)
    }
}
