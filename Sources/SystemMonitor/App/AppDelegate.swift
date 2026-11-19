import AppKit

/// Application delegate — bootstraps the menu-bar status item.
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItemManager: StatusItemManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hide from Dock (menu-bar-only app).
        NSApp.setActivationPolicy(.accessory)

        // Start the LM Studio stream monitor once at launch.
        // Idempotent — safe if called multiple times or alongside CLI usage.
        // Defer to next runloop cycle so AppKit is fully initialized first.
        DispatchQueue.main.async {
            LMStudioStreamMonitor.shared.startIfNeeded()
        }

        statusItemManager = StatusItemManager()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
