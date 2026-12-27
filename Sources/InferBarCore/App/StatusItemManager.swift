import AppKit

// MARK: - PopoverSessionController

/// Tracks the global NSEvent monitor and active polling state for the popover.
/// Guarantees the global monitor is torn down and polling pauses whenever AppKit
/// dismisses the popover (Esc, Mission Control space switch, focus change, etc.).
final class PopoverSessionController: NSObject, NSPopoverDelegate {
    private let addMonitor: (@escaping () -> Void) -> Any?
    private let removeMonitor: (Any) -> Void
    private let onActiveChanged: (Bool) -> Void
    private var eventMonitor: Any?

    init(
        addMonitor: @escaping (@escaping () -> Void) -> Any? = { handler in
            NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
                handler()
            }
        },
        removeMonitor: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) },
        onActiveChanged: @escaping (Bool) -> Void
    ) {
        self.addMonitor = addMonitor
        self.removeMonitor = removeMonitor
        self.onActiveChanged = onActiveChanged
        super.init()
    }

    deinit {
        tearDownMonitor()
    }

    var hasActiveMonitor: Bool { eventMonitor != nil }

    func didOpen(onOutsideClick: @escaping () -> Void) {
        tearDownMonitor()
        onActiveChanged(true)
        eventMonitor = addMonitor(onOutsideClick)
    }

    func didClose() {
        tearDownMonitor()
        onActiveChanged(false)
    }

    func popoverDidClose(_ notification: Notification) {
        didClose()
    }

    private func tearDownMonitor() {
        if let monitor = eventMonitor {
            removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}

// MARK: - StatusItemManager

/// Manages the NSStatusBar item and its popover. Holds persistent collectors via
/// `SnapshotScheduler` so SMC key enumeration runs once, per-collector intervals
/// are respected, blocking HTTP LLM calls run off the fast-path serial queue,
/// and periodic polling pauses while the popover is closed.
/// Left-click toggles the popover; right-click opens a compact menu with Quit.
final class StatusItemManager: NSObject, NSPopoverDelegate {

    private let statusItem: NSStatusItem
    private let popover: PopoverViewController
    private let scheduler: SnapshotScheduler
    private var popoverSession: PopoverSessionController!
    private var cachedSnapshot: [String: Value] = [:]

    // MARK: Init

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        popover = PopoverViewController()
        scheduler = SnapshotScheduler(
            fastCollectors: [
                CPUCollector(),
                MemoryCollector(),
                DiskCollector(),
                NetworkCollector(),
                BatteryCollector(),
                ProcessesCollector(),
                GPUCollector(),
                SMCCollector()
            ],
            asyncCollectors: [
                LMStudioCollector(),
                LlamaCppCollector()
            ]
        )

        super.init()

        popoverSession = PopoverSessionController { [weak self] active in
            self?.scheduler.setActive(active)
        }

        popover.delegate = self
        popover.onQuit = { NSApp.terminate(nil) }
        popover.onOpenActivityMonitor = { [weak self] in self?.openActivityMonitor() }

        scheduler.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            self.cachedSnapshot = snapshot
            if self.popover.isShown {
                self.popover.update(snapshot: snapshot)
            }
        }

        if let button = statusItem.button {
            let image = NSImage(
                systemSymbolName: "gauge.with.dots.needle.67percent",
                accessibilityDescription: "InferBar"
            )
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(handleStatusClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        // Warm up initial snapshot once, then stay idle until the popover opens.
        scheduler.primeAndStartIdle()

        // SYSMON_PREVIEW=1 auto-opens the popover once for screenshot validation.
        if ProcessInfo.processInfo.environment["SYSMON_PREVIEW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self else { return }
                if !self.cachedSnapshot.isEmpty {
                    self.showPopover()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.showPopover()
                    }
                }
            }
        }
    }

    deinit {
        stop()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func stop() {
        popoverSession?.didClose()
        scheduler.stop()
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        popoverSession.popoverDidClose(notification)
    }

    // MARK: - Click handling & context menu

    @objc private func handleStatusClick(_ sender: Any?) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) == true)
        if isRightClick {
            closePopover()
            showContextMenu()
            return
        }
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let amItem = NSMenuItem(title: "Open Activity Monitor", action: #selector(openActivityMonitor), keyEquivalent: "")
        amItem.target = self
        menu.addItem(amItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit InferBar", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshNow() {
        scheduler.refreshNow()
    }

    @objc private func openActivityMonitor() {
        closePopover()
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.open(url)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Popover toggle

    private func showPopover() {
        guard let button = statusItem.button else { return }
        popover.update(snapshot: cachedSnapshot, isStale: scheduler.isSnapshotStale)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popoverSession.didOpen { [weak self] in
            self?.closePopover()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        popoverSession.didClose()
    }
}
