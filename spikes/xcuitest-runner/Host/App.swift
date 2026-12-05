import SwiftUI

// The UI-test target needs a host app to build against; the runner never launches it.
// It has a text field, so the spike can type into something it owns too.
@main
struct HostApp: App {
    @State private var text = ""
    var body: some Scene {
        WindowGroup {
            VStack {
                Text("hobo runner host")
                TextField("type here", text: $text).accessibilityIdentifier("field")
                Text(text).accessibilityIdentifier("echo")
            }.padding()
        }
    }
}
