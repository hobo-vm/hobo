import Foundation

/// The device frame a simulator's window draws around its screen (decision 28, #67): one of the
/// bundles Xcode installs in `/Library/Developer/DeviceKit/Chrome`, which a device type names by
/// its `chromeIdentifier`. A bundle is a `chrome.json` and PDFs: the body as nine pieces (four
/// corners at their own size, four edges stretched between them), and the hardware buttons, each
/// placed against one edge of the body.
public struct SimulatorChrome: Sendable, Equatable {
    /// Where Xcode installs the frames.
    public static let directory = URL(filePath: "/Library/Developer/DeviceKit/Chrome", directoryHint: .isDirectory)

    public let identifier: String
    /// The folder the images' PDFs are in.
    public let resources: URL
    public let images: Images
    public let inputs: [Input]
    /// The radius of the body's rounded corners, if the frame gives one.
    public let cornerRadius: Double?

    public struct Images: Decodable, Sendable, Equatable {
        public var topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left: String
        /// How far the body reaches past the screen on each side.
        public var sizing: Sizing
        /// Room around the body for the buttons that stand out from it.
        public var devicePadding: Insets?
    }

    public struct Sizing: Decodable, Sendable, Equatable {
        public var leftWidth, rightWidth, topHeight, bottomHeight: Double
    }

    public struct Insets: Decodable, Sendable, Equatable {
        public var top, left, bottom, right: Double
    }

    public struct Input: Decodable, Sendable, Equatable {
        public enum Anchor: String, Decodable, Sendable { case left, right, top, bottom }
        public enum Align: String, Decodable, Sendable { case leading, center, trailing }
        public struct Point: Decodable, Sendable, Equatable { public var x, y: Double }
        public struct Offsets: Decodable, Sendable, Equatable { public var normal: Point }

        public var name: String
        public var accessibilityTitle: String?
        /// `button`, or `switch` for a ring/silent switch, which is drawn and does nothing.
        public var type: String
        /// The HID usage a press sends.
        public var usagePage: UInt32?
        public var usage: UInt32?
        public var image: String
        public var imageDown: String?
        public var anchor: Anchor
        public var align: Align
        /// Drawn over the body (an iPad's Home button) rather than under it (a side button).
        public var onTop: Bool?
        public var offsets: Offsets

        /// The usage pressing it sends to the device, or nil for an input that does nothing.
        public var press: HIDUsage? {
            guard type == "button", let usagePage, let usage else { return nil }
            return HIDUsage(page: usagePage, usage: usage)
        }
    }

    /// A HID usage, which a press of a hardware button sends.
    public struct HIDUsage: Sendable, Equatable {
        public var page: UInt32
        public var usage: UInt32

        public init(page: UInt32, usage: UInt32) {
            self.page = page
            self.usage = usage
        }
    }

    private struct File: Decodable {
        struct Paths: Decodable {
            struct Border: Decodable { var cornerRadiusX: Double? }
            var simpleOutsideBorder: Border?
        }

        /// An input this code can't read (an anchor or alignment a later Xcode adds) is left out, as
        /// one whose image can't be read is, rather than refusing the whole frame.
        struct OptionalInput: Decodable {
            var input: Input?
            init(from decoder: any Decoder) throws { input = try? Input(from: decoder) }
        }

        var identifier: String
        var images: Images
        var inputs: [OptionalInput]?
        var paths: Paths?
    }

    /// The frame `identifier` names, from `directory`. Throws if no bundle there is that frame, or
    /// its `chrome.json` can't be read.
    public static func load(identifier: String, from directory: URL = directory) throws -> SimulatorChrome {
        let bundles = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        // A bundle is named after the identifier's last part (`…chrome.phone11` is `phone11.devicechrome`);
        // that one is read first, and the rest only if it isn't the one.
        let named = identifier.split(separator: ".").last.map { "\($0).devicechrome" }
        let namedFirst = bundles.sorted { a, b in a.lastPathComponent == named && b.lastPathComponent != named }
        for bundle in namedFirst where bundle.pathExtension == "devicechrome" {
            let resources = bundle.appending(path: "Contents/Resources", directoryHint: .isDirectory)
            guard let data = try? Data(contentsOf: resources.appending(path: "chrome.json")) else { continue }
            let file: File
            do {
                file = try JSONDecoder().decode(File.self, from: data)
            } catch {
                if bundle.lastPathComponent == named { throw SimulatorChromeError.unreadable(bundle.path, String(describing: error)) }
                continue
            }
            guard file.identifier == identifier else { continue }
            return SimulatorChrome(
                identifier: identifier, resources: resources, images: file.images, inputs: (file.inputs ?? []).compactMap(\.input),
                cornerRadius: file.paths?.simpleOutsideBorder?.cornerRadiusX
            )
        }
        throw SimulatorChromeError.notInstalled(identifier, directory.path)
    }

    public init(identifier: String, resources: URL, images: Images, inputs: [Input], cornerRadius: Double? = nil) {
        self.identifier = identifier
        self.resources = resources
        self.images = images
        self.inputs = inputs
        self.cornerRadius = cornerRadius
    }

    /// The PDF an image name stands for.
    public func file(for image: String) -> URL { resources.appending(path: "\(image).pdf") }

    /// Where everything goes, in points, with the origin at the top left and y growing down.
    public struct Layout: Sendable, Equatable {
        public struct Button: Sendable, Equatable {
            public var input: Input
            public var frame: CGRect
        }

        /// The whole drawing: the body, the room the buttons stand out into, and the buttons.
        public var size: CGSize
        public var body: CGRect
        public var screen: CGRect
        /// The screen's rounded corners: the body's, less the frame around the screen.
        public var screenCornerRadius: Double
        /// In drawing order; those under the body come first.
        public var buttons: [Button]
    }

    /// Lays the frame out around a screen of `screen` points. `imageSize` gives an image's size in
    /// points, or nil for one that can't be read, whose button is left out.
    public func layout(screen: CGSize, imageSize: (String) -> CGSize?) -> Layout {
        let sizing = images.sizing
        let body = CGSize(width: screen.width + sizing.leftWidth + sizing.rightWidth, height: screen.height + sizing.topHeight + sizing.bottomHeight)
        // Laid out against the body first, then moved so that nothing is left of or above 0.
        var buttons: [Layout.Button] = []
        for input in inputs {
            guard let size = imageSize(input.image) else { continue }
            buttons.append(Layout.Button(input: input, frame: Self.place(input, size: size, on: body)))
        }
        let padding = images.devicePadding ?? Insets(top: 0, left: 0, bottom: 0, right: 0)
        var bounds = CGRect(x: -padding.left, y: -padding.top, width: body.width + padding.left + padding.right, height: body.height + padding.top + padding.bottom)
        for button in buttons { bounds = bounds.union(button.frame) }
        let shift = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
        let shifted = buttons.map { Layout.Button(input: $0.input, frame: $0.frame.applying(shift)) }
        return Layout(
            size: bounds.size,
            body: CGRect(origin: .zero, size: body).applying(shift),
            screen: CGRect(x: sizing.leftWidth, y: sizing.topHeight, width: screen.width, height: screen.height).applying(shift),
            screenCornerRadius: max(0, (cornerRadius ?? 0) - min(sizing.leftWidth, sizing.rightWidth, sizing.topHeight, sizing.bottomHeight)),
            buttons: shifted.filter { $0.input.onTop != true } + shifted.filter { $0.input.onTop == true }
        )
    }

    /// A button's frame on a body of `body` points at the origin. Its inner edge is the offset in
    /// from its anchor's edge (so a side button stands out by its width less that), and along the
    /// edge it goes from the start (`leading`: the top, or the left), the end, or the middle.
    static func place(_ input: Input, size: CGSize, on body: CGSize) -> CGRect {
        let offset = input.offsets.normal
        func along(_ length: Double, _ extent: Double, _ position: Double) -> Double {
            switch input.align {
            case .leading: position
            case .trailing: length + position - extent
            case .center: (length - extent) / 2 + position
            }
        }
        switch input.anchor {
        case .left:
            return CGRect(x: offset.x - size.width, y: along(body.height, size.height, offset.y), width: size.width, height: size.height)
        case .right:
            return CGRect(x: body.width + offset.x, y: along(body.height, size.height, offset.y), width: size.width, height: size.height)
        case .top:
            return CGRect(x: along(body.width, size.width, offset.x), y: offset.y - size.height, width: size.width, height: size.height)
        case .bottom:
            return CGRect(x: along(body.width, size.width, offset.x), y: body.height + offset.y, width: size.width, height: size.height)
        }
    }
}

public enum SimulatorChromeError: Error, Equatable, CustomStringConvertible {
    case notInstalled(String, String)
    case unreadable(String, String)

    public var description: String {
        switch self {
        case .notInstalled(let identifier, let directory): "Xcode's device frame \(identifier) isn't in \(directory)"
        case .unreadable(let bundle, let reason): "can't read the device frame \(bundle): \(reason)"
        }
    }
}
