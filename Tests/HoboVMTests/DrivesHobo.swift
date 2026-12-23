import Foundation
import HoboControl
import HoboCore
import Testing

/// A suite whose tests drive the signed `hobo` binary.
protocol DrivesHobo {}

extension DrivesHobo {
    func run(_ executable: String, _ arguments: [String], in directory: URL, environment extra: [String: String] = [:]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment.merging(extra) { $1 }
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func output(_ executable: String, _ arguments: [String], environment extra: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment.merging(extra) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// What `hobo view` does, but behind every other window and without activating hobo: these
    /// tests run while someone works at the Mac, and must take nothing from them.
    func quietView(_ vm: String, env: [String: String]) throws {
        let vms = URL(filePath: try #require(env["HOBO_VMS"]))
        let reply = try ControlClient.send(.view(activate: false), to: VMStore(directory: vms).job(for: vm).socket)
        #expect(reply == .accepted, "\(reply)")
    }
}
