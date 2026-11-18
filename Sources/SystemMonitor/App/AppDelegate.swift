import AppKit

/// Application delegate — bootstraps the menu-bar status item.
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItemManager: StatusItemManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hide from Dock (menu-bar-only app).
        NSApp.setActivationPolicy(.accessory)

        statusItemManager = StatusItemManager()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
