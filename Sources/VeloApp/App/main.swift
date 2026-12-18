import AppKit

@MainActor
private enum VeloAppEntryPoint {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

VeloAppEntryPoint.run()
