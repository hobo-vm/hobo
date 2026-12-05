import Foundation
import Testing
@testable import HoboCore

/// Reading a DeviceKit frame and laying it out around a simulator's screen, against frames written
/// here in the shape of Xcode's `chrome.json`.
@Suite struct SimulatorChromeTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "hobo-chrome-\(UUID().uuidString)")

    static let images = """
        "images": {
            "topLeft": "TL", "top": "T", "topRight": "TR", "right": "R", "bottomRight": "BR", "bottom": "B",
            "bottomLeft": "BL", "left": "L",
            "sizing": {"leftWidth": 18, "rightWidth": 18, "topHeight": 18, "bottomHeight": 18},
            "devicePadding": {"top": 0, "left": 9, "bottom": 0, "right": 9}
        }
        """

    static func input(_ name: String, anchor: String, align: String, x: Double, y: Double, onTop: Bool = false, type: String = "button") -> String {
        """
        {"name": "\(name)", "type": "\(type)", "usagePage": 12, "usage": 48, "image": "\(name)", "imageDown": "\(name) Dn",
         "anchor": "\(anchor)", "align": "\(align)", "onTop": \(onTop),
         "offsets": {"normal": {"x": \(x), "y": \(y)}, "rollover": {"x": 0, "y": 0}}}
        """
    }

    @discardableResult
    func write(_ bundle: String, identifier: String, inputs: [String] = [], extra: String = "") throws -> URL {
        let resources = directory.appending(path: "\(bundle).devicechrome/Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let json = """
            {"identifier": "\(identifier)", \(Self.images), "inputs": [\(inputs.joined(separator: ","))]\(extra)}
            """
        try json.write(to: resources.appending(path: "chrome.json"), atomically: true, encoding: .utf8)
        return resources
    }

    @Test func loadsTheFrameItsIdentifierNames() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("phone10", identifier: "com.apple.dt.devicekit.chrome.phone10")
        let resources = try write(
            "phone11", identifier: "com.apple.dt.devicekit.chrome.phone11",
            inputs: [Self.input("power", anchor: "right", align: "leading", x: -8, y: 262)],
            extra: #", "paths": {"simpleOutsideBorder": {"cornerRadiusX": 80, "cornerRadiusY": 80}}"#
        )
        let chrome = try SimulatorChrome.load(identifier: "com.apple.dt.devicekit.chrome.phone11", from: directory)
        #expect(chrome.resources.standardizedFileURL == resources.standardizedFileURL)
        #expect(chrome.images.topLeft == "TL" && chrome.images.sizing.leftWidth == 18)
        #expect(chrome.inputs.map(\.name) == ["power"] && chrome.inputs[0].press == SimulatorChrome.HIDUsage(page: 12, usage: 48))
        #expect(chrome.cornerRadius == 80)
        #expect(chrome.file(for: "TL").lastPathComponent == "TL.pdf")
    }

    /// A bundle's name is only a hint: the identifier in its `chrome.json` is what counts.
    @Test func findsAFrameWhoseBundleIsNamedOtherwise() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("renamed", identifier: "com.apple.dt.devicekit.chrome.phone11")
        #expect(try SimulatorChrome.load(identifier: "com.apple.dt.devicekit.chrome.phone11", from: directory).identifier.hasSuffix("phone11"))
    }

    /// A button of a kind a later Xcode adds is left out, and the rest of the frame still loads.
    @Test func anInputThatCantBeReadIsLeftOut() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write(
            "phone11", identifier: "com.apple.dt.devicekit.chrome.phone11",
            inputs: [Self.input("crown", anchor: "back", align: "leading", x: 0, y: 0), Self.input("power", anchor: "right", align: "leading", x: -8, y: 262)]
        )
        let chrome = try SimulatorChrome.load(identifier: "com.apple.dt.devicekit.chrome.phone11", from: directory)
        #expect(chrome.inputs.map(\.name) == ["power"])
    }

    @Test func aFrameThatIsntInstalledIsAnError() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("phone10", identifier: "com.apple.dt.devicekit.chrome.phone10")
        #expect(throws: SimulatorChromeError.notInstalled("com.apple.dt.devicekit.chrome.phone11", directory.path)) {
            try SimulatorChrome.load(identifier: "com.apple.dt.devicekit.chrome.phone11", from: directory)
        }
    }

    /// A frame's own bundle that can't be read says so, rather than that the frame isn't installed;
    /// another bundle that can't be read is passed over.
    @Test func anUnreadableFrameIsAnErrorOnlyInItsOwnBundle() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let broken = directory.appending(path: "broken.devicechrome/Contents/Resources")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: broken.appending(path: "chrome.json"))
        try write("renamed", identifier: "com.apple.dt.devicekit.chrome.phone11")
        #expect(try SimulatorChrome.load(identifier: "com.apple.dt.devicekit.chrome.phone11", from: directory).identifier.hasSuffix("phone11"))

        #expect {
            try SimulatorChrome.load(identifier: "com.apple.dt.devicekit.chrome.broken", from: directory)
        } throws: { error in
            guard case .unreadable(let bundle, _) = error as? SimulatorChromeError else { return false }
            return bundle.hasSuffix("broken.devicechrome")
        }
    }

    /// An iPhone: the body is the screen and the frame's sizing around it, with room for the side
    /// buttons, which stand out from the body's edges.
    @Test func laysOutAPhone() throws {
        let chrome = try chrome(inputs: [
            Self.input("action", anchor: "left", align: "leading", x: 8, y: 160),
            Self.input("power", anchor: "right", align: "leading", x: -8, y: 262),
            Self.input("mute", anchor: "left", align: "leading", x: 8, y: 100, type: "switch"),
        ], cornerRadius: 80)
        let layout = chrome.layout(screen: CGSize(width: 402, height: 874)) { _ in CGSize(width: 16, height: 34) }
        #expect(layout.size == CGSize(width: 438 + 18, height: 910))
        #expect(layout.body == CGRect(x: 9, y: 0, width: 438, height: 910))
        #expect(layout.screen == CGRect(x: 27, y: 18, width: 402, height: 874))
        #expect(layout.screenCornerRadius == 62)
        #expect(layout.buttons.map(\.frame) == [
            CGRect(x: 1, y: 160, width: 16, height: 34),
            CGRect(x: 9 + 438 - 8, y: 262, width: 16, height: 34),
            CGRect(x: 1, y: 100, width: 16, height: 34),
        ])
        #expect(layout.buttons.map { $0.input.press != nil } == [true, true, false])
    }

    /// An iPad's buttons on its top edge, from either end, and a Home button on its face, drawn
    /// last; a button whose image can't be read is left out, and the drawing grows to hold one
    /// that reaches past the padding.
    @Test func laysOutATablet() throws {
        let chrome = try chrome(inputs: [
            Self.input("home", anchor: "bottom", align: "center", x: 0, y: -65, onTop: true),
            Self.input("power", anchor: "top", align: "trailing", x: -84, y: 8),
            Self.input("volume", anchor: "top", align: "leading", x: 90, y: 8),
            Self.input("missing", anchor: "right", align: "center", x: -8, y: 0),
        ])
        let layout = chrome.layout(screen: CGSize(width: 800, height: 1000)) { name in
            switch name {
            case "home": CGSize(width: 44, height: 44)
            case "power", "volume": CGSize(width: 60, height: 16)
            default: nil
            }
        }
        // The top buttons stand out 8 above the body, which the padding has no room for.
        #expect(layout.body == CGRect(x: 9, y: 8, width: 836, height: 1036))
        #expect(layout.size == CGSize(width: 854, height: 1044))
        #expect(layout.buttons.map(\.input.name) == ["power", "volume", "home"])
        #expect(layout.buttons.map(\.frame) == [
            CGRect(x: 9 + 836 - 84 - 60, y: 0, width: 60, height: 16),
            CGRect(x: 9 + 90, y: 0, width: 60, height: 16),
            CGRect(x: 9 + (836 - 44) / 2, y: 8 + 1036 - 65, width: 44, height: 44),
        ])
        #expect(layout.screenCornerRadius == 0, "a frame with no corner radius")
    }

    private func chrome(inputs: [String], cornerRadius: Double? = nil) throws -> SimulatorChrome {
        let json = """
            {"identifier": "x", \(Self.images), "inputs": [\(inputs.joined(separator: ","))]}
            """
        struct File: Decodable { var images: SimulatorChrome.Images; var inputs: [SimulatorChrome.Input] }
        let file = try JSONDecoder().decode(File.self, from: Data(json.utf8))
        return SimulatorChrome(identifier: "x", resources: directory, images: file.images, inputs: file.inputs, cornerRadius: cornerRadius)
    }
}
