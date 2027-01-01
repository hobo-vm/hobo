import Foundation
import Testing
@testable import hobo

struct AizyStatusCommandTests {
    /// The plugin and the command are in two files, and a renamed command would only fail in Aizy.
    @Test func thePluginRunsACommandHoboHas() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plugin = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "aizy-plugin/aizy.json"))) as? [String: Any]
        let command = try #require((plugin?["status"] as? [String: Any])?["command"] as? [String])
        #expect(command.first == "hobo")
        #expect(try HoboCommand.parseAsRoot(Array(command.dropFirst())) is AizyStatusCommand)
    }

    @Test func theCommandIsInNoHelp() {
        #expect(!Usage.text().contains("aizy"))
    }
}
