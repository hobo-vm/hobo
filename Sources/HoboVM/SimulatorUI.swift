import CoreGraphics
import Darwin
import Foundation
import HoboControl
import HoboCore
import HoboUICore

/// `hobo ui` for an iOS simulator (#61): `UIDriver` runs in the simulator's process, over Xcode's
/// private simulator frameworks, as idb drives a simulator (spikes/sim-private). A simulator has no
/// place for an agent, and these reach it from the host: the accessibility tree through
/// AccessibilityPlatformTranslation, which asks the device through `SimDevice`; touches, keys and
/// buttons through SimulatorKit's HID client, as a hardware keyboard and a finger; a turn as the
/// GraphicsServices event Simulator.app sends; the on-screen keyboard by connecting a hardware
/// keyboard or not. None of it is API, so an Xcode update can break it: the integration test
/// (`SimulatorIntegrationTests`) drives each part.
enum SimulatorUI {
    /// Runs the command `arguments` give against `device`, printing what `hobo-ui` would, and
    /// gives its exit status.
    static func run(
        _ arguments: [String], device: SimulatorUIDevice, refs: URL, onOutput: @escaping @Sendable (GuestStream, Data) -> Void
    ) async -> Int32 {
        let json = arguments.contains("--json")
        // Handed to the driver's thread and used nowhere else, so safe though ParsableCommand isn't Sendable.
        nonisolated(unsafe) let command: any ParsableCommand
        do {
            command = try HoboUI.parseAsRoot(arguments)
        } catch {
            onOutput(.stderr, Data((HoboUI.usageError(for: error) + "\n").utf8))
            return 64
        }
        // The frameworks answer by blocking, so off the cooperative pool; one command at a time.
        return await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            Thread.detachNewThread {
                let status = device.exclusively {
                    GuestUI.drive(command, json: json, refs: refs, onOutput: onOutput) { SimulatorBackend(device: device) }
                }
                continuation.resume(returning: status)
            }
        }
    }
}

// MARK: The frameworks

/// The Objective-C runtime's way to a private method: its implementation, cast to `F`, a
/// `@convention(c)` type taking the receiver and selector first. An object a method returns
/// retained (`alloc`, `init…`) comes back `Unmanaged` and is taken as such.
private func objcMethod<F>(_ receiver: AnyObject, _ name: String, as type: F.Type) -> F {
    let selector = NSSelectorFromString(name)
    return unsafeBitCast(class_getMethodImplementation(object_getClass(receiver), selector), to: type)
}

/// A method that takes objects and returns one.
private func call(_ receiver: AnyObject, _ name: String, _ arguments: AnyObject...) -> AnyObject? {
    perform(receiver, name, arguments)?.takeUnretainedValue()
}

/// A method that takes objects and returns nothing: what `perform` gives back for it is no
/// object, and mustn't be touched.
private func tell(_ receiver: AnyObject, _ name: String, _ arguments: AnyObject...) {
    _ = perform(receiver, name, arguments)
}

private func perform(_ receiver: AnyObject, _ name: String, _ arguments: [AnyObject]) -> Unmanaged<AnyObject>? {
    let object = receiver as! NSObject
    let selector = NSSelectorFromString(name)
    return switch arguments.count {
    case 0: object.perform(selector)
    case 1: object.perform(selector, with: arguments[0])
    default: object.perform(selector, with: arguments[0], with: arguments[1])
    }
}

/// The frameworks, each opened once per process. CoreSimulator and AccessibilityPlatformTranslation
/// come with macOS; SimulatorKit with Xcode, beside its Developer folder.
struct SimulatorFrameworks {
    typealias MouseMessage = @convention(c) (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>?, UInt32, UInt, Bool) -> UnsafeMutableRawPointer?
    typealias KeyMessage = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    /// A button (0 Home, 1 lock), a direction (1 down, 2 up) and a target (0x33, the hardware).
    typealias ButtonMessage = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?

    let developerDir: String
    let mouseMessage: MouseMessage
    let keyMessage: KeyMessage
    let buttonMessage: ButtonMessage

    nonisolated(unsafe) private static var loaded: Result<SimulatorFrameworks, SimulatorUIError>?
    private static let lock = NSLock()

    static func load() throws(SimulatorUIError) -> SimulatorFrameworks {
        let result = lock.withLock {
            if loaded == nil { loaded = Result { () throws(SimulatorUIError) in try open() } }
            return loaded!
        }
        return try result.get()
    }

    private static func open() throws(SimulatorUIError) -> SimulatorFrameworks {
        let developerDir = Self.developerDir()
        let simulatorKit = URL(filePath: developerDir).deletingLastPathComponent().appending(path: "SharedFrameworks/SimulatorKit.framework/SimulatorKit").path
        for path in [
            "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
            "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation",
            simulatorKit,
        ] where dlopen(path, RTLD_NOW) == nil {
            throw .missing("\(path) (\(String(cString: dlerror())))")
        }
        let kit = dlopen(simulatorKit, RTLD_NOW)
        guard let mouse = dlsym(kit, "IndigoHIDMessageForMouseNSEvent"), let key = dlsym(kit, "IndigoHIDMessageForKeyboardArbitrary"),
            let button = dlsym(kit, "IndigoHIDMessageForButton")
        else {
            throw .missing("SimulatorKit's HID messages")
        }
        for name in ["SimServiceContext", "AXPTranslator", "AXPTranslatorResponse", "SimulatorKit.SimDeviceLegacyHIDClient"] where NSClassFromString(name) == nil {
            throw .missing(name)
        }
        return SimulatorFrameworks(
            developerDir: developerDir, mouseMessage: unsafeBitCast(mouse, to: MouseMessage.self), keyMessage: unsafeBitCast(key, to: KeyMessage.self),
            buttonMessage: unsafeBitCast(button, to: ButtonMessage.self)
        )
    }

    /// Xcode's Developer folder: `DEVELOPER_DIR`, else what `xcode-select` chose, as `xcrun` finds it.
    private static func developerDir() -> String {
        if let set = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !set.isEmpty { return set }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcode-select")
        process.arguments = ["--print-path"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let fallback = "/Applications/Xcode.app/Contents/Developer"
        guard (try? process.run()) != nil else { return fallback }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // With no developer folder chosen it fails and prints nothing, which would name no path at all.
        let chosen = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && !chosen.isEmpty ? chosen : fallback
    }
}

enum SimulatorUIError: Error, CustomStringConvertible {
    case missing(String)
    case noDevice(String)
    case failed(String)

    var description: String {
        switch self {
        case .missing(let what): "hobo ui can't reach a simulator without Xcode's simulator frameworks: \(what) isn't there"
        case .noDevice(let udid): "the simulator's device \(udid) isn't in its device set"
        case .failed(let what): what
        }
    }
}

// MARK: The device

/// A running simulator's device as `hobo ui` drives it, made once per simulator process: the
/// frameworks' handle on it, its HID client, and the turn hobo last gave it.
final class SimulatorUIDevice: @unchecked Sendable {
    let device: NSObject
    let hid: NSObject
    let udid: String
    let deviceSet: URL
    let frameworks: SimulatorFrameworks
    /// The portrait screen, in points, and screenshot pixels per point.
    let portrait: CGSize
    let scale: Double
    /// An iPad, whose apps turn upside down; an iPhone's stay upright.
    let isPad: Bool
    private let commands = NSLock()
    /// Which way up hobo last turned it: a device boots upright, and only hobo turns a headless one.
    var orientation = HoboUI.Orientation.portrait

    init(udid: String, deviceSet: URL) throws(SimulatorUIError) {
        frameworks = try SimulatorFrameworks.load()
        self.udid = udid
        self.deviceSet = deviceSet
        typealias Make = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> Unmanaged<AnyObject>?
        var error: NSError?
        guard let contextClass = NSClassFromString("SimServiceContext"),
            let context = objcMethod(contextClass, "sharedServiceContextForDeveloperDir:error:", as: Make.self)(
                contextClass, NSSelectorFromString("sharedServiceContextForDeveloperDir:error:"), frameworks.developerDir as NSString, &error
            )?.takeUnretainedValue(),
            let set = objcMethod(context, "deviceSetWithPath:error:", as: Make.self)(
                context, NSSelectorFromString("deviceSetWithPath:error:"), deviceSet.path as NSString, &error
            )?.takeUnretainedValue()
        else { throw .failed("CoreSimulator couldn't open the device set \(deviceSet.path): \(error?.localizedDescription ?? "no reason given")") }
        guard let uuid = UUID(uuidString: udid), let devices = call(set, "devicesByUDID") as? NSDictionary,
            let device = devices[uuid as NSUUID] as? NSObject
        else { throw .noDevice(udid) }
        self.device = device

        // A device whose type an Xcode update dropped has none; unwrapped, it would take the runner down.
        guard let type = call(device, "deviceType") else {
            throw .failed("CoreSimulator has no device type for the simulator \(udid): this Xcode may not support it")
        }
        typealias Size = @convention(c) (AnyObject, Selector) -> CGSize
        typealias Scale = @convention(c) (AnyObject, Selector) -> Float32
        typealias Family = @convention(c) (AnyObject, Selector) -> Int32
        let pixels = objcMethod(type, "mainScreenSize", as: Size.self)(type, NSSelectorFromString("mainScreenSize"))
        scale = Double(objcMethod(type, "mainScreenScale", as: Scale.self)(type, NSSelectorFromString("mainScreenScale")))
        portrait = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        isPad = objcMethod(type, "productFamilyID", as: Family.self)(type, NSSelectorFromString("productFamilyID")) == 2

        typealias Alloc = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>
        typealias InitHID = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject, UnsafeMutablePointer<NSError?>?) -> Unmanaged<AnyObject>?
        let hidClass: AnyClass = NSClassFromString("SimulatorKit.SimDeviceLegacyHIDClient")!
        let allocated = objcMethod(hidClass, "alloc", as: Alloc.self)(hidClass, NSSelectorFromString("alloc"))
        let initialize = unsafeBitCast(
            class_getMethodImplementation(hidClass, NSSelectorFromString("initWithDevice:error:")), to: InitHID.self
        )
        guard let hid = initialize(allocated, NSSelectorFromString("initWithDevice:error:"), device, &error)?.takeRetainedValue() as? NSObject else {
            throw .failed("SimulatorKit couldn't reach the simulator's input: \(error?.localizedDescription ?? "no reason given")")
        }
        self.hid = hid
        AccessibilityBridge.shared.device = device
    }

    /// Runs `body` with no other `hobo ui` command of this simulator's under way: two at once
    /// would mix their touches, and the translator is one per process.
    func exclusively<T>(_ body: () -> T) -> T { commands.withLock(body) }

    // MARK: Input

    /// Sends one HID message, which the client frees, and waits for it to be taken.
    private func send(_ message: UnsafeMutableRawPointer) {
        typealias Send = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, Bool, DispatchQueue, @escaping @convention(block) (NSError?) -> Void) -> Void
        let selector = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
        let done = DispatchSemaphore(value: 0)
        objcMethod(hid, "sendWithMessage:freeWhenDone:completionQueue:completion:", as: Send.self)(
            hid, selector, message, true, .global(), { _ in done.signal() }
        )
        _ = done.wait(timeout: .now() + 5)
    }

    /// A finger down or up at `point`, in portrait points. SimulatorKit's mouse message carries the
    /// touch, but a simulator takes it only repacked as idb's `FBSimulatorIndigoHID` does: a
    /// touch event (type 2) of two 144-byte payloads after a 32-byte header, the second marked
    /// 1, 2, the point as a fraction of the screen in doubles 12 and 20 bytes into each payload's
    /// event, which starts 16 bytes in. A move is another down (a dragged mouse makes no message).
    func touch(_ point: CGPoint, down: Bool) {
        var ratio = CGPoint(x: point.x / portrait.width, y: point.y / portrait.height)
        // NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp; 0x32 is the touch screen.
        guard let base = frameworks.mouseMessage(&ratio, nil, 0x32, down ? 1 : 2, false) else { return }
        let header = 0x20, payload = 144, event = 0x10, touchSize = 116
        // The client frees what it's given with free().
        let message = calloc(1, header + 2 * payload)!
        message.storeBytes(of: UInt32(payload), toByteOffset: 0x18, as: UInt32.self)
        message.storeBytes(of: UInt8(2), toByteOffset: 0x1c, as: UInt8.self)
        message.storeBytes(of: UInt32(0x0b), toByteOffset: header, as: UInt32.self)
        message.storeBytes(of: mach_absolute_time(), toByteOffset: header + 4, as: UInt64.self)
        (message + header + event).copyMemory(from: base + header + event, byteCount: touchSize)
        message.storeBytes(of: ratio.x, toByteOffset: header + event + 12, as: Double.self)
        message.storeBytes(of: ratio.y, toByteOffset: header + event + 20, as: Double.self)
        (message + header + payload).copyMemory(from: message + header, byteCount: payload)
        message.storeBytes(of: UInt32(1), toByteOffset: header + payload + event, as: UInt32.self)
        message.storeBytes(of: UInt32(2), toByteOffset: header + payload + event + 4, as: UInt32.self)
        free(base)
        send(message)
    }

    /// A key down or up, by HID usage.
    func key(_ usage: UInt32, down: Bool) {
        guard let message = frameworks.keyMessage(usage, down ? 1 : 2) else { return }
        send(message)
    }

    /// The Home or lock button down or up.
    func button(_ button: HoboUI.Button.Which, down: Bool) {
        let source: UInt32 = switch button {
        case .home: 0
        case .lock: 1
        // `UIDriver` refuses them for a simulator.
        case .back, .recents: preconditionFailure("an iOS device has no \(button.rawValue) button")
        }
        guard let message = frameworks.buttonMessage(source, down ? 1 : 2, 0x33) else { return }
        send(message)
    }

    /// Whether the device sleeps with its screen dark, which SpringBoard keeps as a notification's
    /// state; nil when the device doesn't say.
    func screenIsBlanked() -> Bool? {
        let name = "darwinNotificationGetState:name:error:"
        guard device.responds(to: NSSelectorFromString(name)) else { return nil }
        // Autoreleasing, as the error comes back unretained: a plain pointer would release it twice and crash.
        typealias GetState = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<UInt64>, NSString, AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool
        var state: UInt64 = 0
        var error: NSError?
        guard objcMethod(device, name, as: GetState.self)(device, NSSelectorFromString(name), &state, "com.apple.springboard.hasBlankedScreen", &error)
        else { return nil }
        return state != 0
    }

    /// Turns the device: a GraphicsServices device-orientation event (50, with the host's flag)
    /// to its PurpleWorkspacePort, laid out as idb's `FBSimulatorPurpleHID` lays it out: the event's
    /// type right after the Mach header, its data's size at 0x48 and the orientation at 0x4c.
    func rotate(to orientation: HoboUI.Orientation) throws(SimulatorUIError) {
        typealias Lookup = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> mach_port_t
        var error: NSError?
        let port = objcMethod(device, "lookup:error:", as: Lookup.self)(device, NSSelectorFromString("lookup:error:"), "PurpleWorkspacePort", &error)
        guard port != MACH_PORT_NULL else {
            throw .failed("the simulator has no port to turn it by: \(error?.localizedDescription ?? "no reason given")")
        }
        let size = 0x50
        let message = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { message.deallocate() }
        message.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let header = message.assumingMemoryBound(to: mach_msg_header_t.self)
        header.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND)
        header.pointee.msgh_size = mach_msg_size_t(size)
        header.pointee.msgh_remote_port = port
        header.pointee.msgh_id = 0x7b
        message.storeBytes(of: UInt32(50 | 0x20000), toByteOffset: 0x18, as: UInt32.self)
        message.storeBytes(of: UInt32(4), toByteOffset: 0x48, as: UInt32.self)
        message.storeBytes(of: orientation.deviceOrientation, toByteOffset: 0x4c, as: UInt32.self)
        let result = mach_msg(header, MACH_SEND_MSG, mach_msg_size_t(size), 0, mach_port_name_t(MACH_PORT_NULL), MACH_MSG_TIMEOUT_NONE, mach_port_name_t(MACH_PORT_NULL))
        guard result == KERN_SUCCESS else { throw .failed("the simulator didn't take the turn (Mach error \(result))") }
        self.orientation = orientation
    }

    /// Connects a hardware keyboard, which hides the on-screen one, or disconnects it.
    func connectHardwareKeyboard(_ connected: Bool) throws(SimulatorUIError) {
        typealias Connect = @convention(c) (AnyObject, Selector, Bool, UInt8, UnsafeMutablePointer<NSError?>?) -> Bool
        var error: NSError?
        let selector = NSSelectorFromString("setHardwareKeyboardEnabled:keyboardType:error:")
        guard objcMethod(device, "setHardwareKeyboardEnabled:keyboardType:error:", as: Connect.self)(device, selector, connected, 0, &error) else {
            throw .failed("the simulator didn't change its keyboard: \(error?.localizedDescription ?? "no reason given")")
        }
    }

    // MARK: Accessibility

    /// The translator, which asks the device for each element and attribute through the bridge.
    var translator: NSObject {
        let translator = call(NSClassFromString("AXPTranslator")!, "sharedInstance") as! NSObject
        typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
        if call(translator, "bridgeTokenDelegate") == nil {
            tell(translator, "setBridgeTokenDelegate:", AccessibilityBridge.shared)
        }
        objcMethod(translator, "setAccessibilityEnabled:", as: SetBool.self)(translator, NSSelectorFromString("setAccessibilityEnabled:"), true)
        return translator
    }

    /// The app in front, as an element; nil while nothing answers (during a boot).
    func frontmostApp() -> NSObject? {
        let translator = translator
        typealias Front = @convention(c) (AnyObject, Selector, UInt32, NSString) -> Unmanaged<AnyObject>?
        let token = UUID().uuidString
        let selector = NSSelectorFromString("frontmostApplicationWithDisplayId:bridgeDelegateToken:")
        guard let translation = objcMethod(translator, "frontmostApplicationWithDisplayId:bridgeDelegateToken:", as: Front.self)(
            translator, selector, 0, token as NSString
        )?.takeUnretainedValue() else { return nil }
        return element(translation, token: token)
    }

    /// The element a touch at `point` (portrait points) would reach.
    func element(at point: CGPoint) -> NSObject? {
        let translator = translator
        typealias At = @convention(c) (AnyObject, Selector, CGPoint, UInt32, NSString) -> Unmanaged<AnyObject>?
        let token = UUID().uuidString
        guard let translation = objcMethod(translator, "objectAtPoint:displayId:bridgeDelegateToken:", as: At.self)(
            translator, NSSelectorFromString("objectAtPoint:displayId:bridgeDelegateToken:"), point, 0, token as NSString
        )?.takeUnretainedValue() else { return nil }
        return element(translation, token: token)
    }

    /// The platform element for a translation, which asks through the bridge under `token`.
    private func element(_ translation: AnyObject, token: String) -> NSObject? {
        tell(translation, "setBridgeDelegateToken:", token as NSString)
        guard let element = call(translator, "macPlatformElementFromTranslation:", translation) as? NSObject else { return nil }
        if let own = call(element, "translation") { tell(own, "setBridgeDelegateToken:", token as NSString) }
        return element
    }

    /// The process an element belongs to.
    func pid(of element: NSObject) -> Int32 {
        guard let translation = call(element, "translation") else { return 0 }
        typealias Pid = @convention(c) (AnyObject, Selector) -> Int32
        return objcMethod(translation, "pid", as: Pid.self)(translation, NSSelectorFromString("pid"))
    }

    // MARK: Pasteboard

    /// The simulator's pasteboard as text, through `simctl`; nil when it holds none.
    func pasteboardText() -> String? {
        let data = simctl(["pbpaste", udid], input: nil)
        return data.map { String(decoding: $0, as: UTF8.self) }
    }

    func setPasteboard(_ text: String) throws(SimulatorUIError) {
        guard simctl(["pbcopy", udid], input: Data(text.utf8)) != nil else {
            throw .failed("simctl couldn't put the text on the simulator's pasteboard")
        }
    }

    /// Runs `simctl` with `input` on its stdin, giving its stdout, or nil if it failed.
    private func simctl(_ command: [String], input: Data?) -> Data? {
        let process = Process()
        process.executableURL = URL(filePath: Simctl.xcrun)
        process.arguments = Simctl.arguments(set: deviceSet, command)
        // pbcopy and pbpaste take text in the locale's encoding, which is MacRoman with none, as
        // under launchd: "é" went in as "√©".
        process.environment = ProcessInfo.processInfo.environment.merging(["LANG": "en_US.UTF-8"]) { _, utf8 in utf8 }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        if let input {
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}

extension HoboUI.Orientation {
    /// UIDeviceOrientation's number for it.
    var deviceOrientation: UInt32 {
        switch self {
        case .portrait: 1
        case .upsideDown: 2
        case .landscapeLeft: 3
        case .landscapeRight: 4
        }
    }
}

/// What AccessibilityPlatformTranslation asks of a host: each request it makes for an element or
/// attribute goes to the device, whose answer it waits for. The translator is one per process, as
/// is the device it asks.
final class AccessibilityBridge: NSObject, @unchecked Sendable {
    static let shared = AccessibilityBridge()
    var device: NSObject?
    /// How long one request may take before it's answered empty: a device that's gone or wedged
    /// would otherwise hold the command for good.
    static let requestTimeout: TimeInterval = 5
    /// A request's client type that gets the whole view tree, as XCTest sees it: one of 2 to 6, as
    /// seen on iOS 27.2. The translator's own, 0, is answered as VoiceOver would be, which leaves
    /// out some containers' elements: a SwiftUI sidebar's rows, a sheet's navigation bar's buttons.
    private static let viewTreeClientType = 2
    /// The client type requests go as while `askingForTheViewTree` runs, nil for the translator's own.
    private var clientType: Int?

    /// `body`'s requests asked as a client that sees the whole view tree. Only on a command's
    /// thread, which has the device to itself (`SimulatorUIDevice.exclusively`).
    func askingForTheViewTree<T>(_ body: () -> T) -> T {
        clientType = Self.viewTreeClientType
        defer { clientType = nil }
        return body()
    }

    @objc(accessibilityTranslationDelegateBridgeCallbackWithToken:)
    func callback(withToken token: NSString) -> AnyObject {
        let block: @convention(block) (AnyObject) -> AnyObject? = { [weak self] request in
            self?.send(request) ?? call(NSClassFromString("AXPTranslatorResponse")!, "emptyResponse")
        }
        return unsafeBitCast(block, to: AnyObject.self)
    }

    @objc(accessibilityTranslationConvertPlatformFrameToSystem:withToken:)
    func convert(_ frame: CGRect, withToken token: NSString) -> CGRect { frame }

    @objc(accessibilityTranslationRootParentWithToken:)
    func rootParent(withToken token: NSString) -> AnyObject? { nil }

    private func send(_ request: AnyObject) -> AnyObject? {
        guard let device else { return nil }
        // A simulator runtime whose requests have no client type is asked as VoiceOver.
        let setClientType = NSSelectorFromString("setClientType:")
        if let clientType, class_respondsToSelector(object_getClass(request), setClientType) {
            typealias SetType = @convention(c) (AnyObject, Selector, Int) -> Void
            objcMethod(request, "setClientType:", as: SetType.self)(request, setClientType, clientType)
        }
        typealias Send = @convention(c) (AnyObject, Selector, AnyObject, DispatchQueue, @escaping @convention(block) (AnyObject?) -> Void) -> Void
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        let selector = NSSelectorFromString("sendAccessibilityRequestAsync:completionQueue:completionHandler:")
        objcMethod(device, "sendAccessibilityRequestAsync:completionQueue:completionHandler:", as: Send.self)(
            device, selector, request, .global(), { response in
                answer.value = response
                done.signal()
            }
        )
        guard done.wait(timeout: .now() + Self.requestTimeout) == .success, let response = answer.value else {
            return call(NSClassFromString("AXPTranslatorResponse")!, "emptyResponse")
        }
        return response
    }

    private final class Answer: @unchecked Sendable { var value: AnyObject? }
}

// MARK: The backend

/// One `hobo ui` command's view of the simulator. Points are the app's interface points, as its
/// accessibility frames are, turned with it; a touch goes in the device's portrait points, so it
/// is turned back by how the app in front shows.
final class SimulatorBackend: UIBackend {
    typealias Element = SimulatorElement

    let device: SimulatorUIDevice
    var platform: UIPlatform { .iOS }
    let scale: PixelScale
    let screen: CGRect
    /// The app roots this command has walked, which keep their elements' parents alive.
    private var walked: [SimulatorElement] = []

    init(device: SimulatorUIDevice) {
        self.device = device
        scale = PixelScale(device.scale)
        screen = CGRect(origin: .zero, size: Self.interfaceSize(of: device))
    }

    /// The size the app in front shows at, in its interface points: the portrait screen turned with it.
    static func interfaceSize(of device: SimulatorUIDevice) -> CGSize {
        // An app still launching can answer with an empty frame, which would leave no screen to aim at.
        device.frontmostApp().flatMap { frame(of: $0) }.flatMap { $0.isEmpty ? nil : $0.size } ?? device.portrait
    }

    static func frame(of element: NSObject) -> CGRect? {
        typealias Frame = @convention(c) (AnyObject, Selector) -> CGRect
        let frame = objcMethod(element, "accessibilityFrame", as: Frame.self)(element, NSSelectorFromString("accessibilityFrame"))
        return frame.isNull ? nil : frame
    }

    func checkAccess() throws {}

    // MARK: Apps

    func identity(pid: Int32, label: String?) -> AppIdentity {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let bundle: Bundle? = proc_pidpath(pid, &path, UInt32(path.count)) > 0
            ? sequence(first: URL(filePath: String(cString: path)), next: { $0.pathComponents.count > 1 ? $0.deletingLastPathComponent() : nil })
                .first { $0.pathExtension == "app" }
                .flatMap(Bundle.init(url:))
            : nil
        let bundleName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? bundle?.object(forInfoDictionaryKey: "CFBundleName")) as? String
        let label = label?.trimmingCharacters(in: .whitespaces)
        let name = label.flatMap { $0.isEmpty ? nil : $0 } ?? bundleName ?? "pid \(pid)"
        return AppIdentity(name: name, id: bundle?.bundleIdentifier, pid: pid)
    }

    /// An iOS simulator shows one app at a time: the one in front is the only one with a tree.
    func apps() throws -> [RunningApp] { try frontmostApp().map { [$0] } ?? [] }

    func frontmostApp() throws -> RunningApp? {
        guard let app = device.frontmostApp() else { return nil }
        return RunningApp(identity: identity(pid: device.pid(of: app), label: app.attribute("AXDescription") as? String))
    }

    func root(of app: RunningApp) throws -> SimulatorElement {
        guard let element = device.frontmostApp(), device.pid(of: element) == app.identity.pid else {
            throw UIError.failed("\(app.identity.name) isn't the app in front anymore")
        }
        let root = SimulatorElement(element, parent: nil)
        walked.append(root)
        return root
    }

    func app(of element: SimulatorElement) -> AppIdentity {
        let pid = device.pid(of: element.object)
        // An element of another process (an alert of the system's over the app) isn't in the walk of
        // the app in front, so its lineage ends at itself, whose label isn't an app's name.
        let root = lineage(element).last.flatMap { $0.isRoot && device.pid(of: $0.object) == pid ? $0 : nil }
        return identity(pid: pid, label: root.flatMap { $0.object.attribute("AXDescription") as? String })
    }

    // MARK: Elements

    func current(_ element: SimulatorElement) -> ElementAttributes? { SimulatorElement.attributes(of: element.object) }

    /// The translator gives no element its parent, so it is the one the element is under in a
    /// walk of the app in front.
    func parent(of element: SimulatorElement) -> SimulatorElement? {
        if element.isRoot { return nil }
        if let parent = element.parent { return parent }
        guard let object = device.frontmostApp() else { return nil }
        let root = SimulatorElement(object, parent: nil)
        walked.append(root)
        return root.find(element.object)?.parent
    }

    func lineage(_ element: SimulatorElement) -> [SimulatorElement] {
        Array(sequence(first: element, next: parent).prefix(200))
    }

    func same(_ a: SimulatorElement, _ b: SimulatorElement) -> Bool { a.object.isEqual(b.object) }

    /// Hit-testing takes the device's portrait points, as a touch does.
    func element(at point: CGPoint) -> SimulatorElement? {
        device.element(at: portrait(point, interface)).map { SimulatorElement($0, parent: nil, isRoot: false) }
    }

    /// The deepest element that says it is focused.
    func focusedElement(of root: SimulatorElement) -> SimulatorElement? {
        var found: SimulatorElement?
        func walk(_ element: SimulatorElement, depth: Int) {
            if element.attributes().focused { found = element }
            guard depth < 60 else { return }
            for child in element.children() { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return found
    }

    func coversWhileLoggingIn(_ element: SimulatorElement) -> Bool { false }
    /// Only the app in front has elements, so there's nothing to bring forward.
    func bringForward(_ element: SimulatorElement, of app: RunningApp) {}
    func windows(over area: CGRect) -> [WindowState] { [] }
    func openMenu(notAt point: CGPoint) -> String? { nil }

    func press(_ element: SimulatorElement) throws {
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        let pressed = objcMethod(element.object, "accessibilityPerformPress", as: Press.self)(element.object, NSSelectorFromString("accessibilityPerformPress"))
        if !pressed { throw UIError.failed("it took no press") }
    }

    func scrollToVisible(_ element: SimulatorElement) -> Bool {
        tell(element.object, "accessibilityPerformAction:", "AXScrollToVisible" as NSString)
        return true
    }

    func menuBar(of root: SimulatorElement) -> SimulatorElement? { nil }
    func menuItems(of element: SimulatorElement) -> [SimulatorElement] { [] }
    func menuItem(_ element: SimulatorElement) -> MenuItemInfo {
        MenuItemInfo(title: element.attributes().displayName ?? "", enabled: true, checked: false, shortcut: nil, submenu: false)
    }

    // MARK: Touch

    /// How the app in front shows: turned with the device if its frame is, else upright (an
    /// iPhone app that won't turn, or the home screen), or upside down on an iPad.
    var interface: HoboUI.Orientation {
        let size = Self.interfaceSize(of: device)
        let turned = device.orientation
        if size.width > size.height { return turned == .landscapeLeft ? .landscapeLeft : .landscapeRight }
        return turned == .upsideDown && device.isPad ? .upsideDown : .portrait
    }

    /// `point`, in interface points, as the device's portrait points a touch is given in.
    func portrait(_ point: CGPoint, _ interface: HoboUI.Orientation) -> CGPoint {
        let size = device.portrait
        return switch interface {
        case .portrait: point
        case .upsideDown: CGPoint(x: size.width - point.x, y: size.height - point.y)
        case .landscapeRight: CGPoint(x: point.y, y: size.height - point.x)
        case .landscapeLeft: CGPoint(x: size.width - point.y, y: point.x)
        }
    }

    func touch(at point: CGPoint, hold seconds: Double) {
        let at = portrait(point, interface)
        device.touch(at, down: true)
        pause(seconds)
        device.touch(at, down: false)
    }

    func click(at point: CGPoint, right: Bool, count: Int, modifiers: [Modifier]) {
        for _ in 0..<max(count, 1) { touch(at: point, hold: 0.05) }
    }

    func movePointer(to point: CGPoint) {}

    /// How often a moving finger says where it is: a screen's 60 Hz.
    static let touchInterval = 1.0 / 60
    /// How many of those a drag's finger stays still at its end before it lifts: 0.2 s.
    static let dragSettleSteps = 12

    /// A finger from `start` to `end`, slowing to a stop there and held still a moment before it
    /// lifts, so the content stops where it was taken rather than flying on: iOS flings by the
    /// finger's speed as it lifts, and 88 points in 0.15 s at an even speed flew on to 294. The
    /// finger says where it is at 60 Hz all the way, the hold included. It takes 0.3 s, and up to
    /// 1 s for a long way.
    func drag(from start: CGPoint, to end: CGPoint, modifiers: [Modifier]) {
        let interface = interface
        let distance = hypot(end.x - start.x, end.y - start.y)
        let seconds = min(max(distance / 400, 0.3), 1)
        let steps = Int((seconds / Self.touchInterval).rounded(.up))
        device.touch(portrait(start, interface), down: true)
        for step in 1...steps {
            // Ease-out: fast at first, slowing to nothing.
            let t = Double(step) / Double(steps)
            let fraction = 1 - pow(1 - t, 3)
            let point = CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
            device.touch(portrait(point, interface), down: true)
            pause(Self.touchInterval)
        }
        for _ in 0..<Self.dragSettleSteps {
            device.touch(portrait(end, interface), down: true)
            pause(Self.touchInterval)
        }
        device.touch(portrait(end, interface), down: false)
    }

    /// How far a line of a scroll moves content: about a table row.
    static let lineDistance = 44.0

    func scroll(at point: CGPoint, _ direction: HoboUI.ScrollDirection, lines: Int) {
        scroll(at: point, direction, distance: Double(lines) * Self.lineDistance)
    }

    /// A swipe the other way from the scroll, as content follows a finger: scrolling down moves the
    /// finger up. It's kept a little inside the screen, so it can come out shorter than asked.
    func scroll(at point: CGPoint, _ direction: HoboUI.ScrollDirection, distance: Double) {
        let inset = 8.0
        let (dx, dy): (Double, Double) = switch direction {
        case .up: (0, distance)
        case .down: (0, -distance)
        case .left: (distance, 0)
        case .right: (-distance, 0)
        }
        let end = CGPoint(
            x: min(max(point.x + dx, screen.minX + inset), screen.maxX - inset),
            y: min(max(point.y + dy, screen.minY + inset), screen.maxY - inset)
        )
        drag(from: point, to: end, modifiers: [])
    }

    // MARK: Keyboard

    func key(_ spec: KeySpec) {
        guard let usage = HIDKeys.usage(ofKey: spec.key) else { return }
        let modifiers = spec.modifiers.compactMap(HIDKeys.usage(of:))
        for modifier in modifiers { device.key(modifier, down: true) }
        device.key(usage, down: true)
        device.key(usage, down: false)
        for modifier in modifiers.reversed() { device.key(modifier, down: false) }
    }

    func canType(_ character: Character) -> Bool { HIDKeys.strokes(for: character) != nil }

    func type(_ text: String) {
        let shift = HIDKeys.usage(of: .shift)!, option = HIDKeys.usage(of: .option)!
        for stroke in text.compactMap(HIDKeys.strokes(for:)).joined() {
            let held = (stroke.shift ? [shift] : []) + (stroke.option ? [option] : [])
            for modifier in held { device.key(modifier, down: true) }
            device.key(stroke.usage, down: true)
            device.key(stroke.usage, down: false)
            for modifier in held.reversed() { device.key(modifier, down: false) }
        }
    }

    /// Cmd-V with `text` on the pasteboard, then what the pasteboard had put back, once the app has
    /// had a moment to take the paste.
    func paste(_ text: String) throws {
        let before = device.pasteboardText()
        try device.setPasteboard(text)
        // Put back on the way out, a paste that never went included.
        defer { if let before { try? device.setPasteboard(before) } }
        // `simctl pbcopy` returns before the device's pasteboard has the text.
        let deadline = Date().addingTimeInterval(3)
        while device.pasteboardText() != text {
            guard Date() < deadline else { throw UIError.failed("the simulator's pasteboard didn't take the text to paste") }
            pause(0.05)
        }
        key(KeySpec(modifiers: [.command], key: "v"))
        pause(0.3)
    }

    func rotate(to orientation: HoboUI.Orientation) throws {
        try device.rotate(to: orientation)
        // The app turns with an animation; its frames move until it's done.
        pause(0.6)
    }

    func showKeyboard(_ shown: Bool) throws { try device.connectHardwareKeyboard(!shown) }

    func press(_ button: HoboUI.Button.Which, hold seconds: Double, count: Int) throws {
        let asleep = button == .lock ? device.screenIsBlanked() : nil
        for press in 0..<count {
            // Well inside the double-press time iOS allows, which an app switcher needs.
            if press > 0 { pause(0.1) }
            device.button(button, down: true)
            pause(seconds)
            device.button(button, down: false)
        }
        // iOS ignores a lock press that comes while the device is still going to sleep, so one right
        // after this, meant to wake it, would leave it asleep: this ends once the screen has changed.
        // A longer hold or a double press does something else (Siri, Wallet).
        if button == .lock, count == 1, seconds < 0.5, let asleep { waitForScreen(blanked: !asleep) }
    }

    /// Waits for the screen to go dark or light up, which takes a second or two, and gives up after five.
    private func waitForScreen(blanked: Bool) {
        let deadline = ContinuousClock.now + .seconds(5)
        while device.screenIsBlanked() == !blanked, ContinuousClock.now < deadline { pause(0.05) }
    }

    func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
}

/// An element of the simulator's app in front. The translator reads each attribute from the
/// device when asked; this keeps them as read, with the children and, from a walk, the parent.
final class SimulatorElement: AccessibleElement {
    let object: NSObject
    weak var parent: SimulatorElement?
    let isRoot: Bool
    private var fetched: ElementAttributes?
    private var cached: [SimulatorElement]?

    init(_ object: NSObject, parent: SimulatorElement?, isRoot: Bool? = nil) {
        self.object = object
        self.parent = parent
        self.isRoot = isRoot ?? (parent == nil)
    }

    func attributes() -> ElementAttributes {
        if let fetched { return fetched }
        let read = Self.attributes(of: object) ?? ElementAttributes(platform: .iOS, role: "AXUnknown")
        fetched = read
        return read
    }

    func children() -> [SimulatorElement] {
        if let cached { return cached }
        func askChildren() -> [NSObject] { (call(object, "accessibilityChildren") as? [NSObject]) ?? [] }
        var objects = askChildren()
        // A group VoiceOver's view of the tree leaves empty can still hold elements: a SwiftUI
        // sidebar's rows, a sheet's navigation bar's buttons (#77). Asked again as a client that
        // sees the whole view tree, only for these, since a whole tree takes many times as long.
        if objects.isEmpty, attributes().nativeRole == "AXGroup" {
            objects = AccessibilityBridge.shared.askingForTheViewTree(askChildren)
        }
        let children = objects.map { SimulatorElement($0, parent: self) }
        cached = children
        return children
    }

    /// The element under this one that is `object`.
    func find(_ object: NSObject, depth: Int = 0) -> SimulatorElement? {
        if self.object.isEqual(object) { return self }
        guard depth < 60 else { return nil }
        for child in children() {
            if let found = child.find(object, depth: depth + 1) { return found }
        }
        return nil
    }

    /// Its attributes as the device has them now; nil once it's gone.
    static func attributes(of object: NSObject) -> ElementAttributes? {
        guard let role = object.attribute("AXRole") as? String else { return nil }
        let value: String? = switch object.attribute("AXValue") {
        case let text as String: text
        case let text as NSAttributedString: text.string
        case let number as NSNumber: number.stringValue
        default: nil
        }
        return ElementAttributes(
            platform: .iOS, role: role, subrole: object.attribute("AXSubrole") as? String, title: object.attribute("AXTitle") as? String,
            identifier: object.attribute("AXIdentifier") as? String, label: object.attribute("AXDescription") as? String, value: value,
            frame: SimulatorBackend.frame(of: object), enabled: (object.attribute("AXEnabled") as? Bool) ?? true,
            focused: (object.attribute("AXFocused") as? Bool) ?? false, selected: (object.attribute("AXSelected") as? Bool) ?? false
        )
    }
}

extension NSObject {
    /// An NSAccessibility attribute, as the platform element answers for it.
    fileprivate func attribute(_ name: String) -> Any? {
        call(self, "accessibilityAttributeValue:", name as NSString)
    }
}
