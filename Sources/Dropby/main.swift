import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: StatusController?
    private var panel: PanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Inbox.reset()
        let store = Store.shared
        store.start()
        let status = StatusController(store: store)
        self.status = status
        panel = PanelController(store: store, status: status)

        // Until people are picked: drop the panel so the setup is right there.
        if store.screen == .onboarding || store.screen == .picker {
            Task {
                try? await Task.sleep(nanoseconds: 450_000_000)
                // The picker is shown but doesn't take the keyboard: at login you're typing elsewhere.
                store.show(focus: store.screen != .picker)
            }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
