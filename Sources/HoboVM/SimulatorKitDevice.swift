import AppKit
import Foundation
import HoboCore
import IOSurface
import ObjectiveC

/// A booted simulator's screen and input, through Xcode's private simulator frameworks, for its
/// window (#67): CoreSimulator's device, whose display port hands over the screen as an IOSurface,
/// and SimulatorKit's HID client, which takes touches, keys and button presses. idb drives a
/// simulator the same way. Nothing here has a public counterpart, so every call is made by name
/// through the Objective-C runtime, and a framework or method missing from this Xcode is an error
/// that refuses the window rather than a crash.
@MainActor
final class SimulatorKitDevice {
    /// The device type's main screen, from CoreSimulator.
    struct DeviceType {
        /// In points.
        var screenSize: CGSize
        var scale: Double
        /// The frame SimulatorKit draws around it, which `SimulatorChrome` reads.
        var chromeIdentifier: String?
    }

    static let coreSimulator = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
    /// HID targets, as SimulatorKit's `IndigoHIDTarget` numbers them.
    private static let touchScreenTarget: UInt32 = 0x32
    private static let hardwareTarget: UInt32 = 0x33
    /// `IndigoHIDMessageForButton`'s code for the Home button.
    private static let homeButton: UInt32 = 0
    /// The direction codes SimulatorKit's HID messages take for a button or key going down and up.
    private static func direction(down: Bool) -> UInt32 { down ? 1 : 2 }

    let deviceType: DeviceType
    private let device: NSObject
    private let screen: NSObject
    private let simulatorKit: UnsafeMutableRawPointer
    private var hid: NSObject?
    private let log: (String) -> Void
    /// The screen callbacks' registration, while there is one.
    private var screenCallbacks: NSUUID?

    /// The device `udid` of the device set at `deviceSet`, which must be booted.
    init(developerDirectory: URL, deviceSet: URL, udid: String, log: @escaping (String) -> Void) throws {
        self.log = log
        guard dlopen(Self.coreSimulator, RTLD_NOW) != nil else { throw SimulatorKitError.framework(Self.coreSimulator, Self.dlerror()) }
        let kitPath = developerDirectory.deletingLastPathComponent()
            .appending(path: "SharedFrameworks/SimulatorKit.framework/SimulatorKit").path
        guard let kit = dlopen(kitPath, RTLD_NOW) else { throw SimulatorKitError.framework(kitPath, Self.dlerror()) }
        simulatorKit = kit

        let context = try Self.call(
            try Self.class("SimServiceContext"), "sharedServiceContextForDeveloperDir:error:", developerDirectory.path as NSString
        )
        let set = try Self.call(context, "deviceSetWithPath:error:", deviceSet.path as NSString)
        guard let devices = try Self.call(set, "devicesByUDID") as? NSDictionary, let uuid = NSUUID(uuidString: udid),
            let device = devices[uuid] as? NSObject
        else { throw SimulatorKitError.noDevice(udid, deviceSet.path) }
        self.device = device

        let type = try Self.call(device, "deviceType")
        // CoreSimulator gives the screen's size in pixels.
        let pixels = try Self.size(type, "mainScreenSize")
        let scale = try Self.float(type, "mainScreenScale")
        guard scale > 0 else { throw SimulatorKitError.call("mainScreenScale", "it gave \(scale)") }
        deviceType = DeviceType(
            screenSize: CGSize(width: pixels.width / Double(scale), height: pixels.height / Double(scale)), scale: Double(scale),
            chromeIdentifier: type.responds(to: NSSelectorFromString("chromeIdentifier")) ? (try? Self.call(type, "chromeIdentifier")) as? String : nil
        )

        // The device's main display is the port whose surface is the main screen's size; the
        // others are external displays and CarPlay, which have none until something uses them.
        let renderable = NSProtocolFromString("SimDisplayIOSurfaceRenderable")
        var found: NSObject?
        for port in (try Self.call(try Self.call(device, "io"), "ioPorts") as? [NSObject]) ?? [] {
            guard let descriptor = try? Self.call(port, "descriptor"), let renderable, descriptor.conforms(to: renderable),
                let surface = Self.surface(of: descriptor)
            else { continue }
            if CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface)) == pixels {
                found = descriptor
                break
            }
            found = found ?? descriptor
        }
        guard let found else { throw SimulatorKitError.noScreen(udid) }
        screen = found
    }

    /// The screen as it is now: with its rounded corners cut away when the device has them.
    var surface: IOSurfaceRef? {
        Self.surface(of: screen, selector: "maskedFramebufferSurface") ?? Self.surface(of: screen)
    }

    /// Calls `frame` on the main actor each time the screen has a new frame, and `surfaceChanged`
    /// when it moves to a new surface (a rotation), until `stopWatchingScreen`.
    func watchScreen(frame: @escaping @MainActor () -> Void, surfaceChanged: @escaping @MainActor () -> Void) {
        stopWatchingScreen()
        let id = NSUUID()
        screenCallbacks = id
        typealias Register = @convention(c) (
            NSObject, Selector, NSUUID, DispatchQueue,
            @convention(block) () -> Void, @convention(block) (AnyObject?, AnyObject?) -> Void, @convention(block) (AnyObject?) -> Void
        ) -> Void
        let selector = NSSelectorFromString("registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:")
        // Bound first: a closure written in the call would be passed as a block that mustn't
        // escape, and CoreSimulator keeps these.
        let onFrame: @convention(block) () -> Void = { MainActor.assumeIsolated { frame() } }
        let onSurfaces: @convention(block) (AnyObject?, AnyObject?) -> Void = { _, _ in MainActor.assumeIsolated { surfaceChanged() } }
        let onProperties: @convention(block) (AnyObject?) -> Void = { _ in MainActor.assumeIsolated { surfaceChanged() } }
        unsafeBitCast(Self.msgSend, to: Register.self)(screen, selector, id, .main, onFrame, onSurfaces, onProperties)
    }

    func stopWatchingScreen() {
        guard let id = screenCallbacks else { return }
        screenCallbacks = nil
        try? Self.perform(screen, "unregisterScreenCallbacksWithUUID:", id)
    }

    enum Phase { case began, moved, ended }

    /// A touch at `point` on the screen, in its pixels.
    func touch(_ phase: Phase, at point: CGPoint) {
        typealias Make = @convention(c) (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>?, UInt32, UInt, CGSize, UInt32) -> UnsafeMutableRawPointer?
        guard let make = function("IndigoHIDMessageForMouseNSEvent", as: Make.self) else { return }
        let type: NSEvent.EventType = switch phase {
        case .began: .leftMouseDown
        case .moved: .leftMouseDragged
        case .ended: .leftMouseUp
        }
        let pixels = CGSize(width: deviceType.screenSize.width * deviceType.scale, height: deviceType.screenSize.height * deviceType.scale)
        var point = point
        send(make(&point, nil, Self.touchScreenTarget, type.rawValue, pixels, 0))
    }

    /// The key with the Mac virtual key code `keyCode` going down or up on the device's hardware
    /// keyboard. SimulatorKit reads only an event's key code and whether it is a `keyDown`, so a
    /// modifier, which AppKit reports as `flagsChanged`, is sent as a key going down or up too.
    func key(_ keyCode: UInt16, down: Bool) {
        typealias Make = @convention(c) (NSEvent) -> UnsafeMutableRawPointer?
        guard let make = function("IndigoHIDMessageForKeyboardNSEvent", as: Make.self),
            let event = NSEvent.keyEvent(
                with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
            )
        else { return }
        send(make(event))
    }

    /// A hardware button, by the HID usage the device frame gives it.
    func button(_ usage: SimulatorChrome.HIDUsage, down: Bool) {
        typealias Make = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
        guard let make = function("IndigoHIDMessageForHIDArbitrary", as: Make.self) else { return }
        send(make(Self.hardwareTarget, usage.page, usage.usage, Self.direction(down: down)))
    }

    /// The Home button, which a device with Face ID has no button in its frame for.
    func home(down: Bool) {
        typealias Make = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
        guard let make = function("IndigoHIDMessageForButton", as: Make.self) else { return }
        send(make(Self.homeButton, Self.direction(down: down), Self.hardwareTarget))
    }

    /// The side button's usage, which locks the device.
    static let lockUsage = SimulatorChrome.HIDUsage(page: 12, usage: 48)

    // MARK: The HID client

    private func function<F>(_ name: String, as type: F.Type) -> F? {
        guard let symbol = dlsym(simulatorKit, name) else {
            log("warning: SimulatorKit has no \(name), so the window's input doesn't reach the simulator")
            return nil
        }
        return unsafeBitCast(symbol, to: F.self)
    }

    /// Sends a message an `IndigoHIDMessageFor…` function made, which the client frees.
    private func send(_ message: UnsafeMutableRawPointer?) {
        guard let message else { return }
        guard let client = hidClient() else {
            free(message)
            return
        }
        typealias Send = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer, Bool, DispatchQueue, @convention(block) (NSError?) -> Void) -> Void
        let log = log
        // Bound first, as in `watchScreen`: the client keeps it until the message is sent.
        let completion: @convention(block) (NSError?) -> Void = { error in
            if let error { log("warning: the simulator didn't take an input event: \(error.localizedDescription)") }
        }
        unsafeBitCast(Self.msgSend, to: Send.self)(
            client, NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:"), message, true, .main, completion
        )
    }

    /// Made on first use: the window may be only looked at.
    private func hidClient() -> NSObject? {
        if let hid { return hid }
        do {
            let type = try Self.class("_TtC12SimulatorKit24SimDeviceLegacyHIDClient")
            typealias Alloc = @convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>
            typealias Init = @convention(c) (NSObject, Selector, NSObject, NSErrorPointer) -> Unmanaged<NSObject>?
            let allocated = unsafeBitCast(Self.msgSend, to: Alloc.self)(type as! AnyClass, NSSelectorFromString("alloc")).takeUnretainedValue()
            var error: NSError?
            guard let client = unsafeBitCast(Self.msgSend, to: Init.self)(allocated, NSSelectorFromString("initWithDevice:error:"), device, &error)
            else { throw SimulatorKitError.call("initWithDevice:error:", error?.localizedDescription ?? "no reason given") }
            hid = client.takeRetainedValue()
            return hid
        } catch {
            log("warning: the window's input can't reach the simulator: \(error)")
            return nil
        }
    }

    // MARK: Calling by name

    /// `objc_msgSend`, cast to each call's own signature, where an `NSError **` is an `NSErrorPointer`
    /// (`objcMethod` in SimulatorUI.swift says why).
    private static let msgSend: UnsafeMutableRawPointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")!

    private static func `class`(_ name: String) throws -> AnyObject {
        guard let type = NSClassFromString(name) else { throw SimulatorKitError.missing(name) }
        return type
    }

    /// Calls a method that takes no argument, or one object and maybe an `NSError **` after it,
    /// and returns the object it returns, which must not be nil.
    private static func call(_ target: AnyObject, _ name: String, _ argument: AnyObject? = nil) throws -> NSObject {
        let selector = try check(target, name)
        let result: NSObject?
        var error: NSError?
        if name.hasSuffix(":error:") {
            typealias Call = @convention(c) (AnyObject, Selector, AnyObject?, NSErrorPointer) -> Unmanaged<NSObject>?
            result = unsafeBitCast(msgSend, to: Call.self)(target, selector, argument, &error)?.takeUnretainedValue()
        } else if name.hasSuffix(":") {
            typealias Call = @convention(c) (AnyObject, Selector, AnyObject?) -> Unmanaged<NSObject>?
            result = unsafeBitCast(msgSend, to: Call.self)(target, selector, argument)?.takeUnretainedValue()
        } else {
            typealias Call = @convention(c) (AnyObject, Selector) -> Unmanaged<NSObject>?
            result = unsafeBitCast(msgSend, to: Call.self)(target, selector)?.takeUnretainedValue()
        }
        guard let result else { throw SimulatorKitError.call(name, error?.localizedDescription ?? "it returned nothing") }
        return result
    }

    /// Calls a method that takes one object and returns nothing.
    private static func perform(_ target: AnyObject, _ name: String, _ argument: AnyObject) throws {
        typealias Call = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        unsafeBitCast(msgSend, to: Call.self)(target, try check(target, name), argument)
    }

    private static func size(_ target: AnyObject, _ name: String) throws -> CGSize {
        typealias Call = @convention(c) (AnyObject, Selector) -> CGSize
        return unsafeBitCast(msgSend, to: Call.self)(target, try check(target, name))
    }

    private static func float(_ target: AnyObject, _ name: String) throws -> Float {
        typealias Call = @convention(c) (AnyObject, Selector) -> Float
        return unsafeBitCast(msgSend, to: Call.self)(target, try check(target, name))
    }

    private static func check(_ target: AnyObject, _ name: String) throws -> Selector {
        let selector = NSSelectorFromString(name)
        guard target.responds(to: selector) else { throw SimulatorKitError.missing(name) }
        return selector
    }

    private static func surface(of screen: NSObject, selector: String = "framebufferSurface") -> IOSurfaceRef? {
        guard let object = try? call(screen, selector) else { return nil }
        return unsafeBitCast(object, to: IOSurfaceRef.self)
    }

    private static func dlerror() -> String { Darwin.dlerror().map { String(cString: $0) } ?? "unknown error" }
}

enum SimulatorKitError: Error, CustomStringConvertible {
    case framework(String, String)
    case missing(String)
    case call(String, String)
    case noDevice(String, String)
    case noScreen(String)

    var description: String {
        switch self {
        case .framework(let path, let reason): "can't load \(path) (\(reason)); a simulator's window needs Xcode"
        case .missing(let name): "this Xcode's simulator frameworks have no \(name), which the window needs"
        case .call(let name, let reason): "the simulator frameworks' \(name) failed: \(reason)"
        case .noDevice(let udid, let set): "CoreSimulator has no device \(udid) in \(set)"
        case .noScreen(let udid): "the simulator \(udid) has no screen to show yet"
        }
    }
}
