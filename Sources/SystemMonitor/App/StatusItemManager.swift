import AppKit

// MARK: - StatusItemManager

/// Manages the NSStatusBar item and its popover. Holds persistent collectors so
/// SMC key enumeration runs once and delta counters sample cleanly every second.
/// Left-click toggles the popover; right-click opens a compact menu with Quit.
final class StatusItemManager: NSObject {

    private let statusItem: NSStatusItem
    private let popover: PopoverViewController
    private let sampleQueue = DispatchQueue(label: "com.systemmonitor.sampler", qos: .userInitiated)
    private let updateTimer: DispatchSourceTimer
    private let collectors: [Collector] = [
        CPUCollector(), MemoryCollector(), DiskCollector(), NetworkCollector(),
        BatteryCollector(), ProcessesCollector(), GPUCollector(), SMCCollector(),
        LMStudioCollector(), LlamaCppCollector()
    ]
    private var primed = false
    private var cachedSnapshot: [String: Value] = [:]
    private var eventMonitor: Any?

    // MARK: Init

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        popover = PopoverViewController()
        updateTimer = DispatchSource.makeTimerSource(queue: sampleQueue)

        super.init()

        popover.onQuit = { NSApp.terminate(nil) }
        popover.onOpenActivityMonitor = { [weak self] in self?.openActivityMonitor() }

        if let button = statusItem.button {
            let image = NSImage(
                systemSymbolName: "gauge.with.dots.needle.67percent",
                accessibilityDescription: "SystemMonitor"
            )
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(handleStatusClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        updateTimer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        updateTimer.setEventHandler { [weak self] in self?.update() }
        updateTimer.resume()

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
        updateTimer.cancel()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    // MARK: Update (always runs on sampleQueue)

    private func update() {
        if !primed {
            for c in collectors { _ = c.sample() }
            Thread.sleep(forTimeInterval: 0.5)
            primed = true
        }

        var snapshot: [String: Value] = ["timestamp": .str(Date().ISO8601Format())]
        for c in collectors {
            if let m = c.sample() { snapshot[c.name] = .obj(m) }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cachedSnapshot = snapshot
            if self.popover.isShown {
                self.popover.update(snapshot: snapshot)
            }
        }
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

        let quitItem = NSMenuItem(title: "Quit SystemMonitor", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshNow() {
        sampleQueue.async { [weak self] in self?.update() }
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
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        popover.update(snapshot: cachedSnapshot)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

}
