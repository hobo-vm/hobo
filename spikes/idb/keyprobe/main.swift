// KeyProbe: shows the last hardware key press (HID usage and modifiers) in a label
// that idb's accessibility tree reads back, so the spike can see what arrives.
import UIKit

final class ProbeController: UIViewController {
    let label = UILabel()
    var log: [String] = []

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.numberOfLines = 0
        label.text = "ready"
        label.accessibilityIdentifier = "keys"
        label.frame = CGRect(x: 20, y: 100, width: 360, height: 400)
        view.addSubview(label)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key else { continue }
            var mods: [String] = []
            if key.modifierFlags.contains(.shift) { mods.append("shift") }
            if key.modifierFlags.contains(.control) { mods.append("ctrl") }
            if key.modifierFlags.contains(.alternate) { mods.append("alt") }
            if key.modifierFlags.contains(.command) { mods.append("cmd") }
            log.append("\(key.keyCode.rawValue)[\(mods.joined(separator: "+"))]'\(key.charactersIgnoringModifiers)'")
        }
        label.text = log.suffix(12).joined(separator: " ")
    }
}

final class AppDelegate: UIResponder, UIApplicationDelegate {}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = ProbeController()
        window.makeKeyAndVisible()
        self.window = window
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
