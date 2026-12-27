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

        // Start the LM Studio and llama.cpp stream monitors once at launch.
        // Idempotent — safe if called multiple times or alongside CLI usage.
        // Defer to next runloop cycle so AppKit is fully initialized first.
        DispatchQueue.main.async {
            LMStudioStreamMonitor.shared.startIfNeeded()
            LlamaCppStreamMonitor.shared.startIfNeeded()
        }

        statusItemManager = StatusItemManager()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        statusItemManager?.stop()
        LMStudioStreamMonitor.shared.stop()
        LlamaCppStreamMonitor.shared.stop()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
