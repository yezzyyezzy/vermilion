import AppKit

@main
enum Main {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        // delegate 是弱引用，run 返回之前要一直留着它。
        withExtendedLifetime(delegate) { app.run() }
    }
}
