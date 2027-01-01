import AppKit

/// Application delegate — bootstraps the menu-bar status item.
public final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItemManager: StatusItemManager?

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Hide from Dock (menu-bar-only app).
        NSApp.setActivationPolicy(.accessory)

        statusItemManager = StatusItemManager()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        statusItemManager?.stop()
        OMLXStateStore.shared.stop()
        LlamaCppStreamMonitor.shared.stop()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
