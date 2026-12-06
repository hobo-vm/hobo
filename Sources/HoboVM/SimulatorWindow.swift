import AppKit
import HoboCore

/// The window onto a running iOS simulator (`hobo view`, `start --gui`; decision 28, #67): its
/// screen inside Xcode's frame for the device, live, taking touches from the mouse, typing as a
/// hardware keyboard, and presses of the frame's buttons. It comes and goes as a VM's window does
/// (`GuestWindowPresence`), and closing it asks whether to keep the simulator running or shut it
/// down; a simulator has no state to suspend to.
@MainActor
final class SimulatorWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let deviceView: SimulatorDeviceView
    private let device: SimulatorKitDevice
    private let name: String
    private let icon: NSImage?
    /// Called when the user picks Shut Down.
    var onShutDown: (() -> Void)?
    /// Whether the window is showing, as opposed to hidden by Keep Running.
    private(set) var isShown = false
    /// The strip at the top of the window that the title and its buttons sit on.
    private let titleBarHeight: CGFloat

    /// The window for the booted device `device`. Throws if its frame can't be drawn.
    init(device: SimulatorKitDevice, name: String, chromeDirectory: URL = SimulatorChrome.directory) throws {
        self.device = device
        self.name = name
        icon = VMIcon.image(for: name)
        guard let identifier = device.deviceType.chromeIdentifier else { throw SimulatorKitError.missing("a device frame for this device type") }
        let chrome = try SimulatorChrome.load(identifier: identifier, from: chromeDirectory)
        deviceView = SimulatorDeviceView(chrome: chrome, device: device)
        let size = deviceView.layout.size
        // The device alone on the desktop, as in Xcode's Simulator: a clear window, whose shadow
        // then follows the device's outline, with the title and its buttons over a clear strip
        // above it, the one part of the window that isn't the device.
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        titleBarHeight = window.frame.height - window.contentLayoutRect.height
        super.init()
        window.title = name
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        let content = NSView()
        content.addSubview(deviceView)
        window.contentView = content
        // At the device's size in points, unless that is taller than the screen allows.
        let room = (NSScreen.main?.visibleFrame.height ?? 900) * 0.9 - titleBarHeight
        let scale = min(1, room / size.height)
        window.setContentSize(windowSize(forDeviceWidth: size.width * scale))
        window.contentMinSize = windowSize(forDeviceWidth: size.width / 4)
        window.isReleasedWhenClosed = false
        // A phone has no use for a full-screen Space, and a clear window would show an empty one.
        window.collectionBehavior.insert(.fullScreenNone)
        window.delegate = self
        placeDevice()
        window.center()
    }

    /// The window's content size for a device drawn `width` points wide.
    private func windowSize(forDeviceWidth width: CGFloat) -> NSSize {
        let size = deviceView.layout.size
        return NSSize(width: width, height: width * size.height / size.width + titleBarHeight)
    }

    /// The device fills the window below the title strip.
    private func placeDevice() {
        guard let bounds = window.contentView?.bounds else { return }
        deviceView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - titleBarHeight))
    }

    /// Resizing keeps the device's proportions, with the title strip on top of them.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let size = deviceView.layout.size
        // Each edge of the drag proposes a device width; whichever moved further from the current one wins.
        let current = sender.contentLayoutRect.width
        let fromWidth = content.width
        let fromHeight = (content.height - titleBarHeight) * size.width / size.height
        let proposed = abs(fromWidth - current) >= abs(fromHeight - current) ? fromWidth : fromHeight
        let width = max(sender.contentMinSize.width, proposed)
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: windowSize(forDeviceWidth: width))).size
    }

    func windowDidResize(_ notification: Notification) { placeDevice() }

    func windowDidResignKey(_ notification: Notification) { deviceView.releaseKeys() }

    /// Shows the window as `GuestWindowPresence.show` says, the screen following the device.
    func show(activate: Bool = true) {
        deviceView.startShowingScreen()
        GuestWindowPresence.show(window, icon: icon, menu: makeMenu(), activate: activate)
        if activate { window.makeFirstResponder(deviceView) }
        isShown = true
    }

    /// Hides the window, which stops following the screen.
    func hide() {
        isShown = false
        GuestWindowPresence.withdraw(window)
        deviceView.stopShowingScreen()
    }

    /// No Quit: quitting would end the simulator, and the close dialog already offers both ways out.
    private func makeMenu() -> NSMenu {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Keep \(name) Running in Background", action: #selector(keepRunning), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Shut Down \(name)", action: #selector(shutDown), keyEquivalent: "").target = self

        let deviceMenu = NSMenu(title: "Device")
        deviceMenu.addItem(withTitle: "Home", action: #selector(home), keyEquivalent: "h").target = self
        deviceMenu.items.last?.keyEquivalentModifierMask = [.shift, .command]
        deviceMenu.addItem(withTitle: "Lock", action: #selector(lock), keyEquivalent: "l").target = self
        return GuestWindowPresence.menuBar([appMenu, deviceMenu])
    }

    @objc private func keepRunning() { hide() }

    @objc private func shutDown() {
        hide()
        onShutDown?()
    }

    @objc private func home() { deviceView.press { down in self.device.home(down: down) } }

    @objc private func lock() { deviceView.press { down in self.device.button(SimulatorKitDevice.lockUsage, down: down) } }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Keep \(name) running?"
        alert.informativeText = "Keep Running hides the window and leaves the simulator running headless; hobo view \(name) shows it again."
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Shut Down")
        alert.addButton(withTitle: "Cancel")
        // A sheet, not a modal loop, so the control socket keeps being served while it is up.
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn: hide()
            case .alertSecondButtonReturn: shutDown()
            default: break
            }
        }
        return false
    }
}

/// The device: its frame drawn from the chrome's PDFs, laid out in the chrome's points and scaled
/// to the window, with the screen's surface in a layer over it. The mouse on the screen is a
/// finger, on a button presses it, and anywhere else on the frame moves the window.
@MainActor
final class SimulatorDeviceView: NSView {
    let layout: SimulatorChrome.Layout
    private let chrome: SimulatorChrome
    private let device: SimulatorKitDevice
    /// The screen's surface, in a view of its own so that AppKit scales it with the frame.
    private let screenView = SimulatorScreenView()
    private var images: [String: NSImage] = [:]
    /// The button the mouse went down on, drawn pressed until it comes up.
    private var pressed: SimulatorChrome.Layout.Button?
    private var touching = false
    /// The keys and modifiers sent down to the device and not yet up.
    private var heldKeys: Set<UInt16> = []

    init(chrome: SimulatorChrome, device: SimulatorKitDevice) {
        self.chrome = chrome
        self.device = device
        var images: [String: NSImage] = [:]
        func image(_ name: String) -> NSImage? {
            if let image = images[name] { return image }
            let image = NSImage(contentsOf: chrome.file(for: name))
            images[name] = image
            return image
        }
        for name in [chrome.images.topLeft, chrome.images.top, chrome.images.topRight, chrome.images.right,
                     chrome.images.bottomRight, chrome.images.bottom, chrome.images.bottomLeft, chrome.images.left] {
            _ = image(name)
        }
        for input in chrome.inputs {
            _ = image(input.image)
            if let down = input.imageDown { _ = image(down) }
        }
        layout = chrome.layout(screen: device.deviceType.screenSize) { image($0)?.size }
        self.images = images
        super.init(frame: NSRect(origin: .zero, size: layout.size))
        screenView.frame = layout.screen
        screenView.layer?.cornerRadius = layout.screenCornerRadius
        screenView.layer?.cornerCurve = .continuous
        screenView.layer?.masksToBounds = true
        addSubview(screenView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The drawing keeps the chrome's points whatever the window's size: the view scales them.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        setBoundsSize(layout.size)
    }

    func startShowingScreen() {
        showSurface()
        device.watchScreen(
            frame: { [weak self] in self?.screenView.surfaceChanged() },
            surfaceChanged: { [weak self] in self?.showSurface() }
        )
    }

    func stopShowingScreen() { device.stopWatchingScreen() }

    private func showSurface() { screenView.show(device.surface) }

    override func draw(_ dirtyRect: NSRect) {
        for button in layout.buttons where button.input.onTop != true { draw(button) }
        drawBody()
        for button in layout.buttons where button.input.onTop == true { draw(button) }
    }

    /// The device's frame from its nine parts, or a black rounded rectangle when they can't be read.
    ///
    /// By hand rather than with `NSDrawNinePartImage`, which tiles the edges: their PDFs are a point
    /// long, and the tiles' seams showed as stripes down the frame.
    private func drawBody() {
        let parts = chrome.images
        let body = layout.body
        guard let topLeft = images[parts.topLeft], let top = images[parts.top], let topRight = images[parts.topRight],
              let left = images[parts.left], let right = images[parts.right], let bottomLeft = images[parts.bottomLeft],
              let bottom = images[parts.bottom], let bottomRight = images[parts.bottomRight]
        else {
            NSColor.black.setFill()
            NSBezierPath(roundedRect: body, xRadius: 40, yRadius: 40).fill()
            return
        }
        func place(_ image: NSImage, in rect: NSRect) {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let inner = NSRect(
            x: body.minX + left.size.width, y: body.minY + top.size.height,
            width: body.width - left.size.width - right.size.width, height: body.height - top.size.height - bottom.size.height
        )
        NSColor.black.setFill()
        inner.fill()
        // The edges reach half a point under the corners, which are drawn over them, so no
        // hairline shows where they meet.
        let seam = 0.5
        place(top, in: NSRect(x: body.minX + topLeft.size.width - seam, y: body.minY,
                              width: body.width - topLeft.size.width - topRight.size.width + 2 * seam, height: top.size.height))
        place(bottom, in: NSRect(x: body.minX + bottomLeft.size.width - seam, y: body.maxY - bottom.size.height,
                                 width: body.width - bottomLeft.size.width - bottomRight.size.width + 2 * seam, height: bottom.size.height))
        place(left, in: NSRect(x: body.minX, y: body.minY + topLeft.size.height - seam,
                               width: left.size.width, height: body.height - topLeft.size.height - bottomLeft.size.height + 2 * seam))
        place(right, in: NSRect(x: body.maxX - right.size.width, y: body.minY + topRight.size.height - seam,
                                width: right.size.width, height: body.height - topRight.size.height - bottomRight.size.height + 2 * seam))
        place(topLeft, in: NSRect(origin: NSPoint(x: body.minX, y: body.minY), size: topLeft.size))
        place(topRight, in: NSRect(origin: NSPoint(x: body.maxX - topRight.size.width, y: body.minY), size: topRight.size))
        place(bottomLeft, in: NSRect(origin: NSPoint(x: body.minX, y: body.maxY - bottomLeft.size.height), size: bottomLeft.size))
        place(bottomRight, in: NSRect(origin: NSPoint(x: body.maxX - bottomRight.size.width, y: body.maxY - bottomRight.size.height), size: bottomRight.size))
    }

    private func draw(_ button: SimulatorChrome.Layout.Button) {
        let name = pressed == button ? button.input.imageDown ?? button.input.image : button.input.image
        images[name]?.draw(in: button.frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    // MARK: Input

    /// Presses and lets go, as a click on a button does.
    func press(_ send: @escaping (Bool) -> Void) {
        send(true)
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            send(false)
        }
    }

    /// Where `event` is on the screen, in its pixels, kept on it.
    private func screenPoint(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        let screen = layout.screen
        let scale = device.deviceType.scale
        let x = min(max(point.x - screen.minX, 0), screen.width) * scale
        let y = min(max(point.y - screen.minY, 0), screen.height) * scale
        return CGPoint(x: x, y: y)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if layout.screen.contains(point) {
            touching = true
            device.touch(.began, at: screenPoint(event))
        } else if let button = layout.buttons.last(where: { $0.input.press != nil && $0.frame.contains(point) }),
                  let usage = button.input.press
        {
            pressed = button
            needsDisplay = true
            device.button(usage, down: true)
        } else {
            window?.performDrag(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if touching { device.touch(.moved, at: screenPoint(event)) }
    }

    override func mouseUp(with event: NSEvent) {
        if touching {
            touching = false
            device.touch(.ended, at: screenPoint(event))
        } else if let usage = pressed?.input.press {
            pressed = nil
            needsDisplay = true
            device.button(usage, down: false)
        }
    }

    override func keyDown(with event: NSEvent) {
        heldKeys.insert(event.keyCode)
        device.key(event.keyCode, down: true)
    }

    override func keyUp(with event: NSEvent) {
        // Not for a key whose down went to a menu item (⇧⌘H) or another window.
        guard heldKeys.remove(event.keyCode) != nil else { return }
        device.key(event.keyCode, down: false)
    }

    override func flagsChanged(with event: NSEvent) {
        guard let down = Self.modifierIsDown(event.keyCode, flags: event.modifierFlags) else { return }
        if event.keyCode == Self.capsLock {
            // Each press toggles it, and macOS reports the press alone.
            device.key(event.keyCode, down: true)
            device.key(event.keyCode, down: false)
            return
        }
        if down { heldKeys.insert(event.keyCode) } else { heldKeys.remove(event.keyCode) }
        device.key(event.keyCode, down: down)
    }

    /// Lets go of every key the device has down. A key or modifier held when the window stops
    /// being key (⌘Tab) comes up in another app, so the device would otherwise keep it down:
    /// repeating, or every later key a ⌘ shortcut.
    func releaseKeys() {
        for keyCode in heldKeys { device.key(keyCode, down: false) }
        heldKeys.removeAll()
    }

    static let capsLock: UInt16 = 57

    /// Whether the modifier `keyCode` is now down, from the flags of its `flagsChanged` event, or
    /// nil for a key code that isn't a modifier. Left and right are told apart by the flags' device
    /// bits (`NX_DEVICEL…KEYMASK`), so letting go of one while the other is held reads as up.
    static func modifierIsDown(_ keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool? {
        let deviceBit: UInt? = switch keyCode {
        case 59: 0x1 // left control
        case 56: 0x2 // left shift
        case 60: 0x4 // right shift
        case 55: 0x8 // left command
        case 54: 0x10 // right command
        case 58: 0x20 // left option
        case 61: 0x40 // right option
        case 62: 0x2000 // right control
        default: nil
        }
        if let deviceBit { return flags.rawValue & deviceBit != 0 }
        switch keyCode {
        case capsLock: return flags.contains(.capsLock)
        case 63: return flags.contains(.function)
        default: return nil
        }
    }
}

/// The layer the screen's surface is shown in. Clicks go through it to the device view, which
/// turns them into touches.
@MainActor
final class SimulatorScreenView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ surface: IOSurfaceRef?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = surface
        CATransaction.commit()
    }

    /// The surface has a new frame. Core Animation reads an IOSurface's pixels again only when
    /// told: by `setContentsChanged`, which isn't in its headers, or by being given it again.
    func surfaceChanged() {
        guard let layer else { return }
        let selector = NSSelectorFromString("setContentsChanged")
        if layer.responds(to: selector) {
            layer.perform(selector)
        } else {
            let surface = layer.contents
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = nil
            layer.contents = surface
            CATransaction.commit()
        }
    }
}
