import Foundation
import Testing
@testable import hobo

struct SkillPathsTests {
    private func json(_ paths: SkillPaths) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(paths), as: UTF8.self)
    }

    /// `installed` and `removed` are one path or null, as from hobos that wrote only Claude Code's copy.
    @Test func claudeCodesCopyKeepsItsOwnKey() throws {
        #expect(try json(SkillPaths(key: "installed", claude: "/c", paths: ["/c", "/a"])) == #"{"installed":"/c","paths":["/c","/a"]}"#)
        #expect(try json(SkillPaths(key: "removed", claude: nil, paths: ["/a"])) == #"{"paths":["/a"],"removed":null}"#)
    }
}
